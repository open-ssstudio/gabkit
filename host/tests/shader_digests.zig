//! Release guard for the committed compiled shaders.
//!
//! - Every `.spv` / `.msl` in a known group (`groups`, found by directory listing, so a shader added later is covered
//!   without touching this file) carries the source hash that `scripts/shader-source-hash.py` stamps, and that hash is
//!   the one of a source on disk right now (the source, then its includes depth-first in pre-order, as the script hashes
//!   them). Editing a source or an include without rerunning `scripts/shaders.sh` fails here.
//! - The stamp is a hash only (no source path), so it is checked against its own source only when the source has the
//!   artifact's name (`x.frag` for `x.frag.spv`); an artifact built from a differently named source (the `-array` and
//!   `-straight` variants, `pbr-*`) must match some source on disk. Stamping the path as well would change every committed
//!   artifact; the next full shader regeneration is the time to add it.
//! - `host/tools/scene-edit/shaders` (the editor's line shaders) is built without the stamp script: it is exempt from the
//!   stamp check (`stamped = false`) and still checked against its SHA256SUMS.
//! - SHA256SUMS is checked both ways: every line names a file that exists and matches, and every artifact in the
//!   directory (`.abi` included) is listed.
//! - Any `.spv` / `.msl` in the repository outside the known groups fails, so a new directory cannot go unguarded
//!   (the walk skips `.git`, `.zig-cache`, `zig-out`, `zig-pkg` and `artifacts`: build output and fetched packages).
const std = @import("std");
const Dir = std.Io.Dir;

const Group = struct {
    /// Holds the compiled artifacts (and SHA256SUMS when it has one).
    artifacts: []const u8,
    /// Holds the sources the artifacts were built from.
    sources: []const u8,
    /// The directory whose SHA256SUMS lists the artifacts, and the path prefix its lines use for them.
    sums: []const u8,
    prefix: []const u8 = "",
    /// Whether the artifacts carry the source hash stamp.
    stamped: bool = true,
};

const groups = [_]Group{
    .{ .artifacts = "shaders", .sources = "shaders", .sums = "shaders" },
    .{ .artifacts = "shaders/custom", .sources = "shaders/custom", .sums = "shaders", .prefix = "custom/" },
    .{ .artifacts = "shaders/env3d", .sources = "shaders/env3d", .sums = "shaders/env3d" },
    .{ .artifacts = "shaders/impostor", .sources = "shaders/impostor", .sums = "shaders/impostor" },
    .{ .artifacts = "shaders/effekseer", .sources = "shaders/effekseer", .sums = "shaders", .prefix = "effekseer/" },
    .{ .artifacts = "tests/consumer/materials/compiled", .sources = "tests/consumer/materials", .sums = "tests/consumer/materials/compiled" },
    .{ .artifacts = "tools/devrun/fx2d", .sources = "tools/devrun/fx2d", .sums = "tools/devrun/fx2d" },
    .{ .artifacts = "tools/scene-edit/shaders", .sources = "tools/scene-edit/shaders", .sums = "tools/scene-edit/shaders", .stamped = false },
};

/// The test's working directory, inside the repository root.
const host_dir = "host";
const repo_root = "..";
const skipped_dirs = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg", "artifacts" };

/// Hand-compiled fixtures the live reload tests load as bytes (a one-colour fragment shader): not shaders.sh output, so they are exempt.
/// Paths from the repository root.
const fixtures = [_][]const u8{ "tests/data/live-solid.frag", "tests/data/live-solid.frag.spv", "tests/data/live-solid.frag.msl" };

/// Includes not found next to the including file are searched here (shaders.sh passes `-I host/shaders`).
const include_root = "shaders";
const marker = "GabKit source SHA-256: ";

const Digest = [32]u8;
const Files = std.ArrayList([]u8);

fn isSource(name: []const u8) bool {
    inline for (.{ ".vert", ".frag", ".comp", ".glsl" }) |ext| if (std.mem.endsWith(u8, name, ext)) return true;
    return false;
}

fn isCompiled(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".msl") or std.mem.endsWith(u8, name, ".spv");
}

/// What SHA256SUMS lists next to the sources: the compiled shaders and the `.abi` material descriptors.
fn isArtifact(name: []const u8) bool {
    return isCompiled(name) or std.mem.endsWith(u8, name, ".abi");
}

/// The quoted name of an `#include "..."` line, the way the script's `^\s*#\s*include\s+"([^"]+)"` reads it.
fn includeName(raw: []const u8) ?[]const u8 {
    var line = std.mem.trimStart(u8, raw, " \t\r");
    if (!std.mem.startsWith(u8, line, "#")) return null;
    line = std.mem.trimStart(u8, line[1..], " \t");
    if (!std.mem.startsWith(u8, line, "include")) return null;
    line = line["include".len..];
    const rest = std.mem.trimStart(u8, line, " \t");
    // `\s+`: `#includefoo` and `#include"x"` are not includes.
    if (rest.len == line.len or !std.mem.startsWith(u8, rest, "\"")) return null;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
    if (end == 1) return null;
    return rest[1..end];
}

fn freeFiles(gpa: std.mem.Allocator, files: *Files) void {
    for (files.items) |f| gpa.free(f);
    files.deinit(gpa);
}

fn exists(io: std.Io, base: Dir, path: []const u8) bool {
    base.access(io, path, .{}) catch return false;
    return true;
}

/// Appends each include of `path` (depth-first, pre-order: an include's own includes come right after it, each file once,
/// keyed by its normalised path), like `includes_of` in `scripts/shader-source-hash.py`.
fn collectIncludes(gpa: std.mem.Allocator, io: std.Io, base: Dir, root: []const u8, files: *Files, path: []const u8) !void {
    const text = try base.readFileAlloc(io, path, gpa, .limited(1 << 22));
    defer gpa.free(text);
    const dir = std.fs.path.dirname(path) orelse ".";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const name = includeName(raw) orelse continue;
        var found: ?[]u8 = null;
        for ([_][]const u8{ dir, root }) |search| {
            const joined = try std.fs.path.join(gpa, &.{ search, name });
            defer gpa.free(joined);
            const candidate = try std.fs.path.resolveAlloc(gpa, &.{joined});
            if (exists(io, base, candidate)) {
                found = candidate;
                break;
            }
            gpa.free(candidate);
        }
        const candidate = found orelse {
            std.debug.print("{s}: cannot find include {s}\n", .{ path, name });
            return error.MissingInclude;
        };
        const duplicate = for (files.items) |f| {
            if (std.mem.eql(u8, f, candidate)) break true;
        } else false;
        if (duplicate) {
            gpa.free(candidate);
            continue;
        }
        try files.append(gpa, candidate);
        try collectIncludes(gpa, io, base, root, files, candidate);
    }
}

/// The source, then every file it `#include "..."`s transitively, in the order the script hashes them.
fn sourceFiles(gpa: std.mem.Allocator, io: std.Io, base: Dir, root: []const u8, path: []const u8) !Files {
    var files: Files = .empty;
    errdefer freeFiles(gpa, &files);
    try files.append(gpa, try std.fs.path.resolveAlloc(gpa, &.{path}));
    try collectIncludes(gpa, io, base, root, &files, files.items[0]);
    return files;
}

fn sourceDigest(gpa: std.mem.Allocator, io: std.Io, base: Dir, root: []const u8, path: []const u8) !Digest {
    var files = try sourceFiles(gpa, io, base, root, path);
    defer freeFiles(gpa, &files);
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (files.items) |f| {
        const bytes = try base.readFileAlloc(io, f, gpa, .limited(1 << 22));
        defer gpa.free(bytes);
        hasher.update(bytes);
    }
    return hasher.finalResult();
}

fn spirvMarker(bytes: []const u8) ?[]const u8 {
    var offset: usize = 20;
    while (offset + 4 <= bytes.len) {
        const instruction = std.mem.readInt(u32, bytes[offset..][0..4], .little);
        const length = (instruction >> 16) * 4;
        if (length == 0 or length > bytes.len - offset) return null;
        // OpSourceExtension carries the stamp.
        if (instruction & 0xffff == 4) {
            const text = std.mem.sliceTo(bytes[offset + 4 ..][0 .. length - 4], 0);
            if (std.mem.startsWith(u8, text, marker)) return text[marker.len..];
        }
        offset += length;
    }
    return null;
}

fn mslMarker(bytes: []const u8) ?[]const u8 {
    const prefix = "// " ++ marker;
    if (!std.mem.startsWith(u8, bytes, prefix)) return null;
    const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return null;
    return bytes[prefix.len..end];
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "includes are collected depth-first in pre-order, each once, like the stamp script" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "inc");
    try tmp.dir.writeFile(io, .{ .sub_path = "src.frag", .data = "#version 450\n#include \"a.glsl\"\n  #  include \t\"b.glsl\"\n#include \"a.glsl\"\n" });
    // a includes c (next to a), then shared.glsl from the include root. b includes c again.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.glsl", .data = "#include \"c.glsl\"\n#include \"shared.glsl\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.glsl", .data = "#include \"./c.glsl\"\n#include <ignored>\n#includeX \"nope.glsl\"\n#include\"nope2.glsl\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.glsl", .data = "// leaf\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/shared.glsl", .data = "// shared\n" });

    var files = try sourceFiles(gpa, io, tmp.dir, "inc", "src.frag");
    defer freeFiles(gpa, &files);
    const expected = [_][]const u8{ "src.frag", "a.glsl", "c.glsl", "inc/shared.glsl", "b.glsl" };
    try std.testing.expectEqual(expected.len, files.items.len);
    for (expected, files.items) |want, got| try std.testing.expectEqualStrings(want, got);

    try std.testing.expectEqualStrings("x.glsl", includeName("#include \"x.glsl\"").?);
    try std.testing.expect(includeName("#include") == null);
    try std.testing.expect(includeName("#include\"x\"") == null);
    try std.testing.expect(includeName("#includes \"x\"") == null);
}

/// SHA256SUMS lines of one directory: "<64 hex>  <name>" (names may carry a subdirectory), name -> hash.
const Sums = std.StringHashMapUnmanaged([]const u8);

/// Parses and checks one SHA256SUMS: every line names a file that exists and matches. Returns the failure count.
fn checkSums(arena: std.mem.Allocator, io: std.Io, cwd: Dir, dir: []const u8, sums: *Sums) !usize {
    var failures: usize = 0;
    const path = try std.fs.path.join(arena, &.{ dir, "SHA256SUMS" });
    const text = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| {
        std.debug.print("{s}: cannot read ({s})\n", .{ path, @errorName(err) });
        return 1;
    };
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < 67 or !std.mem.eql(u8, line[64..66], "  ")) {
            std.debug.print("{s}: malformed line '{s}'\n", .{ path, line });
            failures += 1;
            continue;
        }
        const hash = line[0..64];
        const name = line[66..];
        try sums.put(arena, name, hash);
        const bytes = cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{ dir, name }), arena, .limited(1 << 24)) catch {
            std.debug.print("{s}: lists {s}, which does not exist\n", .{ path, name });
            failures += 1;
            continue;
        };
        if (!std.mem.eql(u8, hash, &sha256Hex(bytes))) {
            std.debug.print("{s}: {s} differs from its SHA256SUMS line\n", .{ path, name });
            failures += 1;
        }
    }
    return failures;
}

test "every committed compiled shader matches its sources and SHA256SUMS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cwd = Dir.cwd();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Hex digests of every source as it stands on disk, and by path.
    var current: std.StringHashMapUnmanaged(void) = .empty;
    var by_path: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (groups) |group| {
        var dir = try cwd.openDir(io, group.sources, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !isSource(entry.name)) continue;
            const path = try std.fs.path.join(arena, &.{ group.sources, entry.name });
            const digest = try sourceDigest(gpa, io, cwd, include_root, path);
            const hex = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
            try current.put(arena, hex, {});
            try by_path.put(arena, path, hex);
        }
    }
    try std.testing.expect(current.count() > 20);

    var failures: usize = 0;

    // SHA256SUMS, line by line, once per directory.
    var sums_by_dir: std.StringHashMapUnmanaged(Sums) = .empty;
    for (groups) |group| {
        if (sums_by_dir.contains(group.sums)) continue;
        var sums: Sums = .empty;
        failures += try checkSums(arena, io, cwd, group.sums, &sums);
        try sums_by_dir.put(arena, group.sums, sums);
    }

    // Artifacts: the stamp, and a SHA256SUMS line.
    var checked: usize = 0;
    var stamped: usize = 0;
    for (groups) |group| {
        const sums = sums_by_dir.get(group.sums).?;
        var dir = try cwd.openDir(io, group.artifacts, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !isArtifact(entry.name)) continue;
            const path = try std.fs.path.join(arena, &.{ group.artifacts, entry.name });
            checked += 1;
            if (!sums.contains(try std.fs.path.join(arena, &.{ group.prefix, entry.name }))) {
                std.debug.print("{s}: missing from SHA256SUMS\n", .{path});
                failures += 1;
            }
            if (!isCompiled(entry.name) or !group.stamped) continue;
            const bytes = try cwd.readFileAlloc(io, path, arena, .limited(1 << 24));
            const stamp = (if (std.mem.endsWith(u8, entry.name, ".spv")) spirvMarker(bytes) else mslMarker(bytes)) orelse {
                std.debug.print("{s}: no source hash stamp\n", .{path});
                failures += 1;
                continue;
            };
            stamped += 1;
            // The source named like the artifact, when there is one, else any source on disk.
            const source_name = entry.name[0 .. entry.name.len - 4];
            const own = by_path.get(try std.fs.path.join(arena, &.{ group.sources, source_name }));
            if (own) |hex| {
                if (!std.mem.eql(u8, stamp, hex)) {
                    std.debug.print("{s}: stale, its source hash {s} is not that of {s}; rerun host/scripts/shaders.sh\n", .{ path, stamp, source_name });
                    failures += 1;
                }
            } else if (!current.contains(stamp)) {
                std.debug.print("{s}: stale, its source hash {s} matches no source on disk; rerun host/scripts/shaders.sh\n", .{ path, stamp });
                failures += 1;
            }
        }
    }
    try std.testing.expect(checked > 150);
    try std.testing.expect(stamped > 150);

    failures += try unlistedCompiled(gpa, io, cwd);
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "the shaders.sh table lists exactly the committed GabKit shaders of host/shaders" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cwd = Dir.cwd();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listed = try std.process.run(arena, io, .{ .argv = &.{ "sh", "scripts/shaders.sh", "--list" } });
    try std.testing.expect(listed.term == .exited and listed.term.exited == 0);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var rows = std.mem.splitScalar(u8, listed.stdout, '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        var columns = std.mem.splitScalar(u8, row, '\t');
        const name = columns.next().?;
        const source = columns.next() orelse return error.TableRowWithoutSource;
        try std.testing.expect(columns.next() != null);
        try names.put(arena, name, {});
        // Every listed shader has both compiled files and a source on disk.
        for ([_][]const u8{ "spv", "msl" }) |ext| {
            const path = try std.fmt.allocPrint(arena, "shaders/{s}.{s}", .{ name, ext });
            cwd.access(io, path, .{}) catch |err| {
                std.debug.print("{s}: listed by shaders.sh --list but missing ({t})\n", .{ path, err });
                return error.ListedShaderMissing;
            };
        }
        cwd.access(io, try std.fmt.allocPrint(arena, "shaders/{s}", .{source}), .{}) catch return error.ListedSourceMissing;
    }
    try std.testing.expect(names.count() > 90);

    // And every compiled shader beside them is listed, but the sprite materials, which `--material` builds.
    var dir = try cwd.openDir(io, "shaders", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var unlisted: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".spv")) continue;
        if (std.mem.startsWith(u8, entry.name, "sprite-material")) continue;
        if (!names.contains(entry.name[0 .. entry.name.len - ".spv".len])) {
            std.debug.print("shaders/{s}: not in the shaders.sh table\n", .{entry.name});
            unlisted += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), unlisted);
}

/// Counts the `.spv` / `.msl` files in the repository outside the known groups' directories.
fn unlistedCompiled(gpa: std.mem.Allocator, io: std.Io, cwd: Dir) !usize {
    var root = try cwd.openDir(io, repo_root, .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walkSelectively(gpa);
    defer walker.deinit();
    var failures: usize = 0;
    walk: while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                for (skipped_dirs) |skip| if (std.mem.eql(u8, entry.basename, skip)) continue :walk;
                try walker.enter(io, entry);
            },
            .file => {
                if (!isCompiled(entry.basename)) continue;
                const parent = std.fs.path.dirname(entry.path) orelse "";
                const known = for (groups) |group| {
                    var buf: [std.fs.max_path_bytes]u8 = undefined;
                    const want = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ host_dir, group.artifacts });
                    if (std.mem.eql(u8, parent, want)) break true;
                } else for (fixtures) |fixture| {
                    var buf: [std.fs.max_path_bytes]u8 = undefined;
                    if (std.mem.eql(u8, entry.path, try std.fmt.bufPrint(&buf, "{s}/{s}", .{ host_dir, fixture }))) break true;
                } else false;
                if (!known) {
                    std.debug.print("{s}: compiled shader outside the known groups; add its directory to `groups`\n", .{entry.path});
                    failures += 1;
                }
            },
            else => {},
        }
    }
    return failures;
}
