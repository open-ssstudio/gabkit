//! Tests of the run itself (`lib.run`) on throwaway projects of audio and raw assets, which need no external tool.

const std = @import("std");
const lib = @import("lib.zig");
const cache = @import("cache.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Result = struct { outcome: lib.Outcome, out: []const u8, err: []const u8 };

const Project = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,

    fn init() !*Project {
        const p = try std.testing.allocator.create(Project);
        p.tmp = std.testing.tmpDir(.{ .iterate = true });
        p.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        p.base = try p.tmp.dir.realPathFileAlloc(std.testing.io, ".", p.arena.allocator());
        try p.write("src/a.ogg", "OggS-a");
        try p.write("src/b.bin", "bbb");
        try p.write("src/b.bin.import.zon", ".{ .kind = .raw, .pack = \"boot\" }");
        return p;
    }

    fn deinit(p: *Project) void {
        p.tmp.cleanup();
        p.arena.deinit();
        std.testing.allocator.destroy(p);
    }

    fn path(p: *Project, rel: []const u8) []const u8 {
        return std.fs.path.join(p.arena.allocator(), &.{ p.base, rel }) catch @panic("oom");
    }

    fn write(p: *Project, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try p.tmp.dir.createDirPath(std.testing.io, d);
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = rel, .data = data });
    }

    fn read(p: *Project, rel: []const u8) ![]u8 {
        return p.tmp.dir.readFileAlloc(std.testing.io, rel, p.arena.allocator(), .limited(1 << 24));
    }

    fn exists(p: *Project, rel: []const u8) bool {
        p.tmp.dir.access(std.testing.io, rel, .{}) catch return false;
        return true;
    }

    const Run = struct {
        out: []const u8 = "out",
        cache: []const u8 = "cache",
        check: bool = false,
        identity: ?cache.Key = .{ 1, 2 },
        source: []const u8 = "src",
    };

    fn bake(p: *Project, r: Run) !Result {
        return p.bakeWith(std.testing.allocator, r);
    }

    fn bakeWith(p: *Project, gpa: Allocator, r: Run) !Result {
        var out: Io.Writer.Allocating = .init(p.arena.allocator());
        var err: Io.Writer.Allocating = .init(p.arena.allocator());
        const outcome = try lib.run(gpa, std.testing.io, .{
            .source = p.path(r.source),
            .out = p.path(r.out),
            .cache = p.path(r.cache),
            .check = r.check,
            .identity = r.identity,
        }, &out.writer, &err.writer);
        return .{ .outcome = outcome, .out = out.written(), .err = err.written() };
    }
};

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

test "a baker without an explicit identity keys on its own executable" {
    const p = try Project.init();
    defer p.deinit();
    const first = try p.bake(.{ .identity = null });
    try std.testing.expectEqual(lib.Status.ok, first.outcome.status);
    const exe = try lib.executableIdentity(std.testing.allocator, std.testing.io);
    try std.testing.expect(exe[0] != 0 or exe[1] != 0);
    // The default is the executable's hash, so naming it explicitly changes nothing...
    const same = try p.bake(.{ .identity = exe });
    try std.testing.expect(same.outcome.up_to_date);
    // ...and any other identity (a rebuilt baker) invalidates the cache.
    const other = try p.bake(.{ .identity = .{ 7, 7 } });
    try std.testing.expect(!other.outcome.up_to_date and other.outcome.baked == 2);
}

test "check on a fresh clone without a cache is current and writes nothing" {
    const p = try Project.init();
    defer p.deinit();
    _ = try p.bake(.{});
    const fresh = try p.bake(.{ .check = true, .cache = "no-such-cache" });
    try std.testing.expectEqual(lib.Status.ok, fresh.outcome.status);
    try std.testing.expect(!p.exists("no-such-cache"));
    try p.write("src/a.ogg", "OggS-changed");
    const stale = try p.bake(.{ .check = true, .cache = "no-such-cache" });
    try std.testing.expectEqual(lib.Status.out_of_date, stale.outcome.status);
    try std.testing.expect(!p.exists("no-such-cache"));
    // The real cache is untouched by the checks.
    const after = try p.bake(.{});
    try std.testing.expectEqual(@as(u32, 1), after.outcome.baked);
}

test "outputs are replaced atomically, never rewritten in place" {
    const p = try Project.init();
    defer p.deinit();
    _ = try p.bake(.{});
    const before = try p.read("out/main.gkpack");
    // A second name for the same file stands in for a reader that has it open or mapped.
    try std.Io.Dir.hardLink(p.tmp.dir, "out/main.gkpack", p.tmp.dir, "reader.gkpack", std.testing.io, .{});
    try p.write("src/a.ogg", "OggS-changed-content");
    const second = try p.bake(.{});
    try std.testing.expectEqual(@as(u32, 1), second.outcome.baked);
    try std.testing.expect(!std.mem.eql(u8, before, try p.read("out/main.gkpack")));
    try std.testing.expectEqualSlices(u8, before, try p.read("reader.gkpack"));
}

test "I/O errors name the path and the operation" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("out", "a file where the output directory should be");
    const r = try p.bake(.{});
    try std.testing.expectEqual(lib.Status.errors, r.outcome.status);
    try std.testing.expect(has(r.err, "cannot create the output directory"));
    try std.testing.expect(has(r.err, "/out: error:"));
}

test "the cache directory is pruned by listing, strays included" {
    const p = try Project.init();
    defer p.deinit();
    _ = try p.bake(.{});
    try p.write("cache/objects/0000.gkobj.tmp", "left by a killed run");
    try p.write("cache/objects/old.gkobj", "object of a key nobody uses");
    try p.write("cache/deps/old.txt", "x");
    try p.write("src/a.ogg", "OggS-changed-again");
    _ = try p.bake(.{});
    try std.testing.expect(!p.exists("cache/objects/0000.gkobj.tmp"));
    try std.testing.expect(!p.exists("cache/objects/old.gkobj"));
    try std.testing.expect(!p.exists("cache/deps/old.txt"));
}

test "the cache cannot be the output directory" {
    const p = try Project.init();
    defer p.deinit();
    const r = try p.bake(.{ .cache = "out" });
    try std.testing.expectEqual(lib.Status.errors, r.outcome.status);
    try std.testing.expect(has(r.err, "must differ from the output directory"));
}

test "case-only differences between pack names are errors" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("src/c.bin", "ccc");
    try p.write("src/c.bin.import.zon", ".{ .kind = .raw, .pack = \"Boot\" }");
    const r = try p.bake(.{});
    try std.testing.expectEqual(lib.Status.errors, r.outcome.status);
    try std.testing.expect(has(r.err, "differs only by case"));
}

const stress_assets = 24;

fn stress(p: *Project, index: usize, failures: *std.atomic.Value(u32)) void {
    var out_name_buf: [16]u8 = undefined;
    const out_name = std.fmt.bufPrint(&out_name_buf, "out{d}", .{index}) catch unreachable;
    for (0..4) |_| {
        // Each thread uses a general-purpose allocator of its own; the project's arena is not thread safe.
        var gpa: std.heap.DebugAllocator(.{}) = .init;
        defer _ = gpa.deinit();
        var out_buf: [4096]u8 = undefined;
        var out: Io.Writer = .fixed(&out_buf);
        var err_buf: [4096]u8 = undefined;
        var err: Io.Writer = .fixed(&err_buf);
        const base = p.base;
        var src_buf: [512]u8 = undefined;
        var out_path_buf: [512]u8 = undefined;
        var cache_buf: [512]u8 = undefined;
        const outcome = lib.run(gpa.allocator(), std.testing.io, .{
            .source = std.fmt.bufPrint(&src_buf, "{s}/src", .{base}) catch unreachable,
            .out = std.fmt.bufPrint(&out_path_buf, "{s}/{s}", .{ base, out_name }) catch unreachable,
            .cache = std.fmt.bufPrint(&cache_buf, "{s}/cache", .{base}) catch unreachable,
            .identity = .{ 1, 2 },
        }, &out, &err) catch {
            _ = failures.fetchAdd(1, .monotonic);
            return;
        };
        if (outcome.status != .ok) _ = failures.fetchAdd(1, .monotonic);
    }
}

test "bakes that share a cache take turns instead of corrupting it" {
    const p = try Project.init();
    defer p.deinit();
    for (0..stress_assets) |i| {
        var name: [32]u8 = undefined;
        try p.write(try std.fmt.bufPrint(&name, "src/f{d}.ogg", .{i}), try std.fmt.bufPrint(name[16..], "OggS-{d}", .{i}));
    }
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, stress, .{ p, i, &failures });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    const reference = try p.read("out0/main.gkpack");
    for (1..4) |i| {
        var name: [32]u8 = undefined;
        try std.testing.expectEqualSlices(u8, reference, try p.read(try std.fmt.bufPrint(&name, "out{d}/main.gkpack", .{i})));
    }
}
