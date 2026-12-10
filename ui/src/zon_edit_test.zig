const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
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
    return m;
}

/// The baker rejects node fields on an instance and on the root of an extending document.
fn isInheriting(doc: schema.Document, ordinal: usize, node: schema.Node) bool {
    return node.instance != null or (ordinal == 0 and doc.extends != null);
}

/// A node with `.state` records which default-valued properties its source writes.
fn withAuthored(before: schema.Node, after: schema.Node, prop: schema.Property, present: bool) schema.Node {
    if (after.state.len == 0) return after;
    var affected = schema.propertyBit(prop);
    if (prop == .x) affected |= schema.propertyBit(.y);
    if (prop == .y) affected |= schema.propertyBit(.x);
    const defaults = schema.defaultPropertyBits(after);
    var bits = before.authored_defaults & ~affected;
    if (present) bits |= defaults & affected;
    var o = after;
    o.authored_defaults = bits & defaults;
    return o;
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
        .hit_padding => o.hit_padding = v.pair,
        .layout => o.layout = v.layout,
        .gap => switch (o.layout) {
            .free => return null,
            .row, .column => |*stack| stack.gap = v.number,
        },
        .ignore_layout => o.ignore_layout = v.boolean,
        .visible => o.visible = v.boolean,
        .clip => o.clip = v.boolean,
        .ignore_safe_area => o.ignore_safe_area = v.boolean,
        .mask => o.mask = v.boolean,
        .mask_show_graphic => o.mask_show_graphic = v.boolean,
        .mask_invert => o.mask_invert = v.boolean,
        .view3d => o.view3d = @intCast(v.count),
        .fill_amount => if (o.fill) |*f| {
            f.amount = v.number;
        } else return null,
        .tile_offset => if (o.tile) |*tile| {
            tile.offset = v.pair;
        } else return null,
        .flip_x => if (o.sprite != null or o.nine != null) {
            o.flip_x = v.boolean;
        } else return null,
        .flip_y => if (o.sprite != null or o.nine != null) {
            o.flip_y = v.boolean;
        } else return null,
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

fn patchIndex(n: schema.Node, prop: schema.Property) ?usize {
    for (n.overrides, 0..) |p, i| if (p.node.len == 0 and p.prop == prop) return i;
    return null;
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

/// Overrides apply in order and a layout write replaces the whole stack, gap included: the editor keeps the
/// last write effective.
fn overrideSet(a: Allocator, n: schema.Node, prop: schema.Property, v: schema.Value) !?schema.Node {
    switch (prop) {
        .gap => if (patchIndex(n, .layout)) |i| {
            var layout = n.overrides[i].value.layout;
            switch (layout) {
                .free => return null,
                .row, .column => |*stack| {
                    stack.gap = v.number;
                    return try withOverride(a, try withOverride(a, n, .layout, .{ .layout = layout }), .gap, null);
                },
            }
        },
        .layout => return try withOverride(a, try withOverride(a, n, .layout, v), .gap, null),
        else => {},
    }
    return try withOverride(a, n, prop, v);
}

/// The node after a successful set, or null if the property has no field on a plain node.
fn expectedSet(a: Allocator, doc: schema.Document, ordinal: usize, node: schema.Node, prop: schema.Property, v: schema.Value) !?schema.Node {
    if (isInheriting(doc, ordinal, node)) return overrideSet(a, node, prop, v);
    const c = withValue(node, prop, v) orelse return null;
    return withAuthored(node, c, prop, true);
}

/// The node after a clear: back to the default, in its field or in its bare override.
fn expectedClear(a: Allocator, doc: schema.Document, ordinal: usize, node: schema.Node, prop: schema.Property) !schema.Node {
    if (isInheriting(doc, ordinal, node)) {
        var n = try withOverride(a, node, prop, null);
        if (prop == .gap) if (patchIndex(n, .layout)) |i| {
            var layout = n.overrides[i].value.layout;
            switch (layout) {
                .free => {},
                .row, .column => |*stack| stack.gap = 0,
            }
            n = try withOverride(a, n, .layout, .{ .layout = layout });
        };
        return n;
    }
    const base = defaultNode(node, prop);
    const default = schema.property(base, prop) orelse return node;
    const c = withValue(node, prop, default) orelse return node;
    return withAuthored(node, c, prop, false);
}

/// True if `after` is `before` with only node `ordinal` replaced by `expected`.
fn onlyNodeChanged(a: Allocator, before: schema.Document, after: schema.Document, ordinal: usize, expected: schema.Node) !bool {
    var bl: std.ArrayList(*const schema.Node) = .empty;
    var al: std.ArrayList(*const schema.Node) = .empty;
    try flatten(a, &before.root, &bl);
    try flatten(a, &after.root, &al);
    if (bl.items.len != al.items.len) return false;
    for (bl.items, al.items, 0..) |x, y, i| {
        if (x.children.len != y.children.len) return false;
        const want = if (i == ordinal) expected else x.*;
        if (!schema.equal(strip(want), strip(y.*))) return false;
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

fn commentLines(text: []const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trim(u8, line, " \t\r"), "//")) n += 1;
    }
    return n;
}

const Edit = enum { set, clear };

/// The edited span lies inside the node, and no comment was lost: a set keeps every `//`; a clear keeps every
/// comment line and loses at most the trailing comments of the fields it removed.
fn expectLocal(before: []const u8, after: []const u8, span: [2]usize, edit: Edit) !void {
    if (std.mem.eql(u8, before, after)) return;
    var p: usize = 0;
    while (p < before.len and p < after.len and before[p] == after[p]) p += 1;
    var q: usize = 0;
    while (q < before.len - p and q < after.len - p and before[before.len - 1 - q] == after[after.len - 1 - q]) q += 1;
    try testing.expect(p >= span[0]);
    try testing.expect(before.len - q <= span[1]);
    const lost = std.mem.count(u8, before, "//") -| std.mem.count(u8, after, "//");
    switch (edit) {
        .set => try testing.expectEqual(@as(usize, 0), lost),
        .clear => {
            try testing.expectEqual(commentLines(before), commentLines(after));
            try testing.expect(lost <= 2);
        },
    }
}

const Shape = struct {
    bad: bool = false,

    fn report(context: *anyopaque, issue: uib.Issue) Allocator.Error!void {
        const shape: *Shape = @ptrCast(@alignCast(context));
        if (std.mem.indexOf(u8, issue.message, "through overrides") != null or
            std.mem.indexOf(u8, issue.message, "requires an instance") != null) shape.bad = true;
    }
};

/// The baker's rule for where an inheriting node may hold properties.
fn expectBakeShape(doc: schema.Document, ordinal: usize, node: schema.Node) !void {
    var shape: Shape = .{};
    var local = node;
    local.children = &.{};
    local.instance = null;
    uib.validateNode(local, isInheriting(doc, ordinal, node), null, null, 0, .{ .context = &shape, .report = Shape.report }) catch {};
    try testing.expect(!shape.bad);
}

/// Everything a successful set must satisfy. `src` holds the edited text.
fn verifySet(a: Allocator, text: []const u8, src: *const Source, before: schema.Document, nodes: []const *const schema.Node, ordinal: usize, prop: schema.Property, v: schema.Value, span: [2]usize) !void {
    const after = try parseDoc(a, src.text());
    const want = (try expectedSet(a, before, ordinal, nodes[ordinal].*, prop, v)).?;
    if (!try onlyNodeChanged(a, before, after, ordinal, want)) {
        std.debug.print("set {s} on {s}:\n{s}\n", .{ @tagName(prop), nodes[ordinal].name, src.text() });
        return error.TestUnexpectedResult;
    }
    var list: std.ArrayList(*const schema.Node) = .empty;
    try flatten(a, &after.root, &list);
    try expectBakeShape(after, ordinal, list.items[ordinal].*);
    try expectLocal(text, src.text(), span, .set);
}

fn verifyClear(a: Allocator, text: []const u8, src: *const Source, before: schema.Document, nodes: []const *const schema.Node, ordinal: usize, prop: schema.Property, span: [2]usize) !void {
    const after = try parseDoc(a, src.text());
    const want = try expectedClear(a, before, ordinal, nodes[ordinal].*, prop);
    if (!try onlyNodeChanged(a, before, after, ordinal, want)) {
        std.debug.print("clear {s} on {s}:\n{s}\n", .{ @tagName(prop), nodes[ordinal].name, src.text() });
        return error.TestUnexpectedResult;
    }
    var list: std.ArrayList(*const schema.Node) = .empty;
    try flatten(a, &after.root, &list);
    try expectBakeShape(after, ordinal, list.items[ordinal].*);
    try expectLocal(text, src.text(), span, .clear);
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
    src.setProperty(ref, prop, v) catch |err| {
        if (src.message) |m| std.debug.print("{s}\n", .{m});
        return err;
    };
    try verifySet(a, text, &src, before, nodes.items, ref.ordinal, prop, v, span);
    return gpa.dupe(u8, src.text());
}

fn applyClear(text: []const u8, path: []const []const u8, prop: schema.Property) ![]u8 {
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
    src.clearProperty(ref, prop) catch |err| {
        if (src.message) |m| std.debug.print("{s}\n", .{m});
        return err;
    };
    try verifyClear(a, text, &src, before, nodes.items, ref.ordinal, prop, span);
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

/// Whole-document variants, for tests that need `.extends`, `.states` or an unusual layout.
fn expectSetDoc(text: []const u8, path: []const []const u8, prop: schema.Property, v: schema.Value, want: []const u8) !void {
    const got = try applySet(text, path, prop, v);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

fn expectClearDoc(text: []const u8, path: []const []const u8, prop: schema.Property, want: []const u8) !void {
    const got = try applyClear(text, path, prop);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

const A: []const []const u8 = &.{ "Root", "A" };
const root: []const []const u8 = &.{"Root"};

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
    // The removed field's own trailing comment goes with it.
    try expectClear(mixed, A, .clip, "    .{ .name = \"A\", .alpha = 1,\n    },\n");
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

const ext_doc = ".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\", .children = .{ .{ .name = \"K\" } } } }\n";

test "an extending root takes its properties through overrides" {
    try expectSetDoc(ext_doc, root, .w, .{ .size = .{ .px = 10 } }, ".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\", .overrides = .{ .w = 10 }, .children = .{ .{ .name = \"K\" } } } }\n");
    try expectSetDoc(ext_doc, &.{ "Root", "K" }, .w, .{ .size = .{ .px = 10 } }, ".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\", .children = .{ .{ .name = \"K\", .size = .{ .w = 10 } } } } }\n");
    try expectSetDoc(ext_doc, root, .x, .{ .number = 3 }, ".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\", .overrides = .{ .x = 3 }, .children = .{ .{ .name = \"K\" } } } }\n");
    // `.extends = null` extends nothing.
    try expectSetDoc(".{ .kind = .component, .name = \"V\", .extends = null, .root = .{ .name = \"Root\" } }\n", root, .w, .{ .size = .{ .px = 10 } }, ".{ .kind = .component, .name = \"V\", .extends = null, .root = .{ .name = \"Root\", .size = .{ .w = 10 } } }\n");
    try expectClearDoc(".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\", .overrides = .{ .w = 10 } } }\n", root, .w, ".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\" } }\n");
}

const stateful = ".{ .kind = .component, .name = \"St\", .root = .{ .name = \"Root\", .state = .{ .none = \"a\" }, .children = .{\n" ++
    "    .{ .name = \"A\", .state = .{ .none = \"a\" } },\n" ++
    "} }, .states = .{ .none = .{ .a = .{ .{ \"A\", .alpha, 5 } } } } }\n";

test "null on an optional property is written where it matters" {
    try expectSet("    .{ .name = \"A\", .instance = \"C\" },\n", A, .max_w, .{ .limit = null }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .max_w = null } },\n");
    try expectSet("    .{ .name = \"A\", .instance = null },\n", A, .max_w, .{ .limit = null }, "    .{ .name = \"A\", .instance = null },\n");
    try expectSetDoc(ext_doc, root, .region, .{ .region = null }, ".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\", .overrides = .{ .region = null }, .children = .{ .{ .name = \"K\" } } } }\n");
    // An authored default beats a state patch, so the stateful node keeps an explicit null.
    try expectSetDoc(stateful, A, .max_w, .{ .limit = null }, ".{ .kind = .component, .name = \"St\", .root = .{ .name = \"Root\", .state = .{ .none = \"a\" }, .children = .{\n" ++
        "    .{ .name = \"A\", .state = .{ .none = \"a\" }, .max = .{ .w = null } },\n" ++
        "} }, .states = .{ .none = .{ .a = .{ .{ \"A\", .alpha, 5 } } } } }\n");
    // A plain node needs nothing written.
    try expectSet("    .{ .name = \"A\", .text = .{ .style = \"ui\" } },\n", A, .outline, .{ .outline = null }, "    .{ .name = \"A\", .text = .{ .style = \"ui\" } },\n");
}

test "gap and layout overrides keep the last write effective" {
    const both = "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .gap = 4, .layout = .{ .row = .{ .gap = 8 } } } },\n";
    try expectSet(both, A, .gap, .{ .number = 6 }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .{ .row = .{ .gap = 6 } } } },\n");
    const gap = "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .gap = 4 } },\n";
    try expectSet(gap, A, .layout, .{ .layout = .{ .column = .{} } }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .{ .column = .{} } } },\n");
    try expectSet(gap, A, .layout, .{ .layout = .{ .row = .{ .gap = 2 } } }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .{ .row = .{ .gap = 2 } } } },\n");
    try expectSet(gap, A, .layout, .{ .layout = .free }, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .free } },\n");
    // A free layout has no gap to set, whether it is overridden or authored on the node.
    inline for ([_][]const u8{
        "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .free } },\n",
        "    .{ .name = \"A\", .instance = \"C\", .layout = .free },\n",
    }) |body| {
        var src = try Source.init(gpa, head ++ body ++ tail);
        defer src.deinit();
        try testing.expectError(error.Unmappable, src.setProperty(src.findNode(A).?, .gap, .{ .number = 6 }));
        try testing.expectEqualStrings(head ++ body ++ tail, src.text());
    }
    // A sequence: the layout replaces the earlier gap; a later gap lands inside the layout.
    var text: []u8 = try gpa.dupe(u8, head ++ "    .{ .name = \"A\", .instance = \"C\" },\n" ++ tail);
    defer gpa.free(text);
    const steps = [_]struct { prop: schema.Property, v: schema.Value }{
        .{ .prop = .gap, .v = .{ .number = 6 } },
        .{ .prop = .layout, .v = .{ .layout = .{ .column = .{} } } },
        .{ .prop = .gap, .v = .{ .number = 2 } },
    };
    for (steps) |step| {
        const next = try applySet(text, A, step.prop, step.v);
        gpa.free(text);
        text = next;
    }
    try testing.expectEqualStrings(head ++ "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .{ .column = .{ .gap = 2 } } } },\n" ++ tail, text);
    try expectClear("    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .{ .row = .{ .gap = 2 } } } },\n", A, .gap, "    .{ .name = \"A\", .instance = \"C\", .overrides = .{ .layout = .{ .row = .{} } } },\n");
}

const coupled = ".{ .kind = .component, .name = \"St\", .root = .{ .name = \"Root\", .state = .{ .none = \"a\" }, .offset = .{ 1, 2 } },\n" ++
    "  .states = .{ .none = .{ .a = .{ .{ \"\", .y, 5 } } } } }\n";

test "a stateful offset refuses to pin the axis a state patches" {
    var src = try Source.init(gpa, coupled);
    defer src.deinit();
    const ref = src.findNode(root).?;
    try testing.expectError(error.CoupledAxis, src.setProperty(ref, .x, .{ .number = 5 }));
    try testing.expectError(error.CoupledAxis, src.clearProperty(ref, .x));
    try testing.expectEqualStrings(coupled, src.text());
    // No state patches x, so y is free to change.
    try src.setProperty(ref, .y, .{ .number = 9 });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".offset = .{ 1, 9 }") != null);
}

test "mounted children are addressed by mount and name" {
    const text = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{ .{ .name = \"I\", .instance = \"C\", .children = .{\n" ++
        "    .{ .name = \"Icon\", .mount = \"Left\" },\n    .{ .name = \"Icon\", .mount = \"Right\" },\n    .{ .name = \"Solo\", .mount = \"Left\" },\n} } } } }\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    try testing.expect(src.findNode(&.{ "Root", "I", "Icon" }) == null);
    try testing.expectEqual(@as(u32, 2), src.findNode(&.{ "Root", "I", "Left/Icon" }).?.ordinal);
    try testing.expectEqual(@as(u32, 3), src.findNode(&.{ "Root", "I", "Right/Icon" }).?.ordinal);
    try testing.expectEqual(@as(u32, 4), src.findNode(&.{ "Root", "I", "Solo" }).?.ordinal);
    try testing.expectEqual(@as(u32, 4), src.findNode(&.{ "Root", "I", "Left/Solo" }).?.ordinal);
    const got = try applySet(text, &.{ "Root", "I", "Right/Icon" }, .visible, .{ .boolean = false });
    defer gpa.free(got);
    try testing.expect(std.mem.indexOf(u8, got, ".{ .name = \"Icon\", .mount = \"Right\", .visible = false },") != null);
}

test "clearing never reaches across a newline or into comments" {
    // The comment line between two fields stays when the first goes.
    try expectClearDoc(".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .size = .{ .w = 1,\n    // about h\n    .h = 2 } } }\n", root, .w, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .size = .{\n    // about h\n    .h = 2 } } }\n");
    // A last field without a comma takes the previous comma, not the comment between.
    try expectClearDoc(".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .alpha = 1, // keep\n    .clip = true } }\n", root, .clip, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .alpha = 1 // keep\n } }\n");
    try expectClearDoc(".{ .kind = .screen, .name = \"S\", .root = .{\n    .name = \"Root\",\n    .alpha = 1, // keep\n    .clip = true, } }\n", root, .clip, ".{ .kind = .screen, .name = \"S\", .root = .{\n    .name = \"Root\",\n    .alpha = 1, // keep\n } }\n");
    try expectClearDoc(".{ .kind = .screen, .name = \"S\", .root = .{\n    .name = \"Root\",\n    .alpha = 1,\n    // about clip\n    .clip = true }\n}\n", root, .clip, ".{ .kind = .screen, .name = \"S\", .root = .{\n    .name = \"Root\",\n    .alpha = 1\n    // about clip\n }\n}\n");
    // The only field of a multi-line record leaves the comment after the brace.
    try expectClearDoc(".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .size = .{ // sizes\n    .w = 1 } } }\n", root, .w, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .size = .{ // sizes\n } } }\n");
    // A field sharing a line with its successor on the next line keeps the line break.
    try expectClearDoc(".{ .kind = .screen, .name = \"S\", .root = .{\n    .name = \"Root\", .alpha = 1, // own\n    // about clip\n    .clip = true,\n} }\n", root, .alpha, ".{ .kind = .screen, .name = \"S\", .root = .{\n    .name = \"Root\",\n    // about clip\n    .clip = true,\n} }\n");
}

test "an authored null renderable counts as absent" {
    try expectSetDoc(".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .sprite = null, .text = .{ .style = \"ui\" } } }\n", root, .tint, .{ .string = "#FF0000" }, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .sprite = null, .text = .{ .style = \"ui\", .tint = \"#FF0000\" } } }\n");
}

test "quoted keys are decoded" {
    try expectSet("    .{ .name = \"A\", .@\"\\x61lpha\" = 3 },\n", A, .alpha, .{ .byte = 9 }, "    .{ .name = \"A\", .@\"\\x61lpha\" = 9 },\n");
    try expectSet("    .{ .name = \"A\", .layout = .{ .@\"row\" = .{} } },\n", A, .gap, .{ .number = 2 }, "    .{ .name = \"A\", .layout = .{ .@\"row\" = .{ .gap = 2 } } },\n");
}

test "an empty multi-line record takes the file's indent unit" {
    const tabs = ".{ .kind = .screen, .name = \"S\", .root = .{\n\t.name = \"Root\",\n\t.overrides = .{\n\t},\n\t.instance = \"C\",\n} }\n";
    try expectSetDoc(tabs, root, .alpha, .{ .byte = 9 }, ".{ .kind = .screen, .name = \"S\", .root = .{\n\t.name = \"Root\",\n\t.overrides = .{\n\t\t.alpha = 9,\n\t},\n\t.instance = \"C\",\n} }\n");
    const two = ".{ .kind = .screen, .name = \"S\", .root = .{\n  .name = \"Root\",\n  .overrides = .{\n  },\n  .instance = \"C\",\n} }\n";
    try expectSetDoc(two, root, .alpha, .{ .byte = 9 }, ".{ .kind = .screen, .name = \"S\", .root = .{\n  .name = \"Root\",\n  .overrides = .{\n    .alpha = 9,\n  },\n  .instance = \"C\",\n} }\n");
}

const atomic_doc = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .instance = \"C\", .offset = .{ 3, 0 },\n" ++
    "    .overrides = .{ .gap = 4, .layout = .{ .row = .{ .gap = 8 } }, .x = 1 } } }\n";

const Step = union(enum) {
    set: struct { prop: schema.Property, v: schema.Value },
    clear: schema.Property,
    set_field: struct { path: []const []const u8, text: []const u8 },
    remove_field: []const []const u8,
};

fn atomicSteps(a: Allocator) !void {
    var src = try Source.init(a, atomic_doc);
    defer src.deinit();
    const ref = src.findNode(root).?;
    const steps = [_]Step{
        .{ .clear = .x },
        .{ .set = .{ .prop = .gap, .v = .{ .number = 6 } } },
        .{ .set = .{ .prop = .layout, .v = .{ .layout = .{ .column = .{} } } } },
        .{ .set_field = .{ .path = &.{"alpha"}, .text = "\"not a byte\"" } },
        .{ .set_field = .{ .path = &.{"alpha"}, .text = "\"still not\"" } },
        .{ .set_field = .{ .path = &.{ "size", "w" }, .text = "5" } },
        .{ .remove_field = &.{ "size", "w" } },
        .{ .clear = .gap },
        .{ .set = .{ .prop = .visible, .v = .{ .boolean = false } } },
    };
    for (steps) |step| {
        const before = try gpa.dupe(u8, src.text());
        defer gpa.free(before);
        const result = switch (step) {
            .set => |x| src.setProperty(ref, x.prop, x.v),
            .clear => |prop| src.clearProperty(ref, prop),
            .set_field => |x| src.setField(ref, x.path, x.text),
            .remove_field => |path| src.removeField(ref, path),
        };
        result catch |err| {
            try testing.expectEqualStrings(before, src.text());
            if (err != error.ParseZon) return err;
        };
    }
}

test "every call is atomic under allocation failure" {
    try testing.checkAllAllocationFailures(gpa, atomicSteps, .{});
}

test "keys and names of any length are found" {
    const long: *const [140]u8 = &@splat('P');
    const text = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .instance = \"C\", .overrides = .{ .@\"" ++ long ++ ".visible\" = false, .alpha = 1 } } }\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    const ref = src.findNode(root).?;
    try src.setField(ref, &.{ "overrides", long ++ ".visible" }, "true");
    try testing.expect(std.mem.indexOf(u8, src.text(), long ++ ".visible\" = true") != null);
    try src.removeField(ref, &.{ "overrides", long ++ ".visible" });
    try testing.expectEqualStrings(".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .instance = \"C\", .overrides = .{ .alpha = 1 } } }\n", src.text());
    // The same key spelled with an escape, past any buffer.
    const escaped = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .instance = \"C\", .overrides = .{ .@\"" ++ long ++ "\\x2evisible\" = false } } }\n";
    var other = try Source.init(gpa, escaped);
    defer other.deinit();
    try other.removeField(.{ .ordinal = 0 }, &.{ "overrides", long ++ ".visible" });
    try testing.expectEqualStrings(".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .instance = \"C\", .overrides = .{} } }\n", other.text());
    // A long node name, plain and escaped.
    const name: *const [300]u8 = &@splat('N');
    var tree = try Source.init(gpa, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{ .{ .name = \"" ++ name ++ "\" }, .{ .name = \"" ++ name ++ "\\x41\" } } } }\n");
    defer tree.deinit();
    try testing.expectEqual(@as(u32, 1), tree.findNode(&.{ "Root", name }).?.ordinal);
    try testing.expectEqual(@as(u32, 2), tree.findNode(&.{ "Root", name ++ "A" }).?.ordinal);
}

test "an unmounted sibling keeps its plain name" {
    const text = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{ .{ .name = \"I\", .instance = \"C\", .children = .{\n" ++
        "    .{ .name = \"Icon\" },\n    .{ .name = \"Icon\", .mount = \"Left\" },\n    .{ .name = \"Free\", .mount = \"\" },\n} } } } }\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    try testing.expectEqual(@as(u32, 2), src.findNode(&.{ "Root", "I", "Icon" }).?.ordinal);
    try testing.expectEqual(@as(u32, 3), src.findNode(&.{ "Root", "I", "Left/Icon" }).?.ordinal);
    try testing.expectEqual(@as(u32, 4), src.findNode(&.{ "Root", "I", "Free" }).?.ordinal);
}

test "a state on another node does not couple the offset" {
    const text = ".{ .kind = .component, .name = \"St\", .root = .{ .name = \"Root\", .children = .{\n" ++
        "    .{ .name = \"L\", .state = .{ .none = \"a\" } },\n" ++
        "    .{ .name = \"K\", .mount = \"M\", .state = .{ .none = \"a\" } },\n" ++
        "} }, .states = .{ .none = .{ .a = .{ .{ \"K\", .y, 30 }, .{ \"M/K\", .x, 4 } } } } }\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    // L is patched by nobody, so both axes are free.
    try src.setProperty(src.findNode(&.{ "Root", "L" }).?, .x, .{ .number = 5 });
    try src.setProperty(src.findNode(&.{ "Root", "L" }).?, .y, .{ .number = 5 });
    // K is patched on both axes, by plain name and by baked key.
    const k = src.findNode(&.{ "Root", "M/K" }).?;
    try testing.expectError(error.CoupledAxis, src.setProperty(k, .x, .{ .number = 5 }));
    try testing.expectError(error.CoupledAxis, src.setProperty(k, .y, .{ .number = 5 }));
}

// ---- value round trip over arbitrary floats and strings ----

fn randomFloat(r: std.Random) f32 {
    return switch (r.uintLessThan(u8, 6)) {
        0 => @bitCast(r.int(u32)),
        1 => @as(f32, @floatFromInt(r.int(i32))) / 7.0,
        2 => r.float(f32),
        3 => ([_]f32{ -0.0, 0, 1e-45, -1e-45, 3.4028235e38, -3.4028235e38, 1.1754944e-38, 16777216, 0.1, 1e10, 1e-10 })[r.uintLessThan(usize, 11)],
        else => @as(f32, @floatFromInt(r.int(u16))),
    };
}

fn randomString(r: std.Random, buf: []u8) []const u8 {
    const alphabet = [_][]const u8{ "a", "\"", "\\", "\n", "\r", "\t", "//", "\\\\", "\xc3\xa9", "\xe2\x9c\x93", "}", "{", ".", " ", "\x7f", "\x01", "#FF00AA", "@\"" };
    var n: usize = 0;
    for (0..r.uintLessThan(usize, 8)) |_| {
        const piece = alphabet[r.uintLessThan(usize, alphabet.len)];
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    return buf[0..n];
}

test "written values read back equal" {
    var prng = std.Random.DefaultPrng.init(12345);
    const r = prng.random();
    const base = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .layout = .{ .row = .{} }, .text = .{ .style = \"ui\" }, .children = .{ .{ .name = \"N\", .nine = .{}, .fill = .{}, .tile = .{} } } } }\n";
    var tried: usize = 0;
    var bufs: [3][256]u8 = undefined;
    for (0..3000) |_| {
        const prop = std.enums.values(schema.Property)[r.uintLessThan(usize, schema.property_count)];
        if (prop == .state) continue;
        const v: schema.Value = switch (schema.propertyType(prop)) {
            .size => .{ .size = switch (r.uintLessThan(u8, 9)) {
                0 => .{ .px = randomFloat(r) },
                1 => .{ .percent = randomFloat(r) },
                2 => .fill,
                3 => .{ .fill_weight = randomFloat(r) },
                4 => .{ .parent = randomFloat(r) },
                5 => .{ .fit = randomFloat(r) },
                6 => .{ .texture = randomFloat(r) },
                7 => .{ .aspect = randomFloat(r) },
                else => .{ .texture_aspect = randomFloat(r) },
            } },
            .number => .{ .number = randomFloat(r) },
            .limit => .{ .limit = if (r.boolean()) null else randomFloat(r) },
            .boolean => .{ .boolean = r.boolean() },
            .byte => .{ .byte = r.int(u8) },
            .string => .{ .string = if (prop == .tex) "a/b c.png" else randomString(r, &bufs[0]) },
            .text => .{ .text = switch (r.uintLessThan(u8, 4)) {
                0 => .{ .literal = randomString(r, &bufs[0]) },
                1 => .{ .key = randomString(r, &bufs[0]) },
                2 => .{ .rich = randomString(r, &bufs[0]) },
                else => .{ .rich_key = .{ .key = randomString(r, &bufs[1]), .source = randomString(r, &bufs[2]) } },
            } },
            .anchor => .{ .anchor = r.enumValue(schema.Anchor) },
            .pair => .{ .pair = .{ randomFloat(r), randomFloat(r) } },
            .layout => .{ .layout = switch (r.uintLessThan(u8, 3)) {
                0 => .free,
                1 => .{ .row = .{ .gap = randomFloat(r), .align_main = r.enumValue(schema.Align), .align_cross = r.enumValue(schema.Align), .gum_positions = r.boolean() } },
                else => .{ .column = .{ .gap = randomFloat(r), .align_main = r.enumValue(schema.Align) } },
            } },
            .region => .{ .region = if (r.boolean()) null else .{ r.int(u32), r.int(u32), r.int(u32), std.math.maxInt(u32) } },
            .font_file => .{ .font_file = if (r.boolean()) null else "f/g.ttf" },
            .halign => .{ .halign = r.enumValue(@FieldType(schema.Value, "halign")) },
            .valign => .{ .valign = r.enumValue(schema.VAlign) },
            .wrap => .{ .wrap = r.enumValue(@FieldType(schema.Value, "wrap")) },
            .count => .{ .count = r.int(u32) },
            .outline => .{ .outline = if (r.boolean()) null else .{ .width = randomFloat(r), .color = .{ r.int(u8), r.int(u8), r.int(u8) } } },
            .shrink => .{ .shrink = if (r.boolean()) null else .{ .min_scale = randomFloat(r) } },
            .state => unreachable,
        };
        if (!schema.validValue(prop, v)) continue;
        const path: []const []const u8 = switch (prop) {
            .tex, .region, .border, .border_scale, .fill_amount, .tile_offset, .flip_x, .flip_y => &.{ "Root", "N" },
            else => root,
        };
        var src = try Source.init(gpa, base);
        defer src.deinit();
        src.setProperty(src.findNode(path).?, prop, v) catch |err| {
            std.debug.print("set {s} {any}: {s} {?s}\n", .{ @tagName(prop), v, @errorName(err), src.message });
            return err;
        };
        tried += 1;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const doc = try parseDoc(arena.allocator(), src.text());
        const node = if (path.len == 2) doc.root.children[0] else doc.root;
        const got = schema.property(node, prop).?;
        if (!schema.equal(got, v)) {
            std.debug.print("{s}: wrote {any}, read {any}\n{s}\n", .{ @tagName(prop), v, got, src.text() });
            return error.TestExpectedEqual;
        }
    }
    try testing.expect(tried > 1000);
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
        .padding, .hit_padding => &.{ .{ .pair = .{ 4, 8 } }, .{ .pair = .{ 0, 0 } } },
        .layout => &.{ .{ .layout = .free }, .{ .layout = .{ .column = .{ .gap = 6 } } } },
        .gap, .border, .border_scale, .line_height => &.{ .{ .number = 6 }, .{ .number = 1.5 } },
        .fill_amount => &.{ .{ .number = 0.25 }, .{ .number = 1.5 } },
        .tile_offset => &.{ .{ .pair = .{ 0.5, -2 } }, .{ .pair = .{ 0, 0 } } },
        .rotation => &.{ .{ .number = 45 }, .{ .number = -12.5 } },
        .ignore_layout, .visible, .clip, .ignore_safe_area, .mask, .mask_show_graphic, .mask_invert, .flip_x, .flip_y => &.{ .{ .boolean = true }, .{ .boolean = false } },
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
        .max_lines, .view3d => &.{ .{ .count = 3 }, .{ .count = 0 } },
        .outline => &.{ .{ .outline = .{ .width = 2, .color = .{ 1, 2, 3 } } }, .{ .outline = null } },
        .shrink => &.{ .{ .shrink = .{ .min_scale = 0.5 } }, .{ .shrink = null } },
        .state => &.{},
    };
}

const sweep_stride = 8;
const Stats = struct { files: usize = 0, nodes: usize = 0, sets: usize = 0, unmappable: usize = 0, coupled: usize = 0, clears: usize = 0 };

// Samples written for the sweep: an extending root, mounted children that share a name, and stateful nodes
// whose states patch an offset axis.
const extra_samples = [_][]const u8{
    ".{ .kind = .component, .name = \"V\", .extends = \"Base\", .root = .{ .name = \"Root\", .overrides = .{ .w = 5, .gap = 2 }, .children = .{\n" ++
        "    .{ .name = \"Icon\", .mount = \"Left\", .sprite = .{ .tex = \"a.png\" } },\n" ++
        "    .{ .name = \"Icon\", .mount = \"Right\", .text = .{ .style = \"ui\" } },\n" ++
        "    .{ .name = \"Slot\", .instance = \"C\", .overrides = .{ .layout = .{ .row = .{ .gap = 3 } }, .gap = 1 } },\n" ++
        "} } }\n",
    ".{ .kind = .component, .name = \"St\", .root = .{ .name = \"Root\", .state = .{ .none = \"a\" }, .children = .{\n" ++
        "    .{ .name = \"K\", .state = .{ .none = \"a\" }, .offset = .{ 1, 2 }, // pinned\n" ++
        "      .text = .{ .style = \"ui\" } },\n" ++
        "    .{ .name = \"L\", .state = .{ .none = \"a\" }, .layout = .{ .row = .{} }, .sprite = .{} },\n" ++
        "} }, .states = .{ .none = .{ .a = .{ .{ \"K\", .y, 30 }, .{ \"L\", .alpha, 5 } } } } }\n",
};

fn sweepFile(text: []const u8, stats: *Stats, stride: usize) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try parseDoc(a, text);
    var nodes: std.ArrayList(*const schema.Node) = .empty;
    try flatten(a, &before.root, &nodes);
    stats.files += 1;
    for (nodes.items, 0..) |node, ordinal| {
        stats.nodes += 1;
        const ref: zon_edit.NodeRef = .{ .ordinal = @intCast(ordinal) };
        for (std.enums.values(schema.Property)) |prop| {
            // Debug builds make the full product take minutes: every property meets every kind of node over the
            // files, with the second sample value on a sparser stride.
            const slot = ordinal + @backingInt(prop);
            if (slot % stride != 0) continue;
            for (samples(prop), 0..) |v, which| {
                if (which == 1 and slot % (2 * stride) != 0) continue;
                var src = try Source.init(gpa, text);
                defer src.deinit();
                const span = src.nodeSpan(ref).?;
                src.setProperty(ref, prop, v) catch |err| switch (err) {
                    error.Unmappable => {
                        try testing.expect(try expectedSet(a, before, ordinal, node.*, prop, v) == null);
                        try testing.expectEqualStrings(text, src.text());
                        stats.unmappable += 1;
                        continue;
                    },
                    error.CoupledAxis => {
                        try testing.expect(node.state.len != 0 and (prop == .x or prop == .y));
                        try testing.expectEqualStrings(text, src.text());
                        stats.coupled += 1;
                        continue;
                    },
                    else => {
                        if (src.message) |m| std.debug.print("{s}: set {s} on {s}: {s}\n", .{ m, @tagName(prop), node.name, @errorName(err) });
                        return err;
                    },
                };
                stats.sets += 1;
                try verifySet(a, text, &src, before, nodes.items, ordinal, prop, v, span);
            }
            if (prop == .state) continue;
            var src = try Source.init(gpa, text);
            defer src.deinit();
            const span = src.nodeSpan(ref).?;
            src.clearProperty(ref, prop) catch |err| switch (err) {
                error.Required => {
                    try testing.expect(prop == .style);
                    continue;
                },
                error.CoupledAxis => {
                    try testing.expect(node.state.len != 0 and (prop == .x or prop == .y));
                    try testing.expectEqualStrings(text, src.text());
                    stats.coupled += 1;
                    continue;
                },
                else => {
                    if (src.message) |m| std.debug.print("{s}: clear {s} on {s}\n", .{ m, @tagName(prop), node.name });
                    return err;
                },
            };
            stats.clears += 1;
            try verifyClear(a, text, &src, before, nodes.items, ordinal, prop, span);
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
            sweepFile(text, &stats, sweep_stride) catch |err| {
                std.debug.print("sweep failed in {s}/{s}\n", .{ name, entry.path });
                return err;
            };
        }
    }
    try testing.expect(stats.files >= 60);
    // The written samples are small enough to sweep in full.
    for (extra_samples) |text| try sweepFile(text, &stats, 1);
    std.debug.print("zon_edit sweep: {d} files, {d} nodes, {d} sets, {d} unmappable, {d} coupled, {d} clears\n", .{ stats.files, stats.nodes, stats.sets, stats.unmappable, stats.coupled, stats.clears });
    try testing.expect(stats.coupled > 0);
}

// ---- tree edits ----

fn writeShape(a: Allocator, n: *const schema.Node, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(a, n.name);
    if (n.children.len == 0) return;
    try out.append(a, '(');
    for (n.children, 0..) |*c, i| {
        if (i != 0) try out.append(a, ',');
        try writeShape(a, c, out);
    }
    try out.append(a, ')');
}

/// The tree of names the text parses to, like `Root(A(K),B)`.
fn shapeOf(text: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const doc = try parseDoc(arena.allocator(), text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var scratch: std.ArrayList(u8) = .empty;
    try writeShape(arena.allocator(), &doc.root, &scratch);
    try out.appendSlice(gpa, scratch.items);
    return out.toOwnedSlice(gpa);
}

fn expectShape(text: []const u8, want: []const u8) !void {
    const got = try shapeOf(text);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

fn refOf(src: *const Source, names: []const []const u8) !zon_edit.NodeRef {
    return src.findNode(names) orelse error.TestUnexpectedResult;
}

const tree_body =
    "    // the first\n" ++
    "    .{\n" ++
    "        .name = \"A\",\n" ++
    "        .children = .{\n" ++
    "            .{ .name = \"K\" }, // kid\n" ++
    "            // second kid\n" ++
    "            .{ .name = \"L\" },\n" ++
    "        },\n" ++
    "    },\n" ++
    "    .{ .name = \"B\" }, // trailing\n" ++
    "    .{ .name = \"C\" },\n";

test "insert a child at the front, middle and end of a list" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    const a = try refOf(&src, &.{ "Root", "A" });
    const n = try src.insertChild(a, 1, .{ .plain = .{ .name = "M" } });
    try testing.expectEqual(@as(u32, 3), n.ordinal);
    _ = try src.insertChild(a, 0, .{ .plain = .{ .name = "F", .kind = .sprite } });
    _ = try src.insertChild(a, 4, .{ .plain = .{ .name = "E", .kind = .text } });
    try expectShape(src.text(), "Root(A(F,K,M,L,E),B,C)");
    // Comments and the other nodes' text are untouched.
    try testing.expect(std.mem.indexOf(u8, src.text(), "            .{ .name = \"K\" }, // kid\n") != null);
    try testing.expect(std.mem.indexOf(u8, src.text(), "            // second kid\n            .{ .name = \"L\" },\n") != null);
    try testing.expect(std.mem.indexOf(u8, src.text(), "    .{ .name = \"B\" }, // trailing\n") != null);
    try testing.expectError(error.DuplicateName, src.insertChild(a, 0, .{ .plain = .{ .name = "K" } }));
    try testing.expectError(error.InvalidName, src.insertChild(a, 0, .{ .plain = .{ .name = "a/b" } }));
    try testing.expectError(error.InvalidName, src.insertChild(a, 0, .{ .plain = .{ .name = "" } }));
    try testing.expectError(error.BadIndex, src.insertChild(a, 9, .{ .plain = .{ .name = "Z" } }));
}

test "insert a first child into a leaf, an empty list and the root" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    const b = try refOf(&src, &.{ "Root", "B" });
    const x = try src.insertChild(b, 0, .{ .plain = .{ .name = "X" } });
    try testing.expectEqual(@as(u32, 5), x.ordinal);
    try expectShape(src.text(), "Root(A(K,L),B(X),C)");
    try testing.expect(std.mem.indexOf(u8, src.text(), "    .{ .name = \"B\", .children = .{ .{ .name = \"X\" } } }, // trailing\n") != null);

    var empty = try Source.init(gpa, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{} } }\n");
    defer empty.deinit();
    _ = try empty.insertChild(.{ .ordinal = 0 }, 0, .{ .plain = .{ .name = "A" } });
    _ = try empty.insertChild(.{ .ordinal = 0 }, 1, .{ .instance = .{ .name = "I", .component = "Button" } });
    try expectShape(empty.text(), "Root(A,I)");

    var bare = try Source.init(gpa, ".{\n    .kind = .screen,\n    .name = \"S\",\n    .root = .{\n        .name = \"Root\",\n        .alpha = 3,\n    },\n}\n");
    defer bare.deinit();
    _ = try bare.insertChild(.{ .ordinal = 0 }, 0, .{ .plain = .{ .name = "A" } });
    _ = try bare.insertChild(.{ .ordinal = 0 }, 1, .{ .plain = .{ .name = "B", .kind = .nine } });
    try expectShape(bare.text(), "Root(A,B)");
    try testing.expectEqualStrings(".{\n    .kind = .screen,\n    .name = \"S\",\n    .root = .{\n        .name = \"Root\",\n        .alpha = 3,\n" ++
        "        .children = .{\n            .{ .name = \"A\" },\n            .{ .name = \"B\", .size = .{ .w = 64, .h = 64 }, .nine = .{} },\n        },\n    },\n}\n", bare.text());
}

test "duplicate a node under a fresh name, comments inside it copied" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    const a = try refOf(&src, &.{ "Root", "A" });
    const copy = try src.duplicateNode(a);
    try testing.expectEqual(@as(u32, 4), copy.ordinal);
    try expectShape(src.text(), "Root(A(K,L),A2(K,L),B,C)");
    const again = try src.duplicateNode(try refOf(&src, &.{ "Root", "A2" }));
    try testing.expectEqual(@as(u32, 7), again.ordinal);
    try expectShape(src.text(), "Root(A(K,L),A2(K,L),A3(K,L),B,C)");
    try testing.expect(std.mem.indexOf(u8, src.text(), "    .{\n        .name = \"A2\",\n        .children = .{\n            .{ .name = \"K\" }, // kid\n            // second kid\n") != null);
    const b = try src.duplicateNode(try refOf(&src, &.{ "Root", "B" }));
    try testing.expectEqual(@as(u32, 11), b.ordinal);
    try expectShape(src.text(), "Root(A(K,L),A2(K,L),A3(K,L),B,B2,C)");
    try testing.expectError(error.RootNode, src.duplicateNode(.{ .ordinal = 0 }));
}

test "delete removes the subtree and the comments above it, and a list left empty" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    try src.removeNode(try refOf(&src, &.{ "Root", "A", "L" }));
    try testing.expect(std.mem.indexOf(u8, src.text(), "second kid") == null);
    try expectShape(src.text(), "Root(A(K),B,C)");
    try src.removeNode(try refOf(&src, &.{ "Root", "A", "K" }));
    try expectShape(src.text(), "Root(A,B,C)");
    try testing.expect(std.mem.indexOf(u8, src.text(), "kid") == null);
    try testing.expect(std.mem.indexOf(u8, src.text(), "// the first\n") != null);
    try src.removeNode(try refOf(&src, &.{ "Root", "B" }));
    try src.removeNode(try refOf(&src, &.{ "Root", "A" }));
    try expectShape(src.text(), "Root(C)");
    try src.removeNode(try refOf(&src, &.{ "Root", "C" }));
    try expectShape(src.text(), "Root");
    try testing.expectError(error.RootNode, src.removeNode(.{ .ordinal = 0 }));
}

test "delete in one-line lists" {
    var src = try Source.init(gpa, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{ .{ .name = \"A\" }, .{ .name = \"B\" }, .{ .name = \"C\" } } } }\n");
    defer src.deinit();
    try src.removeNode(try refOf(&src, &.{ "Root", "B" }));
    try testing.expectEqualStrings(".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{ .{ .name = \"A\" }, .{ .name = \"C\" } } } }\n", src.text());
    try src.removeNode(try refOf(&src, &.{ "Root", "C" }));
    try src.removeNode(try refOf(&src, &.{ "Root", "A" }));
    try expectShape(src.text(), "Root");
}

test "move reorders and reparents" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    // Reorder: C to the front.
    var r = try src.moveNode(try refOf(&src, &.{ "Root", "C" }), .{ .ordinal = 0 }, 0);
    try testing.expectEqual(@as(u32, 1), r.ordinal);
    try expectShape(src.text(), "Root(C,A(K,L),B)");
    // Reparent B into A at the front.
    r = try src.moveNode(try refOf(&src, &.{ "Root", "B" }), try refOf(&src, &.{ "Root", "A" }), 0);
    try expectShape(src.text(), "Root(C,A(B,K,L))");
    try testing.expectEqual(@as(u32, 3), r.ordinal);
    // K out to the root's end; A keeps L.
    r = try src.moveNode(try refOf(&src, &.{ "Root", "A", "K" }), .{ .ordinal = 0 }, 2);
    try expectShape(src.text(), "Root(C,A(B,L),K)");
    try testing.expectEqual(@as(u32, 5), r.ordinal);
    // Comments travel with the moved node.
    r = try src.moveNode(try refOf(&src, &.{ "Root", "A", "L" }), .{ .ordinal = 0 }, 0);
    try expectShape(src.text(), "Root(L,C,A(B),K)");
    try testing.expect(std.mem.indexOf(u8, src.text(), "// second kid\n        .{ .name = \"L\" }") != null or std.mem.indexOf(u8, src.text(), "// second kid\n    .{ .name = \"L\" }") != null);
    // A leaf into a leaf; its old parent's list empties.
    r = try src.moveNode(try refOf(&src, &.{ "Root", "A", "B" }), try refOf(&src, &.{ "Root", "C" }), 0);
    try expectShape(src.text(), "Root(L,C(B),A,K)");
    // Same place is a no-op.
    const before = try gpa.dupe(u8, src.text());
    defer gpa.free(before);
    _ = try src.moveNode(try refOf(&src, &.{ "Root", "L" }), .{ .ordinal = 0 }, 0);
    try testing.expectEqualStrings(before, src.text());
}

test "move into an own subtree, onto a taken name, and out of range is refused" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    const before = try gpa.dupe(u8, src.text());
    defer gpa.free(before);
    const a = try refOf(&src, &.{ "Root", "A" });
    try testing.expectError(error.OwnSubtree, src.moveNode(a, a, 0));
    try testing.expectError(error.OwnSubtree, src.moveNode(a, try refOf(&src, &.{ "Root", "A", "K" }), 0));
    try testing.expectError(error.RootNode, src.moveNode(.{ .ordinal = 0 }, a, 0));
    try testing.expectError(error.BadIndex, src.moveNode(try refOf(&src, &.{ "Root", "B" }), a, 3));
    try testing.expectEqualStrings(before, src.text());
    // A name taken at the destination.
    _ = try src.insertChild(a, 0, .{ .plain = .{ .name = "B" } });
    try testing.expectError(error.DuplicateName, src.moveNode(try refOf(&src, &.{ "Root", "B" }), a, 0));
}

test "rename" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    try src.renameNode(try refOf(&src, &.{ "Root", "A", "K" }), "Kid \"1\"");
    try expectShape(src.text(), "Root(A(Kid \"1\",L),B,C)");
    try testing.expect(std.mem.indexOf(u8, src.text(), "}, // kid\n") != null);
    try src.renameNode(.{ .ordinal = 0 }, "Top");
    try expectShape(src.text(), "Top(A(Kid \"1\",L),B,C)");
    try testing.expectError(error.DuplicateName, src.renameNode(try refOf(&src, &.{ "Top", "B" }), "C"));
    try testing.expectError(error.InvalidName, src.renameNode(try refOf(&src, &.{ "Top", "B" }), "x.y"));
    try src.renameNode(try refOf(&src, &.{ "Top", "B" }), "B");
}

const referenced_doc =
    ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n" ++
    "    .{ .name = \"A\", .children = .{ .{ .name = \"K\" } } },\n" ++
    "    .{ .name = \"B\" },\n" ++
    "} },\n" ++
    ".exposes = .{ .title = \"B.visible\" },\n" ++
    ".states = .{ .none = .{ .on = .{ .{ \"A/K\", .alpha, 5 } } } } }\n";

test "a node a state patch or an exposure addresses cannot be deleted, renamed or reparented" {
    var src = Source.init(gpa, referenced_doc) catch |err| {
        // The fixture's record syntax is only for this test: show why it does not load.
        std.debug.print("fixture: {s}\n", .{@errorName(err)});
        return err;
    };
    defer src.deinit();
    const a = try refOf(&src, &.{ "Root", "A" });
    const k = try refOf(&src, &.{ "Root", "A", "K" });
    const b = try refOf(&src, &.{ "Root", "B" });
    try testing.expectError(error.Referenced, src.removeNode(k));
    try testing.expectError(error.Referenced, src.removeNode(a));
    try testing.expectError(error.Referenced, src.renameNode(a, "A2"));
    try testing.expectError(error.Referenced, src.renameNode(b, "B2"));
    try testing.expectError(error.Referenced, src.moveNode(k, .{ .ordinal = 0 }, 0));
    try testing.expectError(error.Referenced, src.moveNode(b, a, 0));
    try testing.expectEqualStrings(referenced_doc, src.text());
    // Reordering keeps every path, and a node nothing addresses goes freely.
    _ = try src.moveNode(b, .{ .ordinal = 0 }, 0);
    _ = try src.insertChild(.{ .ordinal = 0 }, 2, .{ .plain = .{ .name = "Free" } });
    try src.removeNode(try refOf(&src, &.{ "Root", "Free" }));
}

const generated_doc =
    ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n" ++
    "    .{ .name = \"G\", .generated = true, .children = .{ .{ .name = \"Inner\" } } },\n" ++
    "    .{ .name = \"H\" },\n" ++
    "} } }\n";

test "a generated node and its subtree refuse every edit" {
    var src = try Source.init(gpa, generated_doc);
    defer src.deinit();
    const g = try refOf(&src, &.{ "Root", "G" });
    const inner = try refOf(&src, &.{ "Root", "G", "Inner" });
    const h = try refOf(&src, &.{ "Root", "H" });
    try testing.expect(src.isGenerated(g));
    try testing.expect(src.isGenerated(inner));
    try testing.expect(!src.isGenerated(h));
    try testing.expectError(error.Generated, src.setProperty(g, .alpha, .{ .byte = 1 }));
    try testing.expectError(error.Generated, src.setProperty(inner, .alpha, .{ .byte = 1 }));
    try testing.expectError(error.Generated, src.clearProperty(inner, .alpha));
    try testing.expectError(error.Generated, src.setField(inner, &.{"alpha"}, "1"));
    try testing.expectError(error.Generated, src.removeField(inner, &.{"alpha"}));
    try testing.expectError(error.Generated, src.insertChild(inner, 0, .{ .plain = .{ .name = "N" } }));
    try testing.expectError(error.Generated, src.insertChild(g, 0, .{ .plain = .{ .name = "N" } }));
    try testing.expectError(error.Generated, src.removeNode(inner));
    try testing.expectError(error.Generated, src.renameNode(g, "X"));
    try testing.expectError(error.Generated, src.duplicateNode(g));
    try testing.expectError(error.Generated, src.moveNode(g, .{ .ordinal = 0 }, 1));
    try testing.expectError(error.Generated, src.moveNode(h, g, 0));
    try testing.expectEqualStrings(generated_doc, src.text());
    // The rest of the document stays editable.
    try src.setProperty(h, .alpha, .{ .byte = 9 });
    _ = try src.insertChild(h, 0, .{ .plain = .{ .name = "N" } });
}

/// A text whose every line end is CRLF: no stray `\r`, no bare `\n`.
fn expectPureCrlf(text: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, text, "\r\r") == null);
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '\n')) |at| : (i = at + 1) {
        try testing.expect(at > 0 and text[at - 1] == '\r');
    }
    var j: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, j, '\r')) |at| : (j = at + 1) {
        try testing.expect(at + 1 < text.len and text[at + 1] == '\n');
    }
}

test "duplicate and move keep a CRLF file pure CRLF, however often they run" {
    const crlf = try std.mem.replaceOwned(u8, gpa, head ++ tree_body ++ tail, "\n", "\r\n");
    defer gpa.free(crlf);
    var src = try Source.init(gpa, crlf);
    defer src.deinit();
    _ = try src.duplicateNode(try refOf(&src, &.{ "Root", "A" }));
    try expectPureCrlf(src.text());
    try expectShape(src.text(), "Root(A(K,L),A2(K,L),B,C)");
    // Moves to the front, into a node with children, into a leaf and back out, repeatedly.
    for (0..3) |_| {
        _ = try src.moveNode(try refOf(&src, &.{ "Root", "C" }), .{ .ordinal = 0 }, 0);
        try expectPureCrlf(src.text());
        _ = try src.moveNode(try refOf(&src, &.{ "Root", "B" }), try refOf(&src, &.{ "Root", "A" }), 1);
        try expectPureCrlf(src.text());
        _ = try src.moveNode(try refOf(&src, &.{ "Root", "A", "L" }), try refOf(&src, &.{ "Root", "C" }), 0);
        try expectPureCrlf(src.text());
        _ = try src.moveNode(try refOf(&src, &.{ "Root", "C", "L" }), try refOf(&src, &.{ "Root", "A" }), 0);
        _ = try src.moveNode(try refOf(&src, &.{ "Root", "A", "B" }), .{ .ordinal = 0 }, 3);
        try expectPureCrlf(src.text());
    }
    // An insert into an empty list and a delete too.
    const n = try src.insertChild(try refOf(&src, &.{ "Root", "B" }), 0, .{ .plain = .{ .name = "N" } });
    try expectPureCrlf(src.text());
    _ = n;
    try src.removeNode(try refOf(&src, &.{ "Root", "B", "N" }));
    try expectPureCrlf(src.text());
}

test "a move carries the trailing comment of its line, and takes a comment above only when it stands alone" {
    var src = try Source.init(gpa, head ++ tree_body ++ tail);
    defer src.deinit();
    // B has `// trailing` on its line: it moves with B, to the front and into another node.
    _ = try src.moveNode(try refOf(&src, &.{ "Root", "B" }), .{ .ordinal = 0 }, 0);
    try testing.expect(std.mem.indexOf(u8, src.text(), "    .{ .name = \"B\" }, // trailing\n    // the first\n") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, src.text(), "// trailing"));
    _ = try src.moveNode(try refOf(&src, &.{ "Root", "B" }), try refOf(&src, &.{ "Root", "C" }), 0);
    try expectShape(src.text(), "Root(A(K,L),C(B))");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, src.text(), "// trailing"));
    // K's `// kid` goes with it to the end of the root's list (an own-line entry with a comma).
    _ = try src.moveNode(try refOf(&src, &.{ "Root", "A", "K" }), .{ .ordinal = 0 }, 2);
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ .name = \"K\" }, // kid\n") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, src.text(), "// kid"));
    // A node that shares its line takes no comment above it and leaves none duplicated.
    const shared = head ++ "    // about A\n    .{ .name = \"A\" }, .{ .name = \"B\" },\n" ++ tail;
    var two = try Source.init(gpa, shared);
    defer two.deinit();
    _ = try two.moveNode(try refOf(&two, &.{ "Root", "A" }), .{ .ordinal = 0 }, 1);
    try expectShape(two.text(), "Root(B,A)");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, two.text(), "// about A"));
    try testing.expect(std.mem.indexOf(u8, two.text(), "// about A\n    .{ .name = \"B\" }") != null);
    // A one-line list with a trailing comment is made multi-line, not commented out.
    var one = try Source.init(gpa, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n    .{ .name = \"A\" }, // note\n    .{ .name = \"B\", .children = .{ .{ .name = \"K\" } } },\n} } }\n");
    defer one.deinit();
    _ = try one.moveNode(try refOf(&one, &.{ "Root", "A" }), try refOf(&one, &.{ "Root", "B" }), 1);
    try expectShape(one.text(), "Root(B(K,A))");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, one.text(), "// note"));
}

const wrapped_doc =
    ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n" ++
    "    .{ .name = \"Wrap\", .children = .{ .{ .name = \"G\", .generated = true } } },\n" ++
    "    .{ .name = \"H\" },\n" ++
    "} } }\n";

test "generated content is not deleted, copied, renamed or re-parented through an ancestor" {
    var src = try Source.init(gpa, wrapped_doc);
    defer src.deinit();
    const wrap = try refOf(&src, &.{ "Root", "Wrap" });
    const h = try refOf(&src, &.{ "Root", "H" });
    try testing.expect(!src.isGenerated(wrap));
    try testing.expectError(error.Generated, src.removeNode(wrap));
    try testing.expectError(error.Generated, src.duplicateNode(wrap));
    try testing.expectError(error.Generated, src.renameNode(wrap, "Other"));
    try testing.expectError(error.Generated, src.moveNode(wrap, h, 0));
    // Raw field edits cannot replace or drop the children holding it, nor mark or unmark a node.
    try testing.expectError(error.Generated, src.removeField(wrap, &.{"children"}));
    try testing.expectError(error.Generated, src.setField(wrap, &.{"children"}, ".{}"));
    try testing.expectError(error.Generated, src.setField(h, &.{"generated"}, "false"));
    try testing.expectError(error.Generated, src.removeField(h, &.{"generated"}));
    try testing.expectEqualStrings(wrapped_doc, src.text());
    // Paths start below the root, so the root may be renamed (and back).
    try src.renameNode(.{ .ordinal = 0 }, "Top");
    try src.renameNode(.{ .ordinal = 0 }, "Root");
    try testing.expectEqualStrings(wrapped_doc, src.text());
    // Reordering within the parent moves the text unchanged and keeps every path below it; adding beside the
    // generated node, and editing the ancestor itself, are fine.
    _ = try src.moveNode(wrap, .{ .ordinal = 0 }, 1);
    try expectShape(src.text(), "Root(H,Wrap(G))");
    _ = try src.insertChild(try refOf(&src, &.{ "Root", "Wrap" }), 1, .{ .plain = .{ .name = "N" } });
    try src.setProperty(try refOf(&src, &.{ "Root", "Wrap" }), .alpha, .{ .byte = 9 });
    // The marked node itself still refuses.
    try testing.expectError(error.Generated, src.removeNode(try refOf(&src, &.{ "Root", "Wrap", "G" })));
}

test "node names from component names" {
    const a = try Source.nameFromComponent(gpa, "Kit/ItemCell");
    defer gpa.free(a);
    try testing.expectEqualStrings("ItemCell", a);
    const b = try Source.nameFromComponent(gpa, "Kit/Sub/Item.Cell");
    defer gpa.free(b);
    try testing.expectEqualStrings("Item_Cell", b);
    const c = try Source.nameFromComponent(gpa, "Plain");
    defer gpa.free(c);
    try testing.expectEqualStrings("Plain", c);
    const d = try Source.nameFromComponent(gpa, "Kit/");
    defer gpa.free(d);
    try testing.expectEqualStrings("Instance", d);
}

test "tree edits are atomic under allocation failure" {
    try testing.checkAllAllocationFailures(gpa, treeSteps, .{});
}

fn treeSteps(a: Allocator) !void {
    var src = try Source.init(a, head ++ tree_body ++ tail);
    defer src.deinit();
    const ka = try refOf(&src, &.{ "Root", "A", "K" });
    _ = try src.insertChild(.{ .ordinal = 0 }, 1, .{ .plain = .{ .name = "N", .kind = .text } });
    _ = try src.duplicateNode(try refOf(&src, &.{ "Root", "A" }));
    _ = ka;
    _ = try src.moveNode(try refOf(&src, &.{ "Root", "C" }), try refOf(&src, &.{ "Root", "A" }), 1);
    try src.renameNode(try refOf(&src, &.{ "Root", "B" }), "BB");
    try src.removeNode(try refOf(&src, &.{ "Root", "A", "L" }));
}

// ---- state and transition edits ----

const states_doc =
    ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n" ++
    "    .{ .name = \"A\", .children = .{ .{ .name = \"K\" } } },\n" ++
    "    .{ .name = \"B\" },\n" ++
    "} },\n" ++
    ".states = .{\n" ++
    "    // looks\n" ++
    "    .look = .{\n" ++
    "        .on = .{ .{ \"A/K\", .alpha, 5 } }, // lit\n" ++
    "        .off = .{},\n" ++
    "    },\n" ++
    "},\n" ++
    ".transitions = .{ .look = .{ .default = .{ .duration_ms = 100 } } },\n" ++
    "}\n";

fn expectStates(text: []const u8, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const doc = try parseDoc(arena.allocator(), text);
    var out: std.ArrayList(u8) = .empty;
    const a = arena.allocator();
    for (doc.states, 0..) |c, ci| {
        try out.print(a, "{s}{s}:", .{ if (ci == 0) "" else " ", if (c.name.len == 0) "none" else c.name });
        for (c.states) |st| {
            try out.print(a, " {s}[", .{st.name});
            for (st.set, 0..) |p, i| try out.print(a, "{s}{s}.{s}", .{ if (i == 0) "" else ",", p.node, @tagName(p.prop) });
            try out.appendSlice(a, "]");
        }
        try out.appendSlice(a, ";");
    }
    try testing.expectEqualStrings(want, out.items);
}

fn expectTransition(text: []const u8, category: []const u8, state: ?[]const u8, want: ?schema.Transition) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const doc = try parseDoc(arena.allocator(), text);
    for (doc.transitions) |c| if (std.mem.eql(u8, c.category, if (std.mem.eql(u8, category, "none")) "" else category)) {
        if (state) |name| {
            for (c.states) |st| if (std.mem.eql(u8, st.name, name)) {
                try testing.expect(want != null);
                try testing.expect(schema.equal(want.?, st.transition));
                return;
            };
        } else {
            try testing.expect(want != null);
            try testing.expect(schema.equal(want.?, c.default));
            return;
        }
    };
    try testing.expect(want == null);
}

test "state operations edit .states in place, comments kept, every result parsed" {
    var src = try Source.init(gpa, states_doc);
    defer src.deinit();
    try src.addCategory("tab");
    try src.addState("tab", "one");
    try src.addState("tab", "two");
    try expectStates(src.text(), "look: on[A/K.alpha] off[]; tab: one[] two[];");
    try testing.expectError(error.DuplicateName, src.addState("tab", "one"));
    try testing.expectError(error.DuplicateName, src.addCategory("look"));
    try testing.expectError(error.CategoryNotFound, src.addState("nope", "x"));
    try testing.expectError(error.InvalidName, src.addState("tab", ""));
    // Patches: add, replace in place, remove.
    try src.setPatch("look", "off", "B", .alpha, .{ .byte = 9 });
    try src.setPatch("look", "off", "", .visible, .{ .boolean = false });
    try src.setPatch("look", "on", "A/K", .alpha, .{ .byte = 77 });
    try expectStates(src.text(), "look: on[A/K.alpha] off[B.alpha,.visible]; tab: one[] two[];");
    try testing.expect(std.mem.indexOf(u8, src.text(), "// looks") != null);
    try testing.expect(std.mem.indexOf(u8, src.text(), "// lit") != null);
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ \"A/K\", .alpha, 77 }") != null);
    try src.removePatch("look", "off", "B", .alpha);
    try src.removePatch("look", "off", "B", .alpha);
    try expectStates(src.text(), "look: on[A/K.alpha] off[.visible]; tab: one[] two[];");
    try testing.expectError(error.NodeNotFound, src.setPatch("look", "on", "Nope", .alpha, .{ .byte = 1 }));
    try testing.expectError(error.InvalidValue, src.setPatch("look", "on", "B", .alpha, .{ .boolean = true }));
    try testing.expectError(error.StateNotFound, src.setPatch("look", "nope", "B", .alpha, .{ .byte = 1 }));
    try testing.expectError(error.Unmappable, src.setPatch("look", "on", "B", .state, .{ .state = &.{} }));
    // Rename and delete.
    try src.renameState("tab", "two", "second");
    try src.renameCategory("tab", "pages");
    try src.deleteState("pages", "one");
    try expectStates(src.text(), "look: on[A/K.alpha] off[.visible]; pages: second[];");
    try src.deleteCategory("pages");
    try expectStates(src.text(), "look: on[A/K.alpha] off[.visible];");
    try testing.expectError(error.DuplicateName, src.renameState("look", "on", "off"));
    try testing.expectError(error.InvalidName, src.renameCategory("look", "none"));
    // A duplicate carries the patches, and the comment inside the copied text.
    const copy = try src.duplicateState("look", "on");
    defer gpa.free(copy);
    try testing.expectEqualStrings("on2", copy);
    try expectStates(src.text(), "look: on[A/K.alpha] off[.visible] on2[A/K.alpha];");
    try src.deleteCategory("look");
    // The comment above the category stays in the emptied record, which therefore stays too.
    try expectStates(src.text(), "");
    try testing.expect(std.mem.indexOf(u8, src.text(), "// looks") != null);
    try testing.expect(std.mem.indexOf(u8, src.text(), ".transitions") == null);
    // The uncategorized group is a category named none.
    try src.addCategory("none");
    try src.addState("none", "ready");
    try expectStates(src.text(), "none: ready[];");
}

test "transitions: set, replace, clear and prune, in category and state records" {
    var src = try Source.init(gpa, states_doc);
    defer src.deinit();
    const slow: schema.Transition = .{ .duration_ms = 250, .ease = .out_quad, .delay_ms = 20 };
    try src.setCategoryTransition("look", slow);
    try expectTransition(src.text(), "look", null, slow);
    try src.setStateTransition("look", "off", .{ .duration_ms = 0 });
    try expectTransition(src.text(), "look", "off", .{ .duration_ms = 0 });
    try src.setStateTransition("look", "on", .{ .duration_ms = 40, .ease = .in_out_sine });
    try expectTransition(src.text(), "look", "on", .{ .duration_ms = 40, .ease = .in_out_sine });
    try src.setStateTransition("look", "on", .{ .duration_ms = 50 });
    try expectTransition(src.text(), "look", "on", .{ .duration_ms = 50 });
    try testing.expectError(error.InvalidValue, src.setStateTransition("look", "on", .{ .duration_ms = -1 }));
    try testing.expectError(error.InvalidValue, src.setCategoryTransition("look", .{ .duration_ms = 5, .ease = .custom_curve }));
    try testing.expectError(error.StateNotFound, src.setStateTransition("look", "nope", slow));
    try testing.expectError(error.CategoryNotFound, src.setCategoryTransition("nope", slow));
    // The transitions follow a rename and a duplicate, and leave with a delete.
    try src.renameState("look", "on", "lit");
    try expectTransition(src.text(), "look", "lit", .{ .duration_ms = 50 });
    const copy = try src.duplicateState("look", "lit");
    defer gpa.free(copy);
    try expectTransition(src.text(), "look", copy, .{ .duration_ms = 50 });
    try src.renameCategory("look", "glow");
    try expectTransition(src.text(), "glow", null, slow);
    try src.deleteState("glow", "lit");
    try expectTransition(src.text(), "glow", "lit", null);
    // A transition that plays a clip, kept by a duplicate.
    try src.setStateTransition("glow", "off", .{ .clip = "pop" });
    try expectTransition(src.text(), "glow", "off", .{ .clip = "pop" });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".off = .{ .clip = \"pop\" }") != null);
    try testing.expectError(error.InvalidValue, src.setStateTransition("glow", "off", .{ .clip = "pop", .duration_ms = 5 }));
    const played = try src.duplicateState("glow", "off");
    defer gpa.free(played);
    try expectTransition(src.text(), "glow", played, .{ .clip = "pop" });
    try src.setStateTransition("glow", played, null);
    // Clearing everything removes the entries.
    try src.setStateTransition("glow", "off", null);
    try src.setStateTransition("glow", copy, null);
    try src.setCategoryTransition("glow", null);
    try testing.expect(std.mem.indexOf(u8, src.text(), ".transitions") == null);
    try src.setCategoryTransition("glow", .{ .duration_ms = 5 });
    try src.setCategoryTransition("glow", .{});
    try testing.expect(std.mem.indexOf(u8, src.text(), ".transitions") == null);
}

test "a state a selection or an exposure names is refused, not rewritten" {
    const text =
        ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .state = .{ .look = \"on\" }, .children = .{\n" ++
        "    .{ .name = \"A\", .state = .{ .none = \"idle\" } },\n" ++
        "} },\n" ++
        ".exposes = .{ .look = .{ \"A.state\", \"look\" } },\n" ++
        ".states = .{\n" ++
        "    .look = .{ .on = .{}, .off = .{} },\n" ++
        "    .none = .{ .idle = .{} },\n" ++
        "    .free = .{ .a = .{ .{ \"A\", .state, .{ .look = \"off\" } } } },\n" ++
        "},\n" ++
        "}\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    try testing.expectError(error.Referenced, src.renameState("look", "on", "lit"));
    try testing.expectError(error.Referenced, src.deleteState("look", "on"));
    try testing.expectError(error.Referenced, src.renameState("look", "off", "x"));
    try testing.expectError(error.Referenced, src.deleteState("none", "idle"));
    try testing.expectError(error.Referenced, src.renameCategory("look", "glow"));
    try testing.expectError(error.Referenced, src.deleteCategory("look"));
    try testing.expectError(error.Referenced, src.deleteCategory("none"));
    try testing.expectEqualStrings(text, src.text());
    // Nothing selects the category free, or its state.
    try src.renameState("free", "a", "b");
    try src.renameCategory("free", "open");
    try src.deleteCategory("open");
}

test "generated content refuses state edits" {
    const text =
        ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n" ++
        "    .{ .name = \"G\", .generated = true },\n" ++
        "    .{ .name = \"H\" },\n" ++
        "} },\n" ++
        ".states = .{ .look = .{ .on = .{ .{ \"G\", .alpha, 1 }, .{ \"H\", .alpha, 2 } }, .off = .{ .{ \"H\", .alpha, 3 } } } },\n" ++
        ".transitions = .{ .look = .{ .default = .{ .duration_ms = 100 } } },\n" ++
        "}\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    try testing.expectError(error.Generated, src.setPatch("look", "off", "G", .alpha, .{ .byte = 1 }));
    try testing.expectError(error.Generated, src.removePatch("look", "on", "G", .alpha));
    try testing.expectError(error.Generated, src.renameState("look", "on", "lit"));
    try testing.expectError(error.Generated, src.deleteState("look", "on"));
    try testing.expectError(error.Generated, src.duplicateState("look", "on"));
    try testing.expectError(error.Generated, src.renameCategory("look", "glow"));
    try testing.expectError(error.Generated, src.deleteCategory("look"));
    try testing.expectEqualStrings(text, src.text());
    // The rest stays editable: a state with no generated target, and a patch on a plain node of the mixed state.
    try src.renameState("look", "off", "dark");
    try src.setPatch("look", "on", "H", .alpha, .{ .byte = 4 });
    try src.setStateTransition("look", "on", .{ .duration_ms = 10 });
    // A generated root refuses everything.
    var gen = try Source.init(gpa, ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .generated = true }, .states = .{ .look = .{ .on = .{} } } }\n");
    defer gen.deinit();
    try testing.expectError(error.Generated, gen.addCategory("x"));
    try testing.expectError(error.Generated, gen.addState("look", "x"));
    try testing.expectError(error.Generated, gen.setCategoryTransition("look", .{ .duration_ms = 5 }));
}

test "state edits keep a CRLF file pure CRLF" {
    const crlf = try std.mem.replaceOwned(u8, gpa, states_doc, "\n", "\r\n");
    defer gpa.free(crlf);
    var src = try Source.init(gpa, crlf);
    defer src.deinit();
    try src.addCategory("tab");
    try src.addState("tab", "one");
    try src.setPatch("tab", "one", "B", .alpha, .{ .byte = 1 });
    try src.setPatch("look", "off", "B", .alpha, .{ .byte = 2 });
    try src.setPatch("look", "off", "A", .alpha, .{ .byte = 3 });
    try src.setStateTransition("tab", "one", .{ .duration_ms = 30 });
    try src.setCategoryTransition("tab", .{ .duration_ms = 90, .ease = .in_quad });
    const copy = try src.duplicateState("look", "on");
    defer gpa.free(copy);
    try src.removePatch("look", "off", "B", .alpha);
    try src.renameState("look", "off", "dark");
    try src.deleteState("look", "on");
    try expectPureCrlf(src.text());
}

test "state edits are atomic under allocation failure" {
    try testing.checkAllAllocationFailures(gpa, stateSteps, .{});
}

fn stateSteps(a: Allocator) !void {
    var src = try Source.init(a, states_doc);
    defer src.deinit();
    try src.addCategory("tab");
    try src.addState("tab", "one");
    try src.setPatch("tab", "one", "B", .alpha, .{ .byte = 1 });
    try src.setPatch("look", "off", "B", .alpha, .{ .byte = 2 });
    try src.setStateTransition("tab", "one", .{ .duration_ms = 30, .ease = .in_quad });
    try src.setCategoryTransition("look", .{ .duration_ms = 90, .delay_ms = 5 });
    const copy = try src.duplicateState("look", "on");
    defer a.free(copy);
    try src.removePatch("look", "on", "A/K", .alpha);
    try src.renameState("look", "off", "dark");
    try src.renameCategory("tab", "pages");
    try src.deleteState("look", "on2");
    try src.deleteCategory("pages");
}

test "a patch addresses a mounted child by its mount/name key, and an escaped property key is one patch" {
    const text = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n" ++
        "    .{ .name = \"I\", .instance = \"C\", .children = .{\n" ++
        "        .{ .name = \"Icon\", .mount = \"Left\" },\n" ++
        "        .{ .name = \"Icon\", .mount = \"Right\" },\n" ++
        "        .{ .name = \"Deep\", .mount = \"Slot/Inner\" },\n" ++
        "    } },\n} }, .states = .{ .none = .{ .on = .{ .{ \"I/Left/Icon\", .@\"alpha\", 5 } } } } }\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    // The mount is part of the key: no split at its slash.
    try src.setPatch("none", "on", "I/Right/Icon", .alpha, .{ .byte = 9 });
    try src.setPatch("none", "on", "I/Slot/Inner/Deep", .alpha, .{ .byte = 8 });
    try src.setPatch("none", "on", "I/Left/Icon", .alpha, .{ .byte = 7 });
    // A mounted child is reached only through its mount path, as the baker resolves it: never by its plain name.
    try testing.expectError(error.NodeNotFound, src.setPatch("none", "on", "I/Deep", .visible, .{ .boolean = false }));
    try testing.expectError(error.NodeNotFound, src.setPatch("none", "on", "I/Icon", .alpha, .{ .byte = 1 }));
    try testing.expectError(error.NodeNotFound, src.setPatch("none", "on", "I/Nope/Icon", .alpha, .{ .byte = 1 }));
    // The escaped `.@"alpha"` is found: replaced in place, not duplicated, and removed.
    try testing.expect(std.mem.indexOf(u8, src.text(), "\"I/Left/Icon\", .@\"alpha\", 7 }") != null);
    try testing.expect(std.mem.indexOf(u8, src.text(), "\"I/Left/Icon\", .@\"alpha\", 5") == null);
    try src.removePatch("none", "on", "I/Left/Icon", .alpha);
    try testing.expect(std.mem.indexOf(u8, src.text(), "\"I/Left/Icon\"") == null);
}

test "an instance's own state selection does not name this document's states" {
    const text = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .children = .{\n" ++
        "    .{ .name = \"I\", .instance = \"C\", .state = .{ .look = \"on\" }, .overrides = .{ .state = .{ .look = \"on\" } } },\n" ++
        "} }, .states = .{ .look = .{ .on = .{}, .off = .{} } } }\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    // `look` of the instance is the component's category, not this one.
    try src.renameState("look", "on", "lit");
    try src.deleteState("look", "off");
    try src.renameCategory("look", "view");
    try testing.expect(std.mem.indexOf(u8, src.text(), ".view = .{") != null);
    try testing.expect(std.mem.indexOf(u8, src.text(), ".state = .{ .look = \"on\" }") != null);
}

test "a root instance's own state selection names this document's states" {
    const text = ".{ .kind = .screen, .name = \"S\", .root = .{ .name = \"Root\", .instance = \"C\", .state = .{ .own = \"a\" } },\n" ++
        ".states = .{ .own = .{ .a = .{}, .b = .{} } } }\n";
    var src = try Source.init(gpa, text);
    defer src.deinit();
    try testing.expectError(error.Referenced, src.renameState("own", "a", "c"));
    try testing.expectError(error.Referenced, src.deleteState("own", "a"));
    try testing.expectError(error.Referenced, src.renameCategory("own", "mine"));
    // The state nothing selects stays editable.
    try src.renameState("own", "b", "c");
}

test "authoredString reads the text a string property is written as, assetRoot the document's root" {
    const text =
        \\.{
        \\    .kind = .screen,
        \\    .name = "S",
        \\    .asset_root = "../Kit",
        \\    .root = .{ .name = "S", .size = .{ .w = 100, .h = 100 }, .children = .{
        \\        .{ .name = "Tinted", .size = .{ .w = 10, .h = 10 }, .sprite = .{ .tex = "a.png", .tint = "gold" } },
        \\        .{ .name = "Plain", .size = .{ .w = 10, .h = 10 }, .sprite = .{ .tex = "a.png" } },
        \\        .{ .name = "Bare", .size = .{ .w = 10, .h = 10 } },
        \\    } },
        \\}
    ;
    var src = try Source.init(gpa, text);
    defer src.deinit();
    const asset_root = (try src.assetRoot()).?;
    defer gpa.free(asset_root);
    try testing.expectEqualStrings("../Kit", asset_root);
    const ref = src.findNode(&.{ "S", "Tinted" }).?;
    const tint = (try src.authoredString(ref, .tint)).?;
    defer gpa.free(tint);
    try testing.expectEqualStrings("gold", tint);
    const tex = (try src.authoredString(ref, .tex)).?;
    defer gpa.free(tex);
    try testing.expectEqualStrings("a.png", tex);
    try testing.expect((try src.authoredString(src.findNode(&.{ "S", "Plain" }).?, .tint)) == null);
    try testing.expectError(error.Unmappable, src.authoredString(src.findNode(&.{ "S", "Bare" }).?, .tint));
}

test "a plain ZON document: field edits on scene objects keep the layout, and a splice only has to parse" {
    const scene =
        \\.{
        \\    .root = .{
        \\        .name = "Gate",
        \\        // the keep
        \\        .children = .{
        \\            .{ .name = "Keep", .instance = "props/keep.scene.zon", .position = .{ 1, 0, 0 } },
        \\            .{ .name = "Glow", .light = .{ .range = 6 } },
        \\        },
        \\    },
        \\}
        \\
    ;
    try std.testing.expectError(error.ParseZon, zon_edit.Source.init(std.testing.allocator, scene));
    var src = try zon_edit.Source.initChecked(std.testing.allocator, scene, .zon);
    defer src.deinit();
    try src.setField(.{ .ordinal = 1 }, &.{"position"}, ".{ 2, 0, 0 }");
    try src.setField(.{ .ordinal = 1 }, &.{"rotation"}, ".{ 0, 90, 0 }");
    try src.setField(.{ .ordinal = 2 }, &.{ "light", "range" }, "8.5");
    try src.removeField(.{ .ordinal = 2 }, &.{ "light", "range" });
    try src.setField(.{ .ordinal = 2 }, &.{ "light", "intensity" }, "2");
    try std.testing.expectError(error.ParseZon, src.setField(.{ .ordinal = 2 }, &.{ "light", "range" }, "8.5 }"));
    try std.testing.expect(src.message != null);
    try std.testing.expectEqualStrings(
        \\.{
        \\    .root = .{
        \\        .name = "Gate",
        \\        // the keep
        \\        .children = .{
        \\            .{ .name = "Keep", .instance = "props/keep.scene.zon", .position = .{ 2, 0, 0 }, .rotation = .{ 0, 90, 0 } },
        \\            .{ .name = "Glow", .light = .{ .intensity = 2 } },
        \\        },
        \\    },
        \\}
        \\
    , src.text());
}

const clip_doc =
    \\.{
    \\    .name = "Pop",
    \\    .kind = .screen,
    \\    .root = .{ .name = "Root", .children = .{ .{ .name = "Box", .size = .{ .w = 10, .h = 10 } } } },
    \\    .events = .{"land"},
    \\    .clips = .{
    \\        .open = .{
    \\            .length = 2,
    \\            .marks = .{ .land = 0.5, .after = .{ "land", 0.25 } },
    \\            .tracks = .{
    \\                // the drop
    \\                .{ "Box", .offset_y, .{ .{ .dur = 0.5, .from = -40, .to = 0, .ease = .in_quad }, .{ .at = "land", .dur = 0.3, .to = 8 } } },
    \\                .{ "Box", .rotation, .{.{ .at = 1, .dur = 0.5, .wobble = .{ .amount = 4, .hz = 6 } }} },
    \\            },
    \\            .keys = .{.{ .at = "land", .event = "land" }},
    \\        },
    \\    },
    \\}
;

fn clipOf(a: Allocator, text: []const u8) !schema.Clip {
    const doc = try parseDoc(a, text);
    return doc.clips[0];
}

test "clip edits: move, trim, fields, add, remove, marks; comments kept, every result parsed" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var src = try Source.init(gpa, clip_doc);
    defer src.deinit();
    // A move keeps the mark and changes the offset; a block back at 0 loses `.at`.
    try src.setClipTime("open", .{ .block = .{ .track = 0, .block = 1 } }, .{ .mark = "land", .offset = 0.1 }, .{ .seconds = 0.4 });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ .at = .{ \"land\", 0.1 }, .dur = 0.4, .to = 8 }") != null);
    try src.setClipTime("open", .{ .block = .{ .track = 1, .block = 0 } }, .{}, .{ .seconds = 0.5 });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ .dur = 0.5, .wobble") != null);
    try src.setClipTime("open", .{ .block = .{ .track = 1, .block = 0 } }, .{ .offset = 1.25 }, .keep);
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ .dur = 0.5, .wobble = .{ .amount = 4, .hz = 6 }, .at = 1.25 }") != null);
    // A key moves; a step block has no duration.
    try src.setClipTime("open", .{ .key = 0 }, .{ .mark = "after" }, .keep);
    try testing.expectEqualStrings("after", (try clipOf(a, src.text())).keys[0].at.mark);
    // Fields: ease replaced in place, from removed, a shape field set.
    try src.setClipBlockField("open", 0, 0, &.{"ease"}, ".out_back");
    try src.setClipBlockField("open", 0, 0, &.{"from"}, null);
    try src.setClipBlockField("open", 1, 0, &.{ "wobble", "amount" }, "9");
    var c = try clipOf(a, src.text());
    try testing.expectEqual(.out_back, c.tracks[0].blocks[0].shape.tween.ease);
    try testing.expect(c.tracks[0].blocks[0].shape.tween.from == null);
    try testing.expectEqual(@as(f32, 9), c.tracks[1].blocks[0].shape.wobble.amount.number);
    // Add a block and a track; remove them again, the track with its last block.
    const at = try src.insertClipBlock("open", 0, .{ .at = .{ .offset = 1.5 }, .dur = 0.25, .shape = .{ .tween = .{ .from = .{ .number = 8 }, .to = .{ .number = 0 }, .ease = .out_quad } } });
    try testing.expectEqual(@as(u32, 2), at);
    const t = try src.addClipTrack("open", "Box", "alpha", .{ .at = .{ .mark = "land" }, .shape = .{ .tween = .{ .to = .{ .number = 128 } } } });
    try testing.expectEqual(@as(u32, 2), t);
    c = try clipOf(a, src.text());
    try testing.expectEqual(@as(usize, 3), c.tracks.len);
    try testing.expectEqual(schema.ClipTarget.alpha, c.tracks[2].target);
    try testing.expectEqualStrings("land", c.tracks[2].blocks[0].at.mark);
    // A material parameter's track is spelled `.@"material.NAME"`, as the reader takes it.
    _ = try src.addClipTrack("open", "Box", "material.width", .{ .dur = 0.5, .shape = .{ .tween = .{ .to = .{ .number = 1 } } } });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ \"Box\", .@\"material.width\", .{ .{ .dur = 0.5, .to = 1 } } }") != null);
    c = try clipOf(a, src.text());
    try testing.expectEqual(schema.ClipTarget.material, c.tracks[3].target);
    try testing.expectEqualStrings("width", c.tracks[3].param);
    try src.removeClipItem("open", .{ .block = .{ .track = 3, .block = 0 } });
    try testing.expectEqual(@as(f32, 1.5), c.tracks[0].blocks[2].at.offset);
    // A whole block written again keeps its place in the list.
    try src.replaceClipBlock("open", 0, 2, .{ .at = .{ .offset = 1.25 }, .dur = 0.5, .shape = .{ .tween = .{ .to = .{ .number = 3 }, .ease = .in_out_sine } } });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".{ .at = 1.25, .dur = 0.5, .to = 3, .ease = .in_out_sine }") != null);
    try src.removeClipItem("open", .{ .block = .{ .track = 2, .block = 0 } });
    try src.removeClipItem("open", .{ .block = .{ .track = 0, .block = 2 } });
    c = try clipOf(a, src.text());
    try testing.expectEqual(@as(usize, 2), c.tracks.len);
    try testing.expectEqual(@as(usize, 2), c.tracks[0].blocks.len);
    // Marks and the clip's own fields.
    try src.setClipMark("open", "land", .{ .offset = 0.75 });
    try src.setClipField("open", "length", "3");
    try src.setClipField("open", "loop", "true");
    c = try clipOf(a, src.text());
    try testing.expectEqual(@as(f32, 0.75), c.marks[0].at.offset);
    try testing.expectEqual(@as(f32, 3), c.length);
    try testing.expect(c.loop);
    // The key list goes when its last key does.
    try src.removeClipItem("open", .{ .key = 0 });
    try testing.expect(std.mem.indexOf(u8, src.text(), ".keys") == null);
    try testing.expect(std.mem.indexOf(u8, src.text(), "// the drop") != null);
    // Refusals leave the text as it was.
    const before = try gpa.dupe(u8, src.text());
    defer gpa.free(before);
    try testing.expectError(error.NodeNotFound, src.setClipTime("nope", .{ .key = 0 }, .{}, .keep));
    try testing.expectError(error.BadIndex, src.setClipTime("open", .{ .block = .{ .track = 0, .block = 9 } }, .{}, .keep));
    try testing.expectError(error.NodeNotFound, src.setClipMark("open", "nope", .{}));
    try testing.expectError(error.InvalidValue, src.setClipTime("open", .{ .block = .{ .track = 0, .block = 0 } }, .{}, .{ .seconds = -1 }));
    try testing.expectError(error.ParseZon, src.setClipBlockField("open", 0, 0, &.{"ease"}, ".not_an_ease"));
    try testing.expectEqualStrings(before, src.text());
}
