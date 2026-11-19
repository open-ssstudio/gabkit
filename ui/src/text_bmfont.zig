//! Interim text engine for the RGBA8 BMFont pages emitted by Gum's FontCache tool.
const std = @import("std");
const ui = @import("gk_ui");
const api = ui.text_api;
const gum = @import("gk_gum");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Face = struct { font: gum.data.Font, first_page: u16, assets: std.heap.ArenaAllocator };
const Slot = struct { glyphs: std.ArrayList(api.Glyph) = .empty, next: ?u32 = null };
const Line = struct { end: usize, next: usize, width: f32 };

pub const BMFont = struct {
    a: Allocator,
    io: Io,
    dir: Io.Dir,
    assets: std.heap.ArenaAllocator,
    styles: std.StringHashMapUnmanaged(u32) = .empty,
    faces: std.ArrayList(Face) = .empty,
    pages: std.ArrayList(api.AtlasInfo) = .empty,
    uploads: [2]std.ArrayList(api.Upload) = .{ .empty, .empty },
    upload_index: u1 = 0,
    slots: std.ArrayList(Slot) = .empty,
    first_free: ?u32 = null,
    codepoints: std.ArrayList(u32) = .empty,
    lines: std.ArrayList(Line) = .empty,
    failed_path: [4096]u8 = undefined,
    failed_len: usize = 0,

    pub fn init(a: Allocator, io: Io, dir: Io.Dir) BMFont {
        return .{ .a = a, .io = io, .dir = dir, .assets = .init(a) };
    }

    pub fn deinit(b: *BMFont) void {
        for (b.slots.items) |*slot| slot.glyphs.deinit(b.a);
        b.slots.deinit(b.a);
        b.codepoints.deinit(b.a);
        b.lines.deinit(b.a);
        for (b.faces.items) |*face| face.assets.deinit();
        for (&b.uploads) |*batch| b.clearUploads(batch);
        b.assets.deinit();
    }

    pub fn engine(b: *BMFont) api.Engine {
        return .{ .ptr = b, .vtable = &.{ .style = style, .layout = shape, .glyphs = glyphs, .release = release, .atlasInfo = atlasInfo, .takeUploads = takeUploads } };
    }

    fn style(ptr: *anyopaque, name: []const u8) api.Error!api.StyleId {
        const b: *BMFont = @ptrCast(@alignCast(ptr));
        if (b.styles.get(name)) |id| return id;
        const a = b.assets.allocator();
        var buffer: [4096]u8 = undefined;
        const path = if (std.mem.startsWith(u8, name, "gum-fnt:"))
            name["gum-fnt:".len..]
        else
            fontPath(name, &buffer) orelse return error.UnknownStyle;
        if (!ui.schema.assetPath(path)) return error.UnknownStyle;
        b.notePath(path);
        var assets = std.heap.ArenaAllocator.init(b.a);
        errdefer assets.deinit();
        const face_allocator = assets.allocator();
        const bytes = try b.read(path);
        defer b.a.free(bytes);
        const parsed = gum.font.parse(face_allocator, try face_allocator.dupe(u8, path), bytes) catch |e| switch (e) {
            error.BadFont => return error.FontLoad,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const first: u16 = std.math.cast(u16, b.pages.items.len) orelse return error.FontLoad;
        if (parsed.page_files.len > 65536 - b.pages.items.len) return error.FontLoad;
        const uploads = &b.uploads[b.upload_index];
        const old_uploads = uploads.items.len;
        try b.pages.ensureUnusedCapacity(a, parsed.page_files.len);
        try uploads.ensureUnusedCapacity(a, parsed.page_files.len);
        errdefer {
            for (uploads.items[old_uploads..]) |upload| b.a.free(upload.pixels);
            b.pages.shrinkRetainingCapacity(first);
            uploads.shrinkRetainingCapacity(old_uploads);
        }
        for (parsed.page_files) |file| {
            const img = try std.fs.path.join(b.a, &.{ std.fs.path.dirname(path) orelse ".", file });
            defer b.a.free(img);
            b.notePath(img);
            const png = try b.read(img);
            defer b.a.free(png);
            const page = try coverage(b.a, png, parsed.font.outline > 0);
            const atlas: u16 = @intCast(b.pages.items.len);
            b.pages.appendAssumeCapacity(.{ .w = page.w, .h = page.h, .mode = .bitmap });
            uploads.appendAssumeCapacity(.{ .atlas = atlas, .x = 0, .y = 0, .w = page.w, .h = page.h, .pixels = page.pixels });
        }
        const id: u32 = @intCast(b.faces.items.len);
        try b.faces.ensureUnusedCapacity(a, 1);
        try b.styles.put(a, try face_allocator.dupe(u8, name), id);
        b.faces.appendAssumeCapacity(.{ .font = parsed.font, .first_page = first, .assets = assets });
        b.failed_len = 0;
        return id;
    }

    pub fn failedFile(b: *const BMFont) ?[]const u8 {
        return if (b.failed_len == 0) null else b.failed_path[0..b.failed_len];
    }

    fn notePath(b: *BMFont, path: []const u8) void {
        b.failed_len = @min(b.failed_path.len, path.len);
        @memcpy(b.failed_path[0..b.failed_len], path[0..b.failed_len]);
    }

    fn read(b: *BMFont, path: []const u8) api.Error![]u8 {
        return b.dir.readFileAlloc(b.io, path, b.a, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.FontLoad,
        };
    }

    fn shape(ptr: *anyopaque, req: *const api.Request) api.Error!api.Layout {
        const b: *BMFont = @ptrCast(@alignCast(ptr));
        if (req.style >= b.faces.items.len) return error.UnknownStyle;
        const face = &b.faces.items[req.style];
        const f = &face.font;
        const line_height = fl(f.line_height) * req.line_height;
        try b.codepoints.resize(b.a, req.text.len);
        const codepoints = b.codepoints.items[0..gum.font.decodeInto(b.codepoints.items, req.text)];
        b.lines.clearRetainingCapacity();

        const width = if (req.wrap == .word) req.max_width else null;
        var start: usize = 0;
        var max_width: f32 = 0;
        var truncated = false;
        while (start < codepoints.len) {
            if (req.max_lines != 0 and b.lines.items.len == req.max_lines) {
                truncated = true;
                break;
            }
            const line = nextLine(f, codepoints, start, width);
            try b.lines.append(b.a, line);
            max_width = @max(max_width, line.width);
            start = line.next;
        }
        if (codepoints.len != 0 and codepoints[codepoints.len - 1] == '\n' and !truncated) {
            if (req.max_lines == 0 or b.lines.items.len < req.max_lines) {
                try b.lines.append(b.a, .{ .end = start, .next = start, .width = 0 });
            } else truncated = true;
        }

        const slot = if (b.first_free) |index| blk: {
            b.first_free = b.slots.items[index].next;
            break :blk index;
        } else blk: {
            const index: u32 = @intCast(b.slots.items.len);
            try b.slots.append(b.a, .{});
            break :blk index;
        };
        const id: api.LayoutId = @fromBackingInt(@intCast(slot));
        errdefer release(ptr, id);
        const out = &b.slots.items[slot].glyphs;
        out.clearRetainingCapacity();
        start = 0;
        for (b.lines.items, 0..) |line, i| {
            const spare = max_width - line.width;
            var x = fl(f.outline) + switch (req.halign) {
                .start => @as(f32, 0),
                .center => spare / 2,
                .end => spare,
            };
            const y = fl(i) * line_height;
            for (codepoints[start..line.end]) |cp| {
                const g = gum.font.glyph(f, cp);
                if (cp != ' ' and cp != '\t' and g.w != 0 and g.h != 0) {
                    try out.append(b.a, .{
                        .atlas = face.first_page + g.page,
                        .mode = .bitmap,
                        .src = .{ .x = fl(g.x), .y = fl(g.y), .w = fl(g.w), .h = fl(g.h) },
                        .dst = .{ .x = x + fl(g.xoffset), .y = y + fl(g.yoffset), .w = fl(g.w), .h = fl(g.h) },
                    });
                }
                x += fl(g.xadvance);
            }
            start = line.next;
        }
        return .{ .id = id, .metrics = .{
            .w = max_width,
            .h = fl(b.lines.items.len) * line_height,
            .baseline = fl(f.base),
            .lines = @intCast(b.lines.items.len),
            .truncated = truncated,
        } };
    }

    fn glyphs(ptr: *anyopaque, id: api.LayoutId) []const api.Glyph {
        const b: *BMFont = @ptrCast(@alignCast(ptr));
        return b.slots.items[@backingInt(id)].glyphs.items;
    }

    fn release(ptr: *anyopaque, id: api.LayoutId) void {
        const b: *BMFont = @ptrCast(@alignCast(ptr));
        const index = @backingInt(id);
        b.slots.items[index].next = b.first_free;
        b.first_free = index;
    }

    fn atlasInfo(ptr: *anyopaque, atlas: u16) api.AtlasInfo {
        const b: *BMFont = @ptrCast(@alignCast(ptr));
        return b.pages.items[atlas];
    }

    fn takeUploads(ptr: *anyopaque) []const api.Upload {
        const b: *BMFont = @ptrCast(@alignCast(ptr));
        const index = b.upload_index;
        b.upload_index ^= 1;
        b.clearUploads(&b.uploads[b.upload_index]);
        return b.uploads[index].items;
    }

    fn clearUploads(b: *BMFont, batch: *std.ArrayList(api.Upload)) void {
        for (batch.items) |upload| b.a.free(upload.pixels);
        batch.clearRetainingCapacity();
    }
};

fn fontPath(name: []const u8, buffer: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "gum:")) return null;
    var fields = std.mem.splitScalar(u8, name["gum:".len..], ':');
    const family = fields.next() orelse return null;
    const size = std.fmt.parseFloat(f32, fields.next() orelse return null) catch return null;
    if (!std.math.isFinite(size) or size <= 0) return null;
    const outline = fields.next() orelse return null;
    if (outline.len == 0 or outline[0] != 'o') return null;
    const thickness = std.fmt.parseInt(i32, outline[1..], 10) catch return null;
    const weight = fields.next() orelse return null;
    const slant = fields.next() orelse return null;
    const smoothing = fields.next();
    if (fields.next() != null or
        (!ui.schema.eql(weight, "regular") and !ui.schema.eql(weight, "bold")) or
        (!ui.schema.eql(slant, "upright") and !ui.schema.eql(slant, "italic")) or
        (smoothing != null and !ui.schema.eql(smoothing.?, "noSmooth"))) return null;
    return gum.tree.fontKey(&.{
        .font = if (ui.schema.eql(family, "Default")) "" else family,
        .font_size = size,
        .outline = thickness,
        .bold = ui.schema.eql(weight, "bold"),
        .italic = ui.schema.eql(slant, "italic"),
        .smooth = smoothing == null,
    }, buffer) catch null;
}

fn fl(n: anytype) f32 {
    return @floatFromInt(n);
}

fn nextLine(f: *const gum.data.Font, cps: []const u32, start: usize, limit: ?f32) Line {
    var width: f32 = 0;
    var last_break: ?Line = null;
    var i = start;
    while (i < cps.len) : (i += 1) {
        const cp = cps[i];
        if (cp == '\n') return .{ .end = i, .next = i + 1, .width = width };
        const space = cp == ' ' or cp == '\t';
        if (space and i > start) {
            if (last_break == null or last_break.?.next != i)
                last_break = .{ .end = i, .next = i + 1, .width = width }
            else
                last_break.?.next = i + 1;
        }
        const next_width = width + fl(gum.font.glyph(f, cp).xadvance);
        if (limit != null and next_width > limit.? and i > start) {
            return last_break orelse .{ .end = i, .next = i, .width = width };
        }
        width = next_width;
    }
    return .{ .end = i, .next = i, .width = width };
}

const Coverage = struct { w: u32, h: u32, pixels: []const u8 };

fn coverage(a: Allocator, png: []const u8, outlined: bool) api.Error!Coverage {
    if (png.len < 33 or !ui.schema.eql(png[0..8], "\x89PNG\r\n\x1a\n") or
        !ui.schema.eql(png[12..16], "IHDR") or !ui.schema.eql(png[24..29], &.{ 8, 6, 0, 0, 0 }))
        return error.FontLoad;
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    if (w == 0 or h == 0 or w > 8192 or h > 8192) return error.FontLoad;
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(a);
    var pos: usize = 8;
    while (png.len - pos >= 12) {
        const len = std.mem.readInt(u32, png[pos..][0..4], .big);
        if (len > png.len - pos - 12) return error.FontLoad;
        const tag = png[pos + 4 ..][0..4];
        if (ui.schema.eql(tag, "IDAT")) try compressed.appendSlice(a, png[pos + 8 ..][0..len]);
        if (ui.schema.eql(tag, "IEND")) break;
        pos += @as(usize, len) + 12;
    }
    var reader = Io.Reader.fixed(compressed.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder = std.compress.flate.Decompress.init(&reader, .zlib, &window);
    const stride: usize = @as(usize, w) * 4;
    const prev = try a.alloc(u8, stride);
    defer a.free(prev);
    @memset(prev, 0);
    const row = try a.alloc(u8, stride);
    defer a.free(row);
    const pixels = try a.alloc(u8, @as(usize, w) * h);
    errdefer a.free(pixels);
    for (0..h) |y| {
        const filter = decoder.reader.takeByte() catch return error.FontLoad;
        decoder.reader.readSliceAll(row) catch return error.FontLoad;
        for (row, 0..) |*byte, x| {
            const left = if (x >= 4) row[x - 4] else 0;
            const above = prev[x];
            const corner = if (x >= 4) prev[x - 4] else 0;
            byte.* +%= switch (filter) {
                0 => 0,
                1 => left,
                2 => above,
                3 => @intCast((@as(u16, left) + above) / 2),
                4 => paeth(left, above, corner),
                else => return error.FontLoad,
            };
        }
        for (0..w) |x| {
            const rgba = row[x * 4 ..][0..4];
            pixels[y * w + x] = if (outlined) @intCast((@as(u16, rgba[0]) * rgba[3] + 127) / 255) else rgba[3];
        }
        @memcpy(prev, row);
    }
    if (decoder.reader.takeByte()) |_| {
        return error.FontLoad;
    } else |err| {
        if (err != error.EndOfStream) return error.FontLoad;
    }
    return .{ .w = w, .h = h, .pixels = pixels };
}

fn paeth(left: u8, above: u8, corner: u8) u8 {
    const p = @as(i16, left) + @as(i16, above) - @as(i16, corner);
    const l = @abs(p - left);
    const a = @abs(p - above);
    const c = @abs(p - corner);
    return if (l <= a and l <= c) left else if (a <= c) above else corner;
}

test "style load retries a missing page and transfers coverage through upload batches" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.writeFile(io, .{ .sub_path = "test.fnt", .data =
        \\info outline=0
        \\common lineHeight=9 base=7
        \\page id=0 file="first.png"
        \\page id=1 file="second.png"
        \\char id=65 x=0 y=0 width=1 height=1 xoffset=0 yoffset=0 xadvance=1 page=1
    });
    const page = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\xf8\xff\xff\x7f\x03\x00\x09\x7c\x03\x7e\x4e\xbb\x1b\x5d\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    try directory.dir.writeFile(io, .{ .sub_path = "first.png", .data = page });
    var adapter = BMFont.init(a, io, directory.dir);
    defer adapter.deinit();
    const api_engine = adapter.engine();
    try std.testing.expectError(error.FontLoad, api_engine.style("gum-fnt:test.fnt"));
    try std.testing.expectEqualStrings("second.png", std.fs.path.basename(adapter.failedFile().?));
    try std.testing.expectEqual(@as(usize, 0), adapter.pages.items.len);
    try std.testing.expectEqual(@as(usize, 0), api_engine.takeUploads().len);

    try directory.dir.writeFile(io, .{ .sub_path = "second.png", .data = page });
    const id = try api_engine.style("gum-fnt:test.fnt");
    try std.testing.expectEqual(id, try api_engine.style("gum-fnt:test.fnt"));
    const batch = api_engine.takeUploads();
    try std.testing.expectEqual(@as(usize, 2), batch.len);
    try std.testing.expectEqualSlices(u8, &.{128}, batch[1].pixels);
    try std.testing.expectEqual(@as(usize, 0), api_engine.takeUploads().len);

    const shaped = try api_engine.layout(&.{ .style = id, .text = "A", .max_width = null });
    defer api_engine.release(shaped.id);
    try std.testing.expectEqual(@as(f32, 1), shaped.metrics.w);
    try std.testing.expectEqual(@as(u16, 1), api_engine.glyphs(shaped.id)[0].atlas);
}
