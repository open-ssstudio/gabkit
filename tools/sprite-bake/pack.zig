const std = @import("std");
const anim = @import("gk_anim");
const png = @import("png.zig");
const diagnostics = @import("diagnostics.zig");
const Allocator = std.mem.Allocator;

pub const Source = struct {
    name: []const u8,
    image: png.Image,
    source_w: u16,
    source_h: u16,
    trim_x: u16 = 0,
    trim_y: u16 = 0,
    pivot_x: f32,
    pivot_y: f32,
    duration_ms: ?u32 = null,
};

const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16,
    h: u16,

    fn right(r: Rect) u16 {
        return r.x + r.w;
    }

    fn bottom(r: Rect) u16 {
        return r.y + r.h;
    }

    fn contains(r: Rect, inner: Rect) bool {
        return r.x <= inner.x and r.y <= inner.y and r.right() >= inner.right() and r.bottom() >= inner.bottom();
    }

    fn overlaps(r: Rect, other: Rect) bool {
        return r.x < other.right() and other.x < r.right() and r.y < other.bottom() and other.y < r.bottom();
    }
};

const Tile = struct {
    image: png.Image,
    page: u16 = 0,
    rect: Rect = undefined,
};

const Bin = struct {
    free: std.ArrayList(Rect) = .empty,
    width: u16 = 0,
    height: u16 = 0,

    fn place(bin: *Bin, a: Allocator, used: Rect) !void {
        bin.width = @max(bin.width, used.right());
        bin.height = @max(bin.height, used.bottom());
        var i = bin.free.items.len;
        while (i > 0) {
            i -= 1;
            const r = bin.free.items[i];
            if (!r.overlaps(used)) continue;
            _ = bin.free.orderedRemove(i);
            if (used.x > r.x) try bin.free.append(a, .{ .x = r.x, .y = r.y, .w = used.x - r.x, .h = r.h });
            if (used.y > r.y) try bin.free.append(a, .{ .x = r.x, .y = r.y, .w = r.w, .h = used.y - r.y });
            if (used.right() < r.right()) try bin.free.append(a, .{ .x = used.right(), .y = r.y, .w = r.right() - used.right(), .h = r.h });
            if (used.bottom() < r.bottom()) try bin.free.append(a, .{ .x = r.x, .y = used.bottom(), .w = r.w, .h = r.bottom() - used.bottom() });
        }
        i = 0;
        while (i < bin.free.items.len) {
            const r = bin.free.items[i];
            for (bin.free.items, 0..) |other, j| {
                if (j == i or !other.contains(r)) continue;
                if (!r.contains(other) or j < i) break;
            } else {
                i += 1;
                continue;
            }
            _ = bin.free.orderedRemove(i);
        }
    }
};

pub const Options = struct { page_size: u16 = 2048, padding: u16 = 1, premultiply: bool = true };
pub const Result = struct { regions: []anim.Region, images: []png.Image };

pub fn validateScale(scale: f64) error{InvalidScale}!void {
    if (!(scale > 0 and scale <= 1)) return error.InvalidScale;
}

/// All allocations belong to the bake arena.
pub fn pack(a: Allocator, sources: []const Source, opts: Options, scale: f64) !Result {
    try validateScale(scale);
    if (opts.page_size == 0 or opts.page_size > 4096 or opts.padding == 0 or @as(u32, opts.padding) * 2 >= opts.page_size)
        return error.InvalidPackingOptions;
    const regions = try a.alloc(anim.Region, sources.len);
    const tile_ids = try a.alloc(usize, sources.len);
    var tiles: std.ArrayList(Tile) = .empty;
    var by_pixels: std.StringHashMapUnmanaged(usize) = .empty;
    for (sources, regions, tile_ids) |original, *region, *tile_id| {
        const source = if (scale == 1) original else try downscale(a, original, scale, opts.premultiply);
        const trimmed = try trim(a, source.image);
        const image = trimmed.image;
        if (@as(u32, image.width) + 2 * @as(u32, opts.padding) > opts.page_size or
            @as(u32, image.height) + 2 * @as(u32, opts.padding) > opts.page_size)
        {
            diagnostics.err("frame '{s}' trims to {d}x{d}, too large for a {d}px page with {d}px extrusion", .{
                source.name, image.width, image.height, opts.page_size, opts.padding,
            });
            return error.OversizedFrame;
        }
        const key = try a.alloc(u8, 4 + image.pixels.len * 4);
        std.mem.writeInt(u16, key[0..2], image.width, .little);
        std.mem.writeInt(u16, key[2..4], image.height, .little);
        @memcpy(key[4..], std.mem.sliceAsBytes(image.pixels));
        const entry = try by_pixels.getOrPut(a, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = tiles.items.len;
            try tiles.append(a, .{ .image = image });
        }
        tile_id.* = entry.value_ptr.*;
        region.* = .{
            .page = 0,
            .x = 0,
            .y = 0,
            .w = image.width,
            .h = image.height,
            .trim_x = source.trim_x + trimmed.x,
            .trim_y = source.trim_y + trimmed.y,
            .source_w = source.source_w,
            .source_h = source.source_h,
            .pivot_x = source.pivot_x,
            .pivot_y = source.pivot_y,
        };
    }

    const order = try a.alloc(usize, tiles.items.len);
    for (order, 0..) |*id, i| id.* = i;
    std.mem.sortUnstable(usize, order, tiles.items, struct {
        fn less(items: []Tile, l: usize, r: usize) bool {
            const lhs = items[l].image;
            const rhs = items[r].image;
            const long_l = @max(lhs.width, lhs.height);
            const long_r = @max(rhs.width, rhs.height);
            if (long_l != long_r) return long_l > long_r;
            const short_l = @min(lhs.width, lhs.height);
            const short_r = @min(rhs.width, rhs.height);
            if (short_l != short_r) return short_l > short_r;
            return l < r;
        }
    }.less);

    var bins: std.ArrayList(Bin) = .empty;
    for (order) |id| {
        const tile = &tiles.items[id];
        const w = tile.image.width + 2 * opts.padding;
        const h = tile.image.height + 2 * opts.padding;
        var page: usize = bins.items.len;
        var used: Rect = .{ .w = w, .h = h };
        var short: u16 = std.math.maxInt(u16);
        var long: u16 = std.math.maxInt(u16);
        for (bins.items, 0..) |bin, index| {
            for (bin.free.items) |r| {
                if (w > r.w or h > r.h) continue;
                const s = @min(r.w - w, r.h - h);
                const l = @max(r.w - w, r.h - h);
                if (s > short or (s == short and l >= long)) continue;
                page = index;
                used.x = r.x;
                used.y = r.y;
                short = s;
                long = l;
            }
        }
        if (page == bins.items.len) {
            if (page > std.math.maxInt(u16)) return error.TooManyPages;
            var bin: Bin = .{};
            try bin.free.append(a, .{ .w = opts.page_size, .h = opts.page_size });
            try bins.append(a, bin);
        }
        try bins.items[page].place(a, used);
        tile.page = @intCast(page);
        tile.rect = used;
    }
    for (regions, tile_ids) |*region, id| {
        const tile = tiles.items[id];
        region.page = tile.page;
        region.x = tile.rect.x + opts.padding;
        region.y = tile.rect.y + opts.padding;
    }
    const images = try a.alloc(png.Image, bins.items.len);
    const pixels = try a.alloc([]png.Pixel, bins.items.len);
    for (bins.items, images, pixels) |bin, *image, *data| {
        data.* = try a.alloc(png.Pixel, @as(usize, bin.width) * bin.height);
        @memset(data.*, @splat(0));
        image.* = .{ .width = bin.width, .height = bin.height, .pixels = data.* };
    }
    for (tiles.items) |tile| {
        const page = images[tile.page];
        for (0..tile.rect.h) |y| {
            const sy: usize = @min(y -| opts.padding, tile.image.height - 1);
            for (0..tile.rect.w) |x| {
                const sx: usize = @min(x -| opts.padding, tile.image.width - 1);
                var sample = tile.image.pixels[sy * tile.image.width + sx];
                if (opts.premultiply and scale == 1) {
                    for (sample[0..3]) |*channel| channel.* = @intCast((@as(u16, channel.*) * sample[3] + 127) / 255);
                }
                pixels[tile.page][(@as(usize, tile.rect.y) + y) * page.width + tile.rect.x + x] = sample;
            }
        }
    }
    return .{ .regions = regions, .images = images };
}

fn scaledSize(size: u16, scale: f64) u16 {
    return @max(1, @as(u16, @intFromFloat(@round(@as(f64, @floatFromInt(size)) * scale))));
}

fn scaledPivot(pivot: f32, old_size: u16, new_size: u16) f32 {
    const numerator = @as(f64, pivot) * @as(f64, @floatFromInt(new_size));
    return @floatCast(numerator / @as(f64, @floatFromInt(old_size)));
}

fn downscale(a: Allocator, src: Source, scale: f64, premultiply: bool) !Source {
    const w: usize = scaledSize(src.source_w, scale);
    const h: usize = scaledSize(src.source_h, scale);
    const left: usize = src.trim_x;
    const top: usize = src.trim_y;
    const right = left + src.image.width;
    const bottom = top + src.image.height;

    // Filter on the full source grid, allocating only boxes that intersect the crop.
    // In integer grid units, an input texel is w by h and an output texel is source_w by source_h.
    const x0 = left * w / src.source_w;
    const y0 = top * h / src.source_h;
    const x1 = (right * w - 1) / src.source_w + 1;
    const y1 = (bottom * h - 1) / src.source_h + 1;
    const pixels = try a.alloc(png.Pixel, (x1 - x0) * (y1 - y0));
    const area = @as(u64, src.source_w) * src.source_h;
    for (y0..y1) |y| {
        const start_y = @max(y * src.source_h, top * h);
        const end_y = @min((y + 1) * src.source_h, bottom * h);
        for (x0..x1) |x| {
            const start_x = @max(x * src.source_w, left * w);
            const end_x = @min((x + 1) * src.source_w, right * w);
            var alpha: u64 = 0;
            var rgb: [3]u64 = @splat(0);
            for (start_y / h..(end_y - 1) / h + 1) |sy| {
                const overlap_y = @min(end_y, (sy + 1) * h) - @max(start_y, sy * h);
                for (start_x / w..(end_x - 1) / w + 1) |sx| {
                    const overlap_x = @min(end_x, (sx + 1) * w) - @max(start_x, sx * w);
                    const pixel = src.image.pixels[(sy - top) * src.image.width + sx - left];
                    const weight = @as(u64, overlap_x) * overlap_y * pixel[3];
                    alpha += weight;
                    for (&rgb, pixel[0..3]) |*sum, channel| sum.* += weight * channel;
                }
            }
            const out = &pixels[(y - y0) * (x1 - x0) + x - x0];
            out.* = .{ 0, 0, 0, @intCast((alpha + area / 2) / area) };
            if (out[3] != 0) {
                const divisor = if (premultiply) area * 255 else alpha;
                for (out[0..3], rgb) |*channel, sum| channel.* = @intCast((sum + divisor / 2) / divisor);
            }
        }
    }
    var dst = src;
    dst.image = .{ .width = @intCast(x1 - x0), .height = @intCast(y1 - y0), .pixels = pixels };
    dst.source_w = @intCast(w);
    dst.source_h = @intCast(h);
    dst.trim_x = @intCast(x0);
    dst.trim_y = @intCast(y0);
    dst.pivot_x = scaledPivot(src.pivot_x, src.source_w, dst.source_w);
    dst.pivot_y = scaledPivot(src.pivot_y, src.source_h, dst.source_h);
    return dst;
}

fn trim(a: Allocator, image: png.Image) !struct { x: u16, y: u16, image: png.Image } {
    var x0 = image.width;
    var y0 = image.height;
    var x1: u16 = 0;
    var y1: u16 = 0;
    for (image.pixels, 0..) |pixel, i| {
        if (pixel[3] == 0) continue;
        const x: u16 = @intCast(i % image.width);
        const y: u16 = @intCast(i / image.width);
        x0 = @min(x, x0);
        y0 = @min(y, y0);
        x1 = @max(x + 1, x1);
        y1 = @max(y + 1, y1);
    }
    if (x1 == 0) return .{ .x = 0, .y = 0, .image = .{ .width = 1, .height = 1, .pixels = &.{@splat(0)} } };
    const w = x1 - x0;
    const h = y1 - y0;
    if (w == image.width and h == image.height) return .{ .x = 0, .y = 0, .image = image };
    const pixels = try a.alloc(png.Pixel, @as(usize, w) * h);
    for (0..h) |y| {
        @memcpy(pixels[y * w ..][0..w], image.pixels[(y + y0) * image.width + x0 ..][0..w]);
    }
    return .{ .x = x0, .y = y0, .image = .{ .width = w, .height = h, .pixels = pixels } };
}
