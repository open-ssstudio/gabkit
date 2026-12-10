//! Bakes the materials of each document (docs/ui-stack.md, "Materials"): checks every preset, node material and value
//! against the shader's own layout (a built-in's, or a layout file the bake was given), and appends `Model.materials`,
//! `Model.material_blocks` and each node's `material` and `material_block`.
const std = @import("std");
const schema = @import("schema.zig");
const zon = @import("zon.zig");
const uib = @import("uib.zig");
const bake = @import("bake.zig");
const layouts = @import("material_layout.zig");
const Allocator = std.mem.Allocator;
const Layout = layouts.Layout;

/// A shader a screen can name: its layout and the block a preset starts from.
pub const Shader = struct {
    layout: Layout,
    start: [16]u32,
};

/// The shader `name` names: a built-in, or one of `custom` (the layout files given to the bake), or null.
pub fn find(custom: []const Layout, name: []const u8) ?Shader {
    if (layouts.builtin(name)) |b| return .{ .layout = b.layout, .start = @bitCast(b.block) };
    for (custom) |l| if (std.mem.eql(u8, l.name, name)) return .{ .layout = l, .start = @splat(0) };
    return null;
}

/// The value a member of kind `kind` takes from `v`, as four lanes of 32-bit words, or null when `v` does not fit: a number
/// for a scalar, a pair for a two-lane vector, three or four numbers (or a colour) for the wider ones, whole numbers for the
/// integer kinds. `other` members take no value.
pub fn words(kind: layouts.Kind, v: schema.ClipValue, palette: bake.Palette) ?[4]u32 {
    const lanes = floats(kind.lanes(), v, palette) orelse return null;
    var out: [4]u32 = @splat(0);
    for (lanes[0..kind.lanes()], out[0..kind.lanes()]) |f, *word| {
        if (!std.math.isFinite(f)) return null;
        word.* = switch (kind.scalar()) {
            .float => @bitCast(f),
            .int => if (@trunc(f) == f and f >= -2147483648.0 and f <= 2147483647.0) @bitCast(@as(i32, @intFromFloat(f))) else return null,
            .uint => if (@trunc(f) == f and f >= 0 and f <= 4294967295.0) @intFromFloat(f) else return null,
            .other => return null,
        };
    }
    return out;
}

/// `v` as `lanes` floats (the rest zero), or null when its shape does not match.
pub fn floats(lanes: u8, v: schema.ClipValue, palette: bake.Palette) ?[4]f32 {
    return switch (v) {
        .number => |n| if (lanes == 1) .{ n, 0, 0, 0 } else null,
        .pair => |p| if (lanes == 2) .{ p[0], p[1], 0, 0 } else null,
        .numbers => |list| if (list.len == lanes and lanes >= 3) blk: {
            var out: [4]f32 = @splat(0);
            @memcpy(out[0..lanes], list);
            break :blk out;
        } else null,
        .color => |c| if (lanes >= 3) blk: {
            var rgba = color(palette, c) orelse return null;
            if (lanes == 3) rgba[3] = 0;
            break :blk rgba;
        } else null,
        .boolean => null,
    };
}

/// `#RRGGBB`, `#RRGGBBAA` or a palette token as RGBA from 0 to 1, or null.
pub fn color(palette: bake.Palette, s: []const u8) ?[4]f32 {
    const digits = if (std.mem.startsWith(u8, s, "#")) s[1..] else (palette.map.get(s) orelse return null);
    const hex = if (std.mem.startsWith(u8, digits, "#")) digits[1..] else digits;
    if (hex.len != 6 and !(hex.len == 8 and s[0] == '#')) return null;
    for (hex) |c| if (!std.ascii.isHex(c)) return null;
    var out: [4]f32 = .{ 1, 1, 1, 1 };
    for (0..hex.len / 2) |i| out[i] = @as(f32, @floatFromInt(std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch return null)) / 255;
    return out;
}

/// Why `name` of `layout` cannot be set or animated from a screen, or null when it can (`animated`: by a clip).
pub fn unsettable(layout: Layout, name: []const u8, animated: bool) ?[]const u8 {
    const member = layout.member(name) orelse return "the shader has no such parameter";
    if (std.mem.eql(u8, name, layouts.node_size_name) or std.mem.eql(u8, name, layouts.time_name)) return "the runtime fills it";
    if (member.kind == .other) return "an array, matrix or struct member cannot be set from a screen";
    if (animated and !member.kind.animatable()) return "only float, vec2, vec3 and vec4 parameters can be animated";
    return null;
}

const Baker = struct {
    a: Allocator,
    diag: *zon.Diagnostics,
    palette: bake.Palette,

    fn problem(b: *Baker, file: []const u8, field: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const at = b.diag.locate(file, field, field);
        try b.diag.add("{s}:{d}:{d}: {s}: " ++ fmt, .{ file, at.line, at.column, field } ++ args);
    }

    /// Writes `params` into `block`; problems name `field` and the shader.
    fn set(b: *Baker, file: []const u8, field: []const u8, shader: []const u8, layout: Layout, block: *[16]u32, params: []const schema.MaterialParam) !void {
        for (params) |param| {
            const at = try zon.mapField(b.a, field, param.name);
            if (unsettable(layout, param.name, false)) |why| {
                try b.problem(file, at, "shader '{s}', parameter '{s}': {s}", .{ shader, param.name, why });
                continue;
            }
            const member = layout.member(param.name).?;
            const value = words(member.kind, param.value, b.palette) orelse {
                try b.problem(file, at, "shader '{s}', parameter '{s}': expected a finite {s}", .{ shader, param.name, kindText(member.kind) });
                continue;
            };
            @memcpy(block[member.offset / 4 ..][0..member.kind.lanes()], value[0..member.kind.lanes()]);
        }
    }
};

/// What a value of `kind` looks like in a screen file.
pub fn kindText(kind: layouts.Kind) []const u8 {
    return switch (kind) {
        .float => "number (float)",
        .vec2 => "pair .{ x, y } (vec2)",
        .vec3 => "list of three numbers or a colour (vec3)",
        .vec4 => "list of four numbers or a colour (vec4)",
        .int => "whole number (int)",
        .uint => "whole number of 0 or more (uint)",
        .ivec2, .uvec2 => "pair of whole numbers",
        .ivec3, .uvec3 => "list of three whole numbers",
        .ivec4, .uvec4 => "list of four whole numbers",
        .other => "value",
    };
}

/// Bakes the materials of `inputs` (sorted like `docs`) into `model`. `locations` holds each model node's source place and
/// `textures` each preset's second texture (an index in `Model.textures` or `no_index`), in document then preset order.
/// Problems go to `diag`.
pub fn run(diag: *zon.Diagnostics, inputs: []const bake.Input, docs: []const uib.Document, model: *uib.Model, custom: []const Layout, palette: bake.Palette, locations: []const bake.Location, textures: []const u32) !void {
    var b: Baker = .{ .a = diag.arena, .diag = diag, .palette = palette };
    var materials: std.ArrayList(uib.Material) = .empty;
    var blocks: std.ArrayList([16]u32) = .empty;
    const nodes = try b.a.dupe(uib.Node, model.nodes);
    var texture_at: usize = 0;
    for (inputs, docs) |input, doc| {
        const file = input.path;
        const first: u32 = @intCast(materials.items.len);
        const presets = input.document.materials;
        for (presets) |preset| {
            const field = try zon.mapField(b.a, ".materials", preset.name);
            const texture = textures[texture_at];
            texture_at += 1;
            if (!schema.validString(preset.name, false)) try b.problem(file, field, "invalid material name", .{});
            var record: uib.Material = .{
                .name = preset.name,
                .shader = preset.shader,
                .layout_hash = 0,
                .size = 0,
                .pad = preset.pad,
                .texture = texture,
                .node_size = uib.no_index,
                .time = uib.no_index,
                .block = @splat(0),
            };
            // The host's `max_pad`.
            if (preset.pad > 16) try b.problem(file, try std.fmt.allocPrint(b.a, "{s}.pad", .{field}), "pad must be 0 to 16 texels", .{});
            if (find(custom, preset.shader)) |shader| {
                record.layout_hash = layouts.hash(shader.layout);
                record.size = shader.layout.size;
                record.block = shader.start;
                if (shader.layout.filled(layouts.node_size_name, .vec2)) |at| record.node_size = at;
                if (shader.layout.filled(layouts.time_name, .float)) |at| record.time = at;
                try b.set(file, try std.fmt.allocPrint(b.a, "{s}.params", .{field}), preset.shader, shader.layout, &record.block, preset.params);
            } else try b.problem(file, try std.fmt.allocPrint(b.a, "{s}.shader", .{field}), "no shader '{s}': not a built-in, and no layout file of that name was given to the bake (UiBakeOptions.material_layouts)", .{preset.shader});
            try materials.append(b.a, record);
        }
        const end = nodes[doc.root].end;
        for (nodes[doc.root..end], locations[doc.root..end], doc.root..) |*n, loc, i| {
            const chosen = n.local.material orelse continue;
            const field = try std.fmt.allocPrint(b.a, "{s}.material", .{loc.field});
            if (n.component != null or (i == doc.root and doc.base != null)) {
                try b.problem(loc.file, field, "a component instance draws its component's root: put the material there", .{});
                continue;
            }
            if (n.local.sprite == null) {
                try b.problem(loc.file, field, "a material draws a sprite: the node needs .sprite", .{});
                continue;
            }
            if (n.local.fill != null or n.local.tile != null) {
                try b.problem(loc.file, field, "a filled or tiled sprite cannot draw with a material", .{});
                continue;
            }
            const index = for (presets, 0..) |preset, k| {
                if (std.mem.eql(u8, preset.name, chosen.preset)) break k;
            } else {
                try b.problem(loc.file, field, "no material '{s}' in this document's .materials", .{chosen.preset});
                continue;
            };
            n.material = first + @as(u32, @intCast(index));
            if (chosen.set.len == 0) continue;
            const record = materials.items[n.material];
            const shader = find(custom, record.shader) orelse continue;
            var block = record.block;
            try b.set(loc.file, field, record.shader, shader.layout, &block, chosen.set);
            n.material_block = @intCast(blocks.items.len);
            try blocks.append(b.a, block);
        }
    }
    model.nodes = nodes;
    model.materials = materials.items;
    model.material_blocks = blocks.items;
}
