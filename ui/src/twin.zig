//! Compare the incremental path against a fresh layout and display list after the same writes.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const text = @import("gk_ui_text_api");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const draw = @import("draw.zig");

pub const rects_op = 43;
pub const mask_op = 44;
pub const add_item_op = 47;
pub const operation_count = add_item_op + 3;

pub const Twin = struct {
    incremental: tree.Tree,
    reference: tree.Tree,
    cache: emit.Cache,
    full_cache: emit.Cache,
    other: emit.Cache,
    view: tree.Tree.View,
    last_node: tree.Id = 0,
    last_operation: u8 = 0,
    steps: usize = 0,
    batch: usize = 1,
    applied: [operation_count]usize = @splat(0),
    runtime_texture_swaps: [2]usize = @splat(0),
    size_modes: SizeModes = .{},
    alternate_style: ?[]const u8 = null,
    has_components: bool,
    /// The rect lists `rects_op` gives the first nodes: one stable buffer per node index, borrowed by both trees until
    /// that node's next list.
    rect_items: [rect_nodes][8]draw.RectFill = undefined,

    const rect_nodes = 32;

    const runtime_textures = [_]struct { name: []const u8, size: [2]u32, region: ?[4]u32 }{
        .{ .name = "twin.runtime-a", .size = .{ 34, 28 }, .region = null },
        .{ .name = "twin.runtime-b", .size = .{ 73, 57 }, .region = .{ 1, 2, 64, 48 } },
    };

    const SizeModes = struct {
        parent_positive: bool = false,
        parent_negative: bool = false,
        fit_positive: bool = false,
        texture_percent: bool = false,
        texture_aspect: bool = false,
    };

    pub fn init(a: std.mem.Allocator, model: uib.Model, name: []const u8, engine: ?text.Engine, pixels: [2]f32) !Twin {
        var incremental = try tree.Tree.init(a, model, name, engine);
        errdefer incremental.deinit();
        var reference = try tree.Tree.init(a, model, name, engine);
        errdefer reference.deinit();
        for (runtime_textures) |texture| {
            _ = try incremental.registerTexture(texture.name, texture.size[0], texture.size[1], texture.region);
            _ = try reference.registerTexture(texture.name, texture.size[0], texture.size[1], texture.region);
        }
        const has_components = for (model.documents) |doc| {
            if (doc.kind == .component) break true;
        } else false;
        return .{
            .has_components = has_components,
            .incremental = incremental,
            .reference = reference,
            .cache = .init(a),
            .full_cache = .init(a),
            .other = .init(a),
            .view = layout.defaultView(&incremental, pixels),
        };
    }

    pub fn deinit(twin: *Twin) void {
        twin.incremental.deinit();
        twin.reference.deinit();
        twin.cache.deinit();
        twin.full_cache.deinit();
        twin.other.deinit();
    }

    pub fn check(twin: *Twin) !void {
        _ = try layout.ensure(&twin.incremental, twin.view);
        // The reference draws the same text effects at the same clock, from the same start times.
        const reference = &twin.reference;
        reference.text_fx = twin.incremental.text_fx;
        reference.fx_clock = twin.incremental.fx_clock;
        reference.fx_start_at = twin.incremental.fx_start_at;
        reference.fx_reduced_motion = twin.incremental.fx_reduced_motion;
        const same_nodes = twin.incremental.nodes.len == reference.nodes.len;
        for (reference.nodes, 0..) |*node, i| {
            reference.invalidateText(node);
            if (same_nodes) {
                node.fx_started = twin.incremental.nodes[i].fx_started;
                node.fx_start = twin.incremental.nodes[i].fx_start;
            }
        }
        try layout.full(&twin.reference, twin.view);
        const actual = try twin.cache.get(&twin.incremental);
        const expected = try twin.full_cache.get(&twin.reference);
        if (twin.incremental.nodes.len != twin.reference.nodes.len) return error.NodeCountMismatch;
        for (twin.incremental.nodes, twin.reference.nodes, 0..) |a, b, i| {
            if (a.generation != b.generation or a.item_root != b.item_root or
                a.first != b.first or a.last != b.last or a.next != b.next or a.prev != b.prev or a.parent != b.parent)
                return error.TopologyMismatch;
            if (i >= twin.incremental.static_count and a.item_root == null) continue;
            const index: tree.Index = @intCast(i);
            const actual_range = emit.commandNode(&twin.incremental, index);
            const expected_range = emit.commandNode(&twin.reference, index);
            if (actual_range.cmd_begin != expected_range.cmd_begin or actual_range.cmd_self_end != expected_range.cmd_self_end or
                actual_range.cmd_end != expected_range.cmd_end)
            {
                twin.last_node = twin.incremental.publicId(index);
                return error.CommandRangeMismatch;
            }
            if (!effectivelyVisible(&twin.reference, index)) continue;
            if (!sameRect(a.rect, b.rect)) {
                twin.last_node = twin.incremental.publicId(index);
                std.debug.print("rect for {s}: {any} != {any}\n", .{ a.p.name, a.rect, b.rect });
                return error.LayoutMismatch;
            }
        }
        if (actual.list.mask_table.len != expected.list.mask_table.len) return error.MaskCountMismatch;
        for (actual.list.mask_table, expected.list.mask_table, 0..) |a, b, i| {
            if (!sameMask(a, b)) {
                std.debug.print("mask {d}: {any} != {any}\n", .{ i, a, b });
                return error.MaskMismatch;
            }
        }
        if (actual.list.commands.len != expected.list.commands.len) return error.CommandCountMismatch;
        for (actual.list.commands, expected.list.commands, 0..) |a, b, i| {
            if (!sameCommand(a, b)) {
                std.debug.print("command {d}: {any} != {any}\n", .{ i, a, b });
                return error.CommandMismatch;
            }
        }
    }

    pub fn step(twin: *Twin, random: std.Random) !void {
        const index = random.uintLessThan(tree.Index, @intCast(twin.incremental.nodes.len));
        const id = if (index < twin.incremental.static_count or twin.incremental.nodes[index].item_root != null)
            twin.incremental.publicId(index)
        else
            0;
        const op = random.uintLessThan(u8, if (twin.has_components) operation_count else add_item_op);
        // View changes rebuild the incremental side, so leave long runs between them.
        if (op >= 23 and op <= 25 and twin.steps % 127 != 0) {
            try twin.apply(id, random.uintLessThan(u8, 23), random);
        } else try twin.apply(id, op, random);
    }

    pub fn apply(twin: *Twin, id: tree.Id, op: u8, random: std.Random) !void {
        twin.last_node = id;
        twin.last_operation = op;
        twin.steps += 1;
        const n = (twin.incremental.readNode(id) orelse return error.UnknownNode).*;
        const revision = twin.incremental.revision;
        const val: f32 = @floatFromInt(random.intRangeAtMost(i16, -10, 150));
        switch (op) {
            0 => try twin.write(id, .x, val / 3),
            1 => try twin.write(id, .y, val / 3),
            2 => try twin.write(id, .alpha, random.int(u8)),
            3 => if (id != 0) try twin.write(id, .visible, !n.p.visible),
            4 => try twin.write(id, .ignore_layout, !n.p.ignore_layout),
            5 => try twin.write(id, .clip, !n.p.clip),
            6 => try twin.write(id, .anchor, random.enumValue(schema.Anchor)),
            7 => try twin.write(id, .pivot, .{ random.float(f32), random.float(f32) }),
            8 => try twin.write(id, .padding, .{ @abs(val / 20), @abs(val / 30) }),
            9, 10 => {
                const modes = if (op == 9) n.p.size.h else n.p.size.w;
                const mode: schema.AxisSize = switch (random.uintLessThan(u8, 9)) {
                    0 => .{ .px = @abs(val) },
                    1 => .{ .percent = @abs(val) },
                    2 => .{ .fill_weight = @abs(val) + 1 },
                    3 => .{ .fit = val },
                    4 => if (modes != .aspect and modes != .texture_aspect) .{ .aspect = @abs(val) / 80 } else .fill,
                    5 => .{ .parent = if (random.boolean()) @abs(val) else -@abs(val) },
                    6 => .{ .texture = @abs(val) },
                    7 => if (n.texture != null and modes != .aspect and modes != .texture_aspect) .{ .texture_aspect = @abs(val) / 80 } else .fill,
                    else => .fill,
                };
                if (op == 9) try twin.write(id, .w, mode) else try twin.write(id, .h, mode);
                if (revision != twin.incremental.revision) switch (mode) {
                    .parent => |offset| {
                        if (offset > 0) twin.size_modes.parent_positive = true;
                        if (offset < 0) twin.size_modes.parent_negative = true;
                    },
                    .fit => |offset| if (offset > 0) {
                        twin.size_modes.fit_positive = true;
                    },
                    .texture => twin.size_modes.texture_percent = true,
                    .texture_aspect => twin.size_modes.texture_aspect = true,
                    else => {},
                };
            },
            11 => try twin.write(id, .min_w, @min(@abs(val), n.p.max.w orelse 1000)),
            12 => try twin.write(id, .max_h, @max(@abs(val), n.p.min.h orelse 0)),
            13 => if (schema.property(n.p, .tint) != null) try twin.write(id, .tint, if (random.boolean()) "#FFFFFF" else "#5F3B70"),
            14, 15, 16, 17 => if (n.p.text != null) {
                const texts = [_][]const u8{ "", "10,337", "1,921,110", "first line\nwords wrap here", "one" };
                try twin.write(id, .text, .{ .literal = texts[random.uintLessThan(usize, texts.len)] });
            },
            18 => if (n.p.text != null) try twin.write(id, .halign, random.enumValue(text.HAlign)),
            19 => if (n.p.text != null) try twin.write(id, .wrap, random.enumValue(text.Wrap)),
            20 => if (n.p.text != null) try twin.write(id, .max_lines, random.uintLessThan(u32, 4)),
            21 => {
                const stack: schema.Stack = .{ .gap = val / 10, .align_main = random.enumValue(schema.Align), .align_cross = @fromBackingInt(@intCast(random.uintLessThan(u8, 4))) };
                try twin.write(id, .layout, switch (random.uintLessThan(u8, 3)) {
                    0 => .free,
                    1 => .{ .row = stack },
                    else => .{ .column = stack },
                });
            },
            22 => {
                const paint: tree.PaintTransform = if (random.boolean()) .{} else .{ .sx = 0.6, .sy = 1.3, .dx = val / 3, .dy = val / 5 };
                try twin.incremental.setPaintTransform(id, paint);
                try twin.reference.setPaintTransform(id, paint);
            },
            23 => twin.view.rtl = !twin.view.rtl,
            24 => twin.view.zoom = if (twin.view.zoom == 1) 8.0 / 3.0 else 1,
            25 => twin.view.safe = if (twin.view.safe[0] == 0) .{ 7, 11, 3, 19 } else .{ 0, 0, 0, 0 },
            26 => if (n.state_doc) |doc| {
                const groups = twin.incremental.model.documents[doc].states;
                if (groups.len != 0) {
                    const category = groups[random.uintLessThan(usize, groups.len)];
                    if (category.states.len != 0) {
                        const selection = category.states[random.uintLessThan(usize, category.states.len)];
                        twin.incremental.setState(id, category.name, selection.name) catch |e| {
                            twin.reference.setState(id, category.name, selection.name) catch |other| {
                                if (e != other) return error.StateMismatch;
                                if (twin.steps % @max(1, twin.batch) == 0) try twin.check();
                                return;
                            };
                            return error.StateMismatch;
                        };
                        try twin.reference.setState(id, category.name, selection.name);
                    }
                }
            },
            27 => {
                _ = try layout.ensure(&twin.incremental, twin.view);
                _ = try twin.other.get(&twin.incremental);
            },
            28 => if (twin.incremental.textureSource(&n)) |source| {
                const region: ?[4]u32 = if (n.p.nine != null or random.boolean()) null else .{ 0, 0, @max(1, source[2] / 2), @max(1, source[3] / 2) };
                try twin.write(id, .region, region);
            },
            29 => if (n.p.text != null) try twin.write(id, .line_height, 0.5 + @abs(val) / 80),
            30 => try twin.write(id, .x_percent, if (random.boolean()) val else null),
            31 => try twin.write(id, .y_percent, if (random.boolean()) val else null),
            32 => if (n.p.sprite != null or n.p.nine != null) {
                const textures = twin.incremental.model.textures;
                const index = random.uintLessThan(usize, textures.len + runtime_textures.len);
                const name, const width, const height = if (index < textures.len) blk: {
                    const asset = textures[index];
                    break :blk .{ asset.path, asset.width, asset.height };
                } else blk: {
                    const asset = runtime_textures[index - textures.len];
                    const extent = asset.region orelse [4]u32{ 0, 0, asset.size[0], asset.size[1] };
                    break :blk .{ asset.name, extent[2], extent[3] };
                };
                const region = schema.property(n.p, .region).?.region;
                const border = if (n.p.nine) |nine| nine.border else 0;
                if (schema.textureIssue(width, height, region, border, n.p.tile != null) == null) {
                    try twin.write(id, .tex, name);
                    if (n.texture) |previous| {
                        if (previous >= textures.len and index >= textures.len and previous != index)
                            twin.runtime_texture_swaps[@intFromBool(region != null)] += 1;
                    }
                }
            },
            33 => if (n.p.nine != null) {
                const extent = if (twin.incremental.textureSource(&n)) |source| @min(source[2], source[3]) else 0;
                try twin.write(id, .border, @min(@abs(val), @as(f32, @floatFromInt(extent)) / 2));
            },
            34 => if (n.p.nine != null) try twin.write(id, .border_scale, @abs(val) / 25),
            35 => if (n.p.text) |style| {
                const original = twin.incremental.model.nodes[n.base_record].local.text.?.style;
                const next = if (schema.eql(style.style, original)) twin.alternate_style else original;
                if (next) |name| try twin.write(id, .style, name);
            },
            36 => if (n.p.text != null) try twin.write(id, .valign, random.enumValue(schema.VAlign)),
            37 => try twin.write(id, .min_h, @min(@abs(val), n.p.max.h orelse 1000)),
            38 => try twin.write(id, .max_w, @max(@abs(val), n.p.min.w orelse 0)),
            39 => if (n.p.text != null) try twin.write(id, .text, .{ .key = if (random.boolean()) "twin.short" else "twin.long" }),
            40 => {
                const translated = twin.incremental.localize == null;
                const locale: ?tree.Localize = if (translated) .{ .ptr = twin, .lookup = translate } else null;
                twin.incremental.setLocale(if (translated) "en" else "", locale);
                twin.reference.setLocale(if (translated) "en" else "", locale);
            },
            41 => {
                const offset: [2]f32 = .{ val / 3, val / 5 };
                try twin.incremental.setPositionOffset(id, offset);
                try twin.reference.setPositionOffset(id, offset);
            },
            42 => try twin.write(id, .rotation, if (random.boolean()) 0 else val - 65),
            rects_op => {
                const index: u32 = @truncate(id);
                if (index < rect_nodes) {
                    const items = &twin.rect_items[index];
                    const len = if (random.uintLessThan(u8, 4) == 0) 0 else random.uintLessThan(usize, items.len + 1);
                    for (items[0..len]) |*item| {
                        // Some items are cut to the node, empty or not finite, so the drawn count differs from the length.
                        const nan = random.uintLessThan(u8, 40) == 0;
                        item.* = .{
                            .rect = .{
                                .x = if (nan) std.math.nan(f32) else @as(f32, @floatFromInt(random.intRangeAtMost(i16, -20, 120))) / 3,
                                .y = @as(f32, @floatFromInt(random.intRangeAtMost(i16, -20, 120))) / 3,
                                .w = @as(f32, @floatFromInt(random.intRangeAtMost(i16, -5, 80))) / 2,
                                .h = @as(f32, @floatFromInt(random.intRangeAtMost(i16, -5, 80))) / 2,
                            },
                            .tint = .{ .r = random.int(u8), .g = random.int(u8), .b = random.int(u8), .a = random.int(u8) },
                        };
                    }
                    try twin.incremental.setRects(id, items[0..len]);
                    try twin.reference.setRects(id, items[0..len]);
                }
            },
            mask_op => try twin.writeMask(id, .mask, !n.p.mask),
            mask_op + 1 => try twin.writeMask(id, .mask_invert, !n.p.mask_invert),
            mask_op + 2 => try twin.writeMask(id, .mask_show_graphic, !n.p.mask_show_graphic),
            add_item_op => {
                const docs = twin.incremental.model.documents;
                const start = random.uintLessThan(usize, docs.len);
                for (0..docs.len) |offset| {
                    const candidate = docs[(start + offset) % docs.len];
                    if (candidate.kind != .component) continue;
                    _ = twin.addItem(id, candidate.name) catch |err| switch (err) {
                        error.ExpansionLimit => {},
                        else => return err,
                    };
                    break;
                }
            },
            add_item_op + 1 => if (n.item_root) |root| try twin.removeItem(twin.incremental.publicId(root)),
            add_item_op + 2 => if (n.item_root) |root| {
                const parent = twin.incremental.nodes[root].parent.?;
                var before = twin.incremental.nodes[parent].first;
                while (before) |index| : (before = twin.incremental.nodes[index].next) {
                    if (index != root and random.boolean()) break;
                }
                try twin.moveItem(twin.incremental.publicId(root), if (before) |index| twin.incremental.publicId(index) else null);
            },
            else => unreachable,
        }
        if (twin.steps % @max(1, twin.batch) == 0) try twin.check();
        if (revision != twin.incremental.revision or (op >= 23 and op <= 25) or op == 27)
            twin.applied[op] += 1;
    }

    pub fn addItem(twin: *Twin, parent: tree.Id, name: []const u8) !tree.Id {
        const id = twin.incremental.addItem(parent, name) catch |err| {
            if (err != error.ExpansionLimit) return err;
            if (twin.reference.addItem(parent, name)) |_| {
                return error.TopologyMismatch;
            } else |other_err| {
                if (other_err != err) return other_err;
            }
            return err;
        };
        if (try twin.reference.addItem(parent, name) != id) return error.TopologyMismatch;
        return id;
    }

    pub fn removeItem(twin: *Twin, item: tree.Id) !void {
        try twin.incremental.removeItem(item);
        try twin.reference.removeItem(item);
    }

    pub fn moveItem(twin: *Twin, item: tree.Id, before: ?tree.Id) !void {
        try twin.incremental.moveItem(item, before);
        try twin.reference.moveItem(item, before);
    }

    pub fn moveNode(twin: *Twin, node: tree.Id, before: ?tree.Id) !void {
        try twin.incremental.moveNode(node, before);
        try twin.reference.moveNode(node, before);
    }

    fn translate(_: *anyopaque, key: []const u8) []const u8 {
        if (schema.eql(key, "twin.short")) return "short";
        if (schema.eql(key, "twin.long")) return "a longer translated string";
        return key;
    }

    /// A mask write can be refused for nesting too deep; both trees must agree.
    fn writeMask(twin: *Twin, id: tree.Id, comptime prop: schema.Property, value: bool) !void {
        twin.incremental.set(id, prop, value) catch |e| {
            twin.reference.set(id, prop, value) catch |other| {
                if (e != other) return error.MaskMismatch;
                return;
            };
            return error.MaskMismatch;
        };
        try twin.reference.set(id, prop, value);
    }

    fn write(twin: *Twin, id: tree.Id, comptime prop: schema.Property, value: @FieldType(schema.Value, @tagName(schema.propertyType(prop)))) !void {
        try twin.incremental.set(id, prop, value);
        try twin.reference.set(id, prop, value);
    }
};

fn effectivelyVisible(t: *const tree.Tree, id: tree.Index) bool {
    var current: ?tree.Index = id;
    while (current) |i| : (current = t.nodes[i].parent) {
        if (!t.nodes[i].p.visible) return false;
    }
    return true;
}

fn sameRect(a: draw.Rect, b: draw.Rect) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

/// The CPU path emits in device space, so the affine is already composed with any slot pose.
fn sameMask(a: draw.MaskEntry, b: draw.MaskEntry) bool {
    return a.texture == b.texture and std.mem.eql(u8, std.mem.asBytes(&a.edges), std.mem.asBytes(&b.edges)) and
        std.mem.eql(u8, std.mem.asBytes(&a.texels), std.mem.asBytes(&b.texels)) and schema.equal(a.affine, b.affine) and
        a.alpha == b.alpha and a.invert == b.invert and a.slot == b.slot;
}

fn sameRects(a: *const draw.Rects, b: *const draw.Rects) bool {
    if (a.items.len != b.items.len) return false;
    for (0..a.items.len) |i| {
        const x = a.solid(i);
        const y = b.solid(i);
        if ((x == null) != (y == null)) return false;
        if (x != null and !sameCommand(.{ .solid = x.? }, .{ .solid = y.? })) return false;
    }
    return true;
}

fn sameCommand(a: draw.Command, b: draw.Command) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .quad => |q| q.texture == b.quad.texture and sameRect(q.src, b.quad.src) and sameRect(q.dst, b.quad.dst) and schema.equal(q.tint, b.quad.tint) and schema.equal(q.affine, b.quad.affine) and std.meta.eql(q.mask, b.quad.mask) and
            q.filter == b.quad.filter and q.isTiled() == b.quad.isTiled() and schema.equal(q.fill, b.quad.fill),
        .solid => |q| sameRect(q.dst, b.solid.dst) and schema.equal(q.tint, b.solid.tint) and schema.equal(q.affine, b.solid.affine) and std.meta.eql(q.mask, b.solid.mask),
        .nine_slice => |q| q.texture == b.nine_slice.texture and sameRect(q.src, b.nine_slice.src) and sameRect(q.dst, b.nine_slice.dst) and schema.equal(q.tint, b.nine_slice.tint) and schema.equal(q.affine, b.nine_slice.affine) and std.meta.eql(q.mask, b.nine_slice.mask) and
            q.filter == b.nine_slice.filter and schema.equal(q.fill, b.nine_slice.fill) and
            @as(u32, @bitCast(q.border)) == @as(u32, @bitCast(b.nine_slice.border)) and @as(u32, @bitCast(q.dst_border)) == @as(u32, @bitCast(b.nine_slice.dst_border)),
        .glyph => |g| g.atlas == b.glyph.atlas and g.mode == b.glyph.mode and sameRect(g.src, b.glyph.src) and sameRect(g.dst, b.glyph.dst) and schema.equal(g.tint, b.glyph.tint) and schema.equal(g.affine, b.glyph.affine) and std.meta.eql(g.mask, b.glyph.mask) and schema.equal(g.shadow, b.glyph.shadow) and schema.equal(g.outline, b.glyph.outline) and g.sdf_bold == b.glyph.sdf_bold and schema.equal(g.shear, b.glyph.shear) and g.sdf_texels_per_canvas == b.glyph.sdf_texels_per_canvas and g.sdf_texels_per_device_pixel == b.glyph.sdf_texels_per_device_pixel,
        .rects => |q| sameRects(&q, &b.rects),
        .particles => |q| q.node == b.particles.node and schema.equal(q.tint, b.particles.tint) and schema.equal(q.affine, b.particles.affine) and std.meta.eql(q.mask, b.particles.mask),
        .scissor_push => |clip| sameRect(clip, b.scissor_push),
        .paint_scissor_push => |clip| schema.equal(clip, b.paint_scissor_push),
        .scissor_pop => true,
        .view3d => |v| v.id == b.view3d.id and sameRect(v.dst, b.view3d.dst) and schema.equal(v.tint, b.view3d.tint) and schema.equal(v.affine, b.view3d.affine) and v.paint_slot == b.view3d.paint_slot and std.meta.eql(v.mask, b.view3d.mask),
    };
}
