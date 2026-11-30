//! Release guard: every committed compiled shader (`.spv`, `.msl`) must carry the hash of the shader sources on disk
//! that `scripts/shader-source-hash.py` stamps, and match its directory's SHA256SUMS. Both sets come from directory
//! listings, so a shader added later is covered without touching this file.
const std = @import("std");

const Group = struct {
    /// Holds the compiled artifacts (and SHA256SUMS when it has one).
    artifacts: []const u8,
    /// Holds the sources the artifacts were built from.
    sources: []const u8,
    /// The directory whose SHA256SUMS lists the artifacts, and the path prefix its lines use for them.
    sums: []const u8,
    prefix: []const u8 = "",
};

const groups = [_]Group{
    .{ .artifacts = "shaders", .sources = "shaders", .sums = "shaders" },
    .{ .artifacts = "shaders/custom", .sources = "shaders/custom", .sums = "shaders", .prefix = "custom/" },
    .{ .artifacts = "shaders/env3d", .sources = "shaders/env3d", .sums = "shaders/env3d" },
    .{ .artifacts = "shaders/effekseer", .sources = "shaders/effekseer", .sums = "shaders", .prefix = "effekseer/" },
    .{ .artifacts = "tests/consumer/materials/compiled", .sources = "tests/consumer/materials", .sums = "tests/consumer/materials/compiled" },
};

/// Includes not found next to the including file are searched here (shaders.sh passes `-I host/shaders`).
const include_root = "shaders";
const marker = "GabKit source SHA-256: ";

const Digest = [32]u8;

fn isSource(name: []const u8) bool {
    inline for (.{ ".vert", ".frag", ".comp", ".glsl" }) |ext| if (std.mem.endsWith(u8, name, ext)) return true;
    return false;
}

fn isArtifact(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".msl") or std.mem.endsWith(u8, name, ".spv");
}

/// The source, then every file it `#include "..."`s transitively (each once, in discovery order), as the script hashes them.
fn sourceDigest(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Digest {
    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    try files.append(gpa, try gpa.dupe(u8, path));
    var next: usize = 0;
    while (next < files.items.len) : (next += 1) {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, files.items[next], gpa, .limited(1 << 22));
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trimStart(u8, raw, " \t");
            if (!std.mem.startsWith(u8, line, "#")) continue;
            line = std.mem.trimStart(u8, line[1..], " \t");
            if (!std.mem.startsWith(u8, line, "include")) continue;
            line = std.mem.trimStart(u8, line["include".len..], " \t");
            if (!std.mem.startsWith(u8, line, "\"")) continue;
            const end = std.mem.indexOfScalarPos(u8, line, 1, '"') orelse continue;
            const name = line[1..end];
            const dir = std.fs.path.dirname(files.items[next]) orelse ".";
            var found: ?[]u8 = null;
            for ([_][]const u8{ dir, include_root }) |base| {
                const candidate = try std.fs.path.join(gpa, &.{ base, name });
                if (std.Io.Dir.cwd().access(io, candidate, .{})) |_| {
                    found = candidate;
                    break;
                } else |_| gpa.free(candidate);
            }
            const candidate = found orelse {
                std.debug.print("{s}: cannot find include {s}\n", .{ files.items[next], name });
                return error.MissingInclude;
            };
            const duplicate = for (files.items) |f| {
                if (std.mem.eql(u8, f, candidate)) break true;
            } else false;
            if (duplicate) gpa.free(candidate) else try files.append(gpa, candidate);
        }
    }
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (files.items) |f| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, f, gpa, .limited(1 << 22));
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

test "every committed compiled shader matches its sources and SHA256SUMS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Hex digests of every source as it stands on disk.
    var current: std.StringHashMapUnmanaged(void) = .empty;
    defer current.deinit(gpa);
    for (groups) |group| {
        var dir = try cwd.openDir(io, group.sources, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !isSource(entry.name)) continue;
            const path = try std.fs.path.join(arena, &.{ group.sources, entry.name });
            const digest = try sourceDigest(gpa, io, path);
            try current.put(gpa, try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)), {});
        }
    }
    try std.testing.expect(current.count() > 20);

    var checked: usize = 0;
    var failures: usize = 0;
    for (groups) |group| {
        // SHA256SUMS lines: "<64 hex>  <name>" (names may carry a subdirectory).
        var sums: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer sums.deinit(gpa);
        if (cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{ group.sums, "SHA256SUMS" }), arena, .limited(1 << 20))) |text| {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line| try sums.put(gpa, line[66..], line[0..64]);
        } else |_| {}

        var dir = try cwd.openDir(io, group.artifacts, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !isArtifact(entry.name)) continue;
            const path = try std.fs.path.join(arena, &.{ group.artifacts, entry.name });
            const bytes = try cwd.readFileAlloc(io, path, arena, .limited(1 << 24));
            checked += 1;
            const stamp = (if (std.mem.endsWith(u8, entry.name, ".spv")) spirvMarker(bytes) else mslMarker(bytes)) orelse {
                std.debug.print("{s}: no source hash stamp\n", .{path});
                failures += 1;
                continue;
            };
            if (!current.contains(stamp)) {
                std.debug.print("{s}: stale, its source hash {s} matches no source on disk; rerun host/scripts/shaders.sh\n", .{ path, stamp });
                failures += 1;
            }
            {
                const listed = sums.get(try std.fs.path.join(arena, &.{ group.prefix, entry.name })) orelse {
                    std.debug.print("{s}: missing from SHA256SUMS\n", .{path});
                    failures += 1;
                    continue;
                };
                if (!std.mem.eql(u8, listed, &sha256Hex(bytes))) {
                    std.debug.print("{s}: differs from SHA256SUMS\n", .{path});
                    failures += 1;
                }
            }
        }
    }
    try std.testing.expect(checked > 150);
    try std.testing.expectEqual(@as(usize, 0), failures);
}
