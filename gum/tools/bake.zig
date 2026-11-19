//! gum-bake: Gum project (.gumx + .gucx/.gusx/.gutx) -> baked binary for the runtime.
//!
//!   gum-bake <project.gumx | baked.bin> [out.bin] [--root NAME|PREFIX/]... [--text-scale K]...
//!            [--texture PATH]... [--dump-layout ELEMENT] [--dump-draw ELEMENT] [--dump-text ELEMENT] [--deps FILE] [--list-textures]
//!
//! * `--root` limits the bake to the named screens/components (a name ending in `/` is a prefix); default is all.
//! * `--text-scale K` (repeatable) also bakes the FontCache pages at the raster sizes Gum's text oversampling asks for
//!   at ratio K: `FontSize * max(1, FontScale * K)` for every size and `FontScale` the project uses. Only pages that
//!   exist in the project are baked (see gum/scripts/snkrx-bake.sh to generate them), and the runtime then draws
//!   with `Tree.setTextScale(K)` from them, falling back to the regular page where one is missing.
//!   Each raster size also bakes its whole-number page `ceil(size - 1e-4)`, which gumcli can generate; at runtime a text
//!   without an exact page draws from the smallest baked page at or above its raster size.
//! * `--texture PATH` (repeatable) adds a PNG to the texture table even though no baked variable names it, so a host can
//!   set a `SourceFile` to it at runtime (`tree.Set(node, "SourceFile", PATH)`). PATH is relative to the project
//!   directory and spelled as a `SourceFile` value is (e.g. `../../Content/Ui/unit-pip.png`).
//! * `--dump-layout E` prints the laid-out tree of element E; `--dump-draw E` prints its draw list as JSON
//!   (readable by `gum-shot --json`). Both run on the baked data read back from bytes, as a game would load it.
//! * `--dump-text E` prints, for every text node of E, the FontCache page it draws from at the text scale (the last
//!   `--text-scale K`, else 1) and a count of the nodes that get a raster page (`oversampled`) against the regular font.
//! * `--deps FILE` records the bake options and hashes of the inputs read from the project.
//! * `--list-textures` prints the baked texture table paths, one per line.
//! * A `.bin` input skips the bake.
//! * Unsupported variables are all listed before the bake fails (exit code 1). Warnings (variables skipped because
//!   their instance no longer exists) go to stderr and do not fail the bake.

const std = @import("std");
const Io = std.Io;
const gum = @import("gk_gum");

const usage =
    \\usage: gum-bake <project.gumx | baked.bin> [out.bin] [--root NAME|PREFIX/]... [--text-scale K]... [--texture PATH]... [--dump-layout ELEMENT] [--dump-draw ELEMENT] [--dump-text ELEMENT] [--deps FILE] [--list-textures]
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var out_buf: [8192]u8 = undefined;
    var err_buf: [2048]u8 = undefined;
    // streaming: a positional writer would write at offset 0 of a file stdout is redirected to (appending logs)
    var out = Io.File.stdout().writerStreaming(init.io, &out_buf);
    var errw = Io.File.stderr().writerStreaming(init.io, &err_buf);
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
    var dump_text: ?[]const u8 = null;
    var deps_path: ?[]const u8 = null;
    var list_textures = false;
    var roots: std.ArrayList([]const u8) = .empty;
    var text_scales: std.ArrayList(f32) = .empty;
    var textures: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--list-textures")) {
            list_textures = true;
        } else if (std.mem.startsWith(u8, a, "--")) {
            i += 1;
            if (i >= args.len) {
                try err.writeAll(usage);
                return 2;
            }
            const v: []const u8 = args[i];
            if (std.mem.eql(u8, a, "--root")) {
                try roots.append(arena, v);
            } else if (std.mem.eql(u8, a, "--text-scale")) {
                const k = std.fmt.parseFloat(f32, v) catch 0;
                if (!(k > 0) or !std.math.isFinite(k)) {
                    try err.print("--text-scale needs a positive number, got '{s}'\n", .{v});
                    return 2;
                }
                try text_scales.append(arena, k);
            } else if (std.mem.eql(u8, a, "--texture")) {
                try textures.append(arena, v);
            } else if (std.mem.eql(u8, a, "--deps")) {
                deps_path = v;
            } else if (std.mem.eql(u8, a, "--dump-layout")) {
                dump_layout = v;
            } else if (std.mem.eql(u8, a, "--dump-draw")) {
                dump_draw = v;
            } else if (std.mem.eql(u8, a, "--dump-text")) {
                dump_text = v;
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
    if (out_path == null and dump_layout == null and dump_draw == null and dump_text == null and deps_path == null and !list_textures) {
        try err.writeAll(usage);
        return 2;
    }

    const cwd = Io.Dir.cwd();
    if (deps_path) |lock| {
        if (out_path) |bin| {
            const base = try std.process.currentPathAlloc(io, arena);
            const lock_abs = try std.fs.path.resolveAlloc(arena, &.{ base, lock });
            const bin_abs = try std.fs.path.resolveAlloc(arena, &.{ base, bin });
            if (std.mem.eql(u8, lock_abs, bin_abs)) {
                try err.writeAll("--deps and the bake need separate output files\n");
                return 2;
            }
        }
    }
    var bytes: []u8 = undefined;
    if (std.mem.endsWith(u8, in_path, ".bin")) {
        if (deps_path != null) {
            try err.writeAll("--deps needs a .gumx input\n");
            return 2;
        }
        bytes = try cwd.readFileAlloc(io, in_path, arena, .limited(1 << 30));
    } else {
        const dir_path = std.fs.path.dirname(in_path) orelse ".";
        var dir = try cwd.openDir(io, dir_path, .{});
        defer dir.close(io);
        var ds: gum.bake.DirSource = .{ .dir = dir, .io = io };
        var diag: gum.project.Diag = .{ .arena = arena };
        var deps: gum.bake.Dependencies = .{ .upstream = ds.source(), .arena = arena };
        const opts: gum.bake.Options = .{ .roots = roots.items, .text_scales = text_scales.items, .textures = textures.items };
        const source = if (deps_path != null) deps.source() else ds.source();
        bytes = gum.bake.bakeToBytesWith(gpa, arena, source, &diag, std.fs.path.basename(in_path), opts) catch |e| {
            for (diag.warnings.items) |m| try err.print("warning: {s}\n", .{m});
            for (diag.msgs.items) |m| try err.print("{s}\n", .{m});
            try err.print("bake failed: {s} ({d} problem(s))\n", .{ @errorName(e), diag.msgs.items.len });
            return 1;
        };
        defer gpa.free(bytes);
        for (diag.warnings.items) |m| try err.print("warning: {s}\n", .{m});
        if (deps_path) |p| {
            var contents: Io.Writer.Allocating = .init(arena);
            try deps.write(&contents.writer, opts);
            try cwd.writeFile(io, .{ .sub_path = p, .data = contents.written() });
        }
        if (out_path) |p| {
            try cwd.writeFile(io, .{ .sub_path = p, .data = bytes });
            const log = if (list_textures) err else out;
            try log.print("baked {s}: {d} bytes\n", .{ p, bytes.len });
        }
        return try dumps(gpa, arena, bytes, list_textures, dump_layout, dump_draw, dump_text, if (text_scales.items.len != 0) text_scales.items[text_scales.items.len - 1] else 1, out, err);
    }
    return try dumps(gpa, arena, bytes, list_textures, dump_layout, dump_draw, dump_text, if (text_scales.items.len != 0) text_scales.items[text_scales.items.len - 1] else 1, out, err);
}

fn dumps(gpa: std.mem.Allocator, arena: std.mem.Allocator, bytes: []const u8, list_textures: bool, dump_layout: ?[]const u8, dump_draw: ?[]const u8, dump_text: ?[]const u8, text_scale: f32, out: *Io.Writer, err: *Io.Writer) !u8 {
    const dump_element = dump_layout orelse dump_draw orelse dump_text;
    if (!list_textures and dump_element == null) return 0;
    const d = try gum.data.read(arena, bytes);
    if (list_textures) for (d.textures) |tx| try out.print("{s}\n", .{tx.path});
    const name = dump_element orelse return 0;
    const t = gum.tree.Tree.init(gpa, &d, name) catch |e| {
        try err.print("cannot instantiate '{s}': {s}\n", .{ name, @errorName(e) });
        return 1;
    };
    defer t.deinit();
    t.setTextScale(text_scale);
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
    if (dump_text) |dn| {
        if (!std.mem.eql(u8, dn, name)) {
            try err.writeAll("--dump-text must name the same element as --dump-layout / --dump-draw\n");
            return 2;
        }
        _ = try gum.dump.textReport(out, t);
    }
    return 0;
}

test {
    _ = gum;
}
