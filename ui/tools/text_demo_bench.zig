const std = @import("std");
const text = @import("gk_ui_text");
const clock = std.Io.Clock.awake;

pub fn main(init: std.process.Init) !void {
    const plain = try measure(init, false);
    report("plain", plain);

    const markup = "<b>静かな朝、窓から入る光が机の上を照らします。</b>" ++
        "<size=120%><color=#8B2E5C>日本語の文章は、句読点と文字の間で</color></size>" ++
        "<link=help>自然に折り返されます。</link>";
    const paragraph = try parse(init.arena.allocator(), markup);
    try measureCold(init, paragraph.text, null, .{}, "");
    report("rich", try measure(init, true));
    try measureCold(init, paragraph.text, paragraph.attrs, .{}, "");
    try measureCold(init, paragraph.text, null, .{ .raster_threads = 0 }, " (raster threads off)");
    try measurePrewarmed(init, paragraph.text);
    try measurePrewarmAt(init, paragraph.text, null, "");
    try measurePrewarmAt(init, paragraph.text, 0, " (raster threads off)");
}

/// `prewarmAt` of the paragraph on fresh engines: the reserved-layout path a game's string-table warm-up takes.
fn measurePrewarmAt(init: std.process.Init, value: []const u8, threads: ?u8, note: []const u8) !void {
    var times: [15]u64 = undefined;
    for (&times) |*ns| {
        var fresh = try text.Engine.init(init.gpa, init.io, .{ .raster_threads = threads });
        defer fresh.deinit();
        try fresh.loadCatalog(text.bundled_catalog);
        const body = try fresh.apiEngine().style("body");
        const start = clock.now(init.io);
        _ = try fresh.prewarmAt(body, &.{value}, .{ .lang = "ja", .max_width = 390 });
        ns.* = @intCast(start.durationTo(clock.now(init.io)).toNanoseconds());
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("ReleaseFast prewarmAt Japanese paragraph{s}: median {d} us over {d} fresh engines\n", .{ note, times[times.len / 2] / 1000, times.len });
}

fn measureCold(init: std.process.Init, value: []const u8, attrs: ?text.api.Attributes, options: text.Options, note: []const u8) !void {
    var cold: [15]u64 = undefined;
    var cold_bytes: [cold.len]usize = undefined;
    var cold_atlas: usize = 0;
    for (&cold, &cold_bytes) |*ns, *bytes| {
        var counting = std.testing.FailingAllocator.init(init.gpa, .{});
        var fresh = try text.Engine.init(counting.allocator(), init.io, options);
        defer fresh.deinit();
        try fresh.loadCatalog(text.bundled_catalog);
        const api = fresh.apiEngine();
        const body = try api.style("body");
        const before_bytes = counting.allocated_bytes;
        const start = clock.now(init.io);
        const layout = try api.layout(&.{ .style = body, .text = value, .rich = attrs, .lang = "ja", .max_width = 390 });
        ns.* = @intCast(start.durationTo(clock.now(init.io)).toNanoseconds());
        bytes.* = counting.allocated_bytes - before_bytes;
        cold_atlas = fresh.stats().atlas_bytes;
        api.release(layout.id);
    }
    std.mem.sort(u64, &cold, {}, std.sort.asc(u64));
    std.mem.sort(usize, &cold_bytes, {}, std.sort.asc(usize));
    std.debug.print("ReleaseFast cold {s} Japanese paragraph{s}: median {d} us, {d} median Zig bytes/layout, {d} atlas bytes, {d} fresh engines\n", .{
        if (attrs == null) "plain" else "rich", note, cold[cold.len / 2] / 1000, cold_bytes[cold.len / 2], cold_atlas, cold.len,
    });
}

/// A game's load or locale change: prewarm the paragraph's characters plus Latin, then open the screen.
fn measurePrewarmed(init: std.process.Init, value: []const u8) !void {
    const set: text.Engine.PrewarmSet = .{ .scripts = &.{.latin}, .glyphs = value, .lang = "ja" };
    var blocking: [15]u64 = undefined;
    var start_cost: [blocking.len]u64 = undefined;
    var step_max: [blocking.len]u64 = undefined;
    var polls: [blocking.len]u64 = undefined;
    var first: [blocking.len]u64 = undefined;
    var first_bytes: [blocking.len]usize = undefined;
    var glyphs: [blocking.len]usize = undefined;
    for (0..blocking.len) |i| {
        var counting = std.testing.FailingAllocator.init(init.gpa, .{});
        var fresh = try text.Engine.init(counting.allocator(), init.io, .{});
        defer fresh.deinit();
        try fresh.loadCatalog(text.bundled_catalog);
        const t0 = clock.now(init.io);
        _ = try fresh.prewarmSet(set);
        blocking[i] = @intCast(t0.durationTo(clock.now(init.io)).toNanoseconds());
        glyphs[i] = fresh.atlas.lookup.count();
        const api = fresh.apiEngine();
        const body = try api.style("body");
        const before = counting.allocated_bytes;
        const t1 = clock.now(init.io);
        const layout = try api.layout(&.{ .style = body, .text = value, .lang = "ja", .max_width = 390 });
        first[i] = @intCast(t1.durationTo(clock.now(init.io)).toNanoseconds());
        first_bytes[i] = counting.allocated_bytes - before;
        api.release(layout.id);
    }
    for (0..blocking.len) |i| {
        var fresh = try text.Engine.init(init.gpa, init.io, .{});
        defer fresh.deinit();
        try fresh.loadCatalog(text.bundled_catalog);
        const t0 = clock.now(init.io);
        try fresh.prewarmStart(set);
        start_cost[i] = @intCast(t0.durationTo(clock.now(init.io)).toNanoseconds());
        var worst: u64 = 0;
        var count: u64 = 0;
        while (true) {
            const t = clock.now(init.io);
            const state = try fresh.prewarmPoll(64);
            worst = @max(worst, @as(u64, @intCast(t.durationTo(clock.now(init.io)).toNanoseconds())));
            count += 1;
            if (state == .done) break;
            // A frame of other work: the raster threads run beside it.
            const frame = clock.now(init.io);
            while (frame.durationTo(clock.now(init.io)).toNanoseconds() < 500_000) {}
        }
        step_max[i] = worst;
        polls[i] = count;
    }
    var serial: [5]u64 = undefined;
    for (&serial) |*ns| {
        var fresh = try text.Engine.init(init.gpa, init.io, .{ .raster_threads = 0 });
        defer fresh.deinit();
        try fresh.loadCatalog(text.bundled_catalog);
        const t0 = clock.now(init.io);
        _ = try fresh.prewarmSet(set);
        ns.* = @intCast(t0.durationTo(clock.now(init.io)).toNanoseconds());
    }
    std.mem.sort(u64, &serial, {}, std.sort.asc(u64));
    std.debug.print("ReleaseFast prewarm same set, raster threads off: blocking median {d} us over {d} fresh engines\n", .{ serial[serial.len / 2] / 1000, serial.len });
    std.mem.sort(usize, &first_bytes, {}, std.sort.asc(usize));
    std.mem.sort(u64, &blocking, {}, std.sort.asc(u64));
    std.mem.sort(u64, &first, {}, std.sort.asc(u64));
    std.mem.sort(u64, &start_cost, {}, std.sort.asc(u64));
    std.mem.sort(u64, &step_max, {}, std.sort.asc(u64));
    std.mem.sort(u64, &polls, {}, std.sort.asc(u64));
    std.debug.print("ReleaseFast prewarm Latin + Japanese paragraph ({d} glyphs resident): blocking median {d} us; first layout after prewarm median {d} us, {d} median Zig bytes\n", .{
        glyphs[0], blocking[blocking.len / 2] / 1000, first[first.len / 2] / 1000, first_bytes[first_bytes.len / 2],
    });
    std.debug.print("ReleaseFast prewarm async: start median {d} us, worst poll step median {d} us over {d} polls of 64 glyphs\n", .{
        start_cost[start_cost.len / 2] / 1000, step_max[step_max.len / 2] / 1000, polls[polls.len / 2],
    });
}

const Result = struct { median: u64, p95: u64, hits: usize, lookups: usize, bytes: usize, atlas: usize, quads: usize };

fn measure(init: std.process.Init, rich: bool) !Result {
    const a = init.arena.allocator();
    var counting = std.testing.FailingAllocator.init(init.gpa, .{});
    var engine = try text.Engine.init(counting.allocator(), init.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body");
    var inputs: [200]text.rich.Attributed = undefined;
    for (&inputs, 0..) |*input, i| {
        const markup = try std.fmt.allocPrint(a, "<color=#3268AE>Entry {d}</color>: <link=help>office Tiếng Việt 日本語。</link>", .{i});
        input.* = try parse(a, markup);
    }
    var layouts: [inputs.len]text.api.LayoutId = undefined;
    var warm: [101]u64 = undefined;
    var count: usize = 0;
    var before: text.Stats = undefined;
    var before_bytes: usize = 0;
    for (0..warm.len + 10) |i| {
        const start = clock.now(init.io);
        for (inputs, &layouts) |input, *id| {
            id.* = (try api.layout(&.{
                .style = style,
                .text = input.text,
                .rich = if (rich) input.attrs else null,
                .max_width = 310,
            })).id;
            count += api.glyphs(id.*).len;
        }
        const elapsed = start.durationTo(clock.now(init.io)).toNanoseconds();
        var l = layouts.len;
        while (l > 0) {
            l -= 1;
            api.release(layouts[l]);
        }
        const uploads = api.takeUploads();
        if (i == 9) {
            before = engine.stats();
            before_bytes = counting.allocated_bytes;
            count = 0;
        }
        if (i >= 10) {
            if (uploads.len != 0) return error.UnexpectedUpload;
            warm[i - 10] = @intCast(elapsed);
        }
    }
    std.mem.sort(u64, &warm, {}, std.sort.asc(u64));
    const after = engine.stats();
    const hits = after.shaped_hits - before.shaped_hits;
    return .{
        .median = warm[warm.len / 2] / 1000,
        .p95 = warm[warm.len * 95 / 100] / 1000,
        .hits = hits,
        .lookups = hits + after.shaped_misses - before.shaped_misses,
        .bytes = counting.allocated_bytes - before_bytes,
        .atlas = after.atlas_bytes,
        .quads = count,
    };
}

fn parse(a: std.mem.Allocator, markup: []const u8) !text.rich.Attributed {
    const args: text.rich.Arguments = @splat(null);
    var diag: text.rich.Diagnostic = undefined;
    return text.rich.parse(markup, .{}, args, try (try text.rich.Capacity.markup(markup, args)).alloc(a), &diag);
}

fn report(label: []const u8, result: Result) void {
    std.debug.print("ReleaseFast warm 200-string {s} screen: median {d} us, p95 {d} us, {d}/{d} word hits, {d} Zig bytes, {d} atlas bytes, {d} quads across 101 frames\n", .{
        label, result.median, result.p95, result.hits, result.lookups, result.bytes, result.atlas, result.quads,
    });
}
