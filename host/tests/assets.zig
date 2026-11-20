const std = @import("std");
const builtin = @import("builtin");
const assets = @import("../root.zig").assets;

test "desktop packaged assets resolve a fixture and validate paths and capacity" {
    if (builtin.abi.isAndroid()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, "tests/consumer/assets", a);
    defer a.free(root);
    try assets.init(root);
    defer assets.deinit();

    const path = "fixture/message.txt";
    const expected = @embedFile("consumer/assets/fixture/message.txt");
    try std.testing.expect(assets.exists(path));
    try std.testing.expectEqual(expected.len, try assets.size(path));
    var buf: [expected.len + 1]u8 = @splat(0xff);
    try std.testing.expectEqual(expected.len, try assets.readInto(path, &buf));
    try std.testing.expectEqualSlices(u8, expected, buf[0..expected.len]);
    try std.testing.expectEqual(0xff, buf[expected.len]);
    try std.testing.expectError(error.TooLarge, assets.readInto(path, buf[0 .. expected.len - 1]));
    const bytes = try assets.read(a, path);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, expected, bytes);

    try std.testing.expect(!assets.exists("missing"));
    try std.testing.expectError(error.NotFound, assets.size("fixture"));
    try std.testing.expectError(error.NotFound, assets.readInto("missing", &buf));
    for ([_][]const u8{ "", "/etc/passwd", "../assets/fixture/message.txt", "fixture/../fixture/message.txt", "C:/file", "fixture\\message.txt", "fixture/\x00" }) |invalid| {
        try std.testing.expectError(error.InvalidPath, assets.readInto(invalid, &buf));
    }
}

test "desktop asset reads on four workers and the app thread" {
    if (builtin.abi.isAndroid()) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, "tests/consumer/assets", a);
    defer a.free(root);
    try assets.init(root);
    defer assets.deinit();

    const Overlap = struct {
        in_flight: std.atomic.Value(usize) = .init(0),
        peak: std.atomic.Value(usize) = .init(0),
    };
    const Reader = struct {
        result: anyerror!void = {},
        ready: std.Io.Event = .unset,
        start: *std.Io.Event,
        io: std.Io,
        overlap: *Overlap,

        fn run(reader: *@This()) void {
            reader.ready.set(reader.io);
            reader.start.waitUncancelable(reader.io);
            reader.result = check(reader.overlap);
        }

        fn check(overlap: *Overlap) !void {
            const path = "fixture/message.txt";
            const expected = @embedFile("consumer/assets/fixture/message.txt");
            for (0..1000) |_| {
                const active = overlap.in_flight.fetchAdd(1, .monotonic) + 1;
                defer _ = overlap.in_flight.fetchSub(1, .monotonic);
                _ = overlap.peak.fetchMax(active, .monotonic);
                var buf: [expected.len]u8 = undefined;
                try std.testing.expectEqual(expected.len, try assets.readInto(path, &buf));
                try std.testing.expectEqualSlices(u8, expected, &buf);
                var storage: [expected.len]u8 = undefined;
                var allocator = std.heap.FixedBufferAllocator.init(&storage);
                const copy = try assets.read(allocator.allocator(), path);
                try std.testing.expectEqualSlices(u8, expected, copy);
                try std.testing.expectEqual(expected.len, try assets.size(path));
                try std.testing.expect(assets.exists(path));
            }
        }
    };
    var start: std.Io.Event = .unset;
    var overlap: Overlap = .{};
    var readers: [4]Reader = @splat(.{ .start = &start, .io = io, .overlap = &overlap });
    var threads: [readers.len]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer for (threads[0..spawned]) |thread| thread.join();
        errdefer start.set(io);
        for (&readers, &threads) |*reader, *thread| {
            thread.* = try std.Thread.spawn(.{}, Reader.run, .{reader});
            spawned += 1;
        }
        for (&readers) |*reader| reader.ready.waitUncancelable(io);
        start.set(io);
        try Reader.check(&overlap);
    }
    for (readers) |reader| try reader.result;
    try std.testing.expect(overlap.peak.load(.monotonic) >= 2);
}
