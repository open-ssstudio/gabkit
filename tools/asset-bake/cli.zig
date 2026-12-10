//! The `gk-asset-bake` command line, shared by the stock executable (`main.zig`) and the one `addAssets` builds with a
//! game's scene component types (`scene_main.zig`).
//!
//! ```text
//! gk-asset-bake SOURCE OUT [--check] [--verbose] [--cache DIR] [--ui-bake EXE] [--glyph-bake EXE] [--seal-key FILE] [--pack NAME]...
//! gk-asset-bake scene validate SOURCE [SCENE...]
//! gk-asset-bake scene inspect PACK SCENE
//! gk-asset-bake scene outline SOURCE SCENE
//! ```

const std = @import("std");
const lib = @import("lib.zig");
const tables = @import("tables.zig");
const seal_tool = @import("seal_tool.zig");
const scene_bake = @import("scene_bake.zig");
const Io = std.Io;

const usage =
    \\Usage: gk-asset-bake SOURCE OUT [--check] [--verbose] [--cache DIR] [--ui-bake EXE] [--glyph-bake EXE] [--seal-key FILE] [--pack NAME]...
    \\       gk-asset-bake scene validate SOURCE [SCENE...]
    \\       gk-asset-bake scene inspect PACK SCENE
    \\       gk-asset-bake scene outline SOURCE SCENE
    \\
    \\SOURCE is the asset root. OUT receives <pack>.gkpack per pack, assets.zig (typed ids), gen/*.zig and
    \\asset-bake.outputs. Only assets whose inputs, settings or baker changed are baked again.
    \\  --check       change nothing; exit 0 when OUT is current, 2 when it is out of date, 1 on errors
    \\  --verbose     list each asset as baked or cached
    \\  --cache DIR   where baked objects are kept (default OUT/.asset-cache)
    \\  --ui-bake EXE the ui-bake executable of the gabkit_ui package (needed for *.ui folders)
    \\  --glyph-bake EXE  the ui-glyph-bake executable (needed when a *.ui folder sets `.glyphs`)
    \\  --seal-key FILE  the key file that seals the assets with `.seal` (docs/assets.md "Sealing")
    \\  --pack NAME   require that pack to exist; repeatable
    \\
    \\scene validate  check scenes (every *.scene.zon of SOURCE when none is named) and print the diagnostics as JSON;
    \\                exit 1 when there is an error
    \\scene inspect   print a baked scene's objects and components as JSON (SCENE is its path in the asset root)
    \\scene outline   bake one scene in memory and print its diagnostics, objects (with names and the file each came
    \\                from) and components as JSON, for the scene editor; exit 1 when there is an error
    \\
;

/// What the executable links: its config table schemas and scene component types.
pub const Linked = struct {
    tables: []const tables.TableDef = &.{},
    scenes: *const scene_bake.SceneDef = &scene_bake.builtin_only,
};

pub fn main(init: std.process.Init, linked: Linked) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writer(io, &out_buf);
    var err = Io.File.stderr().writer(io, &err_buf);

    if (args.len >= 2 and std.mem.eql(u8, args[1], "scene")) {
        const sub = if (args.len >= 3) args[2] else "";
        if (std.mem.eql(u8, sub, "validate") and args.len >= 4) {
            const ok = try scene_bake.validate(gpa, io, linked.scenes, args[3], args[4..], &out.interface);
            try out.interface.flush();
            if (!ok) std.process.exit(1);
            return;
        }
        if (std.mem.eql(u8, sub, "outline") and args.len == 5) {
            const ok = try scene_bake.outline(gpa, io, linked.scenes, args[3], args[4], &out.interface);
            try out.interface.flush();
            if (!ok) std.process.exit(1);
            return;
        }
        if (std.mem.eql(u8, sub, "inspect") and args.len == 5) {
            scene_bake.inspect(gpa, io, linked.scenes, args[3], args[4], &out.interface) catch |e|
                return fail(io, "scene inspect {s} {s}: {s}", .{ args[3], args[4], @errorName(e) });
            try out.interface.flush();
            return;
        }
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    }

    var opts: lib.Options = .{ .source = "", .out = "", .tables = linked.tables, .scenes = linked.scenes };
    var packs: std.ArrayList([]const u8) = .empty;
    var positional: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
            return;
        } else if (std.mem.eql(u8, arg, "--check")) {
            opts.check = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--cache") or std.mem.eql(u8, arg, "--ui-bake") or std.mem.eql(u8, arg, "--glyph-bake") or std.mem.eql(u8, arg, "--seal-key") or std.mem.eql(u8, arg, "--pack")) {
            i += 1;
            if (i >= args.len) return fail(io, "{s} needs a value", .{arg});
            switch (arg[2]) {
                'c' => opts.cache = args[i],
                'u' => opts.ui_bake = args[i],
                'g' => opts.glyph_bake = args[i],
                's' => opts.seal_key = seal_tool.readKeyFile(gpa, io, args[i]) catch |e|
                    return fail(io, "cannot read the seal key {s}: {s} (a key file is 64 hex digits; `zig build pack-key` makes one)", .{ args[i], @errorName(e) }),
                else => try packs.append(init.arena.allocator(), args[i]),
            }
        } else if (arg.len > 0 and arg[0] == '-') {
            return fail(io, "unknown option '{s}'", .{arg});
        } else {
            switch (positional) {
                0 => opts.source = arg,
                1 => opts.out = arg,
                else => return fail(io, "unexpected argument '{s}'", .{arg}),
            }
            positional += 1;
        }
    }
    if (positional != 2) {
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    }
    opts.require_packs = packs.items;

    const outcome = try lib.run(gpa, io, opts, &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    switch (outcome.status) {
        .ok => {},
        .errors => {
            err.interface.print("asset-bake: {d} error(s), {d} warning(s); nothing written\n", .{ outcome.errors, outcome.warnings }) catch {};
            err.interface.flush() catch {};
            std.process.exit(1);
        },
        .out_of_date => std.process.exit(2),
    }
}

fn fail(io: Io, comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "gk-asset-bake: " ++ fmt ++ "\n", args) catch "gk-asset-bake: bad arguments\n";
    Io.File.stderr().writeStreamingAll(io, text) catch {};
    std.process.exit(2);
}
