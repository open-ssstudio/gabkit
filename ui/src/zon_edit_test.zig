const std = @import("std");
const schema = @import("schema.zig");
const zon = @import("zon.zig");
const zon_edit = @import("zon_edit.zig");
const Allocator = std.mem.Allocator;
const Source = zon_edit.Source;
const testing = std.testing;
const gpa = testing.allocator;

// ---- model helpers: the expected Document after one property edit ----

fn parseDoc(a: Allocator, text: []const u8) !schema.Document {
    const z = try a.dupeSentinel(u8, text, 0);
    var diag: zon.Diagnostics = .{ .arena = a };
    return zon.parse(gpa, "t.ui.zon", z, &diag) catch |err| {
        for (diag.messages.items) |m| std.debug.print("{s}\n", .{m});
        return err;
    };
}

fn flatten(a: Allocator, n: *const schema.Node, out: *std.ArrayList(*const schema.Node)) !void {
    try out.append(a, n);
    for (n.children) |*c| try flatten(a, c, out);
}

fn strip(n: schema.Node) schema.Node {
    var m = n;
    m.children = &.{};
    m.authored_defaults = 0;
    return m;
}

/// The node with `prop` assigned in its own fields, or null if the node has no such field.
fn withValue(n: schema.Node, prop: schema.Property, v: schema.Value) ?schema.Node {
    var o = n;
    switch (prop) {
        .w => o.size.w = v.size,
        .h => o.size.h = v.size,
        .min_w => o.min.w = v.limit,
        .min_h => o.min.h = v.limit,
        .max_w => o.max.w = v.limit,
        .max_h => o.max.h = v.limit,
        .x => o.offset[0] = v.number,
        .y => o.offset[1] = v.number,
        .x_percent => o.x_percent = v.limit,
        .y_percent => o.y_percent = v.limit,
        .anchor => o.anchor = v.anchor,
        .pivot => o.pivot = v.pair,
        .padding => o.padding = v.pair,
        .layout => o.layout = v.layout,
        .gap => switch (o.layout) {
            .free => return null,
            .row, .column => |*stack| stack.gap = v.number,
        },
        .ignore_layout => o.ignore_layout = v.boolean,
        .visible => o.visible = v.boolean,
        .clip => o.clip = v.boolean,
        .ignore_safe_area => o.ignore_safe_area = v.boolean,
        .alpha => o.alpha = v.byte,
        .rotation => o.rotation = v.number,
        .tex => if (o.sprite) |*sp| {
            sp.tex = v.string;
        } else if (o.nine) |*nn| {
            nn.tex = v.string;
        } else return null,
        .region => if (o.sprite) |*sp| {
            sp.region = v.region;
        } else if (o.nine) |*nn| {
            nn.region = v.region;
        } else return null,
        .border => if (o.nine) |*nn| {
            nn.border = v.number;
        } else return null,
        .border_scale => if (o.nine) |*nn| {
            nn.border_scale = v.number;
        } else return null,
        .tint => if (o.sprite) |*sp| {
            sp.tint = v.string;
        } else if (o.nine) |*nn| {
            nn.tint = v.string;
        } else if (o.text) |*t| {
            t.tint = v.string;
        } else return null,
        .text => if (o.text) |*t| {
            t.str = v.text;
        } else return null,
        .style => if (o.text) |*t| {
            t.style = v.string;
        } else return null,
        .font_file => if (o.text) |*t| {
            t.font_file = v.font_file;
        } else return null,
        .halign => if (o.text) |*t| {
            t.halign = v.halign;
        } else return null,
        .valign => if (o.text) |*t| {
            t.valign = v.valign;
        } else return null,
        .wrap => if (o.text) |*t| {
            t.wrap = v.wrap;
        } else return null,
        .max_lines => if (o.text) |*t| {
            t.max_lines = v.count;
        } else return null,
        .line_height => if (o.text) |*t| {
            t.line_height = v.number;
        } else return null,
        .outline => if (o.text) |*t| {
            t.outline = v.outline;
        } else return null,
        .shrink => if (o.text) |*t| {
            t.shrink = v.shrink;
        } else return null,
        .state => unreachable,
    }
    return o;
}

/// The node with its bare override of `prop` set to `v`, or removed when `v` is null.
fn withOverride(a: Allocator, n: schema.Node, prop: schema.Property, v: ?schema.Value) !schema.Node {
    var list: std.ArrayList(schema.Patch) = .empty;
    var placed = false;
    for (n.overrides) |p| {
        if (p.node.len == 0 and p.prop == prop) {
            if (v) |nv| try list.append(a, .{ .prop = prop, .value = nv });
            placed = true;
        } else try list.append(a, p);
    }
    if (!placed) if (v) |nv| try list.append(a, .{ .prop = prop, .value = nv });
    var o = n;
    o.overrides = list.items;
    return o;
}

/// True if `after` is `before` with only node `ordinal` replaced by one of `candidates`.
fn onlyNodeChanged(a: Allocator, before: schema.Document, after: schema.Document, ordinal: usize, candidates: []const schema.Node) !bool {
    var bl: std.ArrayList(*const schema.Node) = .empty;
    var al: std.ArrayList(*const schema.Node) = .empty;
    try flatten(a, &before.root, &bl);
    try flatten(a, &after.root, &al);
    if (bl.items.len != al.items.len) return false;
    for (bl.items, al.items, 0..) |x, y, i| {
        if (x.children.len != y.children.len) return false;
        if (i == ordinal) {
            var any = false;
            for (candidates) |c| any = any or schema.equal(strip(c), strip(y.*));
            if (!any) return false;
        } else if (!schema.equal(strip(x.*), strip(y.*))) return false;
    }
    var da = before;
    da.root = .{ .name = "" };
    var db = after;
    db.root = .{ .name = "" };
    return schema.equal(da, db);
}

fn defaultNode(n: schema.Node, prop: schema.Property) schema.Node {
    return .{
        .name = n.name,
        .sprite = if (n.sprite != null) .{} else null,
        .nine = if (n.nine != null) .{} else null,
        .text = if (n.text != null) .{ .style = "" } else null,
        .layout = if (prop == .layout) .free else switch (n.layout) {
            .free => .free,
            .row => .{ .row = .{} },
            .column => .{ .column = .{} },
        },
    };
}

/// The edited span lies inside the node, and no comment left the text.
fn expectLocal(before: []const u8, after: []const u8, span: [2]usize, comments_stay: bool) !void {
    if (std.mem.eql(u8, before, after)) return;
    var p: usize = 0;
    while (p < before.len and p < after.len and before[p] == after[p]) p += 1;
    var q: usize = 0;
    while (q < before.len - p and q < after.len - p and before[before.len - 1 - q] == after[after.len - 1 - q]) q += 1;
    try testing.expect(p >= span[0]);
    try testing.expect(before.len - q <= span[1]);
    if (comments_stay) try testing.expectEqual(std.mem.count(u8, before, "//"), std.mem.count(u8, after, "//"));
}

// ---- hand-written cases ----

const head = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n";
const tail = "} } }\n";

fn applySet(text: []const u8, path: []const []const u8, prop: schema.Property, v: schema.Value) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var src = try Source.init(gpa, text);
    defer src.deinit();
    const ref = src.findNode(path).?;
    const span = src.nodeSpan(ref).?;
    const before = try parseDoc(a, text);
    var nodes: std.ArrayList(*const schema.Node) = .empty;
    try flatten(a, &before.root, &nodes);
    const node = nodes.items[ref.ordinal].*;
    src.setProperty(ref, prop, v) catch |err| {
        if (src.message) |m| std.debug.print("{s}\n", .{m});
        return err;
    };
    const after = try parseDoc(a, src.text());
    var cands: std.ArrayList(schema.Node) = .empty;
    if (withValue(node, prop, v)) |c| try cands.append(a, c);
    try cands.append(a, try withOverride(a, node, prop, v));
    try testing.expect(try onlyNodeChanged(a, before, after, ref.ordinal, cands.items));
    try expectLocal(text, src.text(), span, true);
    return gpa.dupe(u8, src.text());
}

fn applyClear(text: []const u8, path: []const []const u8, prop: schema.Property) ![]u8 {
    var src = try Source.init(gpa, text);
    defer src.deinit();
    try src.clearProperty(src.findNode(path).?, prop);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try parseDoc(arena.allocator(), src.text());
    return gpa.dupe(u8, src.text());
}

fn expectSet(comptime body: []const u8, path: []const []const u8, prop: schema.Property, v: schema.Value, comptime want: []const u8) !void {
    const got = try applySet(head ++ body ++ tail, path, prop, v);
    defer gpa.free(got);
    try testing.expectEqualStrings(head ++ want ++ tail, got);
}

fn expectClear(comptime body: []const u8, path: []const []const u8, prop: schema.Property, comptime want: []const u8) !void {
    const got = try applyClear(head ++ body ++ tail, path, prop);
    defer gpa.free(got);
    try testing.expectEqualStrings(head ++ want ++ tail, got);
}

const A: []const []const u8 = &.{ "Root", "A" };

test "replace a value in a one-line node" {
    const body = "    .{ .name = \"A\", .size = .{ .w = 10, .h = 20 }, .offset = .{ 1, 2 } }, // keep me\n    .{ .name = \"B\" },\n";
    try expectSet(body, A, .w, .{ .size = .{ .px = 99 } }, "    .{ .name = \"A\", .size = .{ .w = 99, .h = 20 }, .offset = .{ 1, 2 } }, // keep me\n    .{ .name = \"B\" },\n");
    try expectSet(body, A, .y, .{ .number = -5.5 }, "    .{ .name = \"A\", .size = .{ .w = 10, .h = 20 }, .offset = .{ 1, -5.5 } }, // keep me\n    .{ .name = \"B\" },\n");
    try expectSet(body, A, .h, .{ .size = .{ .parent = -12 } }, "    .{ .name = \"A\", .size = .{ .w = 10, .h = .{ .parent = -12 } }, .offset = .{ 1, 2 } }, // keep me\n    .{ .name = \"B\" },\n");
    try expectSet(body, A, .w, .{ .size = .fill }, "    .{ .name = \"A\", .size = .{ .w = .fill, .h = 20 }, .offset = .{ 1, 2 } }, // keep me\n    .{ .name = \"B\" },\n");
}

const multi =
    "    // header of A\n" ++
    "    .{\n" ++
    "        .name = \"A\",\n" ++
    "        // size comment\n" ++
    "        .size = .{ .w = 10, .h = 20 }, // trailing\n" ++
    "        .offset = .{ 1, 2 },\n" ++
    "        // about the sprite\n" ++
    "        .sprite = .{ .tex = \"white.png\", .tint = \"#112233\" },\n" ++
    "    },\n";

test "replace and insert in a multi-line node keeps comments" {
    try expectSet(multi, A, .tint, .{ .string = "#FF0000" }, "" ++
        "    // header of A\n    .{\n        .name = \"A\",\n        // size comment\n" ++
        "        .size = .{ .w = 10, .h = 20 }, // trailing\n        .offset = .{ 1, 2 },\n" ++
        "        // about the sprite\n        .sprite = .{ .tex = \"white.png\", .tint = \"#FF0000\" },\n    },\n");
    try expectSet(multi, A, .alpha, .{ .byte = 128 }, multi[0 .. multi.len - "    },\n".len] ++ "        .alpha = 128,\n    },\n");
    try expectSet(multi, A, .x, .{ .number = 24 }, "" ++
        "    // header of A\n    .{\n        .name = \"A\",\n        // size comment\n" ++
        "        .size = .{ .w = 10, .h = 20 }, // trailing\n        .offset = .{ 24, 2 },\n" ++
        "        // about the sprite\n        .sprite = .{ .tex = \"white.png\", .tint = \"#112233\" },\n    },\n");
}

test "insert after a last field without a trailing comma" {
    const body = "    .{\n        .name = \"A\",\n        .alpha = 3 // note\n    },\n";
    try expectSet(body, A, .clip, .{ .boolean = true }, "    .{\n        .name = \"A\",\n        .alpha = 3, // note\n        .clip = true\n    },\n");
}

test "insert into one-line nodes" {
    try expectSet("    .{ .name = \"A\" },\n", A, .x, .{ .number = 5 }, "    .{ .name = \"A\", .offset = .{ 5, 0 } },\n");
    try expectSet("    .{ .name = \"A\" },\n", A, .y, .{ .number = 5 }, "    .{ .name = \"A\", .offset = .{ 0, 5 } },\n");
    try expectSet("    .{ .name = \"A\", .alpha = 1, },\n", A, .clip, .{ .boolean = true }, "    .{ .name = \"A\", .alpha = 1, .clip = true, },\n");
    try expectSet("    .{ .name = \"A\", .size = .{ .w = 1 } },\n", A, .h, .{ .size = .{ .px = 2 } }, "    .{ .name = \"A\", .size = .{ .w = 1, .h = 2 } },\n");
    try expectSet("    .{ .name = \"A\", .size = .{} },\n", A, .h, .{ .size = .{ .px = 2 } }, "    .{ .name = \"A\", .size = .{ .h = 2 } },\n");
}

test "insert missing fields in the renderable and its parent records" {
    try expectSet("    .{ .name = \"A\", .sprite = .{ .tex = \"w.png\" } },\n", A, .tint, .{ .string = "#FF0000" }, "    .{ .name = \"A\", .sprite = .{ .tex = \"w.png\", .tint = \"#FF0000\" } },\n");
    try expectSet("    .{ .name = \"A\", .sprite = .{} },\n", A, .tex, .{ .string = "w.png" }, "    .{ .name = \"A\", .sprite = .{ .tex = \"w.png\" } },\n");
    try expectSet("    .{ .name = \"A\", .text = .{ .style = \"ui\" } },\n", A, .text, .{ .text = .{ .key = "menu.ok" } }, "    .{ .name = \"A\", .text = .{ .style = \"ui\", .str = .{ .key = \"menu.ok\" } } },\n");
    try expectSet("    .{ .name = \"A\", .text = .{ .style = \"ui\" } },\n", A, .tint, .{ .string = "#010203" }, "    .{ .name = \"A\", .text = .{ .style = \"ui\", .tint = \"#010203\" } },\n");
    try expectSet("    .{ .name = \"A\", .layout = .{ .row = .{} } },\n", A, .gap, .{ .number = 8 }, "    .{ .name = \"A\", .layout = .{ .row = .{ .gap = 8 } } },\n");
    try expectSet("    .{ .name = \"A\" },\n", A, .max_w, .{ .limit = 300 }, "    .{ .name = \"A\", .max = .{ .w = 300 } },\n");
    try expectSet("    .{ .name = \"A\", .nine = .{ .tex = \"n.png\", .border = 4 } },\n", A, .region, .{ .region = .{ 0, 0, 16, 16 } }, "    .{ .name = \"A\", .nine = .{ .tex = \"n.png\", .border = 4, .region = .{ 0, 0, 16, 16 } } },\n");
}

test "insert keeps children last and the comment above them" {
    const body = "    .{\n        .name = \"A\",\n        // the kids\n        .children = .{ .{ .name = \"K\" } },\n    },\n";
    try expectSet(body, A, .visible, .{ .boolean = false }, "    .{\n        .name = \"A\",\n        .visible = false,\n        // the kids\n        .children = .{ .{ .name = \"K\" } },\n    },\n");
    try expectSet("    .{ .name = \"A\", .children = .{ .{ .name = \"K\" } } },\n", A, .clip, .{ .boolean = true }, "    .{ .name = \"A\", .clip = true, .children = .{ .{ .name = \"K\" } } },\n");
}

test "replace a field in a multi-line value" {
    const body = "    .{\n        .name = \"A\",\n        .size = .{\n            .w = 10, // width\n            .h = 20,\n        },\n    },\n";
    try expectSet(body, A, .w, .{ .size = .{ .percent = 50 } }, "    .{\n        .name = \"A\",\n        .size = .{\n            .w = .{ .percent = 50 }, // width\n            .h = 20,\n        },\n    },\n");
    try expectSet(body, A, .anchor, .{ .anchor = .center }, "    .{\n        .name = \"A\",\n        .size = .{\n            .w = 10, // width\n            .h = 20,\n        },\n        .anchor = .center,\n    },\n");
}

test "clear removes the field and keeps other comments" {
    try expectClear(multi, A, .alpha, multi);
    try expectClear(multi, A, .tint, "" ++
        "    // header of A\n    .{\n        .name = \"A\",\n        // size comment\n" ++
        "        .size = .{ .w = 10, .h = 20 }, // trailing\n        .offset = .{ 1, 2 },\n" ++
        "        // about the sprite\n        .sprite = .{ .tex = \"white.png\" },\n    },\n");
    // A field alone on its lines goes whole, with its trailing comment; the comment above stays.
    try expectClear(multi, A, .w, "" ++
        "    // header of A\n    .{\n        .name = \"A\",\n        // size comment\n" ++
        "        .size = .{ .h = 20 }, // trailing\n        .offset = .{ 1, 2 },\n" ++
        "        // about the sprite\n        .sprite = .{ .tex = \"white.png\", .tint = \"#112233\" },\n    },\n");
    const lines = "    .{\n        .name = \"A\",\n        // why\n        .alpha = 5, // five\n        .clip = true,\n    },\n";
    try expectClear(lines, A, .alpha, "    .{\n        .name = \"A\",\n        // why\n        .clip = true,\n    },\n");
    try expectClear(lines, A, .clip, "    .{\n        .name = \"A\",\n        // why\n        .alpha = 5, // five\n    },\n");
    try expectClear(lines, A, .visible, lines);
}

test "clear a field that shares a line with its neighbours" {
    const body = "    .{\n        .name = \"A\", .alpha = 1,\n        .clip = true,\n    },\n";
    try expectClear(body, A, .alpha, "    .{\n        .name = \"A\",\n        .clip = true,\n    },\n");
    try expectClear(body, A, .clip, "    .{\n        .name = \"A\", .alpha = 1,\n    },\n");
    const mixed = "    .{ .name = \"A\", .alpha = 1, .clip = true, // note\n    },\n";
    try expectClear(mixed, A, .clip, "    .{ .name = \"A\", .alpha = 1, // note\n    },\n");
}

test "clear in one-line nodes" {
    try expectClear("    .{ .name = \"A\", .alpha = 1, .clip = true },\n", A, .alpha, "    .{ .name = \"A\", .clip = true },\n");
    try expectClear("    .{ .name = \"A\", .alpha = 1, .clip = true },\n", A, .clip, "    .{ .name = \"A\", .alpha = 1 },\n");
    try expectClear("    .{ .name = \"A\", .alpha = 1, .clip = true, },\n", A, .clip, "    .{ .name = \"A\", .alpha = 1, },\n");
    try expectClear("    .{ .name = \"A\", .size = .{ .w = 1, .h = 2 } },\n", A, .h, "    .{ .name = \"A\", .size = .{ .w = 1 } },\n");
    try expectClear("    .{ .name = \"A\", .size = .{ .w = 1 } },\n", A, .w, "    .{ .name = \"A\" },\n");
    try expectClear("    .{ .name = \"A\", .sprite = .{ .tint = \"#fff\" } },\n", A, .tint, "    .{ .name = \"A\", .sprite = .{} },\n");
    try expectClear("    .{ .name = \"A\", .offset = .{ 1, 2 } },\n", A, .x, "    .{ .name = \"A\", .offset = .{ 0, 2 } },\n");
    try expectClear("    .{ .name = \"A\", .offset = .{ 0, 2 } },\n", A, .y, "    .{ .name = \"A\" },\n");
    try expectClear("    .{ .name = \"A\", .alpha = 1, .children = .{} },\n", A, .alpha, "    .{ .name = \"A\", .children = .{} },\n");
}

test "overrides on instance nodes" {
    const inst = "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .x = 0, .y = 24 } },\n";
    try expectSet(inst, A, .x, .{ .number = 9 }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .x = 9, .y = 24 } },\n");
    try expectSet(inst, A, .w, .{ .size = .{ .px = 400 } }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .x = 0, .y = 24, .w = 400 } },\n");
    try expectSet(inst, A, .visible, .{ .boolean = false }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .x = 0, .y = 24, .visible = false } },\n");
    try expectSet("    .{ .name = \"A\", .instance = \"C\" },\n", A, .x, .{ .number = 7 }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .x = 7 } },\n");
    try expectSet("    .{ .name = \"A\", .instance = \"C\", .children = .{} },\n", A, .y, .{ .number = 7 }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .y = 7 }, .children = .{} },\n");
    // An authored node field wins over a new override.
    try expectSet("    .{ .name = \"A\", .instance = \"C\", .offset = .{ 1, 2 } },\n", A, .x, .{ .number = 7 }, "    .{ .name = \"A\", .instance = \"C\", .offset = .{ 7, 2 } },\n");
    try expectSet("    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .@\"Label.text\" = \"x\" } },\n", A, .text, .{ .text = .{ .literal = "y" } }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .@\"Label.text\" = \"x\", .text = \"y\" } },\n");
    try expectClear(inst, A, .x, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .y = 24 } },\n");
    try expectClear("    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .y = 24 } },\n", A, .y, "    .{ .name = \"A\", .instance = \"C\" },\n");
}

test "deep nodes and mounted children" {
    const text =
        \\.{
        \\    .kind = .screen,
        \\    .name = "S",
        \\    .root = .{
        \\        .name = "Root",
        \\        .children = .{
        \\            .{ .name = "MenuBar", .instance = "Bar" },
        \\            .{
        \\                .name = "Main",
        \\                .instance = "Split",
        \\                .children = .{
        \\                    .{ .name = "Left", .instance = "L", .mount = "First" },
        \\                    // the right side
        \\                    .{ .name = "Right", .size = .{ .w = 5 } },
        \\                },
        \\            },
        \\        },
        \\    },
        \\}
        \\
    ;
    const got = try applySet(text, &.{ "Root", "Main", "Left" }, .visible, .{ .boolean = false });
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, ".{ .name = \"Left\", .instance = \"L\", .mount = \"First\", .overrides = .{ .visible = false } },") != null);
    const right = try applySet(text, &.{ "Root", "Main", "Right" }, .w, .{ .size = .{ .px = 6 } });
    defer gpa.free(right);
    try testing.expect(std.mem.indexOf(u8, right, "// the right side\n                    .{ .name = \"Right\", .size = .{ .w = 6 } },") != null);
    var src = try Source.init(gpa, text);
    defer src.deinit();
    try testing.expectEqual(@as(u32, 0), src.findNode(&.{"Root"}).?.ordinal);
    try testing.expectEqual(@as(u32, 1), src.findNode(&.{ "Root", "MenuBar" }).?.ordinal);
    try testing.expectEqual(@as(u32, 3), src.findNode(&.{ "Root", "Main", "Left" }).?.ordinal);
    try testing.expectEqual(@as(u32, 4), src.findNode(&.{ "Root", "Main", "Right" }).?.ordinal);
}

test "unknown paths and unmappable properties" {
    var src = try Source.init(gpa, head ++ "    .{ .name = \"A\", .size = .{ .w = 1 } },\n    .{ .name = \"T\", .text = .{ .style = \"ui\" } },\n" ++ tail);
    defer src.deinit();
    try testing.expect(src.findNode(&.{ "Root", "Nope" }) == null);
    try testing.expect(src.findNode(&.{ "Nope", "A" }) == null);
    try testing.expect(src.findNode(&.{}) == null);
    const before = try gpa.dupe(u8, src.text());
    defer gpa.free(before);
    const a = src.findNode(A).?;
    const t = src.findNode(&.{ "Root", "T" }).?;
    try testing.expectError(error.Unmappable, src.setProperty(a, .tint, .{ .string = "#FFFFFF" }));
    try testing.expectError(error.Unmappable, src.setProperty(a, .text, .{ .text = .{ .literal = "x" } }));
    try testing.expectError(error.Unmappable, src.setProperty(a, .gap, .{ .number = 1 }));
    try testing.expectError(error.Unmappable, src.setProperty(a, .tex, .{ .string = "a.png" }));
    try testing.expectError(error.Unmappable, src.setProperty(a, .state, .{ .state = &.{.{ .category = "", .name = "x" }} }));
    try testing.expectError(error.Unmappable, src.setProperty(t, .text, .{ .text = .{ .baked_rich = .{ .key = null, .wire = "" } } }));
    try testing.expectError(error.InvalidValue, src.setProperty(a, .pivot, .{ .pair = .{ 2, 0 } }));
    try testing.expectError(error.InvalidValue, src.setProperty(a, .alpha, .{ .number = 1 }));
    try testing.expectError(error.Required, src.clearProperty(t, .style));
    try testing.expectError(error.NodeNotFound, src.setProperty(.{ .ordinal = 99 }, .visible, .{ .boolean = true }));
    try testing.expectEqualStrings(before, src.text());
}

test "null optionals are a no-op when absent and replace when present" {
    try expectSet("    .{ .name = \"A\" },\n", A, .min_w, .{ .limit = null }, "    .{ .name = \"A\" },\n");
    try expectSet("    .{ .name = \"A\", .min = .{ .w = 4 } },\n", A, .min_w, .{ .limit = null }, "    .{ .name = \"A\", .min = .{ .w = null } },\n");
}

test "numbers use the shortest round-trip form without a trailing zero" {
    const body = "    .{ .name = \"A\", .offset = .{ 1, 2 } },\n";
    try expectSet(body, A, .x, .{ .number = 24 }, "    .{ .name = \"A\", .offset = .{ 24, 2 } },\n");
    try expectSet(body, A, .x, .{ .number = -8 }, "    .{ .name = \"A\", .offset = .{ -8, 2 } },\n");
    try expectSet(body, A, .x, .{ .number = 0.1 }, "    .{ .name = \"A\", .offset = .{ 0.1, 2 } },\n");
    try expectSet(body, A, .x, .{ .number = 1234.5 }, "    .{ .name = \"A\", .offset = .{ 1234.5, 2 } },\n");
    try expectSet(body, A, .x, .{ .number = 0 }, "    .{ .name = \"A\", .offset = .{ 0, 2 } },\n");
}

test "strings are escaped and keep UTF-8" {
    const body = "    .{ .name = \"A\", .text = .{ .style = \"ui\", .str = \"old\" } },\n";
    const want = "    .{ .name = \"A\", .text = .{ .style = \"ui\", .str = \"he said \\\"hi\\\"\\n\\\\ h\xc3\xa9llo \xe2\x9c\x93\" } },\n";
    try expectSet(body, A, .text, .{ .text = .{ .literal = "he said \"hi\"\n\\ h\xc3\xa9llo \xe2\x9c\x93" } }, want);
}

test "CRLF files keep their line endings" {
    const body = "    .{\r\n        .name = \"A\",\r\n        .alpha = 1,\r\n    },\r\n";
    const want = "    .{\r\n        .name = \"A\",\r\n        .alpha = 1,\r\n        .clip = true,\r\n    },\r\n";
    const crlf_head = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\r\n";
    const got = try applySet(crlf_head ++ body ++ tail, A, .clip, .{ .boolean = true });
    defer gpa.free(got);
    try testing.expectEqualStrings(crlf_head ++ want ++ tail, got);
    const cleared = try applyClear(got, A, .clip);
    defer gpa.free(cleared);
    try testing.expectEqualStrings(crlf_head ++ body ++ tail, cleared);
}

test "generic field edits and rollback" {
    var src = try Source.init(gpa, head ++ "    .{ .name = \"A\" },\n" ++ tail);
    defer src.deinit();
    const a = src.findNode(A).?;
    try src.setField(a, &.{ "layout", "row", "gap" }, "3");
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ .name = \"A\", .layout = .{ .row = .{ .gap = 3 } } },") != null);
    try src.removeField(a, &.{ "layout", "row", "gap" });
    try src.removeField(a, &.{ "layout", "row", "gap" });
    try src.setField(a, &.{ "layout", "row", "gap" }, "3");
    try src.removeField(a, &.{ "layout", "row", "gap" });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ .name = \"A\", .layout = .{ .row = .{} } },") != null);
    try src.setField(a, &.{"alpha"}, "1");
    const kept = try gpa.dupe(u8, src.text());
    defer gpa.free(kept);
    try testing.expectError(error.ParseZon, src.setField(a, &.{"alpha"}, "\"not a byte\""));
    try testing.expect(src.message != null);
    try testing.expectError(error.NotARecord, src.setField(a, &.{ "alpha", "x" }, "1"));
    try testing.expectEqualStrings(kept, src.text());
    try testing.expectError(error.ParseZon, Source.init(gpa, ".{ .kind = .screen }"));
}

// ---- the sweep: every node of every sample, every property ----

fn samples(prop: schema.Property) []const schema.Value {
    return switch (prop) {
        .w, .h => &.{ .{ .size = .{ .px = 37 } }, .{ .size = .{ .parent = -12 } } },
        .min_w, .min_h, .max_w, .max_h => &.{ .{ .limit = 5.5 }, .{ .limit = null } },
        .x_percent, .y_percent => &.{ .{ .limit = 12.5 }, .{ .limit = null } },
        .x, .y => &.{ .{ .number = -8 }, .{ .number = 0.25 } },
        .anchor => &.{ .{ .anchor = .bottom }, .{ .anchor = .stretch } },
        .pivot => &.{ .{ .pair = .{ 0.5, 0.5 } }, .{ .pair = .{ 1, 0 } } },
        .padding => &.{ .{ .pair = .{ 4, 8 } }, .{ .pair = .{ 0, 0 } } },
        .layout => &.{ .{ .layout = .free }, .{ .layout = .{ .column = .{ .gap = 6 } } } },
        .gap, .border, .border_scale, .line_height => &.{ .{ .number = 6 }, .{ .number = 1.5 } },
        .rotation => &.{ .{ .number = 45 }, .{ .number = -12.5 } },
        .ignore_layout, .visible, .clip, .ignore_safe_area => &.{ .{ .boolean = true }, .{ .boolean = false } },
        .alpha => &.{ .{ .byte = 128 }, .{ .byte = 255 } },
        .tex => &.{ .{ .string = "a/b.png" }, .{ .string = "" } },
        .region => &.{ .{ .region = .{ 1, 2, 3, 4 } }, .{ .region = null } },
        .tint => &.{ .{ .string = "#FF00AA" }, .{ .string = "iron_dark" } },
        .text => &.{ .{ .text = .{ .literal = "he said \"hi\"\n\\ h\xc3\xa9llo" } }, .{ .text = .{ .key = "menu.ok" } } },
        .style => &.{ .{ .string = "big" }, .{ .string = "ui" } },
        .font_file => &.{ .{ .font_file = "f.ttf" }, .{ .font_file = null } },
        .halign => &.{ .{ .halign = .end }, .{ .halign = .start } },
        .valign => &.{ .{ .valign = .center }, .{ .valign = .end } },
        .wrap => &.{ .{ .wrap = .none }, .{ .wrap = .word } },
        .max_lines => &.{ .{ .count = 3 }, .{ .count = 0 } },
        .outline => &.{ .{ .outline = .{ .width = 2, .color = .{ 1, 2, 3 } } }, .{ .outline = null } },
        .shrink => &.{ .{ .shrink = .{ .min_scale = 0.5 } }, .{ .shrink = null } },
        .state => &.{},
    };
}

const sweep_stride = 8;

const Stats = struct { files: usize = 0, nodes: usize = 0, sets: usize = 0, unmappable: usize = 0, clears: usize = 0 };

fn sweepFile(text: []const u8, stats: *Stats) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try parseDoc(a, text);
    var nodes: std.ArrayList(*const schema.Node) = .empty;
    try flatten(a, &before.root, &nodes);
    stats.files += 1;
    for (nodes.items, 0..) |node, ordinal| {
        stats.nodes += 1;
        for (std.enums.values(schema.Property)) |prop| {
            // Debug builds make the full product take minutes: every property meets every kind of node over the
            // files, with the second sample value on a sparser stride.
            const slot = ordinal + @backingInt(prop);
            if (slot % sweep_stride != 0) continue;
            for (samples(prop), 0..) |v, which| {
                if (which == 1 and slot % (2 * sweep_stride) != 0) continue;
                var src = try Source.init(gpa, text);
                defer src.deinit();
                const ref: zon_edit.NodeRef = .{ .ordinal = @intCast(ordinal) };
                const span = src.nodeSpan(ref).?;
                src.setProperty(ref, prop, v) catch |err| {
                    if (err != error.Unmappable) {
                        if (src.message) |m| std.debug.print("{s}: set {s} on {s}: {s}\n", .{ m, @tagName(prop), node.name, @errorName(err) });
                        return err;
                    }
                    try testing.expect(node.instance == null and schema.property(node.*, prop) == null);
                    try testing.expectEqualStrings(text, src.text());
                    stats.unmappable += 1;
                    continue;
                };
                stats.sets += 1;
                const after = try parseDoc(a, src.text());
                var cands: std.ArrayList(schema.Node) = .empty;
                if (withValue(node.*, prop, v)) |c| try cands.append(a, c);
                try cands.append(a, try withOverride(a, node.*, prop, v));
                if (std.mem.eql(u8, text, src.text())) try cands.append(a, node.*); // a null that was already the default
                if (!try onlyNodeChanged(a, before, after, ordinal, cands.items)) {
                    std.debug.print("set {s} on {s}:\n{s}\n", .{ @tagName(prop), node.name, src.text() });
                    return error.TestUnexpectedResult;
                }
                try expectLocal(text, src.text(), span, true);
            }
            if (prop == .state) continue;
            var src = try Source.init(gpa, text);
            defer src.deinit();
            const ref: zon_edit.NodeRef = .{ .ordinal = @intCast(ordinal) };
            const span = src.nodeSpan(ref).?;
            src.clearProperty(ref, prop) catch |err| {
                if (err != error.Required) {
                    if (src.message) |m| std.debug.print("{s}: clear {s} on {s}\n", .{ m, @tagName(prop), node.name });
                    return err;
                }
                try testing.expect(prop == .style);
                continue;
            };
            stats.clears += 1;
            const after = try parseDoc(a, src.text());
            // Cleared properties return to the default, in the node's own field, its bare override, or both.
            const default = schema.property(defaultNode(node.*, prop), prop);
            var cands: std.ArrayList(schema.Node) = .empty;
            const base = if (default) |d| withValue(node.*, prop, d) else null;
            const dropped = try withOverride(a, node.*, prop, null);
            if (base) |b| try cands.append(a, b);
            if (base) |b| try cands.append(a, try withOverride(a, b, prop, null));
            try cands.append(a, dropped);
            try cands.append(a, node.*);
            if (!try onlyNodeChanged(a, before, after, ordinal, cands.items)) {
                std.debug.print("clear {s} on {s}:\n{s}\n", .{ @tagName(prop), node.name, src.text() });
                return error.TestUnexpectedResult;
            }
            try expectLocal(text, src.text(), span, false);
        }
    }
}

test "sweep every node and property of the repository samples" {
    const dirs = [_][]const u8{
        "src/controls/testdata", "tools/testdata/host",     "tools/testdata/rich",
        "../host/tools/editkit", "../host/tools/dataviews", "../host/tools/controls",
        "../host/example/ui",
    };
    var stats: Stats = .{};
    for (dirs) |name| {
        var dir = std.Io.Dir.cwd().openDir(testing.io, name, .{ .iterate = true }) catch continue;
        defer dir.close(testing.io);
        var walk = try dir.walk(gpa);
        defer walk.deinit();
        while (try walk.next(testing.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ui.zon")) continue;
            const text = try dir.readFileAllocOptions(testing.io, entry.path, gpa, .limited(1 << 20), .of(u8), 0);
            defer gpa.free(text);
            sweepFile(text, &stats) catch |err| {
                std.debug.print("sweep failed in {s}/{s}\n", .{ name, entry.path });
                return err;
            };
        }
    }
    std.debug.print("zon_edit sweep: {d} files, {d} nodes, {d} sets, {d} unmappable, {d} clears\n", .{ stats.files, stats.nodes, stats.sets, stats.unmappable, stats.clears });
    try testing.expect(stats.files >= 60);
}
