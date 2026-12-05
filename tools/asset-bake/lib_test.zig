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
        ui_bake: ?[]const u8 = null,
        glyph_bake: ?[]const u8 = null,
        seal_key: ?[32]u8 = null,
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
            .ui_bake = r.ui_bake,
            .glyph_bake = r.glyph_bake,
            .seal_key = r.seal_key,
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

test "a missing or truncated outputs manifest invalidates the fast path and is restored" {
    const p = try Project.init();
    defer p.deinit();
    const first = try p.bake(.{});
    try std.testing.expectEqual(lib.Status.ok, first.outcome.status);
    try p.write("out/asset-bake.outputs", "main.gk");

    const repaired = try p.bake(.{});
    try std.testing.expectEqual(lib.Status.ok, repaired.outcome.status);
    try std.testing.expect(!repaired.outcome.up_to_date);
    const manifest = try p.read("out/asset-bake.outputs");
    try std.testing.expect(has(manifest, "main.gkpack\n"));
    try std.testing.expect(has(manifest, "boot.gkpack\n"));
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

// --- UI bundles, with a stand-in for `ui-bake` -----------------------------------------------------------------------

/// A shell script with the `ui-bake` command line (`SRC -o UIB --emit-zig ZIG --depfile DEPS ...`). It reads nothing, but
/// reports `SRC/a.ui.zon` and `<root>/palette.json` (a file outside the `.ui` folder) as its dependencies, like the real
/// one. `touch-me` in the root makes it rewrite the palette mid-bake, `delete-me` delete it after "reading" it;
/// `probe-me` makes it report `<root>/absent.json` as probed and absent (`?PATH`); `slow` makes it take a moment.
const fake_ui_bake =
    \\#!/bin/sh
    \\src="$1"; uib="$3"; zig="$5"; deps="$7"
    \\root=$(dirname "$src")
    \\[ -e "$root/slow" ] && sleep 0.15
    \\printf 'bundle' > "$uib"
    \\printf 'pub const ui = 1;\n' > "$zig"
    \\printf '%s\n%s\n' "$src/a.ui.zon" "$root/palette.json" > "$deps"
    \\[ -e "$root/probe-me" ] && printf '?%s\n' "$root/absent.json" >> "$deps"
    \\[ -e "$root/delete-me" ] && rm "$root/palette.json"
    \\[ -e "$root/touch-me" ] && printf 'changed by someone else' > "$root/palette.json"
    \\[ -e "$root/touch-old" ] && { printf 'changed by someone else' > "$root/palette.json"; touch -d '2001-01-01 00:00:00' "$root/palette.json"; }
    \\exit 0
    \\
;

fn addUi(p: *Project, root: []const u8, palette: []const u8) !void {
    const a = p.arena.allocator();
    try p.write(try std.fs.path.join(a, &.{ root, "u.ui/a.ui.zon" }), ".{}");
    try p.write(try std.fs.path.join(a, &.{ root, "u.ui/btn.dat" }), "button v1");
    try p.write(try std.fs.path.join(a, &.{ root, "palette.json" }), palette);
    try p.write(try std.fs.path.join(a, &.{ root, "folder.import.zon" }), ".{ .ignore = .{ \"palette.json\", \"touch-me\", \"touch-old\", \"slow\", \"delete-me\", \"probe-me\", \"absent.json\" } }");
}

/// Writes the stand-in `ui-bake` next to the project; returns its path.
fn installFakeUiBake(p: *Project) ![]const u8 {
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fake-ui-bake", .data = fake_ui_bake });
    const path = p.path("fake-ui-bake");
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "chmod", "+x", path } });
    std.testing.allocator.free(result.stdout);
    std.testing.allocator.free(result.stderr);
    return path;
}

fn skipWithoutShell() !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
}

test "a dependency record survives moving the project: the same sources baked from another directory" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    try addUi(p, "src2", "palette one");
    try p.write("src2/a.ogg", "OggS-a");
    try p.write("src2/b.bin", "bbb");
    try p.write("src2/b.bin.import.zon", ".{ .kind = .raw, .pack = \"boot\" }");
    // The build system bakes a fresh snapshot directory per source change, all sharing one cache.
    const first = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(lib.Status.ok, first.outcome.status);
    const same = try p.bake(.{ .ui_bake = ui, .source = "src2", .out = "out2" });
    try std.testing.expectEqual(@as(u32, 0), same.outcome.baked);
    // Editing the palette in the second copy must rebake the bundle, not serve the object of the first copy.
    try p.write("src2/palette.json", "palette two");
    const edited = try p.bake(.{ .ui_bake = ui, .source = "src2", .out = "out2" });
    try std.testing.expectEqual(@as(u32, 1), edited.outcome.baked);
    try std.testing.expect(has(try p.read("out2/gen/ui_u.zig"), "pub const ui"));
    // And back: the first copy's content is still its own.
    const back = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(@as(u32, 1), back.outcome.baked);
}

test "a file inside a UI folder that the bake does not report is still an input" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    _ = try p.bake(.{ .ui_bake = ui });
    try p.write("src/u.ui/btn.dat", "button v2");
    const edited = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(@as(u32, 1), edited.outcome.baked);
}

test "an input edited while its bundle bakes is not recorded as current" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    try p.write("src/touch-me", "");
    const racy = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(lib.Status.ok, racy.outcome.status);
    try std.testing.expect(has(racy.err, "changed while the asset was being baked"));
    try std.testing.expect(!p.exists("cache/state.txt"));
    // Nothing stale is served afterwards: the next bake sees the new palette and bakes again, and then it settles.
    try p.tmp.dir.deleteFile(std.testing.io, "src/touch-me");
    const again = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(again.outcome.baked >= 1);
    const settled = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(settled.outcome.up_to_date);
}

test "a new dependency deleted during the bake is not recorded as current" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    try p.write("src/delete-me", "");
    const racy = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(lib.Status.ok, racy.outcome.status);
    try std.testing.expect(has(racy.err, "changed while the asset was being baked"));
    try std.testing.expect(!p.exists("cache/state.txt"));
    try p.tmp.dir.deleteFile(std.testing.io, "src/delete-me");
    try p.write("src/palette.json", "palette one");
    const again = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(again.outcome.baked >= 1);
    try std.testing.expect(!has(again.err, "changed while"));
    const settled = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(settled.outcome.up_to_date);
}

test "a file the tool probed and found absent settles, and its creation rebakes" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    try p.write("src/probe-me", "");
    const first = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(lib.Status.ok, first.outcome.status);
    try std.testing.expect(!has(first.err, "changed while"));
    const settled = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(settled.outcome.up_to_date);
    try p.write("src/absent.json", "now here");
    const created = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(@as(u32, 1), created.outcome.baked);
}

test "a recorded dependency edited during the bake is caught by its content even when its file time did not move" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    // The first bake records the bundle's dependencies.
    const first = try p.bake(.{ .ui_bake = ui });
    try std.testing.expectEqual(@as(u32, 3), first.outcome.baked + first.outcome.cached);
    try std.testing.expect(!has(first.err, "changed while"));
    // The stand-in rewrites the palette during the bake and restores its old file time (a coarse file system, or a
    // writer that preserves times): only the content shows it.
    try p.write("src/touch-old", "");
    try p.write("src/palette.json", "palette two");
    const racy = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(has(racy.err, "changed while the asset was being baked"));
    try p.tmp.dir.deleteFile(std.testing.io, "src/touch-old");
    const settle = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(!has(settle.err, "changed while"));
    const done = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(done.outcome.up_to_date);
}

test "a file time in the future neither warns nor keeps a bake from being cached" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    var file = try p.tmp.dir.openFile(std.testing.io, "src/palette.json", .{ .mode = .read_write });
    defer file.close(std.testing.io);
    const hour: i96 = 3600 * std.time.ns_per_s;
    const future = Io.Timestamp.now(std.testing.io, .real).addDuration(.{ .nanoseconds = hour });
    try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = future } });
    const first = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(!has(first.err, "changed while"));
    const second = try p.bake(.{ .ui_bake = ui });
    try std.testing.expect(second.outcome.up_to_date);
}

test "the bake window ignores file times from the future and from before the bake" {
    const s: i96 = 1000 * std.time.ns_per_s;
    try std.testing.expect(lib.mtimeInBakeWindow(s + 1, s, s + 5));
    try std.testing.expect(lib.mtimeInBakeWindow(s + 6, s, s + 5)); // within the slack: a coarse file system rounded up
    try std.testing.expect(!lib.mtimeInBakeWindow(s - 1, s, s + 5));
    try std.testing.expect(!lib.mtimeInBakeWindow(s + 3600 * std.time.ns_per_s, s, s + 5));
}

const Edit = struct {
    p: *Project,
    asset: []const u8,
    path: []const u8,
    to: []const u8,
    fired: bool = false,

    fn hook(userdata: ?*anyopaque, asset_path: []const u8) void {
        const e: *Edit = @ptrCast(@alignCast(userdata.?));
        if (e.fired or !std.mem.eql(u8, asset_path, e.asset)) return;
        e.fired = true;
        e.p.write(e.path, e.to) catch @panic("edit failed");
    }
};

test "an input edited between keying and baking is never stored under the old key" {
    const p = try Project.init();
    defer p.deinit();
    var edit: Edit = .{ .p = p, .asset = "a.ogg", .path = "src/a.ogg", .to = "OggS-edited" };
    // The edit lands after the keys were computed (the watcher's window): the baked object holds the new bytes.
    var out: Io.Writer.Allocating = .init(p.arena.allocator());
    var err: Io.Writer.Allocating = .init(p.arena.allocator());
    const racy = try lib.run(std.testing.allocator, std.testing.io, .{
        .source = p.path("src"),
        .out = p.path("out"),
        .cache = p.path("cache"),
        .identity = .{ 1, 2 },
        .before_bake = Edit.hook,
        .before_bake_userdata = &edit,
    }, &out.writer, &err.writer);
    try std.testing.expect(edit.fired);
    try std.testing.expectEqual(lib.Status.ok, racy.status);
    try std.testing.expect(has(err.written(), "changed while the asset was being baked"));
    try std.testing.expect(!p.exists("cache/state.txt"));
    // Undo the edit exactly (save, then Ctrl+Z): the old key must not serve the object that was baked from the edit.
    try p.write("src/a.ogg", "OggS-a");
    const undone = try p.bake(.{});
    try std.testing.expectEqual(lib.Status.ok, undone.outcome.status);
    const pack = try p.read("out/main.gkpack");
    try std.testing.expect(std.mem.find(u8, pack, "OggS-a") != null);
    try std.testing.expect(std.mem.find(u8, pack, "OggS-edited") == null);
}

const EditAfterRead = struct {
    p: *Project,
    file: []const u8,
    path: []const u8,
    to: []const u8,
    fired: bool = false,

    fn hook(userdata: ?*anyopaque, file: []const u8) void {
        const e: *EditAfterRead = @ptrCast(@alignCast(userdata.?));
        if (e.fired or !std.mem.eql(u8, file, e.file)) return;
        e.fired = true;
        e.p.write(e.path, e.to) catch @panic("edit failed");
    }
};

test "an input edited while the content key is being computed is never stored under the old key" {
    const p = try Project.init();
    defer p.deinit();
    var edit: EditAfterRead = .{ .p = p, .file = "a.ogg", .path = "src/a.ogg", .to = "OggS-edited" };
    var out: Io.Writer.Allocating = .init(p.arena.allocator());
    var err: Io.Writer.Allocating = .init(p.arena.allocator());
    const racy = try lib.run(std.testing.allocator, std.testing.io, .{
        .source = p.path("src"),
        .out = p.path("out"),
        .cache = p.path("cache"),
        .identity = .{ 1, 2 },
        .after_key_read = EditAfterRead.hook,
        .after_key_read_userdata = &edit,
    }, &out.writer, &err.writer);
    try std.testing.expect(edit.fired);
    try std.testing.expectEqual(lib.Status.ok, racy.status);
    // The key read the old bytes and the bake the new ones: the run says so and caches nothing under that key.
    try std.testing.expect(has(err.written(), "changed while the asset was being baked"));
    try p.write("src/a.ogg", "OggS-a");
    const undone = try p.bake(.{});
    try std.testing.expectEqual(lib.Status.ok, undone.outcome.status);
    const pack = try p.read("out/main.gkpack");
    try std.testing.expect(std.mem.find(u8, pack, "OggS-a") != null);
    try std.testing.expect(std.mem.find(u8, pack, "OggS-edited") == null);
}

fn runLoop(p: *Project, ui: []const u8, check: bool, rounds: usize, failures: *std.atomic.Value(u32)) void {
    var path_bufs: [3][512]u8 = undefined;
    const src = std.fmt.bufPrint(&path_bufs[0], "{s}/src", .{p.base}) catch unreachable;
    const out_dir = std.fmt.bufPrint(&path_bufs[1], "{s}/{s}", .{ p.base, if (check) "out-check" else "out" }) catch unreachable;
    const cache_dir = std.fmt.bufPrint(&path_bufs[2], "{s}/cache", .{p.base}) catch unreachable;
    for (0..rounds) |round| {
        var gpa: std.heap.DebugAllocator(.{}) = .init;
        defer _ = gpa.deinit();
        var out_buf: [4096]u8 = undefined;
        var out: Io.Writer = .fixed(&out_buf);
        var err_buf: [4096]u8 = undefined;
        var err: Io.Writer = .fixed(&err_buf);
        if (!check) {
            // A new palette each round so that every bake runs the (slow) UI baker.
            var text: [32]u8 = undefined;
            const palette = std.fmt.bufPrint(&text, "palette {d}", .{round}) catch unreachable;
            p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/palette.json", .data = palette }) catch {
                _ = failures.fetchAdd(1, .monotonic);
                return;
            };
        }
        const outcome = lib.run(gpa.allocator(), std.testing.io, .{
            .source = src,
            .out = out_dir,
            .cache = cache_dir,
            .check = check,
            .identity = .{ 1, 2 },
            .ui_bake = ui,
        }, &out, &err) catch {
            _ = failures.fetchAdd(1, .monotonic);
            return;
        };
        // A check may find the bake's outputs stale or current; failing is not an option for either run.
        if (outcome.status == .errors) _ = failures.fetchAdd(1, .monotonic);
    }
}

test "a check running next to a bake does not disturb it, and the other way round" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui = try installFakeUiBake(p);
    try addUi(p, "src", "palette one");
    try p.write("src/slow", "");
    _ = try p.bake(.{ .ui_bake = ui });
    var failures: std.atomic.Value(u32) = .init(0);
    const checker = try std.Thread.spawn(.{}, runLoop, .{ p, ui, true, 12, &failures });
    const baker = try std.Thread.spawn(.{}, runLoop, .{ p, ui, false, 6, &failures });
    checker.join();
    baker.join();
    try std.testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    // Check mode leaves nothing behind in the cache.
    try std.testing.expect(!p.exists("cache/tmp-check"));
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

// --- sealing ---------------------------------------------------------------------------------------------------------

const assets = @import("gk_assets");
const key_a: [32]u8 = @splat(0x11);
const key_b: [32]u8 = @splat(0x22);

/// The folder default seals `data/`; `data/open.bin` opts out and `a.ogg` (outside) stays plain.
fn sealedProject() !*Project {
    const p = try Project.init();
    try p.write("src/data/folder.import.zon", ".{ .seal = true }");
    try p.write("src/data/prices.bin", "PRICES-MARKER sword=100");
    try p.write("src/data/prices.bin.import.zon", ".{ .kind = .raw }");
    try p.write("src/data/open.bin", "OPEN-MARKER");
    try p.write("src/data/open.bin.import.zon", ".{ .kind = .raw, .seal = false }");
    return p;
}

fn parsePack(p: *Project, rel: []const u8) !assets.Pack {
    const bytes = try p.read(rel);
    const aligned = try p.arena.allocator().alignedAlloc(u8, .fromByteUnits(assets.alignment), bytes.len);
    @memcpy(aligned, bytes);
    return assets.Pack.parse(aligned);
}

test "sealing: folder inheritance, an override, the marker absent, the exact bytes back" {
    const p = try sealedProject();
    defer p.deinit();
    const result = try p.bake(.{ .seal_key = key_a });
    try std.testing.expectEqual(lib.Status.ok, result.outcome.status);

    const main_bytes = try p.read("out/main.gkpack");
    try std.testing.expect(!has(main_bytes, "PRICES-MARKER"));
    try std.testing.expect(has(main_bytes, "OPEN-MARKER"));
    const pack = try parsePack(p, "out/main.gkpack");
    const prices = pack.find(assets.idOfPath("data/prices.bin")).?;
    const open = pack.find(assets.idOfPath("data/open.bin")).?;
    const ogg = pack.find(assets.idOfPath("a.ogg")).?;
    try std.testing.expect(prices.sealed and !open.sealed and !ogg.sealed);
    try std.testing.expectEqual(@as(usize, 0), prices.payload.len);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("PRICES-MARKER sword=100", try pack.unsealInto(prices.id, &key_a, &buf));
    try std.testing.expectError(error.AuthenticationFailed, pack.unsealInto(prices.id, &key_b, &buf));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, main_bytes[4..6], .little));
    // `boot` holds nothing sealed: still a version 1 pack.
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, (try p.read("out/boot.gkpack"))[4..6], .little));
}

test "sealing: two bakes from scratch give identical bytes" {
    const p = try sealedProject();
    defer p.deinit();
    _ = try p.bake(.{ .seal_key = key_a });
    _ = try p.bake(.{ .seal_key = key_a, .out = "out2", .cache = "cache2" });
    try std.testing.expectEqualSlices(u8, try p.read("out/main.gkpack"), try p.read("out2/main.gkpack"));
}

test "sealing: another key bakes the packs again and reuses the cache objects" {
    const p = try sealedProject();
    defer p.deinit();
    _ = try p.bake(.{ .seal_key = key_a });
    const before = try p.read("out/main.gkpack");
    const same = try p.bake(.{ .seal_key = key_a });
    try std.testing.expect(same.outcome.up_to_date);
    const other = try p.bake(.{ .seal_key = key_b });
    try std.testing.expect(!other.outcome.up_to_date);
    try std.testing.expectEqual(@as(u32, 0), other.outcome.baked);
    try std.testing.expect(other.outcome.cached > 0);
    try std.testing.expect(!std.mem.eql(u8, before, try p.read("out/main.gkpack")));
    const pack = try parsePack(p, "out/main.gkpack");
    var buf: [64]u8 = undefined;
    _ = try pack.unsealInto(assets.idOfPath("data/prices.bin"), &key_b, &buf);
}

test "sealing: an asset that asks for it without a key is an error, a key without a request is not" {
    const p = try sealedProject();
    defer p.deinit();
    const missing = try p.bake(.{});
    try std.testing.expectEqual(lib.Status.errors, missing.outcome.status);
    try std.testing.expect(has(missing.err, "no seal key"));

    const plain = try Project.init();
    defer plain.deinit();
    const with_key = try plain.bake(.{ .seal_key = key_a });
    try std.testing.expectEqual(lib.Status.ok, with_key.outcome.status);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, (try plain.read("out/main.gkpack"))[4..6], .little));
}

test "sealing: assets.zig lists the sealed ids per pack, and only when something is sealed" {
    const p = try sealedProject();
    defer p.deinit();
    _ = try p.bake(.{ .seal_key = key_a });
    const text = try p.read("out/assets.zig");
    try std.testing.expect(has(text, "pub const sealed = struct {"));
    try std.testing.expect(has(text, "pub const main = [_]u64{ 0x"));
    var id_text: [16]u8 = undefined;
    _ = try std.fmt.bufPrint(&id_text, "{x:0>16}", .{assets.idOfPath("data/prices.bin")});
    try std.testing.expect(has(text, &id_text));
    _ = try std.fmt.bufPrint(&id_text, "{x:0>16}", .{assets.idOfPath("data/open.bin")});
    try std.testing.expect(!has(text[std.mem.find(u8, text, "pub const sealed").?..], &id_text));
    try std.testing.expect(has(text, "pub const boot = [_]u64{ };"));

    const plain = try Project.init();
    defer plain.deinit();
    _ = try plain.bake(.{ .seal_key = key_a });
    try std.testing.expect(!has(try plain.read("out/assets.zig"), "sealed"));
}

test "sealing: a root that seals nothing keeps its bake state with or without a key" {
    const p = try Project.init();
    defer p.deinit();
    _ = try p.bake(.{ .out = "out1", .cache = "cache1" });
    _ = try p.bake(.{ .out = "out2", .cache = "cache2", .seal_key = key_a });
    try std.testing.expectEqualSlices(u8, try p.read("cache1/state.txt"), try p.read("cache2/state.txt"));
    // And the second bake is up to date without the key.
    const again = try p.bake(.{ .out = "out2", .cache = "cache2" });
    try std.testing.expect(again.outcome.up_to_date);
}

/// Stand-ins for `ui-bake` and `ui-glyph-bake` that write fixed bytes: the bake of a sealed UI folder with glyph atlases.
const fake_ui_bake_fonts =
    \\#!/bin/sh
    \\src="$1"; uib="$3"; zig="$5"; deps="$7"
    \\printf 'bundle' > "$uib"
    \\printf '.{}' > "$uib.fonts.zon"
    \\printf 'pub const ui = 1;\n' > "$zig"
    \\printf '%s\n' "$src/a.ui.zon" > "$deps"
    \\exit 0
    \\
;
const fake_glyph_bake =
    \\#!/bin/sh
    \\out="$6"; deps="$8"; blob="${12}"; code="${blob%%=*}"
    \\mkdir -p "$out"
    \\printf 'ATLAS-%s' "$code" > "$out/$code.gkga"
    \\: > "$deps"
    \\exit 0
    \\
;

fn installScript(p: *Project, name: []const u8, text: []const u8) ![]const u8 {
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
    const path = p.path(name);
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "chmod", "+x", path } });
    std.testing.allocator.free(result.stdout);
    std.testing.allocator.free(result.stderr);
    return path;
}

test "sealing: the glyph atlases of a sealed UI folder stay unsealed in the baked pack" {
    try skipWithoutShell();
    const p = try Project.init();
    defer p.deinit();
    const ui_exe = try installScript(p, "fake-ui-bake-fonts", fake_ui_bake_fonts);
    const glyph_exe = try installScript(p, "fake-glyph-bake", fake_glyph_bake);
    try p.write("src/menu.ui/a.ui.zon", ".{}");
    try p.write("src/menu.ui/fonts.zon", ".{}");
    try p.write("src/menu.ui.import.zon", ".{ .seal = true, .verify = false, .glyphs = .{ .loc = \"hud.loc\" } }");
    try p.write("src/hud.loc/languages.json", "{\"version\":1,\"source\":\"en\",\"tables\":[\"UI\"],\"locales\":[{\"code\":\"en\",\"name\":\"English\"},{\"code\":\"ja\",\"name\":\"Japanese\"}]}");
    try p.write("src/hud.loc/UI.csv", "Key,en,ja\nplay,Play,PLAY-JA\n");
    const result = try p.bake(.{ .ui_bake = ui_exe, .glyph_bake = glyph_exe, .seal_key = key_a });
    try std.testing.expectEqual(lib.Status.ok, result.outcome.status);

    const ui_id = assets.idOfPath("menu.ui");
    var found: usize = 0;
    var ui_checked = false;
    for ([_][]const u8{ "en", "ja" }) |code| {
        const pack = try parsePack(p, try std.fmt.allocPrint(p.arena.allocator(), "out/glyphs-{s}.gkpack", .{code}));
        const atlas = pack.find(assets.glyphAtlasId(ui_id, code)) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!atlas.sealed and !atlas.locked);
        try std.testing.expectEqual(assets.Kind.glyph_atlas, atlas.kind);
        try std.testing.expect(has(atlas.payload, "ATLAS-"));
        found += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), found);
    // The bundle itself is sealed, in the main pack.
    const main = try parsePack(p, "out/main.gkpack");
    if (main.find(ui_id)) |ui| {
        try std.testing.expect(ui.sealed);
        ui_checked = true;
    }
    try std.testing.expect(ui_checked);
}
