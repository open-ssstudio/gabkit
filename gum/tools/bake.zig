//! gum-bake: Gum project (.gumx + .gucx/.gusx/.gutx) -> baked binary for the runtime.
//!
//!   gum-bake <project.gumx | baked.bin> [out.bin] [--root NAME|PREFIX/]... [--dump-layout ELEMENT] [--dump-draw ELEMENT]
//!
//! * `--root` limits the bake to the named screens/components (a name ending in `/` is a prefix); default is all.
//! * `--dump-layout E` prints the laid-out tree of element E; `--dump-draw E` prints its draw list as JSON
//!   (readable by `gum-shot --json`). Both run on the baked data read back from bytes, as a game would load it.
//! * A `.bin` input skips the bake.
//! * Unsupported variables are all listed before the bake fails (exit code 1).

const std = @import("std");
const Io = std.Io;
const gum = @import("gk_gum");

const usage =
    \\usage: gum-bake <project.gumx | baked.bin> [out.bin] [--root NAME|PREFIX/]... [--dump-layout ELEMENT] [--dump-draw ELEMENT]
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var out_buf: [8192]u8 = undefined;
    var err_buf: [2048]u8 = undefined;
    var out = Io.File.stdout().writer(init.io, &out_buf);
    var errw = Io.File.stderr().writer(init.io, &err_buf);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const code = run(gpa, init.io, args[1..], &out.interface, &errw.interface) catch |e| blk: {
        errw.interface.print("error: {s}\n", .{@errorName(e)}) catch {};
        break :blk @as(u8, 1);
    };
    try out.interface.flush();
    try errw.interface.flush();
    if (code != 0) std.process.exit(code);
}

fn run(gpa: std.mem.Allocator, io: Io, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var input: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var dump_layout: ?[]const u8 = null;
    var dump_draw: ?[]const u8 = null;
    var roots: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.startsWith(u8, a, "--")) {
            i += 1;
            if (i >= args.len) {
                try err.writeAll(usage);
                return 2;
            }
            const v: []const u8 = args[i];
            if (std.mem.eql(u8, a, "--root")) {
                try roots.append(arena, v);
            } else if (std.mem.eql(u8, a, "--dump-layout")) {
                dump_layout = v;
            } else if (std.mem.eql(u8, a, "--dump-draw")) {
                dump_draw = v;
            } else {
                try err.writeAll(usage);
                return 2;
            }
        } else if (input == null) {
            input = a;
        } else if (out_path == null) {
            out_path = a;
        } else {
            try err.writeAll(usage);
            return 2;
        }
    }
    const in_path = input orelse {
        try err.writeAll(usage);
        return 2;
    };
    if (out_path == null and dump_layout == null and dump_draw == null) {
        try err.writeAll(usage);
        return 2;
    }

    const cwd = Io.Dir.cwd();
    var bytes: []u8 = undefined;
    if (std.mem.endsWith(u8, in_path, ".bin")) {
        bytes = try cwd.readFileAlloc(io, in_path, arena, .limited(1 << 30));
    } else {
        const dir_path = std.fs.path.dirname(in_path) orelse ".";
        var dir = try cwd.openDir(io, dir_path, .{});
        defer dir.close(io);
        var ds: gum.bake.DirSource = .{ .dir = dir, .io = io };
        var diag: gum.project.Diag = .{ .arena = arena };
        bytes = gum.bake.bakeToBytes(gpa, arena, ds.source(), &diag, std.fs.path.basename(in_path), roots.items) catch |e| {
            for (diag.msgs.items) |m| try err.print("{s}\n", .{m});
            try err.print("bake failed: {s} ({d} problem(s))\n", .{ @errorName(e), diag.msgs.items.len });
            return 1;
        };
        defer gpa.free(bytes);
        if (out_path) |p| {
            try cwd.writeFile(io, .{ .sub_path = p, .data = bytes });
            try out.print("baked {s}: {d} bytes\n", .{ p, bytes.len });
        }
        return try dumps(gpa, arena, bytes, dump_layout, dump_draw, out, err);
    }
    return try dumps(gpa, arena, bytes, dump_layout, dump_draw, out, err);
}

fn dumps(gpa: std.mem.Allocator, arena: std.mem.Allocator, bytes: []const u8, dump_layout: ?[]const u8, dump_draw: ?[]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (dump_layout == null and dump_draw == null) return 0;
    const d = try gum.data.read(arena, bytes);
    const name = dump_layout orelse dump_draw.?;
    const t = gum.tree.Tree.init(gpa, &d, name) catch |e| {
        try err.print("cannot instantiate '{s}': {s}\n", .{ name, @errorName(e) });
        return 1;
    };
    defer t.deinit();
    gum.layout.layout(t, d.canvas_w, d.canvas_h) catch |e| {
        try err.print("layout of '{s}' failed: {s}\n", .{ name, @errorName(e) });
        return 1;
    };
    if (dump_layout != null) try gum.dump.layoutTable(out, t);
    if (dump_draw) |dn| {
        if (dump_layout != null and !std.mem.eql(u8, dn, name)) {
            try err.writeAll("--dump-layout and --dump-draw must name the same element\n");
            return 2;
        }
        const list = try gum.emit.emit(t, arena);
        try gum.dump.drawJson(out, list);
    }
    return 0;
}

test {
    _ = gum;
}
