//! Pixel diff of two PNGs: per-channel tolerance, maximum differing-pixel ratio, and a diff image.
//! PNG decoding goes through raylib `LoadImage` (no window needed).

const std = @import("std");
const rl = @import("rl");
const renderer = @import("renderer.zig");

pub const Options = struct {
    /// A pixel differs when any channel differs by more than this.
    tolerance: u8 = 0,
    /// The comparison passes when differing / total <= max_ratio.
    max_ratio: f64 = 0,
};

pub const Result = struct {
    differing: u64,
    total: u64,
    max_delta: u8,
    pass: bool,

    pub fn ratio(r: Result) f64 {
        return if (r.total == 0) 0 else @as(f64, @floatFromInt(r.differing)) / @as(f64, @floatFromInt(r.total));
    }
};

/// Compares two same-size RGBA8 buffers. `diff_out` (same length), when given, receives the diff image: matching
/// pixels as a dimmed grayscale of `b`, differing pixels in red (brighter = larger delta).
pub fn compareRgba(a: []const u8, b: []const u8, opts: Options, diff_out: ?[]u8) Result {
    std.debug.assert(a.len == b.len and a.len % 4 == 0);
    var differing: u64 = 0;
    var max_delta: u8 = 0;
    const total = a.len / 4;
    for (0..total) |i| {
        const pa = a[i * 4 ..][0..4];
        const pb = b[i * 4 ..][0..4];
        var delta: u8 = 0;
        for (pa, pb) |ca, cb| delta = @max(delta, if (ca > cb) ca - cb else cb - ca);
        max_delta = @max(max_delta, delta);
        const bad = delta > opts.tolerance;
        if (bad) differing += 1;
        if (diff_out) |d| {
            const o = d[i * 4 ..][0..4];
            if (bad) {
                o.* = .{ @intCast(@min(255, 128 + @as(u32, delta) / 2)), 0, 0, 255 };
            } else {
                const luma: u8 = @intCast((@as(u32, pb[0]) * 77 + @as(u32, pb[1]) * 150 + @as(u32, pb[2]) * 29) >> 10);
                o.* = .{ luma, luma, luma, 255 };
            }
        }
    }
    const r: Result = .{ .differing = differing, .total = total, .max_delta = max_delta, .pass = false };
    var out = r;
    out.pass = r.ratio() <= opts.max_ratio;
    return out;
}

pub const Error = error{ LoadFailed, SizeMismatch, ExportFailed, OutOfMemory };

pub const LoadedImage = struct {
    img: rl.Image,
    width: u32,
    height: u32,

    pub fn pixels(l: LoadedImage) []const u8 {
        const p: [*]const u8 = @ptrCast(l.img.data.?);
        return p[0 .. l.width * l.height * 4];
    }
    pub fn deinit(l: LoadedImage) void {
        rl.UnloadImage(l.img);
    }
};

pub fn loadRgba(path: [:0]const u8) Error!LoadedImage {
    var img = rl.LoadImage(path.ptr);
    if (img.data == null) return error.LoadFailed;
    rl.ImageFormat(&img, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8);
    return .{ .img = img, .width = @intCast(img.width), .height = @intCast(img.height) };
}

/// Compares two PNG files and writes the diff image to `diff_path` when given.
pub fn compareFiles(
    gpa: std.mem.Allocator,
    a_path: [:0]const u8,
    b_path: [:0]const u8,
    diff_path: ?[:0]const u8,
    opts: Options,
) Error!Result {
    const a = try loadRgba(a_path);
    defer a.deinit();
    const b = try loadRgba(b_path);
    defer b.deinit();
    if (a.width != b.width or a.height != b.height) return error.SizeMismatch;
    const buf: ?[]u8 = if (diff_path != null) try gpa.alloc(u8, a.pixels().len) else null;
    defer if (buf) |x| gpa.free(x);
    const res = compareRgba(a.pixels(), b.pixels(), opts, buf);
    if (diff_path) |p| try renderer.writePng(buf.?, a.width, a.height, p);
    return res;
}

test "compareRgba tolerance and ratio" {
    const a = [_]u8{ 10, 10, 10, 255, 100, 100, 100, 255 };
    const b = [_]u8{ 12, 10, 10, 255, 100, 100, 140, 255 };
    var d: [8]u8 = undefined;
    const strict = compareRgba(&a, &b, .{}, &d);
    try std.testing.expectEqual(@as(u64, 2), strict.differing);
    try std.testing.expectEqual(@as(u8, 40), strict.max_delta);
    try std.testing.expect(!strict.pass);
    const tol = compareRgba(&a, &b, .{ .tolerance = 2 }, null);
    try std.testing.expectEqual(@as(u64, 1), tol.differing);
    try std.testing.expect(!tol.pass);
    const lenient = compareRgba(&a, &b, .{ .tolerance = 2, .max_ratio = 0.5 }, null);
    try std.testing.expect(lenient.pass);
    // differing pixel is red in the diff image, matching pixel gray
    try std.testing.expect(d[0] > 128 and d[1] == 0);
}
