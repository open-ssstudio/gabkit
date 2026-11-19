//! gum-bake: Gum project (.gumx + .gucx/.gusx/.gutx) -> baked binary for the runtime.
//!
//!   gum-bake <project.gumx | baked.bin> [out.bin] [--root NAME|PREFIX/]... [--text-scale K]...
//!            [--texture PATH]... [--dump-layout ELEMENT] [--dump-draw ELEMENT] [--dump-text ELEMENT] [--deps FILE] [--list-textures]
//!            [--emit-cs NAMESPACE FILE]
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
//! * `--emit-cs NAMESPACE FILE` writes typed C# node bindings for exactly one explicit, non-prefix root.
//! * A `.bin` input skips the bake.
//! * Unsupported variables are all listed before the bake fails (exit code 1). Warnings (variables skipped because
//!   their instance no longer exists) go to stderr and do not fail the bake.

const std = @import("std");
const Io = std.Io;
const gum = @import("gk_gum");

const usage =
    \\usage: gum-bake <project.gumx | baked.bin> [out.bin] [--root NAME|PREFIX/]... [--text-scale K]... [--texture PATH]... [--dump-layout ELEMENT] [--dump-draw ELEMENT] [--dump-text ELEMENT] [--deps FILE] [--list-textures] [--emit-cs NAMESPACE FILE]
    \\
;

const EmitCs = struct { namespace: []const u8, path: []const u8 };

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
    var emit_cs: ?EmitCs = null;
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
            } else if (std.mem.eql(u8, a, "--emit-cs")) {
                i += 1;
                if (emit_cs != null or !gum.cs_bindings.validNamespace(v) or i >= args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) {
                    try err.writeAll("--emit-cs needs one C# namespace and output file\n");
                    return 2;
                }
                emit_cs = .{ .namespace = v, .path = args[i] };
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
    if (emit_cs != null and (roots.items.len != 1 or roots.items[0].len == 0 or std.mem.startsWith(u8, roots.items[0], "--") or std.mem.endsWith(u8, roots.items[0], "/"))) {
        try err.writeAll("--emit-cs requires exactly one non-prefix --root\n");
        return 2;
    }
    if (out_path == null and dump_layout == null and dump_draw == null and dump_text == null and deps_path == null and emit_cs == null and !list_textures) {
        try err.writeAll(usage);
        return 2;
    }

    const cwd = Io.Dir.cwd();
    const typed_paths = [_]?[]const u8{ in_path, deps_path, out_path };
    if (emit_cs) |cs| {
        if (!try separateOutput(io, arena, cs.path, typed_paths[0..3], err)) return 2;
        if (out_path) |bin| {
            if (!try separateOutput(io, arena, bin, typed_paths[0..2], err)) return 2;
        }
        if (deps_path) |deps| {
            if (!try separateOutput(io, arena, deps, typed_paths[0..1], err)) return 2;
        }
    } else if (deps_path) |lock| {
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
    var baked = false;
    defer if (baked) gpa.free(bytes);
    var deps_contents: Io.Writer.Allocating = .init(arena);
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
        baked = true;
        for (diag.warnings.items) |m| try err.print("warning: {s}\n", .{m});
        if (deps_path != null) try deps.write(&deps_contents.writer, opts);
    }
    var cs_contents: Io.Writer.Allocating = .init(arena);
    if (emit_cs) |cs| {
        gum.cs_bindings.generate(gpa, bytes, roots.items[0], cs.namespace, &cs_contents.writer, err) catch |e| {
            if (e != error.IdentifierCollision) try err.print("cannot generate bindings for '{s}': {s}\n", .{ roots.items[0], @errorName(e) });
            return 1;
        };
    }
    if (deps_path) |p| try writeOutput(io, p, deps_contents.written(), emit_cs != null);
    if (baked) if (out_path) |p| {
        if (emit_cs != null and !try separateOutput(io, arena, p, typed_paths[0..2], err)) return 2;
        try writeOutput(io, p, bytes, emit_cs != null);
        const log = if (list_textures) err else out;
        try log.print("baked {s}: {d} bytes\n", .{ p, bytes.len });
    };
    if (emit_cs) |cs| {
        // A destination that did not exist above may now resolve to an earlier output on a case-folding filesystem.
        if (!try separateOutput(io, arena, cs.path, typed_paths[0..3], err)) return 2;
        try writeOutput(io, cs.path, cs_contents.written(), true);
    }
    return try dumps(gpa, arena, bytes, list_textures, dump_layout, dump_draw, dump_text, if (text_scales.items.len != 0) text_scales.items[text_scales.items.len - 1] else 1, out, err);
}

fn separateOutput(io: Io, arena: std.mem.Allocator, path: []const u8, others: []const ?[]const u8, err: *Io.Writer) !bool {
    const location = try outputLocation(io, arena, path);
    for (others) |maybe_other| {
        const other = maybe_other orelse continue;
        if (std.mem.eql(u8, location, try outputLocation(io, arena, other))) {
            try err.print("--emit-cs needs separate input and output paths: '{s}' and '{s}'\n", .{ path, other });
            return false;
        }
    }
    return true;
}

fn outputLocation(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    return cwd.realPathFileAlloc(io, path, arena) catch |e| switch (e) {
        error.FileNotFound => {
            const parent = std.fs.path.dirname(path) orelse ".";
            const dir = cwd.realPathFileAlloc(io, parent, arena) catch |dir_err| switch (dir_err) {
                error.FileNotFound => return std.fs.path.resolveAlloc(arena, &.{ try std.process.currentPathAlloc(io, arena), path }),
                else => return dir_err,
            };
            return std.fs.path.join(arena, &.{ dir, std.fs.path.basename(path) });
        },
        else => return e,
    };
}

fn writeOutput(io: Io, path: []const u8, bytes: []const u8, atomic: bool) !void {
    const cwd = Io.Dir.cwd();
    if (!atomic) return cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
    // Replacing each directory entry keeps hardlinked outputs from modifying one another or the input.
    var file = try cwd.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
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

test "emit-cs rejects missing, multiple, prefix or malformed options before reading input" {
    const cases: []const []const [:0]const u8 = &.{
        &.{ "missing.gumx", "out.bin", "--emit-cs", "Test", "SNodes.g.cs" },
        &.{ "missing.gumx", "--root", "S", "--root", "S", "--emit-cs", "Test", "SNodes.g.cs" },
        &.{ "missing.gumx", "--root", "Folder/", "--emit-cs", "Test", "SNodes.g.cs" },
        &.{ "missing.gumx", "--root", "S", "--emit-cs", "Test" },
        &.{ "missing.gumx", "--root", "S", "--emit-cs", "Bad.2Name", "SNodes.g.cs" },
        &.{ "missing.gumx", "--root", "S", "--emit-cs", "Test", "--list-textures" },
        &.{ "missing.gumx", "--root", "S", "--emit-cs", "Test", "SNodes.g.cs", "--emit-cs", "Test", "Other.cs" },
        &.{ "missing.gumx", "out.bin", "--root", "S", "--emit-cs", "Test", "./out.bin" },
        &.{ "missing.gumx", "out.bin", "--root", "S", "--emit-cs", "Test", "SNodes.g.cs", "--deps", "./out.bin" },
    };
    for (cases) |args| {
        var output: Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var errors: Io.Writer.Allocating = .init(std.testing.allocator);
        defer errors.deinit();
        try std.testing.expectEqual(@as(u8, 2), try run(std.testing.allocator, std.testing.io, args, &output.writer, &errors.writer));
        try std.testing.expect(std.mem.startsWith(u8, errors.written(), "--emit-cs"));
        try std.testing.expectEqualStrings("", output.written());
    }
}
