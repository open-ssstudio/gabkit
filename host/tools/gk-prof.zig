//! Offline profiler reports and Chrome/Perfetto trace export. See docs/formats/gkprof.md.
const std = @import("std");
const capture = @import("profile_capture");

const Io = std.Io;
const max_capture_bytes = capture.max_file_bytes;
const usage =
    \\usage: gk-prof export FILE --chrome OUT.json
    \\       gk-prof summary FILE [--frames FIRST..LAST]
    \\       gk-prof diff BASELINE CANDIDATE
    \\
;
var stdout_buf: [8192]u8 = undefined;

const ExportInfo = struct { frames: usize, events: usize };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const code = run(arena, init.io, argv[1..]) catch |failure| switch (failure) {
        error.Usage => blk: {
            std.debug.print("{s}", .{usage});
            break :blk 1;
        },
        else => blk: {
            std.debug.print("gk-prof: {s}\n", .{@errorName(failure)});
            break :blk 2;
        },
    };
    std.process.exit(code);
}

fn run(a: std.mem.Allocator, io: Io, argv: []const []const u8) !u8 {
    if (argv.len == 0) return error.Usage;
    if (std.mem.eql(u8, argv[0], "--help") or std.mem.eql(u8, argv[0], "-h")) {
        std.debug.print("{s}", .{usage});
        return 0;
    }
    const cwd = Io.Dir.cwd();
    if (std.mem.eql(u8, argv[0], "export")) {
        if (argv.len != 4 or !std.mem.eql(u8, argv[2], "--chrome")) return error.Usage;
        const info = try exportCapture(a, io, argv[1], argv[3]);
        var stdout = Io.File.stdout().writer(io, &stdout_buf);
        try stdout.interface.writeAll("{\"ok\":true,\"command\":\"export\",\"frames\":");
        try stdout.interface.print("{d},\"events\":{d},\"chrome\":", .{ info.frames, info.events });
        try std.json.Stringify.encodeJsonString(argv[3], .{}, &stdout.interface);
        try stdout.interface.writeAll("}\n");
        try stdout.interface.flush();
        return 0;
    }
    if (std.mem.eql(u8, argv[0], "summary")) {
        if (argv.len != 2 and argv.len != 4) return error.Usage;
        var range: ?capture.FrameRange = null;
        if (argv.len == 4) {
            if (!std.mem.eql(u8, argv[2], "--frames")) return error.Usage;
            range = try parseRange(argv[3]);
        }
        const bytes = try cwd.readFileAlloc(io, argv[1], a, .limited(max_capture_bytes));
        const profile = try capture.decode(a, bytes);
        if (range) |r| capture.checkRange(&profile, r) catch {
            // Frame numbers are absolute, so show what the capture holds.
            if (capture.captureRange(&profile)) |held|
                std.debug.print("gk-prof: --frames {d}..{d} selects no frame; the capture holds frames {d}..{d}\n", .{ r.first, r.last, held.first, held.last })
            else
                std.debug.print("gk-prof: --frames {d}..{d} selects no frame; the capture is empty\n", .{ r.first, r.last });
            return 2;
        };
        var stdout = Io.File.stdout().writer(io, &stdout_buf);
        try capture.writeSummary(a, &profile, range, &stdout.interface);
        try stdout.interface.flush();
        return 0;
    }
    if (std.mem.eql(u8, argv[0], "diff")) {
        if (argv.len != 3) return error.Usage;
        const base_bytes = try cwd.readFileAlloc(io, argv[1], a, .limited(max_capture_bytes));
        const candidate_bytes = try cwd.readFileAlloc(io, argv[2], a, .limited(max_capture_bytes));
        const base = try capture.decode(a, base_bytes);
        const candidate = try capture.decode(a, candidate_bytes);
        var stdout = Io.File.stdout().writer(io, &stdout_buf);
        try capture.writeDiff(a, &base, &candidate, &stdout.interface);
        try stdout.interface.flush();
        return 0;
    }
    return error.Usage;
}

fn exportCapture(a: std.mem.Allocator, io: Io, input_path: []const u8, output_path: []const u8) !ExportInfo {
    const cwd = Io.Dir.cwd();
    var input_file = try cwd.openFile(io, input_path, .{});
    defer input_file.close(io);
    const source_stat = try input_file.stat(io);
    if (std.mem.eql(u8, input_path, output_path)) return error.SameFile;
    if (cwd.statFile(io, output_path, .{})) |destination_stat| {
        if (source_stat.inode == destination_stat.inode) return error.SameFile;
    } else |failure| switch (failure) {
        error.FileNotFound => {},
        else => return failure,
    }

    var input_buffer: [64 * 1024]u8 = undefined;
    var input_reader = input_file.reader(io, &input_buffer);
    const bytes = try input_reader.interface.allocRemaining(a, .limited(max_capture_bytes));
    const profile = try capture.decode(a, bytes);

    var atomic_file = try cwd.createFileAtomic(io, output_path, .{ .replace = true });
    defer atomic_file.deinit(io);
    var output_buffer: [64 * 1024]u8 = undefined;
    var output_writer = atomic_file.file.writer(io, &output_buffer);
    try capture.writeChromeTrace(&profile, &output_writer.interface);
    try output_writer.interface.flush();
    try atomic_file.replace(io);
    return .{ .frames = profile.frames.len, .events = eventCount(&profile) };
}

fn parseRange(source: []const u8) !capture.FrameRange {
    const split = std.mem.indexOf(u8, source, "..") orelse return error.Usage;
    if (split == 0 or split + 2 == source.len or std.mem.indexOf(u8, source[split + 2 ..], "..") != null) return error.Usage;
    const first = std.fmt.parseInt(u64, source[0..split], 10) catch return error.Usage;
    const last = std.fmt.parseInt(u64, source[split + 2 ..], 10) catch return error.Usage;
    if (first > last) return error.Usage;
    return .{ .first = first, .last = last };
}

fn eventCount(profile: *const capture.Profile) usize {
    var count: usize = 0;
    for (profile.frames) |frame| count += frame.events.len;
    return count;
}

test "export rejects the input path without changing the capture" {
    const io = Io.Threaded.global_single_threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cwd = Io.Dir.cwd();
    var artifacts = try cwd.createDirPathOpen(io, "artifacts/dtp", .{});
    defer artifacts.close(io);
    const path = "artifacts/dtp/gk-prof-same-path-test.gkprof";
    defer cwd.deleteFile(io, path) catch {};

    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"work"};
    const counters: [capture.counter_names.len]u64 = @splat(0);
    const events = [_]capture.Event{.{ .start_ns = 1, .end_ns = 2, .name = 0 }};
    var encoded: Io.Writer.Allocating = .init(arena.allocator());
    try capture.writeHeader(&encoded.writer, &threads, &names, 1);
    try capture.writeFrame(&encoded.writer, .{ .index = 0, .start_ns = 0, .counters = counters, .events = &events });
    var input = try cwd.createFile(io, path, .{ .truncate = true });
    defer input.close(io);
    var file_buffer: [4096]u8 = undefined;
    var file_writer = input.writer(io, &file_buffer);
    try file_writer.interface.writeAll(encoded.written());
    try file_writer.interface.flush();

    const before = try cwd.readFileAlloc(io, path, arena.allocator(), .limited(4096));
    try std.testing.expectError(error.SameFile, exportCapture(arena.allocator(), io, path, path));
    const after = try cwd.readFileAlloc(io, path, arena.allocator(), .limited(4096));
    try std.testing.expectEqualSlices(u8, before, after);
}

test "decode the version 2 horde capture fixture" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const bytes = @embedFile("horde.gkprof");
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[4..6], .little));
    const profile = try capture.decode(arena.allocator(), bytes);
    try std.testing.expectEqual(@as(usize, 120), profile.frames.len);
    try std.testing.expect(!profile.truncated);
    try std.testing.expectEqualStrings("main", profile.threads[0]);
    try std.testing.expect(eventCount(&profile) > profile.frames.len);
    // A version 2 capture has no hardware counters: they decode as zero and no frame carries the flag.
    for (profile.frames) |*frame| {
        for (capture.base_counter_count..capture.counter_names.len) |i| try std.testing.expectEqual(@as(u64, 0), frame.counters[i]);
        try std.testing.expect(frame.counters[capture.hw_flags_index] & capture.hw_flag_valid == 0);
    }
}

test "diff compares version 2 horde capture counters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = @embedFile("horde.gkprof");
    const baseline = try capture.decode(a, bytes);
    const candidate = try capture.decode(a, bytes);
    const shadow_segments = comptime for (capture.counter_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, "shadow_segments_dropped")) break i;
    } else unreachable;
    for (candidate.frames) |*frame| frame.counters[shadow_segments] += 4;

    const report = try capture.compare(a, &baseline, &candidate);
    try std.testing.expect(report.zones.len > 0);
    for (report.zones) |zone| try std.testing.expectEqual(@as(?f64, 0), zone.delta);
    const largest = report.counters[0];
    try std.testing.expectEqualStrings("shadow_segments_dropped", largest.name);
    try std.testing.expectEqual(@as(?f64, 4), largest.delta);
}

test "diff of a version 2 capture against a version 6 capture of the same frames reports no false cpu change" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const baseline = try capture.decode(a, @embedFile("horde.gkprof"));
    try std.testing.expectEqual(@as(u16, 2), baseline.version);
    const cpu = comptime counterIndex("cpu_ns");
    const wait = comptime counterIndex("present_wait_ns");

    // The same frames as a version 6 file: 40% of each callback span moves from cpu_ns into present_wait_ns.
    var encoded: std.Io.Writer.Allocating = .init(a);
    try capture.writeHeader(&encoded.writer, baseline.threads, baseline.names, baseline.frames.len);
    for (baseline.frames) |frame| {
        var v4 = frame;
        v4.counters[wait] = frame.counters[cpu] * 2 / 5;
        v4.counters[cpu] = frame.counters[cpu] - v4.counters[wait];
        try capture.writeFrame(&encoded.writer, v4);
    }
    const candidate = try capture.decode(a, encoded.written());
    try std.testing.expectEqual(@as(u16, 6), candidate.version);

    for ([_]struct { *const capture.Profile, *const capture.Profile }{ .{ &baseline, &candidate }, .{ &candidate, &baseline } }) |pair| {
        const report = try capture.compare(a, pair[0], pair[1]);
        try std.testing.expect(report.cpu_normalised);
        for (report.counters) |row| {
            if (std.mem.eql(u8, row.name, "cpu_ns")) try std.testing.expectEqual(@as(?f64, 0), row.delta);
        }
        var out: std.Io.Writer.Allocating = .init(a);
        try capture.writeDiff(a, pair[0], pair[1], &out.writer);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"baseline_version\":") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"note\":") != null);
    }
    const same = try capture.compare(a, &baseline, &baseline);
    try std.testing.expect(!same.cpu_normalised);
}

fn counterIndex(comptime name: []const u8) usize {
    inline for (capture.counter_names, 0..) |counter, i| {
        if (comptime std.mem.eql(u8, name, counter)) return i;
    }
    @compileError("unknown counter: " ++ name);
}
