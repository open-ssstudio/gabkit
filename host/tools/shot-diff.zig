//! `shot-diff`: the visual regression gate's image tool (docs/shot-gate.md).
//!
//!   shot-diff compare APPROVED.png CURRENT.png [--diff OUT.png] [--threshold DELTA_E] [--max-pixels N] [--downscale F] [--name LABEL]
//!   shot-diff reduce IN.png OUT.png FACTOR
//!   shot-diff clean PATH...
//!   shot-diff exec [--env KEY=VALUE]... -- EXE [ARG]...
//!
//! `--threshold` and `--max-pixels` are full-resolution values; `--downscale F` says both shots were reduced by F, and the
//! comparison scales them (shot_diff.zig). `clean` deletes the gate's `shots/current` and `shots/diff` directory trees
//! (missing ones included) and refuses any other path or one with a `..` component. `exec` runs EXE with the given
//! variables added to the inherited environment, buffers its stderr and prints it only when EXE fails: the render steps
//! use it so their cache key holds no environment, and a failing render still shows its message.
//!
//! Exit codes: 0 pass, 1 fail (the shots differ beyond the threshold and budget), 2 error (unreadable or missing file,
//! bad arguments, a reduce factor above the image size, a refused `clean` path). `exec` exits with the child's code (128
//! plus the signal number when it was killed).
const std = @import("std");
const diff = @import("shot_diff.zig");

extern "c" fn stbi_load_from_memory(bytes: [*]const u8, len: c_int, w: *c_int, h: *c_int, channels: *c_int, requested: c_int) ?[*]u8;
extern "c" fn stbi_image_free(ptr: ?*anyopaque) void;
extern "c" var stbi_write_png_compression_level: c_int;
extern "c" fn stbi_write_png_to_mem(bytes: [*]const u8, stride: c_int, w: c_int, h: c_int, channels: c_int, len: *c_int) ?[*]u8;

const exit_pass = 0;
const exit_fail = 1;
const exit_error = 2;

const Failure = error{ Usage, ReadFailed, InvalidPng, WriteFailed, InvalidFactor, OutOfMemory, SpawnFailed, RefusedPath, OpaqueRequired };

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
        "usage: shot-diff compare APPROVED.png CURRENT.png [--diff OUT.png] [--threshold DELTA_E] [--max-pixels N] [--downscale F] [--name LABEL]\n" ++
            "       shot-diff reduce IN.png OUT.png FACTOR\n" ++
            "       shot-diff clean PATH...\n" ++
            "       shot-diff exec [--env KEY=VALUE]... -- EXE [ARG]...\n",
        .{},
    );
    return error.Usage;
}

fn run(init: std.process.Init, args: []const [:0]const u8) Failure!u8 {
    if (args.len == 0) return usage();
    if (std.mem.eql(u8, args[0], "reduce")) return reduce(init, args[1..]);
    if (std.mem.eql(u8, args[0], "compare")) return compare(init, args[1..]);
    if (std.mem.eql(u8, args[0], "clean")) return clean(init, args[1..]);
    if (std.mem.eql(u8, args[0], "exec")) return exec(init, args[1..]);
    return usage();
}

/// Removes stale outputs before a run, so a crash can never leave an old image that looks current. Only the gate's own
/// `shots/current` and `shots/diff` trees may go.
fn clean(init: std.process.Init, paths: []const [:0]const u8) Failure!u8 {
    if (paths.len == 0) return usage();
    for (paths) |path| if (!diff.cleanPathAllowed(path)) {
        std.debug.print("shot-diff: refusing to clean {s}: only paths ending in shots/current or shots/diff, with no '..' component, may be removed\n", .{path});
        return error.RefusedPath;
    };
    for (paths) |path| {
        std.Io.Dir.cwd().deleteTree(init.io, path) catch |failure| {
            std.debug.print("shot-diff: cannot remove {s}: {s}\n", .{ path, @errorName(failure) });
            return error.WriteFailed;
        };
    }
    return exit_pass;
}

/// Runs a child with `--env` variables set on top of the inherited environment (for the child only), buffers its stderr
/// and replays it only when the child fails, so a passing render is quiet and a failing one is never silent.
fn exec(init: std.process.Init, args: []const [:0]const u8) Failure!u8 {
    var i: usize = 0;
    while (i < args.len and !std.mem.eql(u8, args[i], "--")) : (i += 2) {
        if (!std.mem.eql(u8, args[i], "--env") or i + 1 == args.len) return usage();
        const pair = args[i + 1];
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return usage();
        if (eq == 0) return usage();
        init.environ_map.put(pair[0..eq], pair[eq + 1 ..]) catch return error.OutOfMemory;
    }
    if (i + 1 >= args.len) return usage();
    const a = init.arena.allocator();
    const argv = try a.alloc([]const u8, args.len - i - 1);
    for (args[i + 1 ..], argv) |arg, *out| out.* = arg;

    var child = std.process.spawn(init.io, .{ .argv = argv, .environ_map = init.environ_map, .stderr = .pipe }) catch |failure| {
        std.debug.print("shot-diff: cannot run {s}: {s}\n", .{ argv[0], @errorName(failure) });
        return error.SpawnFailed;
    };
    var buffer: [4096]u8 = undefined;
    var reader = child.stderr.?.reader(init.io, &buffer);
    const captured = reader.interface.allocRemaining(a, .limited(64 << 20)) catch |failure| {
        child.kill(init.io);
        std.debug.print("shot-diff: cannot read the stderr of {s}: {s}\n", .{ argv[0], @errorName(failure) });
        return error.SpawnFailed;
    };
    const term = child.wait(init.io) catch |failure| {
        std.debug.print("shot-diff: cannot wait for {s}: {s}\n", .{ argv[0], @errorName(failure) });
        return error.SpawnFailed;
    };
    switch (term) {
        .exited => |code| {
            if (code != 0) std.debug.print("{s}", .{captured});
            return code;
        },
        .signal => |sig| {
            std.debug.print("{s}shot-diff: {s} was killed by signal {d}\n", .{ captured, argv[0], @intFromEnum(sig) });
            return @intCast(128 + (@intFromEnum(sig) & 0x3f));
        },
        else => {
            std.debug.print("{s}shot-diff: {s} ended abnormally\n", .{ captured, argv[0] });
            return exit_error;
        },
    }
}

fn reduce(init: std.process.Init, args: []const [:0]const u8) Failure!u8 {
    if (args.len != 3) return usage();
    const factor = std.fmt.parseInt(u32, args[2], 10) catch return usage();
    if (factor == 0) return usage();
    const a = init.arena.allocator();
    const image = try load(init.io, a, args[0]);
    // The reduced PNG is written as RGB (committed shots stay small), which would silently drop alpha.
    for (image.pixels) |px| if (px[3] != 255) {
        std.debug.print("shot-diff: {s} has transparent pixels; reduce writes opaque RGB, so a shot must be opaque\n", .{args[0]});
        return error.OpaqueRequired;
    };
    const small = diff.reduce(a, image.width, image.height, image.pixels, factor) catch |failure| switch (failure) {
        error.InvalidFactor => {
            std.debug.print("shot-diff: reduce factor {d} must be 1 to {d} for a {d}x{d} image\n", .{ factor, @max(image.width, image.height), image.width, image.height });
            return error.InvalidFactor;
        },
        else => |e| return e,
    };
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
        } else if (std.mem.eql(u8, arg, "--downscale")) {
            options.downscale = std.fmt.parseInt(u32, value, 10) catch return usage();
            if (options.downscale == 0) return usage();
        } else return usage();
    }
    if (file_count != 2) return usage();
    const label = name orelse files[1];
    // Whatever happens next, an old diff must never be left standing next to a new verdict.
    if (diff_path) |path| std.Io.Dir.cwd().deleteFile(init.io, path) catch {};

    const a = init.arena.allocator();
    const approved = load(init.io, a, files[0]) catch |failure| {
        if (failure != error.ReadFailed) return failure;
        std.debug.print("shot-diff: no approved shot {s} (the owner approves new shots with approve-shots)\n", .{files[0]});
        return exit_error;
    };
    const current = try load(init.io, a, files[1]);
    if (approved.width != current.width or approved.height != current.height) {
        std.debug.print("FAIL {s}: size {d}x{d}, approved {d}x{d}\n", .{ label, current.width, current.height, approved.width, approved.height });
        return exit_fail;
    }
    const out: ?[]diff.Rgba = if (diff_path != null) try a.alloc(diff.Rgba, current.pixels.len) else null;
    const result = diff.compare(approved.pixels, current.pixels, options, out);
    const ok = result.passes(options);
    std.debug.print("{s} {s}: {d} of {d} pixels over delta E {d:.2} (budget {d}), {d} differ at all, max delta E {d:.2}, mean {d:.4}\n", .{
        if (ok) "PASS" else "FAIL",
        label,
        result.changed,
        result.pixels,
        options.effectiveThreshold(),
        options.effectiveBudget(),
        result.different,
        result.max_delta,
        result.mean_delta,
    });
    if (diff_path) |path| if (!ok) {
        try save(init.io, path, current.width, current.height, out.?);
        std.debug.print("diff image: {s}\n", .{path});
    };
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

/// Writes an opaque RGB PNG (a screenshot has no alpha to keep; three channels and a deeper deflate search keep the
/// committed approved shots small).
fn save(io: std.Io, path: []const u8, width: u32, height: u32, pixels: []const diff.Rgba) Failure!void {
    const a = std.heap.c_allocator;
    const rgb = a.alloc(u8, pixels.len * 3) catch return error.OutOfMemory;
    defer a.free(rgb);
    for (pixels, 0..) |px, i| @memcpy(rgb[i * 3 ..][0..3], px[0..3]);
    stbi_write_png_compression_level = 20;
    var len: c_int = undefined;
    const raw = stbi_write_png_to_mem(rgb.ptr, @intCast(width * 3), @intCast(width), @intCast(height), 3, &len) orelse return error.OutOfMemory;
    defer std.c.free(raw);
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) std.Io.Dir.cwd().createDirPath(io, dir) catch return error.WriteFailed;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = raw[0..@intCast(len)] }) catch return error.WriteFailed;
}
