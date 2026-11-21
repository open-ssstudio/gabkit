//! Project mode for the animation editor: find every `*.anim.zon` under a root (one set each), list the
//! PNG folders that have none yet, and write a starter manifest for one. Pure logic with no GPU or UI.
const std = @import("std");
const sb = @import("gk_sprite_bake");
const import = sb.import;
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_manifest = "sprites.anim.zon";
const manifest_suffix = ".anim.zon";
const max_depth = 16;
/// `addSpriteSet` bakes need a duration for every frame; the starter gives all of them this one.
const starter_ms = 100;

/// One `*.anim.zon` file: its folder relative to the root ("" for the root), the file name, and its clip
/// count, or null when it does not parse. The manifest names no format, so every manifest is listed;
/// an Aseprite or Caelus one shows up and then fails to bake in the editor.
pub const Set = struct {
    dir: []const u8,
    manifest: []const u8,
    /// `dir`, or `dir/manifest` when the file is not the default name ("." for the root's default).
    label: []const u8,
    clips: ?usize,
};

/// A folder with PNGs and no `*.anim.zon`.
pub const Folder = struct { dir: []const u8 };

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    sets: []const Set,
    folders: []const Folder,

    pub fn deinit(p: *Project) void {
        p.arena.deinit();
    }

    pub fn find(p: Project, dir: []const u8, manifest: []const u8) ?usize {
        for (p.sets, 0..) |s, i| {
            if (std.mem.eql(u8, s.dir, dir) and std.mem.eql(u8, s.manifest, manifest)) return i;
        }
        return null;
    }

    /// By label, or by folder alone when that folder holds one manifest. Accepts `\`, a leading `./` and a
    /// trailing `/`, as typed on a command line.
    pub fn findLabel(p: Project, raw: []const u8) ?usize {
        var buf: [1024]u8 = undefined;
        if (raw.len > buf.len) return null;
        for (raw, buf[0..raw.len]) |ch, *o| o.* = if (ch == '\\') '/' else ch;
        var label: []const u8 = buf[0..raw.len];
        while (std.mem.startsWith(u8, label, "./")) label = label[2..];
        while (label.len > 1 and label[label.len - 1] == '/') label = label[0 .. label.len - 1];
        if (label.len == 0) label = ".";
        for (p.sets, 0..) |s, i| if (std.mem.eql(u8, s.label, label)) return i;
        var found: ?usize = null;
        for (p.sets, 0..) |s, i| if (std.mem.eql(u8, s.dir, label)) {
            if (found != null) return null; // several manifests there: the label must name one
            found = i;
        };
        return found;
    }
};

fn skipDir(name: []const u8) bool {
    if (name.len != 0 and name[0] == '.') return true;
    for ([_][]const u8{ "zig-pkg", "zig-out", "artifacts" }) |skip| if (std.mem.eql(u8, name, skip)) return true;
    return false;
}

fn joinRel(a: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len == 0) return a.dupe(u8, name);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
}

/// Walks `root` (opened with `.iterate`). Symlinked folders are not followed.
pub fn discover(gpa: Allocator, io: Io, root: Io.Dir) !Project {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var sets: std.ArrayList(Set) = .empty;
    var folders: std.ArrayList(Folder) = .empty;
    try walk(gpa, arena.allocator(), io, root, "", 0, &sets, &folders);
    std.mem.sortUnstable(Set, sets.items, {}, struct {
        fn less(_: void, x: Set, y: Set) bool {
            return std.mem.lessThan(u8, x.label, y.label);
        }
    }.less);
    std.mem.sortUnstable(Folder, folders.items, {}, struct {
        fn less(_: void, x: Folder, y: Folder) bool {
            return std.mem.lessThan(u8, x.dir, y.dir);
        }
    }.less);
    return .{ .arena = arena, .sets = sets.items, .folders = folders.items };
}

fn walk(gpa: Allocator, a: Allocator, io: Io, dir: Io.Dir, rel: []const u8, depth: u32, sets: *std.ArrayList(Set), folders: *std.ArrayList(Folder)) !void {
    var manifests: std.ArrayList([]const u8) = .empty;
    var subdirs: std.ArrayList([]const u8) = .empty;
    var has_png = false;
    var it = dir.iterate();
    while (try it.next(io)) |entry| switch (entry.kind) {
        .file => if (entry.name.len > manifest_suffix.len and std.mem.endsWith(u8, entry.name, manifest_suffix)) {
            try manifests.append(a, try a.dupe(u8, entry.name));
        } else if (std.mem.endsWith(u8, entry.name, ".png")) {
            has_png = true;
        },
        .directory => if (!skipDir(entry.name)) try subdirs.append(a, try a.dupe(u8, entry.name)),
        else => {},
    };
    for (manifests.items) |name| {
        const label = if (std.mem.eql(u8, name, default_manifest))
            (if (rel.len == 0) "." else rel)
        else
            try joinRel(a, rel, name);
        try sets.append(a, .{ .dir = rel, .manifest = name, .label = label, .clips = clipCount(gpa, io, dir, name) });
    }
    if (manifests.items.len == 0 and has_png) try folders.append(a, .{ .dir = rel });
    if (depth >= max_depth) return;
    for (subdirs.items) |name| {
        var child = dir.openDir(io, name, .{ .iterate = true }) catch continue;
        defer child.close(io);
        try walk(gpa, a, io, child, try joinRel(a, rel, name), depth + 1, sets, folders);
    }
}

fn clipCount(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) ?usize {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const parsed = import.readManifestFile(arena.allocator(), io, dir, name) catch return null;
    return parsed.clips.len;
}

// Starter manifest

/// `<prefix>_<digits>.png` gives the prefix; anything else (no numeric suffix, empty prefix) gives null.
fn prefixOf(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, ".png")) return null;
    const stem = name[0 .. name.len - ".png".len];
    const cut = std.mem.lastIndexOfScalar(u8, stem, '_') orelse return null;
    const digits = stem[cut + 1 ..];
    if (cut == 0 or digits.len == 0) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    return stem[0..cut];
}

/// Numeric order of the suffix (walk_2 before walk_10), then the name.
fn numericLess(_: void, x: []const u8, y: []const u8) bool {
    const dx = std.mem.trimStart(u8, x[std.mem.lastIndexOfScalar(u8, x, '_').? + 1 .. x.len - ".png".len], "0");
    const dy = std.mem.trimStart(u8, y[std.mem.lastIndexOfScalar(u8, y, '_').? + 1 .. y.len - ".png".len], "0");
    if (dx.len != dy.len) return dx.len < dy.len;
    return switch (std.mem.order(u8, dx, dy)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, x, y),
    };
}

/// One clip for `prefix`: the pattern `<prefix>_*` when it selects exactly `group` among `all`, else the
/// explicit file names.
fn addGroup(m: *model.Model, a: Allocator, prefix: []const u8, group: [][]const u8, all: []const []const u8) !void {
    const pattern = try std.fmt.allocPrint(a, "{s}_*", .{prefix});
    var exact = true;
    for (all) |name| {
        const in_group = for (group) |g| {
            if (std.mem.eql(u8, g, name)) break true;
        } else false;
        if (import.patternMatches(pattern, name) != in_group) exact = false;
    }
    if (exact) {
        _ = try m.addClip(prefix, &.{pattern});
    } else {
        std.mem.sortUnstable([]const u8, group, {}, numericLess);
        _ = try m.addClip(prefix, group);
    }
}

pub const Starter = struct { model: model.Model, skipped: usize };

/// A manifest with one clip per filename prefix among the PNG `names`. `skipped` counts the files left
/// out for lacking a `_<digits>` suffix. The model has no clips when nothing qualified.
pub fn starterModel(gpa: Allocator, names: []const []const u8) !Starter {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    var skipped: usize = 0;
    for (names) |name| {
        const prefix = prefixOf(name) orelse {
            skipped += 1;
            continue;
        };
        const slot = try groups.getOrPut(a, prefix);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(a, name);
    }
    var m: model.Model = try .init(gpa, .{});
    errdefer m.deinit();
    if (groups.count() != 0) m.setDefaultMs(starter_ms);
    var it = groups.iterator();
    while (it.next()) |entry| try addGroup(&m, a, entry.key_ptr.*, entry.value_ptr.items, names);
    return .{ .model = m, .skipped = skipped };
}

pub const CreateError = error{ NoNumberedFrames, PathAlreadyExists };

/// Writes `sprites.anim.zon` into `dir` (opened with `.iterate`) with the Save path: the same writer, an
/// atomic rename. Never replaces a manifest that is already there.
pub fn createStarter(gpa: Allocator, io: Io, dir: Io.Dir) !struct { clips: usize, skipped: usize } {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".png")) try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var starter = try starterModel(gpa, names.items);
    defer starter.model.deinit();
    const clips = starter.model.manifest.clips.len;
    if (clips == 0) return error.NoNumberedFrames;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try starter.model.write(gpa, &out.writer);
    // The link itself refuses an existing file, so there is no check-then-write race.
    try model.writeAtomic(io, dir, default_manifest, out.written(), false);
    return .{ .clips = clips, .skipped = starter.skipped };
}

// Tests

const testing = std.testing;

fn writeText(dir: Io.Dir, sub_path: []const u8, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
}

fn makeDir(dir: Io.Dir, sub_path: []const u8) !void {
    try dir.createDirPath(testing.io, sub_path);
}

const one_clip = ".{ .default_ms = 10, .clips = .{.{ .name = \"a\", .frames = .{\"a_1.png\"} }} }";

test "discovery finds nested sets and several manifests per folder, and skips build and dot dirs" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try makeDir(tmp.dir, "units/archer");
    try makeDir(tmp.dir, "units/knight");
    try makeDir(tmp.dir, "units/broken");
    try makeDir(tmp.dir, "ui/icons");
    try makeDir(tmp.dir, "gen/ignored");
    for ([_][]const u8{ ".zig-cache", "zig-pkg", "zig-out", "artifacts", ".git", ".hidden" }) |skipped| {
        const path = try std.fmt.allocPrint(testing.allocator, "{s}/deep", .{skipped});
        defer testing.allocator.free(path);
        try makeDir(tmp.dir, path);
        const file = try std.fmt.allocPrint(testing.allocator, "{s}/deep/sprites.anim.zon", .{skipped});
        defer testing.allocator.free(file);
        try writeText(tmp.dir, file, one_clip);
        const png = try std.fmt.allocPrint(testing.allocator, "{s}/deep/a_1.png", .{skipped});
        defer testing.allocator.free(png);
        try model.putPng(tmp.dir, png, 2, 2, &.{.{ 0, 0 }});
    }
    try writeText(tmp.dir, "units/archer/sprites.anim.zon", one_clip);
    try writeText(tmp.dir, "units/knight/sprites.anim.zon", ".{ .clips = .{ .{ .name = \"a\", .frames = .{\"a_*\"} }, .{ .name = \"b\", .frames = .{\"b_*\"} } } }");
    try writeText(tmp.dir, "units/knight/boss.anim.zon", one_clip);
    try writeText(tmp.dir, "units/broken/sprites.anim.zon", "not zon at all");
    try writeText(tmp.dir, "sprites.anim.zon", ".{}");
    try model.putPng(tmp.dir, "ui/icons/star_1.png", 2, 2, &.{.{ 0, 0 }});
    try model.putPng(tmp.dir, "units/knight/a_1.png", 2, 2, &.{.{ 0, 0 }});
    try model.putPng(tmp.dir, "gen/ignored/note.txt.png", 2, 2, &.{.{ 0, 0 }});

    sb.diagnostics.expected_test_error = true; // the baker logs the parse error of the broken manifest
    defer sb.diagnostics.expected_test_error = false;
    var p = try discover(testing.allocator, testing.io, tmp.dir);
    defer p.deinit();

    const labels = [_][]const u8{ ".", "units/archer", "units/broken", "units/knight", "units/knight/boss.anim.zon" };
    try testing.expectEqual(labels.len, p.sets.len);
    for (labels, p.sets) |label, s| try testing.expectEqualStrings(label, s.label);
    try testing.expectEqual(@as(?usize, 0), p.sets[0].clips);
    try testing.expectEqual(@as(?usize, 1), p.sets[1].clips);
    try testing.expectEqual(@as(?usize, null), p.sets[2].clips);
    try testing.expectEqual(@as(?usize, 2), p.sets[3].clips);
    try testing.expectEqualStrings("units/knight", p.sets[4].dir);
    try testing.expectEqualStrings("boss.anim.zon", p.sets[4].manifest);
    try testing.expectEqual(@as(?usize, 4), p.find("units/knight", "boss.anim.zon"));
    try testing.expectEqual(@as(?usize, 3), p.findLabel("units/knight"));
    try testing.expectEqual(@as(?usize, 4), p.findLabel("units/knight/boss.anim.zon"));
    // Command-line spellings: backslashes, ./ and a trailing slash; "./" and "" are the root.
    try testing.expectEqual(@as(?usize, 1), p.findLabel(".\\units\\archer\\"));
    try testing.expectEqual(@as(?usize, 4), p.findLabel("./units/knight/boss.anim.zon"));
    try testing.expectEqual(@as(?usize, 0), p.findLabel("./"));
    try testing.expectEqual(@as(?usize, null), p.findLabel("units/nope"));

    // PNG folders without any manifest: ui/icons and gen/ignored (the skipped trees never show up).
    try testing.expectEqual(@as(usize, 2), p.folders.len);
    try testing.expectEqualStrings("gen/ignored", p.folders[0].dir);
    try testing.expectEqualStrings("ui/icons", p.folders[1].dir);
}

fn expectFrames(m: model.Model, clip: usize, name: []const u8, frames: []const []const u8) !void {
    try testing.expectEqualStrings(name, m.manifest.clips[clip].name);
    try testing.expectEqual(frames.len, m.manifest.clips[clip].frames.?.len);
    for (frames, m.manifest.clips[clip].frames.?) |want, got| try testing.expectEqualStrings(want, got);
}

test "starter manifest groups files by prefix and leaves out unsuffixed PNGs" {
    var starter = try starterModel(testing.allocator, &.{
        "walk_1.png", "walk_2.png", "walk_10.png", "attack_01.png", "attack_02.png", "logo.png", "ui_icon_3.png", "_9.png", "walk_x.png",
    });
    defer starter.model.deinit();
    try testing.expectEqual(@as(usize, 3), starter.skipped); // logo, _9, walk_x
    try testing.expectEqual(@as(usize, 3), starter.model.manifest.clips.len);
    try expectFrames(starter.model, 0, "walk", &.{"walk_*"});
    try expectFrames(starter.model, 1, "attack", &.{"attack_*"});
    try expectFrames(starter.model, 2, "ui_icon", &.{"ui_icon_*"});
    try testing.expect(starter.model.validate() == null);

    var none = try starterModel(testing.allocator, &.{ "logo.png", "title.png" });
    defer none.model.deinit();
    try testing.expectEqual(@as(usize, 0), none.model.manifest.clips.len);
    try testing.expectEqual(@as(usize, 2), none.skipped);
}

test "a group the wildcard would over-match is written as explicit, numerically ordered files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var m: model.Model = try .init(testing.allocator, .{});
    defer m.deinit();
    const all = [_][]const u8{ "walk_1.png", "walk_2.png", "walk_10.png", "walk_3.png" };
    // walk_3 exists in the folder but is not part of this group, so `walk_*` would select too much.
    var group = [_][]const u8{ "walk_10.png", "walk_2.png", "walk_1.png" };
    try addGroup(&m, arena.allocator(), "walk", &group, &all);
    try expectFrames(m, 0, "walk", &.{ "walk_1.png", "walk_2.png", "walk_10.png" });
    // The whole set is one group: the pattern is exact.
    var whole = [_][]const u8{ "walk_1.png", "walk_2.png", "walk_10.png", "walk_3.png" };
    try addGroup(&m, arena.allocator(), "walk", &whole, &all);
    try testing.expectEqual(@as(usize, 2), m.manifest.clips.len);
    try expectFrames(m, 1, "walk", &.{"walk_*"});
}

test "createStarter writes a manifest that reads back and bakes, and never replaces one" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try model.putPng(tmp.dir, "walk_1.png", 4, 4, &.{.{ 0, 0 }});
    try model.putPng(tmp.dir, "walk_2.png", 4, 4, &.{.{ 1, 1 }});
    try model.putPng(tmp.dir, "walk_10.png", 4, 4, &.{.{ 2, 2 }});
    try model.putPng(tmp.dir, "idle_0.png", 3, 5, &.{.{ 1, 1 }});
    try model.putPng(tmp.dir, "logo.png", 6, 2, &.{.{ 1, 1 }});

    const made = try createStarter(testing.allocator, testing.io, tmp.dir);
    try testing.expectEqual(@as(usize, 2), made.clips);
    try testing.expectEqual(@as(usize, 1), made.skipped);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try tmp.dir.readFileAlloc(testing.io, default_manifest, arena.allocator(), .limited(1 << 20));
    try testing.expect(std.mem.startsWith(u8, text, model.header_comment));
    const parsed = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, default_manifest);
    try testing.expectEqual(@as(usize, 2), parsed.clips.len);
    var baked = try model.bakeManifest(testing.allocator, testing.io, tmp.dir, parsed, null);
    defer baked.deinit();
    try testing.expectEqual(@as(usize, 2), baked.set.clips.len);
    // idle (1 frame) and walk (3 frames, numeric order); logo.png is not in any clip.
    var frames: usize = 0;
    for (baked.set.clips) |clip| frames += clip.frame_count;
    try testing.expectEqual(@as(usize, 4), frames);
    try testing.expectEqualStrings("walk_10.png", baked.frameName(1, 2));
    try testing.expectEqual(@as(u32, starter_ms), baked.durations(0)[0].duration_ms);

    // The folder is now a set, not a candidate; a second create refuses.
    var p = try discover(testing.allocator, testing.io, tmp.dir);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.sets.len);
    try testing.expectEqual(@as(?usize, 2), p.sets[0].clips);
    try testing.expectEqual(@as(usize, 0), p.folders.len);
    try testing.expectError(error.PathAlreadyExists, createStarter(testing.allocator, testing.io, tmp.dir));

    var plain = testing.tmpDir(.{ .iterate = true });
    defer plain.cleanup();
    try model.putPng(plain.dir, "logo.png", 2, 2, &.{.{ 0, 0 }});
    try testing.expectError(error.NoNumberedFrames, createStarter(testing.allocator, testing.io, plain.dir));
}
