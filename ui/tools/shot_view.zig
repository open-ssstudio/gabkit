const std = @import("std");
const ui = @import("gk_ui");
const Io = std.Io;

pub const usage = "[--scaler letterbox|constant_pixel_size|constant_physical_size|expand|shrink|match[:match]] [--safe L,T,R,B]";

pub fn parseScaler(value: []const u8) !ui.schema.CanvasScaler {
    var parts = std.mem.splitScalar(u8, value, ':');
    const mode = parts.first();
    if (ui.schema.eql(mode, "match") or ui.schema.eql(mode, "match_width_or_height")) {
        const match = if (parts.next()) |part| try std.fmt.parseFloat(f32, part) else 0;
        if (parts.next() != null or !(match >= 0 and match <= 1)) return error.InvalidScaler;
        return .{ .scale_with_screen_size = .{ .match = match } };
    }
    if (parts.next() != null) return error.InvalidScaler;
    if (ui.schema.eql(mode, "letterbox")) return .letterbox;
    if (ui.schema.eql(mode, "constant_pixel_size")) return .{ .constant_pixel_size = .{} };
    if (ui.schema.eql(mode, "constant_physical_size")) return .{ .constant_physical_size = .{} };
    if (ui.schema.eql(mode, "expand")) return .{ .scale_with_screen_size = .{ .screen_match_mode = .expand } };
    if (ui.schema.eql(mode, "shrink")) return .{ .scale_with_screen_size = .{ .screen_match_mode = .shrink } };
    return error.InvalidScaler;
}

pub fn parseSafe(value: []const u8) ![4]f32 {
    var parts = std.mem.splitScalar(u8, value, ',');
    var safe: [4]f32 = undefined;
    for (&safe) |*inset| {
        inset.* = try std.fmt.parseFloat(f32, parts.next() orelse return error.InvalidSafeArea);
        if (!std.math.isFinite(inset.*) or inset.* < 0) return error.InvalidSafeArea;
    }
    if (parts.next() != null) return error.InvalidSafeArea;
    return safe;
}

pub const RuntimeTexture = struct {
    node: []const u8,
    path: [:0]const u8,

    pub fn parse(value: [:0]const u8) !RuntimeTexture {
        const split = std.mem.indexOfScalar(u8, value, '=') orelse return error.InvalidRuntimeTexture;
        if (split == 0 or split + 1 == value.len) return error.InvalidRuntimeTexture;
        return .{ .node = value[0..split], .path = value[split + 1 ..] };
    }
};

/// Writes the path and the rectangle of every named, visible node as JSON for `ui-shot --rects`: the size of the shot, the
/// canvas scale, and `nodes`, an object from path (the names under the root joined by `/`, as `Tree.find` takes them) to
/// `[x, y, w, h]` in shot pixels. Layout must be current (call `Screen.frame` first). A node with no name, and everything
/// under one, is left out, and so is a hidden node with its subtree. The first of two siblings with one name wins.
pub fn writeRects(w: *Io.Writer, a: std.mem.Allocator, t: *const ui.tree.Tree, pixels: [2]f32) !void {
    try w.print("{{\"size\": [{d}, {d}], \"scale\": {d}, \"nodes\": {{", .{ pixels[0], pixels[1], t.scale });
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(a);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var keys = seen.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        seen.deinit(a);
    }
    var first = true;
    try writeRectsUnder(w, a, t, 0, &path, &seen, &first);
    try w.writeAll(if (first) "}}\n" else "\n}}\n");
}

fn writeRectsUnder(w: *Io.Writer, a: std.mem.Allocator, t: *const ui.tree.Tree, parent: ui.tree.Index, path: *std.ArrayList(u8), seen: *std.StringHashMapUnmanaged(void), first: *bool) !void {
    var child = t.nodes[parent].first;
    while (child) |id| : (child = t.nodes[id].next) {
        const node = &t.nodes[id];
        if (node.p.name.len == 0 or !node.p.visible) continue;
        const keep = path.items.len;
        if (keep != 0) try path.append(a, '/');
        try path.appendSlice(a, node.p.name);
        defer path.shrinkRetainingCapacity(keep);
        if (seen.contains(path.items)) continue;
        try seen.put(a, try a.dupe(u8, path.items), {});
        const origin = ui.layout.canvasToDevice(t, .{ node.rect.x, node.rect.y });
        try w.writeAll(if (first.*) "\n  " else ",\n  ");
        first.* = false;
        try std.json.Stringify.encodeJsonString(path.items, .{}, w);
        try w.print(": [{d:.2}, {d:.2}, {d:.2}, {d:.2}]", .{ origin[0], origin[1], node.rect.w * t.scale, node.rect.h * t.scale });
        try writeRectsUnder(w, a, t, id, path, seen, first);
    }
}

/// The clip options of `ui-shot`: `--clip NAME` with `--at SECONDS` poses the clip at one time, `--clip NAME --frames N` makes a
/// contact sheet. `NAME@SECONDS` is the older spelling of `NAME --at SECONDS`.
pub const ClipOptions = struct {
    name: ?[]const u8 = null,
    at: ?f32 = null,
    frames: ?usize = null,

    pub const Error = error{ ClipOptionsConflict, ClipOptionsNeedClip };

    pub fn setClip(o: *ClipOptions, value: []const u8) !void {
        if (std.mem.lastIndexOfScalar(u8, value, '@')) |at| {
            if (o.at != null) return error.ClipOptionsConflict;
            o.name = value[0..at];
            o.at = try parseSeconds(value[at + 1 ..]);
        } else o.name = value;
        if (o.name.?.len == 0) return error.InvalidClip;
    }

    pub fn setAt(o: *ClipOptions, value: []const u8) !void {
        if (o.at != null) return error.ClipOptionsConflict;
        o.at = try parseSeconds(value);
    }

    pub fn setFrames(o: *ClipOptions, value: []const u8) !void {
        const n = std.fmt.parseInt(usize, value, 10) catch return error.InvalidFrames;
        if (n == 0 or n > ContactSheet.max_frames) return error.InvalidFrames;
        o.frames = n;
    }

    /// The options belong together: a time or a count needs a clip, a sheet spans the whole clip (no `--at`) and does not
    /// combine with the font set switch, which writes its own images.
    pub fn validate(o: ClipOptions, font_set: bool) Error!void {
        if (o.name == null) {
            if (o.at != null or o.frames != null) return error.ClipOptionsNeedClip;
            return;
        }
        if (o.frames != null and (o.at != null or font_set)) return error.ClipOptionsConflict;
    }

    /// The message for an error of `validate`.
    pub fn problem(e: Error) []const u8 {
        return switch (e) {
            error.ClipOptionsNeedClip => "--at and --frames need --clip",
            else => "--frames takes neither --at nor --use-font-set",
        };
    }

    fn parseSeconds(text: []const u8) !f32 {
        const seconds = std.fmt.parseFloat(f32, text) catch return error.InvalidAt;
        if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidAt;
        return seconds;
    }
};

/// The seconds of each frame of a contact sheet of `count` frames over a clip `length` seconds long: evenly spaced, the
/// first at the start and the last at the end. One frame is the start.
pub fn sheetTime(length: f32, index: usize, count: usize) f32 {
    if (count < 2) return 0;
    return length * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count - 1));
}

/// A grid of equally sized frames in one image, each with its time in seconds under it (`ui-shot --clip NAME --frames N`).
/// The frames fill rows left to right. The grid is about as wide as it is tall.
pub const ContactSheet = struct {
    cols: u32,
    rows: u32,
    cell_w: u32,
    cell_h: u32,
    width: u32,
    height: u32,

    pub const max_frames = 64;
    const gap = 8;
    const text_scale = 2;
    const label_h = 7 * text_scale + 2 * gap;
    const background: [4]u8 = .{ 24, 24, 28, 255 };
    const ink: [4]u8 = .{ 235, 235, 235, 255 };

    /// The widest or tallest sheet the PNG export takes.
    pub const max_side = 16384;

    /// Fails with `SheetTooLarge` when the sheet would be wider or taller than `max_side` pixels.
    pub fn init(count: usize, cell_w: u32, cell_h: u32) error{SheetTooLarge}!ContactSheet {
        std.debug.assert(count >= 1 and count <= max_frames);
        const n: f64 = @floatFromInt(count);
        const wide: f64 = @floatFromInt(@max(cell_w, 1));
        const tall: f64 = @floatFromInt(@as(u64, cell_h) + label_h);
        const cols: u64 = std.math.clamp(@as(u64, @intFromFloat(@ceil(@sqrt(n * tall / wide)))), 1, count);
        const rows: u64 = (count + cols - 1) / cols;
        const width = cols * (@as(u64, cell_w) + gap) + gap;
        const height = rows * (@as(u64, cell_h) + label_h) + gap;
        if (width > max_side or height > max_side) return error.SheetTooLarge;
        return .{
            .cols = @intCast(cols),
            .rows = @intCast(rows),
            .cell_w = cell_w,
            .cell_h = cell_h,
            .width = @intCast(width),
            .height = @intCast(height),
        };
    }

    /// An opaque, cleared RGBA image for the sheet, owned by the caller.
    pub fn alloc(s: ContactSheet, a: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const pixels = try a.alloc(u8, @as(usize, s.width) * s.height * 4);
        var i: usize = 0;
        while (i < pixels.len) : (i += 4) @memcpy(pixels[i..][0..4], &background);
        return pixels;
    }

    /// Copies `frame` (`cell_w * cell_h` RGBA pixels) into cell `index` and writes `seconds` under it, as "0.30s".
    pub fn put(s: ContactSheet, pixels: []u8, index: usize, frame: []const u8, seconds: f32) void {
        const col: u32 = @intCast(index % s.cols);
        const row: u32 = @intCast(index / s.cols);
        const x = gap + col * (s.cell_w + gap);
        const y = gap + row * (s.cell_h + label_h);
        const stride = @as(usize, s.width) * 4;
        const line = @as(usize, s.cell_w) * 4;
        for (0..s.cell_h) |dy| @memcpy(pixels[(y + dy) * stride + x * 4 ..][0..line], frame[dy * line ..][0..line]);
        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d:.2}s", .{seconds}) catch return;
        drawText(pixels, s.width, x, y + s.cell_h + gap, x + s.cell_w, text);
    }

    fn drawText(pixels: []u8, width: u32, x: u32, y: u32, limit: u32, text: []const u8) void {
        var pen = x;
        for (text) |ch| {
            if (pen + 5 * text_scale > limit) return;
            const rows = glyph(ch) orelse continue;
            for (rows, 0..) |bits, gy| for (0..5) |gx| {
                if (bits >> @intCast(4 - gx) & 1 == 0) continue;
                for (0..text_scale) |sy| for (0..text_scale) |sx| {
                    const px = pen + gx * text_scale + sx;
                    const py = y + gy * text_scale + sy;
                    @memcpy(pixels[(py * width + px) * 4 ..][0..4], &ink);
                };
            };
            pen += 6 * text_scale;
        }
    }

    /// A 5 by 7 bitmap of the characters a time uses, one byte per row, the low five bits from left to right.
    fn glyph(ch: u8) ?*const [7]u8 {
        const digits = [10][7]u8{
            .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 },
            .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
            .{ 0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b01000, 0b11111 },
            .{ 0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110 },
            .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 },
            .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 },
            .{ 0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110 },
            .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
            .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 },
            .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 },
        };
        const dot: [7]u8 = .{ 0, 0, 0, 0, 0, 0b01100, 0b01100 };
        const s: [7]u8 = .{ 0, 0, 0b01111, 0b10000, 0b01110, 0b00001, 0b11110 };
        const table = comptime blk: {
            var t: [128]?[7]u8 = @splat(null);
            for (digits, 0..) |g, i| t['0' + i] = g;
            t['.'] = dot;
            t['s'] = s;
            break :blk t;
        };
        if (ch >= table.len) return null;
        return if (table[ch]) |*g| g else null;
    }
};
