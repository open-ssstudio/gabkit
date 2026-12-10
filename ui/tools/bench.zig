const std = @import("std");
const ui = @import("gk_ui");
const fonts = @import("font_assets.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !void {
    try @import("cli.zig").main(init, "ui-bench", run);
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len == 2 and ui.schema.eql(args[0], "--load")) {
        try measureLoad(init, args[1], out);
        return 0;
    }
    if (args.len >= 1 and args.len <= 2 and ui.schema.eql(args[0], "--clips")) {
        const frames = if (args.len == 2) try std.fmt.parseInt(usize, args[1], 10) else 2000;
        if (frames == 0) return error.InvalidFrames;
        try benchClips(init, frames, out);
        return 0;
    }
    if (args.len < 6) {
        try err.writeAll("usage: ui-bench <file.uib> <element> <W> <H> <font asset root> <text/path> [frames]\n");
        try err.writeAll("       ui-bench <file.uib> <element> <W> <H> <font asset root> --verify <steps> [--batch N] [seed ...]\n");
        try err.writeAll("       ui-bench --load <file.uib>\n");
        try err.writeAll("       ui-bench --clips [frames]\n");
        return 2;
    }
    var count: Counting = .{ .parent = init.gpa };
    const a = count.allocator();
    const io = init.io;
    const bytes = try Io.Dir.cwd().readFileAlloc(io, args[0], a, .limited(1 << 30));
    defer a.free(bytes);
    const catalog = try fonts.readCatalog(init, args[0], null, err);
    var project = try ui.Project.loadWithCatalog(a, bytes, catalog);
    defer project.deinit();
    var engine = try fonts.load(init, a, project, catalog, args[4], err);
    defer engine.deinit();
    const pixels: [2]f32 = .{ try std.fmt.parseFloat(f32, args[2]), try std.fmt.parseFloat(f32, args[3]) };
    if (ui.schema.eql(args[5], "--verify")) {
        if (args.len < 7) return error.InvalidArguments;
        const steps = try std.fmt.parseInt(usize, args[6], 10);
        var tail = args[7..];
        var batch: usize = 1;
        if (tail.len != 0 and ui.schema.eql(tail[0], "--batch")) {
            if (tail.len < 2) return error.InvalidArguments;
            batch = try std.fmt.parseInt(usize, tail[1], 10);
            if (batch == 0) return error.InvalidArguments;
            tail = tail[2..];
        }
        const seeds: []const [:0]const u8 = if (tail.len == 0) &.{ "1", "42", "9001" } else tail;
        for (seeds) |value| {
            const seed = try std.fmt.parseInt(u64, value, 0);
            var twin = try ui.twin.Twin.init(a, project.model, args[1], engine.apiEngine(), pixels);
            defer twin.deinit();
            twin.batch = batch;
            errdefer err.print("{s}: seed {d}, step {d}, op {d}, node {d}\n", .{
                args[1], seed, twin.steps, twin.last_operation, twin.last_node,
            }) catch {};
            try twin.check();
            var random = std.Random.DefaultPrng.init(seed);
            for (0..steps) |_| {
                try twin.step(random.random());
                _ = engine.takeUploads();
            }
            try twin.check();
            _ = engine.takeUploads();
            try out.print("{s}: seed {d}, {d} identical writes in batches of {d} ({d} patched, {d} rebuilt)\n", .{
                args[1], seed, steps, batch, twin.cache.patches, twin.cache.rebuilds,
            });
        }
        return 0;
    }
    if (args.len > 7) return error.UnknownOption;
    const frames = if (args.len == 7) try std.fmt.parseInt(usize, args[6], 10) else 2000;
    if (frames == 0) return error.InvalidFrames;
    const options: ui.host.Options = .{ .pixels = pixels, .engine = engine.apiEngine() };
    var screen = try project.create(a, args[1], options);
    defer screen.deinit();
    const target = screen.runtime.find(args[5]) orelse blk: {
        const dot = std.mem.lastIndexOfScalar(u8, args[5], '.') orelse return error.UnknownTextNode;
        const scope = screen.runtime.find(args[5][0..dot]) orelse return error.UnknownTextNode;
        const address = screen.runtime.exposure(scope, args[5][dot + 1 ..]) orelse return error.UnknownTextNode;
        if (address.prop != .text) return error.UnknownTextNode;
        break :blk address.id;
    };
    const body_style = (screen.runtime.readNode(target).?.p.text orelse return error.UnknownTextNode).style;

    const list = try listBlob(a, body_style);
    defer a.free(list);
    var list_project = try ui.Project.load(a, list);
    defer list_project.deinit();
    var rows = try list_project.create(a, "List", options);
    defer rows.deinit();
    var ids: [50]ui.host.Id = undefined;
    for (&ids) |*id| id.* = try rows.addItem(1, "Row");

    var large_rows = try list_project.create(a, "List", .{
        .pixels = pixels,
        .engine = options.engine,
        .max_nodes = 2 + 500 * 11,
    });
    defer large_rows.deinit();
    for (0..500) |_| _ = try large_rows.addItem(1, "Row");
    _ = try rows.frame();
    _ = try large_rows.frame();
    _ = try screen.frame();

    var bench: Bench = .{
        .screen = &screen,
        .list = &rows,
        .large_list = &large_rows,
        .target = target,
        .ids = ids,
        .scroll_distance = @max(0, (try large_rows.read(1)).rect.h - (try large_rows.read(0)).rect.h),
    };
    try out.print("{s}, {d} frames per sample, 7 samples, ReleaseFast\n", .{ args[1], frames });
    try out.writeAll("List workloads: 11 nodes per row, default cap for 50 rows, 5502-node cap for 500 rows\n");
    for (std.enums.values(Bench.Case)) |case| {
        const full_scroll = case == .scroll_500_full;
        const sample_frames = if (full_scroll) Bench.full_scroll_frames else frames;
        const scroll_cache = if (bench.scrollList(case)) |scrolled| &scrolled.cache else null;
        for (0..if (full_scroll) sample_frames else 64) |i| try bench.step(case, i);
        const patches_before = if (scroll_cache) |cache| cache.patches else 0;
        const rebuilds_before = if (scroll_cache) |cache| cache.rebuilds else 0;
        var elapsed: [7]f64 = undefined;
        var growth: usize = 0;
        bench.uploads = 0;
        for (&elapsed, 0..) |*result, sample| {
            count.growth = 0;
            const start = Io.Timestamp.now(io, .awake);
            for (0..sample_frames) |i| try bench.step(case, i);
            const ns: f64 = @floatFromInt(start.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds());
            result.* = ns / @as(f64, @floatFromInt(sample_frames)) / 1000;
            growth += count.growth;
            if (full_scroll and sample == 0) {
                try out.print("500-row second end-to-end scroll ({d} frames): {d} bytes, {d} uploads\n", .{
                    sample_frames, count.growth, bench.uploads,
                });
            }
        }
        std.mem.sort(f64, &elapsed, {}, std.sort.asc(f64));
        try out.print("{s}: {d:.3} us/frame, {d:.3} bytes/frame ({d} counted bytes)", .{
            @tagName(case),                                                                         elapsed[elapsed.len / 2],
            @as(f64, @floatFromInt(growth)) / @as(f64, @floatFromInt(sample_frames * elapsed.len)), growth,
        });
        if (scroll_cache) |cache| {
            try out.print(", {d} patches, {d} rebuilds, {d} uploads", .{
                cache.patches - patches_before, cache.rebuilds - rebuilds_before, bench.uploads,
            });
        }
        try out.writeByte('\n');
        if (full_scroll and (growth != 0 or bench.uploads != 0)) return error.WarmScrollGrowth;
    }
    return 0;
}

const Bench = struct {
    screen: *ui.Screen,
    list: *ui.Screen,
    large_list: *ui.Screen,
    target: ui.host.Id,
    ids: [50]ui.host.Id,
    scroll_distance: f32,
    uploads: usize = 0,

    const full_scroll_frames = 501;
    const Case = enum { text_change, scroll_50_rows, scroll_500_rows, scroll_500_full, rebuild_50_rows, paint_transform };

    fn scrollList(b: *Bench, case: Case) ?*ui.Screen {
        return switch (case) {
            .scroll_50_rows => b.list,
            .scroll_500_rows, .scroll_500_full => b.large_list,
            else => null,
        };
    }

    fn step(b: *Bench, case: Case, i: usize) !void {
        const phase: f32 = @floatFromInt(i % 32);
        switch (case) {
            .text_change => {
                var buffer: [8]u8 = undefined;
                const bytes = try std.fmt.bufPrint(&buffer, "{d}", .{10_000 + i % 32});
                try b.screen.node(b.target).set(.text, .{ .literal = bytes });
                std.mem.doNotOptimizeAway((try b.screen.frame()).list.commands.len);
            },
            .scroll_50_rows, .scroll_500_rows, .scroll_500_full => {
                const list = b.scrollList(case).?;
                const offset = if (case == .scroll_500_full)
                    b.scroll_distance * (@as(f32, @floatFromInt(i)) / (full_scroll_frames - 1))
                else
                    phase;
                try list.node(1).setPositionOffset(.{ 0, -offset });
                const frame = try list.frame();
                if (frame.relayout) return error.ScrollRelayout;
                b.uploads += frame.uploads.len;
                std.mem.doNotOptimizeAway(frame.list.commands.len);
            },
            .rebuild_50_rows => {
                for (b.ids) |id| try b.list.removeItem(id);
                for (&b.ids) |*id| id.* = try b.list.addItem(1, "Row");
                std.mem.doNotOptimizeAway((try b.list.frame()).list.commands.len);
            },
            .paint_transform => {
                try b.screen.node(b.target).setPaintTransform(.{ .dx = phase / 4, .sx = 0.95 });
                const frame = try b.screen.frame();
                if (frame.relayout) return error.PaintRelayout;
                std.mem.doNotOptimizeAway(frame.list.commands.len);
            },
        }
    }
};

fn listBlob(a: Allocator, style: []const u8) ![]align(8) u8 {
    return ui.uib.write(a, .{
        .textures = &.{
            .{ .path = "frame.png", .width = 24, .height = 24 },
            .{ .path = "icon.png", .width = 36, .height = 36 },
        },
        .documents = &.{
            .{ .name = "List", .kind = .screen, .root = 0, .base = null, .canvas = .{ 270, 480 }, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
            .{ .name = "Row", .kind = .component, .root = 2, .base = null, .canvas = null, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
        },
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Viewport", .clip = true } },
            .{ .end = 2, .component = null, .local = .{ .name = "List", .size = .{ .w = .fill, .h = .{ .fit = 0 } }, .layout = .{ .column = .{ .gap = 4 } } } },
            .{ .end = 13, .component = null, .local = .{
                .name = "Row",
                .size = .{ .w = .fill, .h = .{ .px = 52 } },
                .nine = .{ .tex = "frame.png", .border = 6 },
                .padding = .{ 8, 6 },
                .layout = .{ .row = .{ .gap = 8, .align_cross = .center } },
            } },
            .{ .end = 6, .component = null, .local = .{ .name = "IconFrame", .size = px(40, 40), .nine = .{ .tex = "frame.png", .border = 4 } } },
            .{ .end = 5, .component = null, .local = .{ .name = "Icon", .offset = .{ 2, 2 }, .size = px(36, 36), .sprite = .{ .tex = "icon.png" } } },
            .{ .end = 6, .component = null, .local = .{ .name = "Badge", .offset = .{ 27, 27 }, .size = px(12, 12), .sprite = .{ .tex = "icon.png" } } },
            .{ .end = 9, .component = null, .local = .{
                .name = "Description",
                .size = .{ .w = .fill, .h = .{ .fit = 0 } },
                .layout = .{ .column = .{} },
            } },
            .{ .end = 8, .component = null, .local = .{
                .name = "Title",
                .size = .{ .w = .fill, .h = .{ .fit = 0 } },
                .text = .{ .style = style, .str = .{ .literal = "Iron ring" }, .wrap = .none },
            } },
            .{ .end = 9, .component = null, .local = .{
                .name = "Detail",
                .size = .{ .w = .fill, .h = .{ .fit = 0 } },
                .text = .{ .style = style, .str = .{ .literal = "+5 defence" }, .wrap = .none },
            } },
            .{ .end = 12, .component = null, .local = .{ .name = "Button", .size = px(86, 32), .nine = .{ .tex = "frame.png", .border = 6 } } },
            .{ .end = 11, .component = null, .local = .{ .name = "Coin", .offset = .{ 5, 8 }, .size = px(16, 16), .sprite = .{ .tex = "icon.png" } } },
            .{ .end = 12, .component = null, .local = .{
                .name = "Price",
                .offset = .{ 24, 0 },
                .size = px(55, 32),
                .text = .{ .style = style, .str = .{ .literal = "120" }, .halign = .center, .valign = .center, .wrap = .none },
            } },
            .{ .end = 13, .component = null, .local = .{
                .name = "Divider",
                .size = .{ .w = .fill, .h = .{ .px = 1 } },
                .anchor = .bottom_start,
                .ignore_layout = true,
                .sprite = .{ .tex = "frame.png" },
            } },
        },
    });
}

fn px(w: f32, h: f32) ui.schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

fn measureLoad(init: std.process.Init, file: []const u8, out: *Io.Writer) !void {
    var count: Counting = .{ .parent = init.gpa };
    const a = count.allocator();
    {
        const bytes = try Io.Dir.cwd().readFileAlloc(init.io, file, a, .limited(1 << 30));
        defer a.free(bytes);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const model = try ui.uib.read(a, arena.allocator(), bytes);
        std.mem.doNotOptimizeAway(model);
        try out.print("read, including backing blob: peak {d} bytes, held {d} bytes\n", .{ count.peak, count.held });
    }
    count.peak = 0;
    var loaded = try ui.uib.load(a, init.io, Io.Dir.cwd(), file);
    defer loaded.deinit();
    try out.print("load, model only: peak {d} bytes, held {d} bytes ({d} documents, {d} nodes, {d} textures)\n", .{
        count.peak, count.held, loaded.model.documents.len, loaded.model.nodes.len, loaded.model.textures.len,
    });
}

const Counting = struct {
    parent: Allocator,
    held: usize = 0,
    peak: usize = 0,
    growth: usize = 0,

    fn allocator(c: *Counting) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn adjust(c: *Counting, old: usize, new: usize) void {
        c.held = c.held - old + new;
        c.peak = @max(c.held, c.peak);
        c.growth += new -| old;
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ptr));
        const result = c.parent.rawAlloc(len, alignment, ra) orelse return null;
        c.adjust(0, len);
        return result;
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ptr));
        if (!c.parent.rawResize(memory, alignment, len, ra)) return false;
        c.adjust(memory.len, len);
        return true;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ptr));
        const result = c.parent.rawRemap(memory, alignment, len, ra) orelse return null;
        c.adjust(memory.len, len);
        return result;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ptr));
        c.parent.rawFree(memory, alignment, ra);
        c.adjust(memory.len, 0);
    }
};

/// Clip playback: 16, 64 and 256 looping clips, one per node, each with four tracks (an eased offset, a scale ring, an
/// alpha tween and a rotation wobble). Times `Screen.step` per frame, with user-space instructions and bytes per frame.
fn benchClips(init: std.process.Init, frames: usize, out: *Io.Writer) !void {
    const max_clips = 256;
    var count: Counting = .{ .parent = init.gpa };
    const a = count.allocator();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const blob = try clipsBlob(init, arena.allocator(), max_clips);
    var project = try ui.Project.load(a, blob);
    defer project.deinit();
    var counter = Instructions.open(init.io);
    defer counter.close();
    try out.print("clips, {d} frames per sample at 60 Hz, 7 samples, ReleaseFast, user-space instructions from {d} PMU(s)\n", .{ frames, counter.n });
    for ([_]usize{ 16, 64, 256 }) |n| {
        var screen = try project.create(a, "Clips", .{ .pixels = .{ 1280, 720 }, .max_nodes = max_clips + 8 });
        defer screen.deinit();
        try screen.reserveClips(@intCast(n), 64);
        var name: [8]u8 = undefined;
        for (0..n) |i| _ = try screen.playNamed(try std.fmt.bufPrint(&name, "c{d}", .{i}), .{ .start_at = @as(f32, @floatFromInt(i % 60)) / 60 });
        const dt: f32 = 1.0 / 60.0;
        for (0..64) |_| _ = screen.step(dt);
        var elapsed: [7]f64 = undefined;
        var instructions: [7]f64 = undefined;
        var growth: usize = 0;
        for (&elapsed, &instructions) |*ns, *ins| {
            count.growth = 0;
            counter.reset();
            const start = Io.Timestamp.now(init.io, .awake);
            for (0..frames) |_| std.mem.doNotOptimizeAway(screen.step(dt));
            const took: f64 = @floatFromInt(start.durationTo(Io.Timestamp.now(init.io, .awake)).toNanoseconds());
            ins.* = @as(f64, @floatFromInt(counter.read())) / @as(f64, @floatFromInt(frames));
            ns.* = took / @as(f64, @floatFromInt(frames));
            growth += count.growth;
            while (screen.pollClipEvent()) |_| {}
        }
        std.mem.sort(f64, &elapsed, {}, std.sort.asc(f64));
        std.mem.sort(f64, &instructions, {}, std.sort.asc(f64));
        try out.print("{d} clips: {d:.0} ns/frame, {d:.0} instructions/frame, {d:.3} bytes/frame\n", .{
            n, elapsed[3], instructions[3], @as(f64, @floatFromInt(growth)) / @as(f64, @floatFromInt(frames * 7)),
        });
    }
}

fn clipsBlob(init: std.process.Init, a: Allocator, n: usize) ![]align(8) u8 {
    var text: std.Io.Writer.Allocating = .init(a);
    const w = &text.writer;
    try w.writeAll(".{ .name = \"Clips\", .kind = .screen, .canvas = .{ 1280, 720 }, .root = .{ .name = \"Root\", .children = .{\n");
    for (0..n) |i| try w.print("  .{{ .name = \"N{d}\", .offset = .{{ {d}, {d} }}, .size = .{{ .w = 32, .h = 32 }} }},\n", .{ i, (i % 32) * 40, (i / 32) * 40 });
    try w.writeAll("} },\n.clips = .{\n");
    for (0..n) |i| try w.print(
        \\  .c{d} = .{{ .length = 1, .loop = true, .tracks = .{{
        \\    .{{ "N{d}", .offset_y, .{{ .{{ .dur = 0.5, .from = 0, .to = -20, .ease = .out_quad }}, .{{ .at = 0.5, .dur = 0.5, .to = 0, .ease = .in_quad }} }} }},
        \\    .{{ "N{d}", .scale, .{{ .{{ .dur = 1, .ring = .{{ .amount = 0.2, .hz = 3, .decay = 0.3 }} }} }} }},
        \\    .{{ "N{d}", .alpha, .{{ .{{ .dur = 1, .from = 100, .to = 255 }} }} }},
        \\    .{{ "N{d}", .rotation, .{{ .{{ .dur = 1, .wobble = .{{ .amount = 5, .hz = 2 }} }} }} }},
        \\  }} }},
        \\
    , .{ i, i, i, i, i });
    try w.writeAll("} }\n");
    try w.writeByte(0);
    const written = text.written();
    const source: [:0]const u8 = written[0 .. written.len - 1 :0];
    var diag: ui.zon.Diagnostics = .{ .arena = a };
    const inputs = [_]ui.bake.Input{.{ .path = "Clips.ui.zon", .document = try ui.zon.parse(a, "Clips.ui.zon", source, &diag) }};
    const palette = try ui.bake.readPalette(&diag, "palette.json", "{}");
    const model = ui.bake.build(a, &diag, init.io, Io.Dir.cwd(), &inputs, palette) catch |e| {
        for (diag.messages.items) |m| std.debug.print("{s}\n", .{m});
        return e;
    };
    return ui.uib.write(a, model);
}

/// User-space instructions retired by this thread, summed over the hybrid PMUs (cpu_core and cpu_atom) when the kernel
/// lists them, else the generic hardware counter (GKIT-D94). Reads 0 when perf_event_open is refused.
const Instructions = struct {
    fds: [2]i32 = .{ -1, -1 },
    n: usize = 0,

    const linux = std.os.linux;

    fn open(io: Io) Instructions {
        var c: Instructions = .{};
        if (@import("builtin").os.tag != .linux) return c;
        const instructions: u64 = @intFromEnum(linux.PERF.COUNT.HW.INSTRUCTIONS);
        for ([_][]const u8{ "cpu_core", "cpu_atom" }) |pmu| {
            var path: [96]u8 = undefined;
            var buf: [32]u8 = undefined;
            const file = std.fmt.bufPrint(&path, "/sys/bus/event_source/devices/{s}/type", .{pmu}) catch continue;
            const text = Io.Dir.cwd().readFile(io, file, &buf) catch continue;
            const id = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch continue;
            c.add(instructions | id << 32);
        }
        if (c.n == 0) c.add(instructions);
        return c;
    }

    fn add(c: *Instructions, config: u64) void {
        var attr: linux.perf_event_attr = .{ .type = .HARDWARE, .config = config };
        attr.flags = .{ .disabled = true, .exclude_kernel = true, .exclude_hv = true };
        const rc = linux.perf_event_open(&attr, 0, -1, -1, linux.PERF.FLAG.FD_CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return;
        c.fds[c.n] = @intCast(rc);
        c.n += 1;
    }

    fn reset(c: *Instructions) void {
        for (c.fds[0..c.n]) |fd| {
            _ = linux.ioctl(fd, linux.PERF.EVENT_IOC.RESET, 0);
            _ = linux.ioctl(fd, linux.PERF.EVENT_IOC.ENABLE, 0);
        }
    }

    fn read(c: *Instructions) u64 {
        var total: u64 = 0;
        for (c.fds[0..c.n]) |fd| {
            _ = linux.ioctl(fd, linux.PERF.EVENT_IOC.DISABLE, 0);
            var value: u64 = 0;
            if (linux.read(fd, std.mem.asBytes(&value), 8) == 8) total += value;
        }
        return total;
    }

    fn close(c: *Instructions) void {
        for (c.fds[0..c.n]) |fd| _ = linux.close(fd);
    }
};
