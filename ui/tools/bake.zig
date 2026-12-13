const std = @import("std");
const ui = @import("gk_ui");
const cli = @import("cli.zig");
const fonts = @import("font_catalog.zig");
const Io = std.Io;

const usage = "usage: ui-bake <dir with .ui.zon> -o out.uib [--palette p.json] [--rich-names names.zon] [--verify] [--fonts map.zon] [--emit-zig FILE] [--depfile FILE] [--material-layout NAME.layout.zon]... [--stats]\n";

pub fn main(init: std.process.Init) !void {
    try cli.main(init, "ui-bake", run);
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len < 3 or !std.mem.eql(u8, args[1], "-o")) {
        try err.writeAll(usage);
        return 2;
    }
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    var palette_path: ?[]const u8 = null;
    var rich_names_path: ?[]const u8 = null;
    var verify = false;
    var stats = false;
    var font_map_path: ?[]const u8 = null;
    var zig_path: ?[]const u8 = null;
    var depfile_path: ?[]const u8 = null;
    var layout_paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--palette") and palette_path == null and i + 1 < args.len) {
            i += 1;
            palette_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--rich-names") and rich_names_path == null and i + 1 < args.len) {
            i += 1;
            rich_names_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--fonts") and font_map_path == null and i + 1 < args.len) {
            i += 1;
            font_map_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--emit-zig") and zig_path == null and i + 1 < args.len) {
            i += 1;
            zig_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--depfile") and depfile_path == null and i + 1 < args.len) {
            i += 1;
            depfile_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--material-layout") and i + 1 < args.len) {
            i += 1;
            try layout_paths.append(a, args[i]);
        } else if (std.mem.eql(u8, args[i], "--verify") and !verify) {
            verify = true;
        } else if (std.mem.eql(u8, args[i], "--stats") and !stats) {
            stats = true;
        } else {
            try err.writeAll(usage);
            return 2;
        }
    }
    const sidecar_path = if (font_map_path != null) try std.fmt.allocPrint(a, "{s}.fonts.zon", .{args[2]}) else null;
    const outputs = [_]?[]const u8{ args[2], zig_path, sidecar_path, depfile_path };
    var destinations: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (outputs) |maybe| if (maybe) |path| {
        const resolved = try cli.outputPath(a, init.io, cwd, path);
        const entry = try destinations.getOrPut(a, resolved);
        if (entry.found_existing) return conflictingPaths(err, path, entry.value_ptr.*);
        entry.value_ptr.* = path;
    };
    for ([_]?[]const u8{ args[0], palette_path, font_map_path, rich_names_path }) |maybe| if (maybe) |path| {
        const resolved = try cli.outputPath(a, init.io, cwd, path);
        if (destinations.get(resolved)) |output| return conflictingPaths(err, output, path);
    };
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
    for (inputs) |input| {
        const resolved = try dir.realPathFileAlloc(init.io, input.path, a);
        if (destinations.get(resolved)) |output| return conflictingPaths(err, output, input.path);
    }
    const rich_names = if (rich_names_path) |path| blk: {
        const source = try cwd.readFileAllocOptions(init.io, path, a, .limited(16 << 20), .of(u8), 0);
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        break :blk std.zon.parse.fromSlice(ui.bake.RichNames, .{ .gpa = init.gpa, .arena = a, .source = source, .diagnostics = &diagnostics }) catch |e| {
            if (e == error.OutOfMemory) return e;
            try err.print("{f}", .{diagnostics.fmt(path)});
            return 1;
        };
    } else ui.bake.RichNames{};
    // The game shaders' layouts (docs/formats/material-layout.md): a document's `.materials` may name them.
    const layouts = ui.material_layout.readAll(init.gpa, a, init.io, cwd, layout_paths.items, err) catch |e| switch (e) {
        error.InvalidLayout => return 1,
        else => |x| return x,
    };
    var reads: ui.bake.Reads = .empty;
    const model = ui.bake.buildWithMaterials(init.gpa, &diag, init.io, dir, inputs, palette, rich_names, &reads, layouts) catch |e| {
        for (diag.messages.items) |msg| try err.print("{s}\n", .{msg});
        try err.print("bake failed: {d} problem(s)\n", .{diag.messages.items.len});
        if (e != error.BakeFailed) return e;
        return 1;
    };
    for (model.textures) |texture| {
        const resolved = try dir.realPathFileAlloc(init.io, texture.path, a);
        if (destinations.get(resolved)) |output| return conflictingPaths(err, output, texture.path);
    }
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
    const binding_hash = ui.uib.bindingHash(bytes);
    const catalog_bytes = if (font_map_path) |path| blk: {
        const map = try fonts.readMap(init, path, err);
        const catalog = try fonts.collect(a, decoded, map, binding_hash, rich_names.styles, err);
        break :blk try std.fmt.allocPrint(a, "{f}\n", .{std.zon.fmt(catalog, .{})});
    } else null;
    const zig_bytes = if (zig_path != null)
        try ui.bindings.generate(a, decoded, binding_hash)
    else
        null;
    if (depfile_path) |path| {
        // Every file the result depends on besides the output, as absolute paths, one per line.
        var list: std.Io.Writer.Allocating = .init(a);
        for ([_]?[]const u8{ palette_path, font_map_path, rich_names_path }) |maybe| if (maybe) |file| {
            try list.writer.print("{s}\n", .{try cwd.realPathFileAlloc(init.io, file, a)});
        };
        for (layout_paths.items) |file| try list.writer.print("{s}\n", .{try cwd.realPathFileAlloc(init.io, file, a)});
        for (inputs) |input| try list.writer.print("{s}\n", .{try dir.realPathFileAlloc(init.io, input.path, a)});
        for (reads.items) |file| try list.writer.print("{s}\n", .{try dir.realPathFileAlloc(init.io, file, a)});
        try cwd.writeFile(init.io, .{ .sub_path = path, .data = list.written() });
    }
    if (sidecar_path) |path| try cwd.writeFile(init.io, .{ .sub_path = path, .data = catalog_bytes.? });
    if (zig_path) |path| try cwd.writeFile(init.io, .{ .sub_path = path, .data = zig_bytes.? });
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
    if (stats) try printStats(out, decoded, bytes.len, std.mem.readInt(u16, bytes[4..6], .little));
    return 0;
}

/// Where the file's bytes go: each record array of the model, the string pool, and each document's clips.
fn printStats(out: *Io.Writer, model: ui.uib.Model, total: usize, wire_version: u16) !void {
    var records: usize = 0;
    try out.print("{s:<24} {s:>8} {s:>10}\n", .{ "records", "count", "bytes" });
    inline for (@typeInfo(ui.uib.Model).@"struct".field_names) |name| {
        const items = @field(model, name);
        if (@typeInfo(@TypeOf(items)) == .pointer) {
            const size = if (comptime std.mem.eql(u8, name, "blocks"))
                try ui.uib.blockBytes(model, model.tracks)
            else
                try ui.uib.recordBytes(items, wire_version);
            records += size;
            try out.print("{s:<24} {d:>8} {d:>10}\n", .{ name, items.len, size });
        }
    }
    try out.print("{s:<24} {s:>8} {d:>10}\n", .{ "header, counts, strings", "", total - records });
    try out.print("{s:<24} {s:>6} {s:>6} {s:>7} {s:>10}\n", .{ "clips by document", "clips", "tracks", "blocks", "bytes" });
    for (model.documents) |d| {
        const clips = d.clips(model);
        if (clips.len == 0) continue;
        var size = try ui.uib.recordBytes(clips, wire_version);
        var tracks: usize = 0;
        var blocks: usize = 0;
        for (clips) |c| {
            const owned = c.tracks.of(ui.uib.Track, model.tracks);
            tracks += owned.len;
            size += try ui.uib.recordBytes(owned, wire_version) + try ui.uib.recordBytes(c.keys.of(ui.uib.ClipKey, model.clip_keys), wire_version) +
                try ui.uib.recordBytes(c.pivots.of(ui.uib.Pivot, model.pivots), wire_version);
            for (owned) |t| blocks += t.blocks.len;
            size += try ui.uib.blockBytes(model, owned);
        }
        try out.print("{s:<24} {d:>6} {d:>6} {d:>7} {d:>10}\n", .{ d.name, clips.len, tracks, blocks, size });
    }
}

fn conflictingPaths(err: *Io.Writer, output: []const u8, other: []const u8) Io.Writer.Error!u8 {
    try err.print("bake output '{s}' conflicts with '{s}'\n", .{ output, other });
    return 2;
}
