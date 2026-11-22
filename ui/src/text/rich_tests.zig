const std = @import("std");
const text = @import("engine.zig");
const rich = text.rich;
const api = text.api;
const t = std.testing;

const names: rich.Names = .{
    .styles = &.{.{ .name = "caption", .value = 5 }},
    .palette = &.{.{ .name = "accent", .value = .{ 10, 20, 30, 120 } }},
    .icons = &.{.{ .name = "gem", .value = .{ .id = 42, .advance = 1.5, .bearing = .{ -0.2, 0.4 }, .align_to = .center } }},
    .fx = &.{.{ .name = "wave", .value = 7 }},
};
const no_args: rich.Arguments = @splat(null);

fn parse(a: std.mem.Allocator, input: []const u8, args: rich.Arguments) !rich.Attributed {
    const cap = try rich.Capacity.markup(input, args);
    var diag: rich.Diagnostic = undefined;
    return rich.parse(input, names, args, try cap.alloc(a), &diag);
}

test "backslash escapes a brace so it is never an argument slot" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var args = no_args;
    args[0] = "X";
    const data = try parse(arena.allocator(), "a\\{0}b{0}\\{c}", args);
    try t.expectEqualStrings("a{0}bX{c}", data.text);
}

test "strict parser flattens every tag and interns nested styles over codepoints" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const data = try parse(arena.allocator(),
        \\é<style=caption><b><i><color=accent><size=150%>a<size=2em>b</size>c</size></color></i></b></style><nobr><link=help><fx=wave><icon=gem/>{0}</fx></link></nobr>\<\\<color=#AABBCC>d</color><color=#10203040>e</color>
    , no_args);
    try t.expectEqualStrings("éabc\u{fffc}{0}<\\de", data.text);
    try t.expectEqual(@as(usize, 8), data.attrs.runs.len);
    const runs = data.attrs.runs;
    try t.expectEqual(@as(u32, 1), runs[1].cp_start);
    try t.expectEqual(runs[1].style_id, runs[3].style_id);
    const a = data.attrs.styles[runs[1].style_id];
    try t.expect(a.bold and a.italic);
    try t.expectEqual(@as(?api.StyleId, 5), a.font_style);
    try t.expectEqual(@as(f32, 1.5), a.size);
    try t.expectEqual(@as(f32, 2), data.attrs.styles[runs[2].style_id].size);
    try t.expectEqual([4]u8{ 10, 20, 30, 120 }, a.tint);
    const interactive = data.attrs.styles[runs[4].style_id];
    try t.expect(interactive.nobr);
    try t.expectEqual(@as(u16, 1), interactive.link);
    try t.expectEqual(@as(u16, 7), interactive.fx);
    try t.expectEqualStrings("help", data.links[0]);
    try t.expectEqual(rich.Slot{ .index = 0, .cp_start = 5, .cp_end = 8 }, data.slots[0]);
    try t.expectEqual(@as(u32, 4), data.attrs.objects[0].cp);
    try t.expectEqual(names.icons[0].value, data.attrs.objects[0].icon);
    try t.expectEqual([4]u8{ 0xaa, 0xbb, 0xcc, 255 }, data.attrs.styles[runs[6].style_id].tint);
    try t.expectEqual([4]u8{ 16, 32, 48, 64 }, data.attrs.styles[runs[7].style_id].tint);
}

test "parser errors report byte offsets and reasons" {
    const cases = [_]struct { input: []const u8, offset: usize, reason: rich.Reason }{
        .{ .input = "é<b><i></b></i>", .offset = 8, .reason = .mismatched_close },
        .{ .input = "字<b>x", .offset = 7, .reason = .unclosed_tag },
        .{ .input = "字<color=accent", .offset = 3, .reason = .unterminated_tag },
        .{ .input = "x<foo>", .offset = 1, .reason = .unknown_tag },
        .{ .input = "<icon=gem>", .offset = 0, .reason = .bad_tag },
        .{ .input = "</>", .offset = 0, .reason = .bad_tag },
        .{ .input = "</icon>", .offset = 0, .reason = .bad_tag },
        .{ .input = "<b=yes>", .offset = 0, .reason = .bad_tag },
        .{ .input = "<size=0em>", .offset = 0, .reason = .bad_value },
        .{ .input = "<size=0.0.1em>", .offset = 0, .reason = .bad_value },
        .{ .input = "<color=#aabbcG>", .offset = 0, .reason = .bad_value },
        .{ .input = "<link=>", .offset = 0, .reason = .bad_value },
        .{ .input = "<style=unknown>", .offset = 0, .reason = .unknown_style },
        .{ .input = "<color=unknown>", .offset = 0, .reason = .unknown_color },
        .{ .input = "<icon=unknown/>", .offset = 0, .reason = .unknown_icon },
        .{ .input = "<fx=unknown>", .offset = 0, .reason = .unknown_fx },
        .{ .input = "x{10}", .offset = 1, .reason = .bad_argument },
        .{ .input = "x{0:Q}", .offset = 1, .reason = .bad_specifier },
        .{ .input = "{0:F7}", .offset = 0, .reason = .bad_specifier },
        .{ .input = "{0:}", .offset = 0, .reason = .bad_specifier },
        .{ .input = "{0:P", .offset = 0, .reason = .bad_specifier },
        .{ .input = "{0:p}", .offset = 0, .reason = .bad_specifier },
        .{ .input = "{0:O1000000000}", .offset = 0, .reason = .bad_specifier },
        .{ .input = "{0 :P}", .offset = 0, .reason = .bad_argument },
        .{ .input = "{0} and {0:P}", .offset = 8, .reason = .conflicting_specifier },
        .{ .input = "{1:N} {0:P} {1:N2}", .offset = 12, .reason = .conflicting_specifier },
        .{ .input = "x\\r", .offset = 1, .reason = .bad_escape },
        .{ .input = "x\xff", .offset = 1, .reason = .invalid_utf8 },
        .{ .input = "x\xed\xa0\x80", .offset = 1, .reason = .invalid_utf8 },
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for (cases) |case| {
        const buffers = try (try rich.Capacity.markup(case.input, no_args)).alloc(arena.allocator());
        var diag: rich.Diagnostic = undefined;
        try t.expectError(error.InvalidMarkup, rich.parse(case.input, names, no_args, buffers, &diag));
        try t.expectEqual(rich.Diagnostic{ .offset = case.offset, .reason = case.reason }, diag);
        _ = arena.reset(.retain_capacity);
    }
}

test "builder uses exact caller buffers and does not interpret argument markup" {
    var bytes: [64]u8 = undefined;
    var runs: [4]api.StyleRun = undefined;
    var styles: [3]api.RichStyle = undefined;
    var style_lookup: [styles.len * 2]u32 = undefined;
    var objects: [1]api.Object = undefined;
    var links: [1][]const u8 = undefined;
    var slots: [1]rich.Slot = undefined;
    var stack: [3]rich.Frame = undefined;
    var b = rich.Builder.init(.{ .text = &bytes, .runs = &runs, .styles = &styles, .style_lookup = &style_lookup, .objects = &objects, .links = &links, .slots = &slots, .stack = &stack });
    const hostile = "<icon=gem/><link=injected>{9}</link>\\<";
    try b.text("A");
    try b.pushColor(.{ 64, 128, 255, 200 });
    try b.pushStyle(9);
    try b.pushLink("help");
    try t.expectError(error.NoSpace, b.pushLink("other"));
    try b.argument(0, hostile);
    try b.icon(names.icons[0].value);
    try b.pop();
    try b.pop();
    try b.text("b");
    try b.pop();
    try b.text("C");
    try t.expectError(error.EmptyStack, b.pop());
    try t.expectError(error.NoSpace, b.icon(names.icons[0].value));
    try t.expectError(error.NoSpace, b.text("012345678901234567890123456789"));
    const data = b.result();
    try t.expectEqualStrings("A" ++ hostile ++ "\u{fffc}bC", data.text);
    try t.expectEqual(@as(usize, 1), data.links.len);
    try t.expectEqual(@as(usize, 1), data.attrs.objects.len);
    try t.expectEqual(@as(usize, 1), data.slots.len);
    try t.expectEqual(@as(u32, 1 + hostile.len), data.attrs.objects[0].cp);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var args = no_args;
    args[0] = hostile;
    const markup = "A<link=help>{0}</link><icon=gem/>B{0}";
    const parsed = try parse(a, markup, args);
    const template = try parse(a, markup, no_args);
    const resolved = try rich.substitute(template, args, try (try rich.Capacity.markup(markup, args)).alloc(a));
    try t.expectEqualDeep(parsed, resolved);
    try t.expectEqualStrings("A" ++ hostile ++ "\u{fffc}B" ++ hostile, resolved.text);
    try t.expectEqual(@as(usize, 1), resolved.attrs.objects.len);
}

test "number specifiers parse into slots that span the literal text and substitute plain strings" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const markup = "<b>{0:P}</b> of {1:N2}, {2:D3}{3:O-2}{4:F0} {0:P} \\{0:P}";
    const data = try parse(a, markup, no_args);
    try t.expectEqualStrings("{0:P} of {1:N2}, {2:D3}{3:O-2}{4:F0} {0:P} {0:P}", data.text);
    try t.expectEqual(@as(usize, 6), data.slots.len);
    try t.expectEqual(rich.Slot{ .index = 0, .cp_start = 0, .cp_end = 5 }, data.slots[0]);
    try t.expectEqual(rich.Slot{ .index = 1, .cp_start = 9, .cp_end = 15 }, data.slots[1]);
    try t.expectEqual(rich.Slot{ .index = 3, .cp_start = 23, .cp_end = 30 }, data.slots[3]);
    // The wire is unchanged: the same slot records, now longer than three codepoints. It round trips and substitutes.
    const wire = try text.rich_wire.encode(data, try a.alloc(u8, try text.rich_wire.encodedSize(data)));
    const decoded = try text.rich_wire.decode(wire, try (try text.rich_wire.capacity(wire)).alloc(a));
    try t.expectEqualDeep(data, decoded);
    var args = no_args;
    args[0] = "25,5 %";
    args[1] = "12.345,67";
    args[2] = "007";
    args[3] = "5";
    args[4] = "3";
    var capacity = try text.rich_wire.capacity(wire);
    capacity.text = decoded.text.len + 40;
    const done = try rich.substitute(decoded, args, try capacity.alloc(a));
    try t.expectEqualStrings("25,5 % of 12.345,67, 00753 25,5 % {0:P}", done.text);
    // Arguments given at parse time replace the whole slot, specifier included; unset ones keep their literal text.
    var some = no_args;
    some[1] = "x";
    const partly = try parse(a, "{0:P}/{1:N}", some);
    try t.expectEqualStrings("{0:P}/x", partly.text);
    // A malformed slot in a template is refused by substitute.
    var bad = decoded;
    bad.text = "{0:Q} of {1:N2}, {2:D3}{3:O-2}{4:F0} {0:P} {0:P}";
    try t.expectError(error.InvalidValue, rich.substitute(bad, args, try capacity.alloc(a)));
    // Capacity counts the argument bytes of a specifier slot.
    var sized = no_args;
    sized[0] = "123456789";
    try t.expect((try rich.Capacity.markup("{0:P}", sized)).text >= 9);
}

test "a translation must keep each argument's specifier" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const validate = text.rich_validate.validate;
    try t.expectEqual(@as(usize, 0), (try validate(a, "Gain {0:P1} and {1}", "{1} und {0:P1}", names, null)).len);
    const issues = try validate(a, "Gain {0:P1} and {1}", "Gain {0:P} and {1:N}", names, null);
    var names_seen: [4][]const u8 = undefined;
    var n: usize = 0;
    for (issues) |issue| switch (issue.problem) {
        .missing_token, .extra_token => |token| {
            names_seen[n] = token.name;
            n += 1;
        },
        else => return error.TestUnexpectedResult,
    };
    try t.expectEqual(@as(usize, 4), n);
    var have: [5][]const u8 = .{ "0:P1", "1", "0:P", "1:N", "" };
    var count: usize = 0;
    for (names_seen) |seen| for (have[0..4]) |h| {
        if (std.mem.eql(u8, seen, h)) count += 1;
    };
    try t.expectEqual(@as(usize, 4), count);
    have[4] = "";
    // A conflicting or malformed specifier is a markup issue on its side.
    const bad = try validate(a, "{0:P}", "{0:P} {0}", names, null);
    try t.expectEqual(rich.Reason.conflicting_specifier, bad[0].problem.markup);
    try t.expectEqual(text.rich_validate.Side.translation, bad[0].side);
}

test "substitution preserves gaps at exact run and style capacity" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const template: rich.Attributed = .{
        .text = "a{0}b",
        .attrs = .{
            .runs = &.{
                .{ .cp_start = 0, .cp_end = 1, .style_id = 0 },
                .{ .cp_start = 4, .cp_end = 5, .style_id = 0 },
            },
            .styles = &.{.{}},
        },
        .links = &.{},
        .slots = &.{.{ .index = 0, .cp_start = 1, .cp_end = 4 }},
    };
    const capacity: rich.Capacity = .{ .text = 5, .runs = 2, .styles = 1, .objects = 0, .links = 0, .slots = 1, .depth = 0 };
    var args = no_args;
    args[0] = "é ";
    const resolved = try rich.substitute(template, args, try capacity.alloc(arena.allocator()));
    try t.expectEqualStrings("aé b", resolved.text);
    try t.expectEqualSlices(api.StyleRun, &.{
        .{ .cp_start = 0, .cp_end = 1, .style_id = 0 },
        .{ .cp_start = 3, .cp_end = 4, .style_id = 0 },
    }, resolved.attrs.runs);
    try t.expectEqual(@as(usize, 1), resolved.attrs.styles.len);
    try t.expectEqual(rich.Slot{ .index = 0, .cp_start = 1, .cp_end = 3 }, resolved.slots[0]);
}

test "style interning handles thousands of distinct sizes and reuses IDs" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const distinct = 4096;
    var markup: std.ArrayList(u8) = .empty;
    for (0..2) |_| {
        for (1..distinct + 1) |size| {
            var buf: [48]u8 = undefined;
            try markup.appendSlice(a, try std.fmt.bufPrint(&buf, "<size={d}em>x</size>", .{size}));
        }
    }
    const parsed = try parse(a, markup.items, no_args);
    try t.expectEqual(@as(usize, distinct), parsed.attrs.styles.len);
    try t.expectEqual(@as(usize, 2 * distinct), parsed.attrs.runs.len);
    for (parsed.attrs.runs, 0..) |run, i| {
        try t.expectEqual(i % distinct, run.style_id);
        try t.expectEqual(@as(f32, @floatFromInt(i % distinct + 1)), parsed.attrs.styles[run.style_id].size);
    }
}

test "wire v1 round trips rich data and rejects malformed or future records" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try parse(a, "한<style=caption><link=move><fx=wave><icon=gem/>{9}</fx></link></style>.", no_args);
    const buf = try a.alloc(u8, try text.rich_wire.encodedSize(data));
    const wire = try text.rich_wire.encode(data, buf);
    const buffs = try (try text.rich_wire.capacity(wire)).alloc(a);
    const decoded = try text.rich_wire.decode(wire, buffs);
    try t.expectEqualDeep(data, decoded);
    try t.expectError(error.NoSpace, text.rich_wire.encode(data, buf[0 .. buf.len - 1]));
    for (0..wire.len) |end|
        try t.expectError(error.InvalidData, text.rich_wire.decode(wire[0..end], buffs));
    buf[4] += 1;
    try t.expectError(error.UnsupportedVersion, text.rich_wire.capacity(wire));
}

test "translation validation compares multisets and reports each unknown name with its side and offset" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const validate = text.rich_validate.validate;
    const source = "<icon=gem/>{1}<link=more>{1}</link>{0}";
    const same = "{0}<link=more>{1}</link>{1}<icon=gem/>";
    try t.expectEqual(@as(usize, 0), (try validate(a, source, same, names, null)).len);
    const issues = try validate(a, source, "{0}<link=less>{1}</link><icon=other/><fx=no><style=x><color=p>x</color></style></fx>", names, null);
    var found: [4]bool = @splat(false);
    var missing: usize = 0;
    var extra: usize = 0;
    for (issues) |issue| switch (issue.problem) {
        .markup => |reason| {
            try t.expectEqual(.translation, issue.side);
            found[
                switch (reason) {
                    .unknown_icon => @as(usize, 0),
                    .unknown_fx => 1,
                    .unknown_style => 2,
                    .unknown_color => 3,
                    else => return error.TestUnexpectedResult,
                }
            ] = true;
        },
        .missing_token => missing += 1,
        .extra_token => extra += 1,
        else => return error.TestUnexpectedResult,
    };
    try t.expectEqual([4]bool{ true, true, true, true }, found);
    try t.expectEqual(@as(usize, 3), missing);
    try t.expectEqual(@as(usize, 2), extra);
    const warning = try validate(a, "a\u{302}\u{301}", "a<color=#ac1022>\u{302}</color>\u{301}", names, null);
    try t.expectEqual(@as(usize, 2), warning.len);
    try t.expectEqual(@as(usize, 1), warning[0].offset);
    try t.expect(warning[0].problem == .grapheme_boundary and warning[1].problem == .grapheme_boundary);
}

const raw_fonts: []const text.FontFile = &.{ .{ .path = "NotoSans-test.ttf" }, .{ .path = "NotoSansJP-test.ttf" } };

fn engineFixture(a: std.mem.Allocator) !text.Engine {
    return text.Engine.init(a, t.io, .{ .font_root = "src/text/testdata" });
}

test "paint maintains kerning, ffi ligatures and stacked Vietnamese marks and warns on split clusters" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 24 });
    const markup = "A<color=#FF0000>V</color> of<color=#FF0000>f</color>ice a<color=#FF0000>\u{302}\u{301}</color>";
    const parsed = try parse(a, markup, no_args);
    var req: api.Request = .{ .style = body, .text = parsed.text, .max_width = null };
    const plain = try engine.layout(&req);
    defer engine.release(plain.id);
    const before = engine.stats();
    req.rich = parsed.attrs;
    const painted = try engine.layout(&req);
    defer engine.release(painted.id);
    const after = engine.stats();
    try t.expectEqual(before.shaped_misses, after.shaped_misses);
    try t.expect(after.shaped_hits > before.shaped_hits);
    try t.expectApproxEqAbs(plain.metrics.w, painted.metrics.w, 0.0001);
    try t.expectEqual(plain.metrics.h, painted.metrics.h);

    const g = engine.glyphs(painted.id);
    const unpainted = engine.glyphs(plain.id);
    const paint = engine.richGlyphs(painted.id);
    try t.expectEqual(0, engine.richGlyphs(plain.id).len);
    try t.expectEqual(unpainted.len, g.len);
    for (g, unpainted, paint) |quad, reference, attrs| {
        try t.expectEqual(attrs.cluster, attrs.order);
        try t.expect(attrs.cluster != 5 and attrs.cluster != 6 and attrs.cluster != 11 and attrs.cluster != 12);
        try t.expectEqual(reference.src, quad.src);
        try t.expectApproxEqAbs(reference.dst.x, quad.dst.x, 0.0001);
        try t.expectEqual(reference.dst.y, quad.dst.y);
        if (attrs.cluster == 1) try t.expectEqual([4]u8{ 255, 0, 0, 255 }, attrs.tint) else try t.expectEqual(api.white, attrs.tint);
    }
    const issues = try text.rich_validate.validate(a, parsed.text, markup, names, .{ .engine = &engine, .style = body });
    var ligatures: usize = 0;
    var graphemes: usize = 0;
    for (issues) |issue| switch (issue.problem) {
        .ligature_boundary => ligatures += 1,
        .grapheme_boundary => graphemes += 1,
        else => return error.TestUnexpectedResult,
    };
    try t.expectEqual(@as(usize, 2), ligatures);
    try t.expectEqual(@as(usize, 1), graphemes);
}

test "shaping class split inside a word uses paragraph context and caches the joined forms" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const fonts: []const text.FontFile = &.{.{ .path = "arabic.ttf" }};
    const regular = try engine.addStyle(.{ .name = "arabic", .fonts = fonts, .size = 24 });
    const variant = try engine.addStyle(.{ .name = "variant", .fonts = fonts, .size = 24, .features = &.{"-kern"}, .language = "ar" });
    const str = "ببب";
    var req: api.Request = .{ .style = regular, .text = str, .max_width = null };
    const plain = try engine.layout(&req);
    defer engine.release(plain.id);
    try t.expectEqual(@as(usize, 6), engine.shaped.items.len);
    const expected = [3]u32{ engine.shaped.items[5].id, engine.shaped.items[3].id, engine.shaped.items[1].id };
    try t.expect(expected[0] != expected[1] and expected[1] != expected[2]);
    req.rich = .{ .runs = &.{.{ .cp_start = 1, .cp_end = 2, .style_id = 0 }}, .styles = &.{.{ .font_style = variant }} };
    const split = try engine.layout(&req);
    defer engine.release(split.id);
    try t.expectEqual(@as(usize, 3), engine.parts.items.len);
    for (engine.parts.items, expected) |part, id| {
        try t.expect(part.item != null);
        try t.expectEqual(id, engine.shaped.items[part.glyph_end - 1].id);
        try t.expectEqual(@as(usize, 2), part.glyph_end - part.glyph_begin);
    }
    try t.expectEqual(@as(u32, 2), engine.richGlyphs(split.id)[0].order);
    const hits = engine.stats().shaped_hits;
    engine.release((try engine.layout(&req)).id);
    try t.expectEqual(hits + 3, engine.stats().shaped_hits);
    // The same item string at a word end must choose the final contextual form.
    req.text = "بب";
    engine.release((try engine.layout(&req)).id);
    try t.expectEqual(expected[2], engine.shaped.items[engine.parts.items[1].glyph_end - 1].id);
}

test "SDF size scales after shaping and bitmap size itemizes" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const sdf = try engine.addStyle(.{ .name = "sdf", .fonts = raw_fonts, .size = 20 });
    const bitmap = try engine.addStyle(.{ .name = "bitmap", .fonts = raw_fonts, .size = 20, .mode = .bitmap });
    const attrs: api.Attributes = .{ .runs = &.{.{ .cp_start = 3, .cp_end = 4, .style_id = 0 }}, .styles = &.{.{ .size = 2 }} };
    var req: api.Request = .{ .style = sdf, .text = "office", .max_width = null, .rich = attrs };
    engine.release((try engine.layout(&req)).id);
    try t.expectEqual(@as(usize, 1), engine.parts.items.len);
    try t.expectEqual(@as(usize, 4), engine.shaped.items.len);
    req.style = bitmap;
    engine.release((try engine.layout(&req)).id);
    try t.expectEqual(@as(usize, 3), engine.parts.items.len);
    try t.expectEqual(@as(u32, 40 * 64), engine.parts.items[1].props.size_class);
}

test "real emphasis uses the chain and synthetic emphasis preserves shaping" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const with_italic = raw_fonts ++ &[_]text.FontFile{.{ .path = "italic.ttf" }};
    const real = try engine.addStyle(.{ .name = "real", .fonts = with_italic, .size = 24 });
    const synthetic = try engine.addStyle(.{ .name = "synthetic", .fonts = raw_fonts, .size = 24 });
    const bold: api.Attributes = .{ .runs = &.{.{ .cp_start = 0, .cp_end = 1, .style_id = 0 }}, .styles = &.{.{ .bold = true }} };
    const italic: api.Attributes = .{ .runs = &.{.{ .cp_start = 0, .cp_end = 1, .style_id = 0 }}, .styles = &.{.{ .italic = true }} };
    var req: api.Request = .{ .style = real, .text = "R", .max_width = null, .rich = italic };
    const real_quad = try engine.layout(&req);
    defer engine.release(real_quad.id);
    try t.expectEqual(@as(f32, 0), engine.richGlyphs(real_quad.id)[0].slant);
    try t.expect(engine.fonts.faces.items[engine.parts.items[0].props.face].real_italic);
    req.style = synthetic;
    const fake = try engine.layout(&req);
    defer engine.release(fake.id);
    try t.expect(engine.richGlyphs(fake.id)[0].slant > 0);
    req.rich = null;
    const plain = try engine.layout(&req);
    defer engine.release(plain.id);
    try t.expectEqual(engine.glyphs(plain.id)[0].src, engine.glyphs(fake.id)[0].src);
    try t.expectEqual(plain.metrics, fake.metrics);
    req.rich = bold;
    const weighted = try engine.layout(&req);
    defer engine.release(weighted.id);
    try t.expectEqual(@as(f32, 0), engine.richGlyphs(weighted.id)[0].bold);
    try t.expect(engine.fonts.faces.items[engine.parts.items[0].props.face].real_bold);
}

test "real italic, real bold and catalog faces preserve tight same-size lines" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const with_italic = raw_fonts ++ &[_]text.FontFile{.{ .path = "italic.ttf" }};
    const real = try engine.addStyle(.{ .name = "real", .fonts = with_italic, .size = 24 });
    const variant = try engine.addStyle(.{ .name = "alt", .fonts = &.{.{ .path = "italic.ttf" }}, .size = 24 });
    var req: api.Request = .{ .style = real, .text = "Real a\nReal a", .line_height = 0.7, .max_width = null };
    const plain = try engine.layout(&req);
    defer engine.release(plain.id);
    const cases = [_]api.RichStyle{ .{ .italic = true }, .{ .bold = true }, .{ .font_style = variant } };
    for (cases) |style| {
        req.rich = .{ .runs = &.{.{ .cp_start = 0, .cp_end = 4, .style_id = 0 }}, .styles = &.{style} };
        const layout = try engine.layout(&req);
        defer engine.release(layout.id);
        try t.expectEqual(@as(u32, 2), layout.metrics.lines);
        try t.expectApproxEqAbs(plain.metrics.h, layout.metrics.h, 0.0001);
        try t.expectEqual(plain.metrics.baseline, layout.metrics.baseline);
        const face = engine.fonts.faces.items[engine.parts.items[0].props.face];
        if (style.italic) try t.expect(face.real_italic);
        if (style.bold) try t.expect(face.real_bold);
    }
}

test "linked pen cells include internal whitespace and the area above short letters" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 20 });
    const parsed = try parse(arena.allocator(), "<link=help>Terms of use</link> now", no_args);
    const layout = try engine.layout(&.{ .style = body, .text = parsed.text, .rich = parsed.attrs, .max_width = null });
    defer engine.release(layout.id);
    const quads = engine.glyphs(layout.id);
    const api_engine = engine.apiEngine();
    const cells = api_engine.vtable.linkCells.?(api_engine.ptr, layout.id);
    try t.expectEqual(@as(usize, 12), cells.len);
    const gap = (cells[5].left + cells[5].right) / 2;
    const cap = quads[0].dst.y + 0.5;
    try t.expect(cap < quads[5].dst.y);
    try t.expectEqual(@as(u16, 1), engine.apiEngine().linkAt(layout.id, gap, cap));
    try t.expectEqual(@as(u16, 1), engine.apiEngine().linkAt(layout.id, (cells[6].left + cells[6].right) / 2, cap));
    try t.expectEqual(@as(u16, 0), engine.apiEngine().linkAt(layout.id, cells[cells.len - 1].right + 0.1, cap));
    try t.expectEqual(@as(u16, 0), engine.apiEngine().linkAt(layout.id, gap, layout.metrics.h));

    var no_cells = api_engine.vtable.*;
    no_cells.linkCells = null;
    const ink = quads[0].dst;
    try t.expectEqual(@as(u16, 1), engine.richGlyphs(layout.id)[0].link);
    const fallback: api.Engine = .{ .ptr = api_engine.ptr, .vtable = &no_cells };
    try t.expectEqual(@as(u16, 0), fallback.linkAt(layout.id, ink.x + ink.w / 2, ink.y + ink.h / 2));
}

test "bitmap synthetic bold has distinct raster coverage and the same advance" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const bitmap = try engine.addStyle(.{ .name = "bitmap", .fonts = &.{.{ .path = "italic.ttf" }}, .size = 80, .mode = .bitmap });
    var req: api.Request = .{ .style = bitmap, .text = "R", .max_width = null };
    const plain = try engine.layout(&req);
    defer engine.release(plain.id);
    req.rich = .{ .runs = &.{.{ .cp_start = 0, .cp_end = 1, .style_id = 0 }}, .styles = &.{.{ .bold = true }} };
    const bold = try engine.layout(&req);
    defer engine.release(bold.id);
    const a = engine.glyphs(plain.id)[0];
    const b = engine.glyphs(bold.id)[0];
    try t.expect(a.src.x != b.src.x or a.src.y != b.src.y);
    try t.expect(b.src.w > a.src.w);
    try t.expect(b.dst.x < a.dst.x);
    try t.expectApproxEqAbs((b.src.w - a.src.w) / 2, a.dst.x - b.dst.x, 1);
    try t.expectEqual(@as(f32, 0), engine.richGlyphs(bold.id)[0].bold);
    try t.expectEqual(plain.metrics, bold.metrics);
    const again = try engine.layout(&req);
    try t.expectEqual(b, engine.glyphs(again.id)[0]);
    try t.expectEqual(engine.richGlyphs(bold.id)[0], engine.richGlyphs(again.id)[0]);
    engine.release(again.id);
    req.rich = null;
    const recycled = try engine.layout(&req);
    defer engine.release(recycled.id);
    try t.expectEqual(0, engine.richGlyphs(recycled.id).len);
}

test "malformed attributes report a dedicated error" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 20 });
    const invalid = [_]api.Attributes{
        .{ .runs = &.{.{ .cp_start = 0, .cp_end = 2, .style_id = 0 }}, .styles = &.{.{}} },
        .{ .objects = &.{.{ .cp = 0, .icon = .{ .id = 1 } }} },
        .{ .styles = &.{.{ .size = 0 }} },
    };
    for (invalid) |attrs| try t.expectError(error.InvalidAttributes, engine.layout(&.{
        .style = style,
        .text = "a",
        .rich = attrs,
        .max_width = null,
    }));

    const bitmap = try engine.addStyle(.{ .name = "bitmap", .fonts = raw_fonts, .size = 16, .mode = .bitmap });
    try t.expectError(error.InvalidAttributes, engine.layout(&.{
        .style = bitmap,
        .text = "a",
        .rich = .{ .runs = &.{.{ .cp_start = 0, .cp_end = 1, .style_id = 0 }}, .styles = &.{.{ .size = 1024 }} },
        .scale = 2,
        .max_width = null,
    }));
}

test "icons grow their line, glue to neighbours, and carry link and fx metadata" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 20 });
    const parsed = try parse(a, "a<link=help><fx=wave><color=accent><size=3em><icon=gem/></size></color></fx></link>b\na", no_args);
    const plain = try engine.layout(&.{ .style = body, .text = "ab\na", .max_width = 25 });
    defer engine.release(plain.id);
    const glued = try engine.layout(&.{ .style = body, .text = parsed.text, .rich = parsed.attrs, .max_width = 25 });
    defer engine.release(glued.id);
    try t.expectEqual(@as(u32, 2), glued.metrics.lines);
    try t.expect(glued.metrics.h > plain.metrics.h);
    const g = engine.glyphs(glued.id)[1];
    const attrs = engine.richGlyphs(glued.id)[1];
    try t.expectEqual(.icon, attrs.kind);
    try t.expectEqual(@as(u32, 42), attrs.icon);
    try t.expectEqual(@as(u16, 7), attrs.fx);
    try t.expectEqual(@as(u32, 1), attrs.cluster);
    try t.expectEqual(@as(u32, 1), attrs.order);
    try t.expectEqual(names.palette[0].value, attrs.tint);
    try t.expect(g.dst.y >= 0);
    try t.expectEqual(@as(u16, 1), engine.apiEngine().linkAt(glued.id, g.dst.x + g.dst.w / 2, g.dst.y + g.dst.h / 2));
    try t.expectEqual(@as(u16, 0), engine.apiEngine().linkAt(glued.id, -500, 0));

    const spaced = try parse(a, "a <icon=gem/> b", no_args);
    const broken = try engine.layout(&.{ .style = body, .text = spaced.text, .rich = spaced.attrs, .max_width = 25 });
    defer engine.release(broken.id);
    try t.expectEqual(@as(u32, 3), broken.metrics.lines);

    const nobr = try parse(a, "<nobr>a b</nobr>", no_args);
    const unbroken = try engine.layout(&.{ .style = body, .text = nobr.text, .rich = nobr.attrs, .max_width = 15 });
    defer engine.release(unbroken.id);
    try t.expectEqual(@as(u32, 1), unbroken.metrics.lines);
}

test "decoration quads share glyph metadata and require no atlas pins" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 20 });
    const layout = try engine.layout(&.{
        .style = body,
        .text = "A A",
        .max_width = null,
        .rich = .{
            .runs = &.{.{ .cp_start = 0, .cp_end = 3, .style_id = 0 }},
            .styles = &.{.{ .link = 1, .fx = 2, .underline = true, .strike = true }},
        },
    });
    defer engine.release(layout.id);
    const quads = engine.glyphs(layout.id);
    try t.expectEqual(@as(usize, 8), quads.len);
    const paint = engine.richGlyphs(layout.id);
    try t.expectEqual(.underline, paint[1].kind);
    try t.expectEqual(.strike, paint[2].kind);
    try t.expectEqual(@as(u16, 2), paint[1].fx);
    try t.expectEqual(@as(u16, 1), engine.apiEngine().linkAt(layout.id, quads[3].dst.x + 1, quads[3].dst.y + 0.1));
}

test "warm retained 200-string rich screen allocates zero Zig bytes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try engineFixture(counting.allocator());
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 24 });
    var inputs: [200]rich.Attributed = undefined;
    for (&inputs, 0..) |*input, i| {
        var buf: [160]u8 = undefined;
        // Vary the paint while keeping the shaping keys within one cache set's capacity.
        const markup = try std.fmt.bufPrint(&buf, "<color=#{X:0>6}>A</color> <link=help><icon=gem/></link> A", .{i});
        // Link names borrow the markup, so keep it alongside the attributed result.
        input.* = try parse(arena.allocator(), try arena.allocator().dupe(u8, markup), no_args);
    }
    var handles: [inputs.len]api.LayoutId = undefined;
    var before_bytes: usize = 0;
    var before: text.Stats = undefined;
    for (0..10) |frame| {
        for (inputs, &handles) |input, *handle| {
            handle.* = (try engine.layout(&.{ .style = body, .text = input.text, .rich = input.attrs, .max_width = 310 })).id;
            try t.expect(engine.glyphs(handle.*).len > 0);
        }
        var i = handles.len;
        while (i != 0) {
            i -= 1;
            engine.release(handles[i]);
        }
        const uploads = engine.takeUploads();
        if (frame == 0) {
            before_bytes = counting.allocated_bytes;
            before = engine.stats();
        } else try t.expectEqual(@as(usize, 0), uploads.len);
    }
    const after = engine.stats();
    try t.expectEqual(before_bytes, counting.allocated_bytes);
    try t.expectEqual(before.shaped_misses, after.shaped_misses);
    try t.expect(after.shaped_hits > before.shaped_hits);
    const hits = after.shaped_hits - before.shaped_hits;
    std.debug.print("rich warm screen: 0 Zig bytes, {d}/{d} shaped-word hits over 9 frames, zero uploads\n", .{ hits, hits });
}

test "monochrome text symbols and private-use glyphs can use system fallback" {
    const candidate = struct {
        fn at(_: *const anyopaque, index: usize) ?@import("provider.zig").Candidate {
            return if (index == 0) .{ .file = .{ .path = "tools/text_demo_assets/symbols.ttf" } } else null;
        }
        const context: u8 = 0;
    };
    var engine = try text.Engine.init(t.allocator, t.io, .{
        .font_root = "src/text/testdata",
        .fallback = .{ .ptr = &candidate.context, .at = candidate.at },
    });
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts[0..1], .size = 20 });
    const layout = try engine.layout(&.{ .style = body, .text = "™♥▶✔\u{e0a0}", .max_width = null });
    defer engine.release(layout.id);
    try t.expectEqual(@as(usize, 5), engine.glyphs(layout.id).len);
    for (engine.shaped.items) |glyph| try t.expect(glyph.id != 0);
    try t.expectEqual(@as(usize, 2), engine.fonts.faces.items.len);
}

test "nobr preserves CJK shape segments and icons survive a preceding grapheme prepend" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 20 });
    const parsed = try parse(arena.allocator(), "<nobr>日本語</nobr>", no_args);
    var request: api.Request = .{ .style = style, .text = parsed.text, .max_width = 21, .lang = "ja" };
    const plain = try engine.layout(&request);
    defer engine.release(plain.id);
    const before = engine.stats();
    const plain_parts = engine.parts.items.len;
    request.rich = parsed.attrs;
    const unbroken = try engine.layout(&request);
    defer engine.release(unbroken.id);
    try t.expectEqual(@as(u32, 3), plain.metrics.lines);
    try t.expectEqual(@as(u32, 1), unbroken.metrics.lines);
    try t.expectEqual(plain_parts, engine.parts.items.len);
    try t.expectEqual(before.shaped_misses, engine.stats().shaped_misses);

    const icons = try parse(arena.allocator(), "\u{600}<icon=gem/> <icon=gem/>", no_args);
    const layout = try engine.layout(&.{ .style = style, .text = icons.text, .rich = icons.attrs, .max_width = null });
    defer engine.release(layout.id);
    var found: usize = 0;
    for (engine.richGlyphs(layout.id)) |attrs| {
        if (attrs.kind == .icon) found += 1;
    }
    try t.expectEqual(@as(usize, 2), found);
}

test "font-aware validation reports unrealizable size and missing font at the run offsets" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 20 });
    const missing = try engine.addStyle(.{ .name = "missing", .fonts = &.{.{ .path = "missing-test.ttf" }}, .size = 24 });
    const report = try text.rich_validate.validate(arena.allocator(), "Before", "<size=100000em>A</size>B<style=missing>C</style>", .{
        .styles = &.{.{ .name = "missing", .value = missing }},
    }, .{ .engine = &engine, .style = body });
    try t.expectEqual(@as(usize, 2), report.len);
    try t.expectEqual(.unrepresentable_size, report[0].problem);
    try t.expectEqual(@as(usize, 0), report[0].offset);
    try t.expectEqual(.font_unavailable, report[1].problem);
    try t.expectEqual(@as(usize, "<size=100000em>A</size>B".len), report[1].offset);
    const single = try text.rich_validate.validate(arena.allocator(), "A", "<size=100000em>A</size>", names, .{ .engine = &engine, .style = body });
    try t.expectEqual(@as(usize, 1), single.len);
    try t.expectEqual(.unrepresentable_size, single[0].problem);
    const invalid_base = try text.rich_validate.validate(arena.allocator(), "", "<style=body>A</style>", .{
        .styles = &.{.{ .name = "body", .value = body }},
    }, .{ .engine = &engine, .style = missing });
    try t.expectEqual(@as(usize, 2), invalid_base.len);
    try t.expectEqual(.font_unavailable, invalid_base[1].problem);
    try t.expectEqual(@as(usize, 0), invalid_base[1].offset);
}

test "paint keeps tightly spaced lines and legacy synthesized base faces intact" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{
        .name = "legacy",
        .fonts = &.{.{ .path = "italic.ttf" }},
        .size = 24,
        .weight = 700,
    });
    var req: api.Request = .{ .style = style, .text = "Real", .line_height = 0.5, .max_width = null };
    const plain = try engine.layout(&req);
    defer engine.release(plain.id);
    req.rich = .{
        .runs = &.{.{ .cp_start = 1, .cp_end = 4, .style_id = 0 }},
        .styles = &.{.{ .italic = true, .tint = .{ 255, 0, 0, 255 } }},
    };
    const rich_layout = try engine.layout(&req);
    defer engine.release(rich_layout.id);
    try t.expectEqual(@as(usize, 1), engine.parts.items.len);
    try t.expectApproxEqAbs(plain.metrics.h, rich_layout.metrics.h, 0.0001);
    try t.expectEqual(plain.metrics.w, rich_layout.metrics.w);
    for (engine.glyphs(plain.id), engine.glyphs(rich_layout.id)) |a, b| try t.expectEqual(a.dst, b.dst);
}

test "ellipsis reshapes the contextual ending without the discarded Arabic suffix" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const fonts: []const text.FontFile = &.{.{ .path = "arabic.ttf" }};
    const regular = try engine.addStyle(.{ .name = "arabic", .fonts = fonts, .size = 24 });
    const variant = try engine.addStyle(.{ .name = "variant", .fonts = fonts, .size = 24, .features = &.{"-kern"} });
    const reference = try engine.layout(&.{ .style = regular, .text = "بب", .max_width = null });
    defer engine.release(reference.id);
    const final = engine.shaped.items[1].id;
    const mark = try engine.layout(&.{ .style = regular, .text = "…", .max_width = null });
    defer engine.release(mark.id);
    const capped = try engine.layout(&.{
        .style = regular,
        .text = "ببب بب",
        .max_width = reference.metrics.w + mark.metrics.w + 1,
        .max_lines = 1,
        .rich = .{
            .runs = &.{.{ .cp_start = 1, .cp_end = 3, .style_id = 0 }},
            .styles = &.{.{ .font_style = variant }},
        },
    });
    defer engine.release(capped.id);
    try t.expect(capped.metrics.truncated);
    try t.expectEqual(@as(usize, 1), engine.lines.items[0].end);
    const ending = engine.lines.items[0].shortened orelse return error.TestUnexpectedResult;
    try t.expectEqual(@as(usize, 2), ending.end);
    try t.expectEqual(final, engine.shaped.items[ending.glyph_end - 1].id);
}

test "ellipsizing a word keeps the internal space before the shortened part" {
    var engine = try engineFixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .fonts = raw_fonts, .size = 24 });
    const reference = try engine.layout(&.{ .style = body, .text = "A off…", .max_width = null });
    defer engine.release(reference.id);
    const capped = try engine.layout(&.{
        .style = body,
        .text = "A office\nA",
        .max_width = reference.metrics.w + 0.01,
        .wrap = .none,
        .max_lines = 1,
        .rich = .{ .runs = &.{.{ .cp_start = 2, .cp_end = 8, .style_id = 0 }}, .styles = &.{.{ .tint = .{ 255, 0, 0, 255 } }} },
    });
    defer engine.release(capped.id);
    const line = engine.lines.items[0];
    try t.expect(capped.metrics.truncated and line.shortened != null);
    try t.expectEqual(@as(usize, 2), line.end);
    const expected_first_letter = engine.glyphs(reference.id)[1].dst.x;
    try t.expectApproxEqAbs(expected_first_letter, engine.glyphs(capped.id)[1].dst.x, 0.0001);
}

test "localized wire preserves source link IDs after reordering" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const imported = try text.rich_validate.importWire(
        a,
        "<link=one>One</link> <link=two>Two</link>",
        "<link=two>Deux</link> <link=one>Un</link>",
        .{},
        null,
    );
    try t.expectEqual(0, imported.issues.len);
    const wire = imported.wire.?;
    const parsed = try text.rich_wire.decode(wire, try (try text.rich_wire.capacity(wire)).alloc(a));
    try t.expectEqualStrings("one", parsed.links[0]);
    try t.expectEqualStrings("two", parsed.links[1]);
    try t.expectEqual(2, parsed.attrs.styles[parsed.attrs.runs[0].style_id].link);
}
