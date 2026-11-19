const std = @import("std");
const ui = @import("gk_ui");
const Io = std.Io;

const usage = "usage: ui-bake <dir with .ui.zon> -o out.uib [--palette p.json] [--verify]\n";

pub fn main(init: std.process.Init) !void {
    try @import("cli.zig").main(init, "ui-bake", run);
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len < 3 or !std.mem.eql(u8, args[1], "-o")) {
        try err.writeAll(usage);
        return 2;
    }
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    var palette_path: ?[]const u8 = null;
    var verify = false;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--palette") and palette_path == null and i + 1 < args.len) {
            i += 1;
            palette_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--verify") and !verify) {
            verify = true;
        } else {
            try err.writeAll(usage);
            return 2;
        }
    }
    var diag: ui.zon.Diagnostics = .{ .arena = a };
    var palette: ui.bake.Palette = .{};
    if (palette_path) |p| {
        if (cwd.readFileAlloc(init.io, p, init.gpa, .limited(16 << 20))) |source| {
            defer init.gpa.free(source);
            palette = try ui.bake.readPalette(&diag, p, source);
        } else |e| {
            if (e == error.OutOfMemory) return e;
            try diag.add("{s}: {s}", .{ p, @errorName(e) });
        }
    }
    var dir = try cwd.openDir(init.io, args[0], .{ .iterate = true });
    defer dir.close(init.io);
    const inputs = try ui.bake.readDir(init.gpa, &diag, init.io, dir, verify);
    const model = ui.bake.build(init.gpa, &diag, init.io, dir, inputs, palette) catch |e| {
        for (diag.messages.items) |msg| try err.print("{s}\n", .{msg});
        try err.print("bake failed: {d} problem(s)\n", .{diag.messages.items.len});
        if (e != error.BakeFailed) return e;
        return 1;
    };
    const bytes = try ui.uib.write(init.gpa, model);
    defer init.gpa.free(bytes);
    var wire_arena = std.heap.ArenaAllocator.init(init.gpa);
    defer wire_arena.deinit();
    const decoded = ui.uib.read(init.gpa, wire_arena.allocator(), bytes) catch |e| {
        if (e == error.OutOfMemory) return e;
        try err.print("{s}: baked model failed binary validation ({s})\n", .{ args[0], @errorName(e) });
        return 1;
    };
    if (verify) {
        const rewritten = try ui.uib.write(init.gpa, decoded);
        defer init.gpa.free(rewritten);
        if (!std.mem.eql(u8, bytes, rewritten)) return error.BinaryRoundTripMismatch;
        try out.print("verified {d} canonical ZON files and binary round trip\n", .{inputs.len});
    }
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = bytes });
    var states: usize = 0;
    var instances: usize = 0;
    for (model.documents) |d| for (d.states) |c| {
        states += c.states.len;
    };
    for (model.nodes) |n| instances += @intFromBool(n.component != null);
    try out.print("baked {s}: {d} bytes, {d} documents, {d} nodes, {d} states, {d} component instances, {d} textures\n", .{
        args[2], bytes.len, model.documents.len, model.nodes.len, states, instances, model.textures.len,
    });
    return 0;
}
