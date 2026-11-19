//! gk-bake: generic config baker driver over the demo schemas in `demo_schema.zig`.
//!
//!   gk-bake demo                                        bake the embedded samples in memory and read them back
//!   gk-bake table <name> <input> <output> [--csv] [--dep <name>=<blob>]... [--index <mode>]
//!   gk-bake dump <name> <blob>                          print every row of a baked table
//!   gk-bake keys <name> <blob> <EnumName>               print the key enum (Zig source) for a string-keyed table
//!   gk-bake constants <input.json> <out.zig> <out.gkcn> [--f32] generate constants accessors + blob; when <out.zig> already
//!                                                       holds the same shape, only the blob is rewritten
//!
//! Tables: factions, units. A game links `gabkit.config.bake` with its own schemas instead of this driver.

const std = @import("std");
const gabkit = @import("gabkit");
const demo = @import("demo_schema.zig");
const config = gabkit.config;
const ErrorDetail = gabkit.foundation.ErrorDetail;

const Io = std.Io;

const factions_sample = @embedFile("sample/factions.json");
const units_sample = @embedFile("sample/units.json");

const Entry = struct { name: []const u8, S: type };
const tables = .{
    Entry{ .name = "factions", .S = demo.Faction },
    Entry{ .name = "units", .S = demo.Unit },
};

const usage =
    \\usage: gk-bake demo
    \\       gk-bake table <factions|units> <input.json|.csv> <output> [--csv] [--dep <name>=<blob>]... [--index auto|sequential|ranges|sorted]
    \\       gk-bake dump <factions|units> <blob>
    \\       gk-bake keys <factions|units> <blob> <EnumName>
    \\       gk-bake constants <input.json> <out.zig> <out.gkcn> [--f32]
    \\
;

const Cli = struct {
    gpa: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,

    fn readFile(self: Cli, path: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(1 << 30));
    }

    fn writeFile(self: Cli, path: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = data });
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writer(init.io, &out_buf);
    var errw = Io.File.stderr().writer(init.io, &err_buf);
    const cli: Cli = .{ .gpa = gpa, .io = init.io, .out = &out.interface, .err = &errw.interface };
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const code = run(cli, args[1..]) catch |e| blk: {
        cli.err.print("error: {s}\n", .{@errorName(e)}) catch {};
        break :blk @as(u8, 1);
    };
    try cli.out.flush();
    try cli.err.flush();
    if (code != 0) std.process.exit(code);
}

fn run(cli: Cli, args: []const [:0]const u8) !u8 {
    if (args.len == 0) {
        try cli.err.writeAll(usage);
        return 2;
    }
    const cmd = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, cmd, "demo")) return demo_cmd(cli);
    if (std.mem.eql(u8, cmd, "table")) return tableCmd(cli, rest);
    if (std.mem.eql(u8, cmd, "dump")) return dumpCmd(cli, rest);
    if (std.mem.eql(u8, cmd, "keys")) return keysCmd(cli, rest);
    if (std.mem.eql(u8, cmd, "constants")) return constantsCmd(cli, rest);
    try cli.err.writeAll(usage);
    return 2;
}

fn demo_cmd(cli: Cli) !u8 {
    var d: ErrorDetail = .{};
    const fb = config.bake.bake(demo.Faction, cli.gpa, factions_sample, &d) catch |e| return bakeFailed(cli, e, d);
    defer cli.gpa.free(fb);
    const ub = config.bake.bakeWith(demo.Unit, cli.gpa, units_sample, .{ .deps = &.{config.bake.dep(demo.Faction, fb)} }, &d) catch |e|
        return bakeFailed(cli, e, d);
    defer cli.gpa.free(ub);
    try cli.out.print("baked factions: {d} bytes, units: {d} bytes\n\n", .{ fb.len, ub.len });
    try dumpBlob(cli.out, demo.Faction, fb);
    try dumpBlob(cli.out, demo.Unit, ub);

    // read back through the registry, the way a game holds its config
    var reg = config.ConfigRegistry.init(cli.gpa);
    defer reg.deinit();
    try reg.register(demo.Faction, fb, &d);
    try reg.register(demo.Unit, ub, &d);
    const units = reg.get(demo.Unit).?;
    const row = units.find("m01002").?;
    try cli.out.print("lookup m01002 -> row {d}, hp {d}, leader row {?d}\n", .{ row, units.row(row).hp, units.row(row).leader.index() });
    try cli.out.print("aggregate version {x}\n", .{reg.aggregateVersion()});
    return 0;
}

fn bakeFailed(cli: Cli, e: anyerror, d: ErrorDetail) u8 {
    cli.err.print("bake failed ({s}): {s}\n", .{ @errorName(e), d.message() }) catch {};
    return 1;
}

fn dumpBlob(w: *Io.Writer, comptime S: type, bytes: []const u8) !void {
    const T = config.Table(S, .{});
    var d: ErrorDetail = .{};
    const t = T.loadDetail(bytes, &d) catch |e| {
        try w.print("load failed ({s}): {s}\n", .{ @errorName(e), d.message() });
        return;
    };
    try w.print("{s}: {d} rows, content version {x}\n", .{ config.schema.tableName(S), t.len(), t.contentVersion() });
    var i: usize = 0;
    while (i < t.len()) : (i += 1) {
        const r = t.row(i);
        try w.print("  [{d}]", .{i});
        inline for (@typeInfo(S).@"struct".field_names) |name| {
            const v = @field(r, name);
            const V = @TypeOf(v);
            switch (comptime config.schema.kindOf(V)) {
                .str => try w.print(" {s}=\"{s}\"", .{ name, t.str(v) }),
                .child => {
                    const c = t.child(@field(T.Field, name), v);
                    try w.print(" {s}=[", .{name});
                    var j: usize = 0;
                    while (j < c.len()) : (j += 1) {
                        if (j > 0) try w.writeAll(", ");
                        try writeRow(w, c, j);
                    }
                    try w.writeAll("]");
                },
                .ref => if (v.index()) |idx| try w.print(" {s}->{d}", .{ name, idx }) else try w.print(" {s}=-", .{name}),
                .@"enum" => try w.print(" {s}={s}", .{ name, @tagName(v) }),
                else => try w.print(" {s}={any}", .{ name, v }),
            }
        }
        try w.writeAll("\n");
    }
    try w.writeAll("\n");
}

fn writeRow(w: *Io.Writer, t: anytype, i: usize) !void {
    const r = t.row(i);
    try w.writeAll("{");
    inline for (@typeInfo(@TypeOf(r)).@"struct".field_names, 0..) |name, k| {
        if (k > 0) try w.writeAll(" ");
        const v = @field(r, name);
        switch (comptime config.schema.kindOf(@TypeOf(v))) {
            .str => try w.print("{s}=\"{s}\"", .{ name, t.str(v) }),
            else => try w.print("{s}={any}", .{ name, v }),
        }
    }
    try w.writeAll("}");
}

fn tableCmd(cli: Cli, args: []const [:0]const u8) !u8 {
    if (args.len < 3) {
        try cli.err.writeAll(usage);
        return 2;
    }
    const name = args[0];
    const input = args[1];
    const output = args[2];
    var csv = std.mem.endsWith(u8, input, ".csv");
    var index: config.bake.IndexMode = .auto;
    var dep_names: std.ArrayList([]const u8) = .empty;
    defer dep_names.deinit(cli.gpa);
    var dep_paths: std.ArrayList([]const u8) = .empty;
    defer dep_paths.deinit(cli.gpa);
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--csv")) {
            csv = true;
        } else if (std.mem.eql(u8, a, "--index") and i + 1 < args.len) {
            i += 1;
            index = std.meta.stringToEnum(config.bake.IndexMode, args[i]) orelse {
                try cli.err.print("unknown index mode '{s}'\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--dep") and i + 1 < args.len) {
            i += 1;
            const eq = std.mem.indexOfScalar(u8, args[i], '=') orelse {
                try cli.err.writeAll("--dep expects <name>=<blob>\n");
                return 2;
            };
            try dep_names.append(cli.gpa, args[i][0..eq]);
            try dep_paths.append(cli.gpa, args[i][eq + 1 ..]);
        } else {
            try cli.err.print("unknown argument '{s}'\n", .{a});
            return 2;
        }
    }
    inline for (tables) |t| {
        if (std.mem.eql(u8, name, t.name)) return bakeTable(cli, t.S, input, output, csv, index, dep_names.items, dep_paths.items);
    }
    try cli.err.print("unknown table '{s}' (factions, units)\n", .{name});
    return 2;
}

fn bakeTable(
    cli: Cli,
    comptime S: type,
    input: []const u8,
    output: []const u8,
    csv: bool,
    index: config.bake.IndexMode,
    dep_names: []const []const u8,
    dep_paths: []const []const u8,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(cli.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try cli.readFile(input);
    defer cli.gpa.free(source);
    var deps: std.ArrayList(config.bake.Dep) = .empty;
    for (dep_names, dep_paths) |dn, dp| {
        const bytes = try cli.readFile(dp);
        // Dep bytes must be aligned for loading.
        const aligned = try config.ConfigBytes.copyFrom(arena, bytes);
        cli.gpa.free(bytes);
        var found = false;
        inline for (tables) |t| {
            if (std.mem.eql(u8, dn, t.name)) {
                try deps.append(arena, config.bake.dep(t.S, aligned.bytes));
                found = true;
            }
        }
        if (!found) {
            try cli.err.print("unknown dep table '{s}'\n", .{dn});
            return 2;
        }
    }
    var d: ErrorDetail = .{};
    const blob = config.bake.bakeWith(S, cli.gpa, source, .{
        .format = if (csv) .csv else .json,
        .deps = deps.items,
        .index = index,
    }, &d) catch |e| return bakeFailed(cli, e, d);
    defer cli.gpa.free(blob);
    try cli.writeFile(output, blob);
    try cli.out.print("{s}: {d} bytes -> {s}\n", .{ config.schema.tableName(S), blob.len, output });
    return 0;
}

fn dumpCmd(cli: Cli, args: []const [:0]const u8) !u8 {
    if (args.len != 2) {
        try cli.err.writeAll(usage);
        return 2;
    }
    const bytes = try cli.readFile(args[1]);
    defer cli.gpa.free(bytes);
    const owned = try config.ConfigBytes.copyFrom(cli.gpa, bytes);
    defer owned.deinit(cli.gpa);
    inline for (tables) |t| {
        if (std.mem.eql(u8, args[0], t.name)) {
            try dumpBlob(cli.out, t.S, owned.bytes);
            return 0;
        }
    }
    try cli.err.print("unknown table '{s}'\n", .{args[0]});
    return 2;
}

fn keysCmd(cli: Cli, args: []const [:0]const u8) !u8 {
    if (args.len != 3) {
        try cli.err.writeAll(usage);
        return 2;
    }
    const bytes = try cli.readFile(args[1]);
    defer cli.gpa.free(bytes);
    const owned = try config.ConfigBytes.copyFrom(cli.gpa, bytes);
    defer owned.deinit(cli.gpa);
    inline for (tables) |t| {
        if (std.mem.eql(u8, args[0], t.name)) {
            try config.bake.emitKeyEnum(t.S, owned.bytes, args[2], cli.out);
            return 0;
        }
    }
    try cli.err.print("unknown table '{s}'\n", .{args[0]});
    return 2;
}

/// Reads `pub const shape_id: u64 = 0x...;` from a generated constants file.
fn existingShape(source: []const u8) ?u64 {
    const marker = "pub const shape_id: u64 = 0x";
    const i = std.mem.indexOf(u8, source, marker) orelse return null;
    const rest = source[i + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ';') orelse return null;
    return std.fmt.parseInt(u64, rest[0..end], 16) catch null;
}

fn constantsCmd(cli: Cli, args: []const [:0]const u8) !u8 {
    var options: config.constants.Options = .{};
    if (args.len == 4 and std.mem.eql(u8, args[3], "--f32")) {
        options.float_type = .f32;
    } else if (args.len != 3) {
        try cli.err.writeAll(usage);
        return 2;
    }
    const source = try cli.readFile(args[0]);
    defer cli.gpa.free(source);
    var d: ErrorDetail = .{};
    const g = config.constants.generateWith(cli.gpa, source, std.fs.path.basename(args[0]), options, &d) catch |e| return bakeFailed(cli, e, d);
    defer g.deinit(cli.gpa);
    const old = cli.readFile(args[1]) catch null;
    defer if (old) |o| cli.gpa.free(o);
    if (old != null and existingShape(old.?) == g.shape_id) {
        try cli.out.print("shape unchanged ({x}): {s} kept\n", .{ g.shape_id, args[1] });
    } else {
        try cli.writeFile(args[1], g.source);
        try cli.out.print("shape {x}: wrote {s}\n", .{ g.shape_id, args[1] });
    }
    try cli.writeFile(args[2], g.blob);
    try cli.out.print("wrote {s} ({d} bytes)\n", .{ args[2], g.blob.len });
    return 0;
}

test "demo samples bake, read back and round-trip" {
    const a = std.testing.allocator;
    var d: ErrorDetail = .{};
    const fb = try config.bake.bake(demo.Faction, a, factions_sample, &d);
    defer a.free(fb);
    const ub = try config.bake.bakeWith(demo.Unit, a, units_sample, .{ .deps = &.{config.bake.dep(demo.Faction, fb)} }, &d);
    defer a.free(ub);
    const t = try config.Table(demo.Unit, .{}).load(ub);
    try std.testing.expectEqual(@as(usize, 3), t.len());
    const row = t.find("m01002").?;
    try std.testing.expectEqual(@as(u32, 1), row);
    try std.testing.expectEqual(@as(?u32, 0), t.row(row).leader.index());
    const skills = t.child(.skills, t.row(0).skills);
    try std.testing.expectEqualStrings("Guard", skills.str(skills.row(1).name));
    const ft = try config.Table(demo.Faction, .{}).load(fb);
    try std.testing.expectEqual(@as(u32, 0xFFFFFF), ft.row(2).color);
}

const gen_constants = @import("sample/constants.gen.zig");

test "generated constants match the sample and read back" {
    const a = std.testing.allocator;
    var d: ErrorDetail = .{};
    const src = @embedFile("sample/constants.json");
    const g = try config.constants.generate(a, src, "constants.json", &d);
    defer g.deinit(a);
    // The checked-in accessors are current: regenerate with
    //   zig build bake -- constants tools/bake/sample/constants.json tools/bake/sample/constants.gen.zig tools/bake/sample/constants.gkcn
    try std.testing.expectEqualStrings(@embedFile("sample/constants.gen.zig"), g.source);
    try std.testing.expectEqual(gen_constants.shape_id, g.shape_id);

    const c = try gen_constants.Constants.load(g.blob);
    const root = c.root();
    try std.testing.expectEqual(@as(i32, 30), root.Engine().TickHz());
    try std.testing.expectEqualStrings("core", root.Engine().Name());
    try std.testing.expect(root.Engine().Deterministic());
    try std.testing.expectEqual(@as(i32, 12), root.Economy().OfflineCapHours());
    try std.testing.expectEqual(@as(usize, 3), gen_constants.Root_Economy_Levels.len);
    try std.testing.expectEqual(@as(i32, 250), root.Economy().Levels().at(1).Cost());
    try std.testing.expectEqual(@as(f64, 1.25), root.Economy().Levels().at(2).Growth());
    try std.testing.expectEqual(@as(f64, 2.5), root.Rates().at(2));
    try std.testing.expectEqual(@as(f64, 1), root.Rates().at(1));

    // a value edit re-bakes only the blob; the old accessors still load it
    const src2 = try std.mem.replaceOwned(u8, a, src, "\"TickHz\": 30", "\"TickHz\": 60");
    defer a.free(src2);
    const edited = try config.constants.bakeBlob(a, src2, g.shape_id, &d);
    defer a.free(edited);
    const c2 = try gen_constants.Constants.load(edited);
    try std.testing.expectEqual(@as(i32, 60), c2.root().Engine().TickHz());
    try std.testing.expect(c2.contentVersion() != c.contentVersion());

    // a blob for another shape is refused
    const other = try config.constants.bakeBlob(a, "{\"A\":1}", null, &d);
    defer a.free(other);
    try std.testing.expectError(error.SchemaMismatch, gen_constants.Constants.load(other));

    // registry accepts constants blobs too
    var reg = config.ConfigRegistry.init(a);
    defer reg.deinit();
    try reg.registerConstants("constants", g.blob, &d);
    try std.testing.expectEqual(c.contentVersion(), reg.version("constants").?);
}

test "generated f32 accessors read the baked constants" {
    const generated = @import("constants_f32");
    const c = try generated.Constants.load(@embedFile("constants_f32_blob"));
    const root = c.root();
    const growth = root.Economy().Levels().at(1).Growth();
    const rate = root.Rates().at(1);
    try std.testing.expectEqual(f32, @TypeOf(growth));
    try std.testing.expectEqual(f32, @TypeOf(rate));
    try std.testing.expectEqual(@as(f32, 1.2), growth);
    try std.testing.expectEqual(@as(f32, 1), rate);
    try std.testing.expectEqual(@as(i32, 30), root.Engine().TickHz());
    try std.testing.expectError(error.SchemaMismatch, gen_constants.Constants.load(@embedFile("constants_f32_blob")));
}
