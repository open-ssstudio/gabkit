//! `shot-diff`: the visual regression gate's image tool (docs/shot-gate.md).
//!
//!   shot-diff compare APPROVED.png CURRENT.png [--diff OUT.png] [--threshold DELTA_E] [--max-pixels N] [--name LABEL]
//!   shot-diff reduce IN.png OUT.png FACTOR
//!
//! Exit codes: 0 pass, 1 fail (the shots differ beyond the threshold and budget), 2 error (unreadable or missing file,
//! bad arguments).
const std = @import("std");
const diff = @import("shot_diff.zig");

extern "c" fn stbi_load_from_memory(bytes: [*]const u8, len: c_int, w: *c_int, h: *c_int, channels: *c_int, requested: c_int) ?[*]u8;
extern "c" fn stbi_image_free(ptr: ?*anyopaque) void;
extern "c" fn stbi_write_png_to_mem(bytes: [*]const u8, stride: c_int, w: c_int, h: c_int, channels: c_int, len: *c_int) ?[*]u8;

const exit_pass = 0;
const exit_fail = 1;
const exit_error = 2;

const Failure = error{ Usage, ReadFailed, InvalidPng, WriteFailed, OutOfMemory };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const code = run(init, args[1..]) catch |failure| {
        if (failure != error.Usage) std.debug.print("shot-diff: error: {s}\n", .{@errorName(failure)});
        std.process.exit(exit_error);
    };
    std.process.exit(code);
}

fn usage() Failure {
    std.debug.print(
        "usage: shot-diff compare APPROVED.png CURRENT.png [--diff OUT.png] [--threshold DELTA_E] [--max-pixels N] [--name LABEL]\n" ++
            "       shot-diff reduce IN.png OUT.png FACTOR\n",
        .{},
    );
    return error.Usage;
}

fn run(init: std.process.Init, args: []const [:0]const u8) Failure!u8 {
    if (args.len == 0) return usage();
    if (std.mem.eql(u8, args[0], "reduce")) return reduce(init, args[1..]);
    if (std.mem.eql(u8, args[0], "compare")) return compare(init, args[1..]);
    return usage();
}

fn reduce(init: std.process.Init, args: []const [:0]const u8) Failure!u8 {
    if (args.len != 3) return usage();
    const factor = std.fmt.parseInt(u32, args[2], 10) catch return usage();
    if (factor == 0) return usage();
    const a = init.arena.allocator();
    const image = try load(init.io, a, args[0]);
    const small = try diff.reduce(a, image.width, image.height, image.pixels, factor);
    try save(init.io, args[1], small.width, small.height, small.pixels);
    return exit_pass;
}

fn compare(init: std.process.Init, args: []const [:0]const u8) Failure!u8 {
    var options: diff.Options = .{};
    var diff_path: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var files: [2][]const u8 = undefined;
    var file_count: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (file_count == files.len) return usage();
            files[file_count] = arg;
            file_count += 1;
            continue;
        }
        i += 1;
        if (i == args.len) return usage();
        const value = args[i];
        if (std.mem.eql(u8, arg, "--diff")) {
            diff_path = value;
        } else if (std.mem.eql(u8, arg, "--name")) {
            name = value;
        } else if (std.mem.eql(u8, arg, "--threshold")) {
            options.threshold = std.fmt.parseFloat(f32, value) catch return usage();
            if (!std.math.isFinite(options.threshold) or options.threshold < 0) return usage();
        } else if (std.mem.eql(u8, arg, "--max-pixels")) {
            options.max_pixels = std.fmt.parseInt(u64, value, 10) catch return usage();
        } else return usage();
    }
    if (file_count != 2) return usage();
    const label = name orelse files[1];

    const a = init.arena.allocator();
    const approved = load(init.io, a, files[0]) catch |failure| {
        if (failure == error.ReadFailed) std.debug.print("shot-diff: no approved shot {s} (the owner approves new shots with approve-shots)\n", .{files[0]});
        return failure;
    };
    const current = try load(init.io, a, files[1]);
    if (approved.width != current.width or approved.height != current.height) {
        std.debug.print("FAIL {s}: size {d}x{d}, approved {d}x{d}\n", .{ label, current.width, current.height, approved.width, approved.height });
        return exit_fail;
    }
    const out: ?[]diff.Rgba = if (diff_path != null) try a.alloc(diff.Rgba, current.pixels.len) else null;
    const result = diff.compare(approved.pixels, current.pixels, options, out);
    const ok = result.passes(options);
    std.debug.print("{s} {s}: {d} of {d} pixels over delta E {d:.1} (budget {d}), {d} differ at all, max delta E {d:.2}, mean {d:.4}\n", .{
        if (ok) "PASS" else "FAIL",
        label,
        result.changed,
        result.pixels,
        options.threshold,
        options.max_pixels,
        result.different,
        result.max_delta,
        result.mean_delta,
    });
    if (diff_path) |path| {
        if (ok) {
            // A leftover diff from an earlier failure would point at a shot that now passes.
            std.Io.Dir.cwd().deleteFile(init.io, path) catch {};
        } else {
            try save(init.io, path, current.width, current.height, out.?);
            std.debug.print("diff image: {s}\n", .{path});
        }
    }
    return if (ok) exit_pass else exit_fail;
}

fn load(io: std.Io, a: std.mem.Allocator, path: []const u8) Failure!diff.Image {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 << 20)) catch return error.ReadFailed;
    if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") or bytes.len > std.math.maxInt(c_int)) {
        std.debug.print("shot-diff: {s} is not a PNG\n", .{path});
        return error.InvalidPng;
    }
    var w: c_int = undefined;
    var h: c_int = undefined;
    var channels: c_int = undefined;
    const raw = stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &channels, 4) orelse {
        std.debug.print("shot-diff: cannot decode {s}\n", .{path});
        return error.InvalidPng;
    };
    defer stbi_image_free(raw);
    const count = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    const pixels = try a.alloc(diff.Rgba, count);
    const source: [*]const diff.Rgba = @ptrCast(raw);
    @memcpy(pixels, source[0..count]);
    return .{ .width = @intCast(w), .height = @intCast(h), .pixels = pixels };
}

fn save(io: std.Io, path: []const u8, width: u32, height: u32, pixels: []const diff.Rgba) Failure!void {
    var len: c_int = undefined;
    const raw = stbi_write_png_to_mem(@ptrCast(pixels.ptr), @intCast(width * 4), @intCast(width), @intCast(height), 4, &len) orelse return error.OutOfMemory;
    defer std.c.free(raw);
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) std.Io.Dir.cwd().createDirPath(io, dir) catch return error.WriteFailed;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = raw[0..@intCast(len)] }) catch return error.WriteFailed;
}
