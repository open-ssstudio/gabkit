const std = @import("std");
const text = @import("gk_ui_text");
const japanese = @import("text_demo_samples.zig").paragraphs[2];
const clock = std.Io.Clock.awake;

pub fn main(init: std.process.Init) !void {
    var engine = try text.Engine.init(init.gpa, init.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body");
    var strings: [200][]const u8 = undefined;
    var buffers: [200][100]u8 = undefined;
    for (&strings, &buffers, 0..) |*string, *buf, i| {
        string.* = try std.fmt.bufPrint(buf, "Entry {d}: office Tiếng Việt 日本語。", .{i});
    }

    var cold: [15]u64 = undefined;
    var cold_atlas: usize = 0;
    for (&cold) |*ns| {
        var fresh = try text.Engine.init(init.gpa, init.io, .{});
        defer fresh.deinit();
        try fresh.loadCatalog(text.bundled_catalog);
        const fresh_api = fresh.apiEngine();
        const body = try fresh_api.style("body");
        const start = clock.now(init.io);
        const layout = try fresh_api.layout(&.{ .style = body, .text = japanese.text, .lang = japanese.lang, .max_width = 390 });
        ns.* = @intCast(start.durationTo(clock.now(init.io)).toNanoseconds());
        cold_atlas = fresh.stats().atlas_bytes;
        fresh_api.release(layout.id);
    }

    try engine.prewarm(style, &strings);
    _ = api.takeUploads();
    var layouts: [strings.len]text.api.LayoutId = undefined;
    var warm: [101]u64 = undefined;
    var count: usize = 0;
    const before = engine.stats();
    for (&warm) |*ns| {
        const start = clock.now(init.io);
        for (strings, &layouts) |string, *id| {
            id.* = (try api.layout(&.{ .style = style, .text = string, .max_width = 310 })).id;
            count += api.glyphs(id.*).len;
        }
        ns.* = @intCast(start.durationTo(clock.now(init.io)).toNanoseconds());
        var i = layouts.len;
        while (i > 0) {
            i -= 1;
            api.release(layouts[i]);
        }
        if (api.takeUploads().len != 0) return error.UnexpectedUpload;
    }
    std.mem.sort(u64, &warm, {}, std.sort.asc(u64));
    std.mem.sort(u64, &cold, {}, std.sort.asc(u64));
    const after = engine.stats();
    const hits = after.shaped_hits - before.shaped_hits;
    const misses = after.shaped_misses - before.shaped_misses;
    std.debug.print("ReleaseFast warm 200-string screen: median {d} us, p95 {d} us, {d}/{d} word hits, {d} atlas bytes, {d} quads across {d} frames\n", .{
        warm[warm.len / 2] / 1000, warm[warm.len * 95 / 100] / 1000, hits, hits + misses, after.atlas_bytes, count, warm.len,
    });
    std.debug.print("ReleaseFast cold Japanese paragraph: median {d} us, {d} atlas bytes, {d} fresh engines\n", .{
        cold[cold.len / 2] / 1000, cold_atlas, cold.len,
    });
}
