const std = @import("std");
const gum = @import("gk_gum");
const ui = @import("gk_ui");
const s = ui.schema;
const Report = @import("report.zig").Report;
const Allocator = std.mem.Allocator;

const anchors = [3][3]s.Anchor{
    .{ .top_start, .top, .top_end },
    .{ .start, .center, .end },
    .{ .bottom_start, .bottom, .bottom_end },
};

pub const Convert = struct {
    a: Allocator,
    source: gum.project.Source,
    data: *const gum.data.Data,
    report: *Report,
    fonts: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    styles: std.StringHashMapUnmanaged(void) = .empty,
    palette: ui.bake.Palette = .{},
    no_wrap: std.AutoHashMapUnmanaged(*const gum.tree.Node, void) = .empty,

    pub fn node(c: *Convert, n: *const gum.tree.Node, location: ?[]const u8) !s.Node {
        const p = &n.p;
        const geometry = c.textureExtent(n);
        const axis_x = try c.axis(n, location, true);
        const axis_y = try c.axis(n, location, false);
        const x = try c.position(location, "X", p.xu, p.x);
        const y = try c.position(location, "Y", p.yu, p.y);
        if (location) |loc| {
            if (p.yo == 3) try c.report.add(.combination, "{s}: YOrigin = 3 (baseline); using bottom pivot", .{loc});
            if (p.wu != p.hu and pairedAspect(p.*))
                try c.report.add(.combination, "{s}: Width={d}, WidthUnits={d}, Height={d}, HeightUnits={d}; using fixed height to break aspect dependency", .{ loc, p.w, p.wu, p.h, p.hu });
            if (p.layout > 2)
                try c.report.add(.combination, "{s}: ChildrenLayout = {d}; using free layout", .{ loc, p.layout });
            if (p.layout == 0 and p.spacing != 0)
                try c.report.add(.combination, "{s}: StackSpacing = {d} on free layout", .{ loc, p.spacing });
        }
        var out: s.Node = .{
            .name = n.name,
            .size = .{ .w = axis_x, .h = axis_y },
            .min = .{ .w = try c.bound(location, "MinWidth", p.min_w), .h = try c.bound(location, "MinHeight", p.min_h) },
            .max = .{ .w = try c.bound(location, "MaxWidth", p.max_w), .h = try c.bound(location, "MaxHeight", p.max_h) },
            .offset = .{ x.offset, y.offset },
            .x_percent = x.percent,
            .y_percent = y.percent,
            .anchor = anchors[y.point][x.point],
            .pivot = .{ pivot(p.xo), pivot(p.yo) },
            .layout = switch (p.layout) {
                1 => .{ .column = .{ .gap = p.spacing, .gum_positions = true } },
                2 => .{ .row = .{ .gap = p.spacing, .gum_positions = true } },
                else => .free,
            },
            .ignore_layout = p.ignored,
            .visible = p.visible,
            .clip = p.clips,
            .alpha = p.a,
        };
        if (n.kind == .container) return out;
        const color = (@as(u24, p.r) << 16) | (@as(u24, p.g) << 8) | p.b;
        const tint = try c.paletteTint(color);
        switch (n.kind) {
            .sprite, .nine_slice => {
                const region = if (p.tex_addr == 1) region: {
                    if (p.tex_l < 0 or p.tex_t < 0 or p.tex_w < 0 or p.tex_h < 0) {
                        if (location) |loc| try c.report.add(.combination, "{s}: TextureAddress=1 with invalid rectangle ({d}, {d}, {d}, {d}); using full texture", .{ loc, p.tex_l, p.tex_t, p.tex_w, p.tex_h });
                        break :region null;
                    }
                    break :region @as(?[4]u32, .{ @intCast(p.tex_l), @intCast(p.tex_t), @intCast(p.tex_w), @intCast(p.tex_h) });
                } else null;
                if (p.tex_addr > 1) if (location) |loc|
                    try c.report.add(.combination, "{s}: TextureAddress={d}, TextureLeft={d}, TextureTop={d}, TextureWidthScale={d}, TextureHeightScale={d}; using full texture", .{
                        loc, p.tex_addr, p.tex_l, p.tex_t, p.tex_ws, p.tex_hs,
                    });
                if (n.kind == .sprite) {
                    out.sprite = .{ .tex = p.source, .region = region, .tint = tint };
                } else {
                    const width: u32 = if (region != null) region.?[2] else geometry[0];
                    const border: f32 = if (p.frame_w) |w| @max(0, @round(w)) else @floatFromInt((width +| 1) / 3);
                    out.nine = .{ .tex = p.source, .region = region, .tint = tint, .border = border, .border_scale = @max(0, p.border_scale) };
                    if (p.border_scale < 0) if (location) |loc|
                        try c.report.add(.combination, "{s}: negative BorderScale = {d}; clamped to zero", .{ loc, p.border_scale });
                }
            },
            .text => {
                const style = if (p.use_custom and p.custom_font.len != 0)
                    try std.fmt.allocPrint(c.a, "gum-fnt:{s}", .{p.custom_font})
                else
                    try std.fmt.allocPrint(c.a, "gum:{s}:{d}:o{d}:{s}:{s}{s}", .{
                        if (p.font.len == 0) "Default" else p.font,
                        p.font_size,
                        p.outline,
                        if (p.bold) "bold" else "regular",
                        if (p.italic) "italic" else "upright",
                        if (p.smooth) "" else ":noSmooth",
                    });
                const font_file = try c.fontFile(p);
                out.text = .{
                    .str = .{ .literal = try c.a.dupe(u8, p.text) },
                    .style = style,
                    .font_file = font_file,
                    .tint = tint,
                    .halign = switch (p.halign) {
                        1 => .center,
                        2 => .end,
                        else => .start,
                    },
                    .valign = switch (p.valign) {
                        1 => .center,
                        2 => .end,
                        else => .start,
                    },
                    .wrap = if (c.no_wrap.contains(n)) .none else .word,
                    .fit_unwrapped = true,
                    .max_lines = @intCast(@max(0, p.max_lines orelse 0)),
                    .line_height = if (p.line_mult > 0) p.line_mult else 1,
                    .outline = if (p.outline > 0) .{ .width = @as(f32, @floatFromInt(p.outline)) * @max(0, p.font_scale) } else null,
                };
                if (location) |loc| {
                    if (p.valign == 3) try c.report.add(.combination, "{s}: VerticalAlignment=3 (baseline); using top", .{loc});
                    if (p.font_scale != 1) try c.report.add(.combination, "{s}: FontScale={d}; using the style's native size", .{ loc, p.font_scale });
                }
                if (location != null) try c.noteStyle(out.text.?);
            },
            else => unreachable,
        }
        return out;
    }

    fn paletteTint(c: Convert, color: u24) ![]const u8 {
        if (color == 0xffffff) return "#FFFFFF";
        for (c.palette.map.keys(), c.palette.map.values()) |key, value| {
            const hex = if (value.len == 7 and value[0] == '#') value[1..] else value;
            const rgb = std.fmt.parseInt(u24, hex, 16) catch continue;
            if (rgb == color) return key;
        }
        return ui.bake.rgb(c.a, color);
    }

    pub fn noteStyle(c: *Convert, style: s.Text) !void {
        const key = try std.fmt.allocPrint(c.a, "{s}\x00{s}", .{ style.style, style.font_file orelse "" });
        const entry = try c.styles.getOrPut(c.a, key);
        if (entry.found_existing) {
            c.a.free(key);
        } else {
            try c.report.add(.style, "{s} | font file: {s}", .{ style.style, style.font_file orelse "(no existing font asset)" });
        }
    }

    fn fontFile(c: *Convert, p: *const gum.tree.Props) !?[]const u8 {
        if (p.use_custom and p.custom_font.len != 0) return c.existingFont(p.custom_font);
        for ([_][]const u8{ ".ttf", ".otf", ".ttc", ".fnt" }) |ext| {
            if (std.ascii.endsWithIgnoreCase(p.font, ext)) {
                if (try c.existingFont(p.font)) |path| return path;
                break;
            }
        }
        var buf: [4096]u8 = undefined;
        const key = try gum.tree.fontKey(p, &buf);
        return c.existingFont(key);
    }

    pub fn existingFont(c: *Convert, key: []const u8) !?[]const u8 {
        const entry = try c.fonts.getOrPut(c.a, key);
        if (entry.found_existing) return entry.value_ptr.*;
        entry.key_ptr.* = try c.a.dupe(u8, key);
        if (c.source.read(c.a, key)) |bytes| {
            c.a.free(bytes);
            entry.value_ptr.* = entry.key_ptr.*;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            entry.value_ptr.* = null;
        }
        return entry.value_ptr.*;
    }

    fn axis(c: *Convert, n: *const gum.tree.Node, location: ?[]const u8, horizontal: bool) !s.AxisSize {
        const p = n.p;
        const value = if (horizontal) p.w else p.h;
        const units = if (horizontal) p.wu else p.hu;
        if (pairedAspect(p) and (p.wu == p.hu or !horizontal)) {
            return .{ .px = @max(value, 0) };
        }
        const label = if (horizontal) "Width" else "Height";
        const parent_layout = if (n.parent) |parent| parent.p.layout else 0;
        const main_axis = (horizontal and parent_layout == 2) or (!horizontal and parent_layout == 1);
        const texture = n.kind == .sprite or n.kind == .nine_slice;
        const unsupported: ?[]const u8 = switch (units) {
            0, 1, 3, 5 => if (value < 0) "negative resolved sizes are outside the UI size range" else null,
            2, 4 => null,
            6 => if (value < 0) "negative resolved sizes are outside the UI size range" else null,
            7 => if (value == 0) null else if (!main_axis) "ratio sizing on a cross or free axis is unsupported" else if (value < 0) "negative ratio weight is unsupported" else null,
            10 => "the maximum of parent size and fit size has no UI mode",
            else => "dimension unit has no UI mode",
        };
        if (unsupported) |reason| if (location) |loc|
            try c.report.add(.combination, "{s}: {s}={d}, {s}Units={d}, parent ChildrenLayout={d}; {s}", .{ loc, label, value, label, units, parent_layout, reason });
        return switch (units) {
            1 => .{ .percent = @max(value, 0) },
            2 => .{ .parent = value },
            3 => .{ .texture = @max(value, 0) },
            4, 10 => .{ .fit = value },
            5 => .{ .aspect = @max(value, 0) / 100 },
            6 => if (texture) .{ .texture_aspect = @max(value, 0) / 100 } else .{ .px = 64 * (@max(value, 0) / 100) },
            7 => if (value > 0) .{ .fill_weight = value } else .{ .px = 0 },
            else => .{ .px = @max(value, 0) },
        };
    }

    fn position(c: *Convert, location: ?[]const u8, label: []const u8, units: u8, value: f32) !struct { point: u2, offset: f32, percent: ?f32 = null } {
        if (units == 2 or units == 3) return .{ .point = 0, .offset = 0, .percent = value };
        if (units >= 9) if (location) |loc|
            try c.report.add(.combination, "{s}: {s}={d}, {s}Units={d}; {s}", .{
                loc, label, value, label, units, if (units == 9) "baseline uses the far edge" else "unsupported unit uses the near edge",
            });
        return .{
            .point = switch (units) {
                4, 5, 9 => 2,
                6, 7, 8 => 1,
                else => 0,
            },
            .offset = if (units == 8 and std.mem.eql(u8, label, "Y")) -value else value,
        };
    }

    fn bound(c: *Convert, location: ?[]const u8, property: []const u8, value: ?f32) !?f32 {
        const n = value orelse return null;
        if (!(n < 0)) return n;
        if (location) |loc| try c.report.add(.combination, "{s}: {s}={d}; clamped to 0", .{ loc, property, n });
        return 0;
    }

    fn textureExtent(c: *Convert, n: *const gum.tree.Node) [2]u32 {
        const p = n.p;
        if (n.kind != .sprite and n.kind != .nine_slice) return .{ 64, 64 };
        if (p.tex_addr == 1 and p.tex_w > 0 and p.tex_h > 0) return .{ @intCast(p.tex_w), @intCast(p.tex_h) };
        const index = c.data.findTexture(p.source) orelse return .{ 64, 64 };
        const t = c.data.textures[index];
        return .{ t.w, t.h };
    }
};

pub fn pairedAspect(p: gum.tree.Props) bool {
    return dependsOnOther(p.wu) and dependsOnOther(p.hu);
}

fn dependsOnOther(units: u8) bool {
    return units == 5 or units == 6;
}

fn pivot(origin: u8) f32 {
    return switch (origin) {
        0 => 0,
        1 => 0.5,
        else => 1,
    };
}

/// Gum properties that share a GabKit field are converted from the effective node together.
pub fn properties(prop: gum.data.Prop) []const s.Property {
    return switch (prop) {
        .Width, .WidthUnits => &.{.w},
        .Height, .HeightUnits => &.{.h},
        .MinWidth => &.{.min_w},
        .MinHeight => &.{.min_h},
        .MaxWidth => &.{.max_w},
        .MaxHeight => &.{.max_h},
        .X, .XUnits => &.{ .anchor, .x, .x_percent },
        .Y, .YUnits => &.{ .anchor, .y, .y_percent },
        .XOrigin, .YOrigin => &.{.pivot},
        .ChildrenLayout, .StackSpacing => &.{.layout},
        .IgnoredByParentSize => &.{.ignore_layout},
        .Visible => &.{.visible},
        .ClipsChildren => &.{.clip},
        .Alpha => &.{.alpha},
        .SourceFile => &.{ .tex, .border },
        .TextureAddress, .TextureLeft, .TextureTop, .TextureWidth, .TextureHeight => &.{ .region, .border },
        .CustomFrameTextureCoordinateWidth => &.{.border},
        .BorderScale => &.{.border_scale},
        .Red, .Green, .Blue => &.{.tint},
        .Text => &.{.text},
        .HorizontalAlignment => &.{.halign},
        .VerticalAlignment => &.{.valign},
        .LineHeightMultiplier => &.{.line_height},
        .MaxNumberOfLines => &.{.max_lines},
        .Font, .FontSize, .IsBold, .IsItalic => &.{ .style, .font_file },
        .Wrap => &.{.wrap},
        .OutlineThickness => &.{ .style, .font_file, .outline },
        .FontScale => &.{.outline},
        .UseCustomFont, .CustomFontFile => &.{ .style, .font_file },
        .UseFontSmoothing => &.{ .style, .font_file },
        else => &.{},
    };
}

pub fn exposureProp(prop: gum.data.Prop, p: gum.tree.Props) ?s.Property {
    return switch (prop) {
        .FontScale => null,
        .X => if (p.xu == 2 or p.xu == 3) .x_percent else .x,
        .Y => if (p.yu == 2 or p.yu == 3) .y_percent else .y,
        .ChildrenLayout => .layout,
        .StackSpacing => .gap,
        else => if (properties(prop).len > 0) properties(prop)[0] else null,
    };
}
