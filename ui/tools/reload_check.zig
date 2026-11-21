//! Headless check of the in-process bake behind UI hot reload: bakes a source directory repeatedly the way a reload does
//! and prints the median and worst time. Exits non-zero when the sources do not bake.
const std = @import("std");
const ui = @import("gk_ui");
const cli = @import("cli.zig");
const Io = std.Io;

const usage = "usage: ui-reload-check <dir with .ui.zon> [--palette p.json] [--runs N] [--bindings]\n";

pub fn main(init: std.process.Init) !void {
    try cli.main(init, "ui-reload-check", run);
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len < 1) {
        try err.writeAll(usage);
        return 2;
    }
    var palette: ?[]const u8 = null;
    var runs: usize = 9;
    var typed = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--palette") and i + 1 < args.len) {
            i += 1;
            palette = args[i];
        } else if (std.mem.eql(u8, args[i], "--bindings")) {
            typed = true;
        } else if (std.mem.eql(u8, args[i], "--runs") and i + 1 < args.len) {
            i += 1;
            runs = try std.fmt.parseInt(usize, args[i], 10);
            if (runs == 0) return 2;
        } else {
            try err.writeAll(usage);
            return 2;
        }
    }
    const a = init.arena.allocator();
    const times = try a.alloc(u64, runs);
    var nodes: usize = 0;
    var documents: usize = 0;
    var bytes: usize = 0;
    // The structure hash the compiled bindings would carry, so a run with --bindings measures a matching project.
    const structure: u64 = if (typed) blk: {
        var probe = ui.HotReload.init(init.gpa, init.io, .{ .dir = args[0], .palette = palette }, err) catch return 1;
        defer probe.deinit();
        break :blk try ui.bindings.structureHash(init.gpa, probe.project().model);
    } else 0;
    for (times) |*time| {
        const start = Io.Timestamp.now(init.io, .awake);
        var hot = ui.HotReload.init(init.gpa, init.io, .{ .dir = args[0], .palette = palette, .bindings = if (typed) .{ .content_hash = 0, .structure_hash = structure } else null }, err) catch return 1;
        time.* = @intCast(start.durationTo(Io.Timestamp.now(init.io, .awake)).toNanoseconds());
        nodes = hot.project().model.nodes.len;
        documents = hot.project().model.documents.len;
        bytes = hot.gen.bytes.len;
        hot.deinit();
    }
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    try out.print("{s}{s}: {d} documents, {d} nodes, {d} bytes; bake + load median {d:.2} ms, worst {d:.2} ms over {d} runs\n", .{
        args[0],
        if (typed) " (with the typed-bindings structure hash)" else "",
        documents,
        nodes,
        bytes,
        @as(f64, @floatFromInt(times[runs / 2])) / 1e6,
        @as(f64, @floatFromInt(times[runs - 1])) / 1e6,
        runs,
    });
    return 0;
}
