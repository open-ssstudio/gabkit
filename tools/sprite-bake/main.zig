const std = @import("std");
const input = @import("import.zig");
const pack = @import("pack.zig");
const baker = @import("bake.zig");
const diagnostics = @import("diagnostics.zig");
const Scale = @import("scale.zig").Scale;
const astc = @import("astc.zig");

const usage =
    \\Usage: gk-sprite-bake NAME SOURCE_DIR OUTPUT_DIR [options]
    \\  --format png|caelus|aseprite        --manifest FILE.anim.zon
    \\  --descriptor FILE.json             --image FILE.png
    \\  --page-size PIXELS                  --page-count COUNT
    \\  --padding PIXELS                   --straight
    \\  --scale DECIMAL|N/D                (0 < scale <= 1)
    \\  --astc 4x4|5x5|6x6|8x8             also write NAME-N.astc pages
    \\
;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return;
    }
    run(a, init.io, args[1..]) catch |err| {
        if (err == error.Usage) std.Io.File.stderr().writeStreamingAll(init.io, usage) catch {};
        if (args.len >= 3) {
            std.log.err("bake '{s}' from '{s}': {s}", .{ args[1], args[2], @errorName(err) });
        }
        std.process.exit(1);
    };
}

fn run(a: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    if (args.len < 3) return error.Usage;
    const name = args[0];
    if (name.len == 0) return error.Usage;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.Usage;

    var import_options: input.Options = .{};
    var pack_options: pack.Options = .{};
    var page_count: ?usize = null;
    var i: usize = 3;
    while (i < args.len) {
        const arg = args[i];
        i += 1;
        if (std.mem.eql(u8, arg, "--straight")) {
            pack_options.premultiply = false;
            continue;
        }
        if (i == args.len) return error.Usage;
        const value = args[i];
        i += 1;
        if (std.mem.eql(u8, arg, "--format")) {
            import_options.format = std.meta.stringToEnum(input.Format, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, arg, "--manifest")) {
            import_options.manifest = value;
        } else if (std.mem.eql(u8, arg, "--descriptor")) {
            import_options.descriptor = value;
        } else if (std.mem.eql(u8, arg, "--image")) {
            import_options.image = value;
        } else if (std.mem.eql(u8, arg, "--page-size")) {
            pack_options.page_size = try std.fmt.parseInt(u16, value, 10);
        } else if (std.mem.eql(u8, arg, "--padding")) {
            pack_options.padding = try std.fmt.parseInt(u16, value, 10);
        } else if (std.mem.eql(u8, arg, "--page-count")) {
            page_count = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--scale")) {
            import_options.scale = Scale.parse(value) catch |err| {
                diagnostics.err("--scale '{s}': {s}", .{ value, Scale.diagnostic });
                return err;
            };
        } else if (std.mem.eql(u8, arg, "--astc")) {
            pack_options.astc = std.meta.stringToEnum(astc.Block, value) orelse {
                diagnostics.err("--astc '{s}': {s}", .{ value, astc.Block.diagnostic });
                return error.Usage;
            };
        } else return error.Usage;
    }

    const cwd: std.Io.Dir = .cwd();
    const source = try cwd.openDir(io, args[1], .{ .iterate = true });
    defer source.close(io);
    const files = try baker.bake(a, try input.load(a, io, source, import_options), pack_options);
    if (page_count) |expected| {
        if (files.pages.len != expected) {
            std.log.err("expected {d} atlas pages, baked {d}", .{ expected, files.pages.len });
            return error.PageCountMismatch;
        }
    }
    const out = try cwd.createDirPathOpen(io, args[2], .{});
    defer out.close(io);
    try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.gkss", .{name}), .data = files.blob });
    try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.zig", .{name}), .data = files.enums });
    for (files.pages, 0..) |page, index| {
        try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}-{d}.png", .{ name, index }), .data = page });
    }
    for (files.astc_pages, 0..) |page, index| {
        try out.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}-{d}.astc", .{ name, index }), .data = page });
    }
}
