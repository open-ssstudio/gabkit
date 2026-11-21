//! Command-list sources for gum-shot and the tests: a JSON loader, a minimal BMFont (text format) glyph-quad
//! builder, and the built-in demo scene. Everything allocates from the caller's arena.
//!
//! JSON shape (rects are [x, y, w, h], tints are [r, g, b, a]):
//!   { "textures": ["Kit/b-iron.png"],
//!     "commands": [ {"quad": {"texture": 0, "src": [..], "dst": [..], "tint": [..]}},
//!                   {"nine_slice": {"texture": 0, "src": [..], "border": 8, "dst_border": 8, "dst": [..], "tint": [..]}},
//!                   {"scissor_push": [x, y, w, h]}, "scissor_pop" ] }

const std = @import("std");
const rl = @import("rl");
const draw = @import("gk_gum").draw;

pub const white: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

pub const Glyph = struct { x: f32, y: f32, w: f32, h: f32, xoff: f32, yoff: f32, advance: f32 };

pub const BmFont = struct {
    line_height: f32,
    base: f32,
    page_file: []const u8,
    glyphs: std.AutoHashMapUnmanaged(u32, Glyph),

    /// Parses BMFont text-format content (single page).
    pub fn parse(arena: std.mem.Allocator, text: []const u8) !BmFont {
        var f: BmFont = .{ .line_height = 0, .base = 0, .page_file = "", .glyphs = .empty };
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            const kind = it.next() orelse continue;
            var g: Glyph = undefined;
            var id: u32 = 0;
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = kv[0..eq];
                const v = kv[eq + 1 ..];
                if (std.mem.eql(u8, kind, "common")) {
                    if (std.mem.eql(u8, k, "lineHeight")) f.line_height = try std.fmt.parseFloat(f32, v);
                    if (std.mem.eql(u8, k, "base")) f.base = try std.fmt.parseFloat(f32, v);
                } else if (std.mem.eql(u8, kind, "page")) {
                    if (std.mem.eql(u8, k, "file")) f.page_file = try arena.dupe(u8, std.mem.trim(u8, v, "\""));
                } else if (std.mem.eql(u8, kind, "char")) {
                    if (std.mem.eql(u8, k, "id")) id = try std.fmt.parseInt(u32, v, 10);
                    if (std.mem.eql(u8, k, "x")) g.x = try std.fmt.parseFloat(f32, v);
                    if (std.mem.eql(u8, k, "y")) g.y = try std.fmt.parseFloat(f32, v);
                    if (std.mem.eql(u8, k, "width")) g.w = try std.fmt.parseFloat(f32, v);
                    if (std.mem.eql(u8, k, "height")) g.h = try std.fmt.parseFloat(f32, v);
                    if (std.mem.eql(u8, k, "xoffset")) g.xoff = try std.fmt.parseFloat(f32, v);
                    if (std.mem.eql(u8, k, "yoffset")) g.yoff = try std.fmt.parseFloat(f32, v);
                    if (std.mem.eql(u8, k, "xadvance")) g.advance = try std.fmt.parseFloat(f32, v);
                }
            }
            if (std.mem.eql(u8, kind, "char")) try f.glyphs.put(arena, id, g);
        }
        return f;
    }

    /// Appends one quad per visible ASCII glyph of `text`, pen starting at (x, y) = top-left of the line box.
    pub fn layout(
        f: BmFont,
        arena: std.mem.Allocator,
        out: *std.ArrayList(draw.Command),
        texture: draw.TextureId,
        text: []const u8,
        x: f32,
        y: f32,
        color: draw.Color,
    ) !void {
        var pen = x;
        for (text) |ch| {
            const g = f.glyphs.get(ch) orelse continue;
            if (g.w > 0 and g.h > 0) try out.append(arena, .{ .quad = .{
                .texture = texture,
                .src = .{ .x = g.x, .y = g.y, .w = g.w, .h = g.h },
                .dst = .{ .x = pen + g.xoff, .y = y + g.yoff, .w = g.w, .h = g.h },
                .tint = color,
            } });
            pen += g.advance;
        }
    }
};

/// Reads a whole file via raylib (copied into `arena`).
pub fn readFile(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try arena.dupeSentinel(u8, path, 0);
    var size: c_int = 0;
    const data = rl.LoadFileData(z.ptr, &size);
    if (data == null) return error.FileNotFound;
    defer rl.UnloadFileData(data);
    return arena.dupe(u8, data[0..@intCast(size)]);
}

// ── JSON ────────────────────────────────────────────────────────────────────────────────────────────────────

const JsonError = error{BadScene} || std.mem.Allocator.Error || std.json.ParseError(std.json.Scanner);

fn num(v: std.json.Value) JsonError!f32 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        else => error.BadScene,
    };
}

fn nums(comptime n: usize, v: std.json.Value) JsonError![n]f32 {
    if (v != .array or v.array.items.len != n) return error.BadScene;
    var out: [n]f32 = undefined;
    for (v.array.items, 0..) |e, i| out[i] = try num(e);
    return out;
}

fn jrect(v: std.json.Value) JsonError!draw.Rect {
    const a = try nums(4, v);
    return .{ .x = a[0], .y = a[1], .w = a[2], .h = a[3] };
}

fn jcolor(v: ?std.json.Value) JsonError!draw.Color {
    const a = try nums(4, v orelse return white);
    return .{ .r = @intFromFloat(a[0]), .g = @intFromFloat(a[1]), .b = @intFromFloat(a[2]), .a = @intFromFloat(a[3]) };
}

fn field(o: std.json.ObjectMap, name: []const u8) JsonError!std.json.Value {
    return o.get(name) orelse error.BadScene;
}

pub fn parseJson(arena: std.mem.Allocator, text: []const u8) JsonError!draw.CommandList {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    if (root != .object) return error.BadScene;
    const tv = try field(root.object, "textures");
    const cv = try field(root.object, "commands");
    if (tv != .array or cv != .array) return error.BadScene;
    const textures = try arena.alloc([]const u8, tv.array.items.len);
    for (tv.array.items, 0..) |t, i| {
        if (t != .string) return error.BadScene;
        textures[i] = t.string;
    }
    var cmds: std.ArrayList(draw.Command) = .empty;
    for (cv.array.items) |c| switch (c) {
        .string => |s| {
            if (!std.mem.eql(u8, s, "scissor_pop")) return error.BadScene;
            try cmds.append(arena, .scissor_pop);
        },
        .object => |o| {
            if (o.get("scissor_push")) |r| {
                try cmds.append(arena, .{ .scissor_push = try jrect(r) });
            } else if (o.get("quad")) |q| {
                if (q != .object) return error.BadScene;
                try cmds.append(arena, .{ .quad = .{
                    .texture = @intFromFloat(try num(try field(q.object, "texture"))),
                    .src = try jrect(try field(q.object, "src")),
                    .dst = try jrect(try field(q.object, "dst")),
                    .tint = try jcolor(q.object.get("tint")),
                } });
            } else if (o.get("nine_slice")) |q| {
                if (q != .object) return error.BadScene;
                const border = try num(try field(q.object, "border"));
                try cmds.append(arena, .{ .nine_slice = .{
                    .texture = @intFromFloat(try num(try field(q.object, "texture"))),
                    .src = try jrect(try field(q.object, "src")),
                    .border = border,
                    .dst_border = if (q.object.get("dst_border")) |d| try num(d) else border,
                    .dst = try jrect(try field(q.object, "dst")),
                    .tint = try jcolor(q.object.get("tint")),
                } });
            } else return error.BadScene;
        },
        else => return error.BadScene,
    };
    return .{ .textures = textures, .commands = cmds.items };
}

// ── demo scene ──────────────────────────────────────────────────────────────────────────────────────────────

pub const demo_font_fnt = "FontCache/Font14AlegreyaSans-Black_ttf.fnt";

/// Hand-built scene over resss02's `ui/` directory: iron frame (9-slice, two border scales), a stretched sprite,
/// a scissored child, tinted glyph quads. Canvas 540x300. Needs `project_dir` = the `ui/` of resss02's removed Gum project (from its history).
pub fn demo(arena: std.mem.Allocator, project_dir: []const u8) !draw.CommandList {
    const fnt_path = try std.fs.path.join(arena, &.{ project_dir, demo_font_fnt });
    const font = try BmFont.parse(arena, try readFile(arena, fnt_path));
    const page = try std.fs.path.join(arena, &.{ "FontCache", font.page_file });
    const textures = try arena.dupe([]const u8, &.{ "Kit/f-iron.png", "Kit/b-gold.png", page });
    var c: std.ArrayList(draw.Command) = .empty;
    try c.append(arena, .{ .nine_slice = .{
        .texture = 0, .src = .{ .x = 0, .y = 0, .w = 96, .h = 96 }, .border = 16, .dst_border = 16,
        .dst = .{ .x = 10, .y = 10, .w = 250, .h = 120 }, .tint = white,
    } });
    try c.append(arena, .{ .nine_slice = .{
        .texture = 0, .src = .{ .x = 0, .y = 0, .w = 96, .h = 96 }, .border = 16, .dst_border = 8,
        .dst = .{ .x = 280, .y = 10, .w = 250, .h = 120 }, .tint = .{ .r = 255, .g = 160, .b = 160, .a = 255 },
    } });
    try c.append(arena, .{ .quad = .{
        .texture = 1, .src = .{ .x = 0, .y = 0, .w = 96, .h = 96 },
        .dst = .{ .x = 10, .y = 150, .w = 120, .h = 60 }, .tint = white,
    } });
    try c.append(arena, .{ .scissor_push = .{ .x = 150, .y = 150, .w = 100, .h = 60 } });
    try c.append(arena, .{ .quad = .{
        .texture = 1, .src = .{ .x = 0, .y = 0, .w = 96, .h = 96 },
        .dst = .{ .x = 120, .y = 130, .w = 140, .h = 100 }, .tint = .{ .r = 120, .g = 200, .b = 255, .a = 255 },
    } });
    try c.append(arena, .{ .scissor_pop = {} });
    try font.layout(arena, &c, 2, "Forge 0123 Quick Fox", 20, 240, .{ .r = 255, .g = 220, .b = 80, .a = 255 });
    try font.layout(arena, &c, 2, "Tinted translucent", 280, 240, .{ .r = 255, .g = 255, .b = 255, .a = 128 });
    return .{ .textures = textures, .commands = c.items };
}
