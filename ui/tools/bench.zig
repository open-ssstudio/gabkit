const std = @import("std");
const ui = @import("gk_ui");
const bmfont = @import("gk_ui_bmfont");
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
    if (args.len < 6) {
        try err.writeAll("usage: ui-bench <file.uib> <element> <W> <H> <font project dir> <text/path> [frames]\n");
        try err.writeAll("       ui-bench <file.uib> <element> <W> <H> <font project dir> --verify <steps> [seed ...]\n");
        try err.writeAll("       ui-bench --load <file.uib>\n");
        return 2;
    }
    var count: Counting = .{ .parent = init.gpa };
    const a = count.allocator();
    const io = init.io;
    var loaded = try ui.uib.load(a, io, Io.Dir.cwd(), args[0]);
    defer loaded.deinit();
    var dir = try Io.Dir.cwd().openDir(io, args[4], .{});
    defer dir.close(io);
    var adapter = bmfont.BMFont.init(a, io, dir);
    defer adapter.deinit();
    errdefer if (adapter.failedFile()) |path| err.print("FontCache: {s}\n", .{path}) catch {};
    const pixels: [2]f32 = .{ try std.fmt.parseFloat(f32, args[2]), try std.fmt.parseFloat(f32, args[3]) };
    if (ui.schema.eql(args[5], "--verify")) {
        if (args.len < 7) return error.MissingSteps;
        const steps = try std.fmt.parseInt(usize, args[6], 10);
        const seeds: []const [:0]const u8 = if (args.len > 7) args[7..] else &.{ "1", "42", "9001" };
        for (seeds) |seed_arg| {
            const seed = try std.fmt.parseInt(u64, seed_arg, 0);
            var twin = try ui.twin.Twin.init(a, loaded.model, args[1], adapter.engine(), pixels);
            defer twin.deinit();
            errdefer err.print("{s}: seed {d}, step {d}, op {d}, node {d} ({s})\n", .{
                args[1], seed, twin.steps, twin.last_operation, twin.last_node, twin.incremental.nodes[twin.last_node].p.name,
            }) catch {};
            try twin.check();
            var random = std.Random.DefaultPrng.init(seed);
            for (0..steps) |_| try twin.step(random.random());
            try out.print("{s}: seed {d}, {d} identical steps ({d} patched, {d} rebuilt)\n  applied:", .{
                args[1], seed, steps, twin.cache.patches, twin.cache.rebuilds,
            });
            for (twin.applied, 0..) |hits, op| {
                if (hits != 0) try out.print(" {d}={d}", .{ op, hits });
            }
            try out.writeByte('\n');
        }
        return 0;
    }

    if (args.len > 7) return error.UnknownOption;
    const frames = if (args.len == 7) try std.fmt.parseInt(usize, args[6], 10) else 2000;
    if (frames == 0) return error.InvalidFrames;
    var tree = try ui.tree.Tree.init(a, loaded.model, args[1], adapter.engine());
    defer tree.deinit();
    var cache = ui.emit.Cache.init(a);
    defer cache.deinit();
    const view = ui.layout.defaultView(&tree, pixels);
    const target = tree.find(args[5]) orelse blk: {
        const dot = std.mem.lastIndexOfScalar(u8, args[5], '.') orelse return error.UnknownTextNode;
        const scope = tree.find(args[5][0..dot]) orelse return error.UnknownTextNode;
        const address = tree.exposure(scope, args[5][dot + 1 ..]) orelse return error.UnknownTextNode;
        if (address.prop != .text) return error.UnknownTextNode;
        break :blk address.id;
    };

    var same_buf: [64][16]u8 = undefined;
    var vary_buf: [64][16]u8 = undefined;
    var same: [64][]const u8 = undefined;
    var vary: [64][]const u8 = undefined;
    for (0..64) |j| {
        same[j] = try std.fmt.bufPrint(&same_buf[j], "{d},{d:0>3}", .{ 10 + j * 37 / 1000, (j * 37) % 1000 });
        vary[j] = try std.fmt.bufPrint(&vary_buf[j], "{d}", .{std.math.pow(u64, 7, j % 12 + 1)});
    }
    for (same ++ vary ++ vary ++ same) |value| try frame(&tree, &cache, target, value, view);
    try out.print("{s}: {d} nodes, {d} frames per case\n", .{ args[1], tree.nodes.len, frames });

    for (0..3) |_| {
        try ui.layout.full(&tree, view);
        _ = try cache.get(&tree);
    }
    const state = findSwitch(&tree);
    const visible = tree.nodes[target].p.visible;
    const cases = [_][]const u8{
        "text set, same length", "text set, varying length", "unchanged",         "full layout only",
        "full emit only",        "state switch",             "visibility toggle", "paint transform",
    };
    if (state) |change| {
        try out.print("  state target {s}.{s} ({s} / {s})\n", .{
            tree.nodes[change.id].p.name, change.category.name, change.category.states[0].name, change.category.states[1].name,
        });
    }
    for (cases, 0..) |name, i| {
        switch (i) {
            5 => if (state) |change| {
                for (0..4) |f| try stateFrame(&tree, &cache, view, change, f);
            } else {
                try out.writeAll("  state switch               no node with two states\n");
                continue;
            },
            6 => for (0..4) |f| try visibilityFrame(&tree, &cache, view, target, visible, f),
            7 => {
                try tree.set(target, .visible, visible);
                for (0..4) |f| try paintFrame(&tree, &cache, view, target, f);
            },
            else => {},
        }
        count.growth = 0;
        const start = Io.Timestamp.now(io, .awake);
        switch (i) {
            0 => for (0..frames) |f| try frame(&tree, &cache, target, same[f & 63], view),
            1 => for (0..frames) |f| try frame(&tree, &cache, target, vary[f & 63], view),
            2 => {
                const last = vary[(frames - 1) & 63];
                for (0..frames) |_| try frame(&tree, &cache, target, last, view);
            },
            3 => for (0..frames) |_| try ui.layout.full(&tree, view),
            4 => for (0..frames) |_| {
                cache.invalidate();
                const result = try cache.get(&tree);
                std.mem.doNotOptimizeAway(result.list.commands.len);
            },
            5 => for (0..frames) |f| try stateFrame(&tree, &cache, view, state.?, f),
            6 => for (0..frames) |f| try visibilityFrame(&tree, &cache, view, target, visible, f),
            7 => for (0..frames) |f| try paintFrame(&tree, &cache, view, target, f),
            else => unreachable,
        }
        const ns = start.untilNow(io, .awake).toNanoseconds();
        const per_frame = @as(f64, @floatFromInt(ns)) / 1000 / @as(f64, @floatFromInt(frames));
        const bytes_per_frame = @as(f64, @floatFromInt(count.growth)) / @as(f64, @floatFromInt(frames));
        try out.print("  {s:<26} {d:>8.3} us/frame   {d:.3} bytes/frame ({d} total)\n", .{ name, per_frame, bytes_per_frame, count.growth });
        if (count.growth != 0) return error.AllocatedInSteadyState;
    }
    return 0;
}

fn frame(t: *ui.tree.Tree, cache: *ui.emit.Cache, id: ui.tree.Id, value: []const u8, view: ui.tree.Tree.View) !void {
    try t.set(id, .text, .{ .literal = value });
    try renderFrame(t, cache, view);
}

const StateSwitch = struct { id: ui.tree.Id, category: ui.schema.Category };

fn findSwitch(t: *const ui.tree.Tree) ?StateSwitch {
    for (t.nodes, 0..) |n, i| {
        const doc = n.state_doc orelse continue;
        for (t.model.documents[doc].states) |category| {
            if (category.states.len >= 2) return .{ .id = @intCast(i), .category = category };
        }
    }
    return null;
}

fn stateFrame(t: *ui.tree.Tree, cache: *ui.emit.Cache, view: ui.tree.Tree.View, change: StateSwitch, f: usize) !void {
    try t.setState(change.id, change.category.name, change.category.states[f & 1].name);
    try renderFrame(t, cache, view);
}

fn visibilityFrame(t: *ui.tree.Tree, cache: *ui.emit.Cache, view: ui.tree.Tree.View, id: ui.tree.Id, visible: bool, f: usize) !void {
    try t.set(id, .visible, if (f & 1 == 0) !visible else visible);
    try renderFrame(t, cache, view);
}

fn paintFrame(t: *ui.tree.Tree, cache: *ui.emit.Cache, view: ui.tree.Tree.View, id: ui.tree.Id, f: usize) !void {
    try t.setPaintTransform(id, if (f & 1 == 0) .{ .sx = 1.25, .sy = 1.25, .dx = 3 } else .{});
    try renderFrame(t, cache, view);
}

fn renderFrame(t: *ui.tree.Tree, cache: *ui.emit.Cache, view: ui.tree.Tree.View) !void {
    _ = try ui.layout.ensure(t, view);
    const result = try cache.get(t);
    std.mem.doNotOptimizeAway(result.list.commands.len);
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
