//! Reads a loc-bake source directory (Lokate's GabKit-mode output) into a `bake.Source`. Shared by the CLI and the UI editor.

const std = @import("std");
const bake = @import("bake.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

fn read(a: Allocator, io: Io, dir: Io.Dir, name: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, name, a, .limited(256 << 20));
}

/// The source in `dir` (opened with `.iterate = true`), every byte allocated from `a`; null when `languages.json` is missing.
pub fn load(a: Allocator, io: Io, dir: Io.Dir) !?bake.Source {
    var tables: std.ArrayList(bake.TableSource) = .empty;
    var links: std.StringHashMapUnmanaged([]const u8) = .empty;
    var languages: ?[]const u8 = null;
    var styles: ?[]const u8 = null;
    var dynamic: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        // Symlinked CSV and JSON files are followed (the read resolves them); directories and the rest are skipped.
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const name = try a.dupe(u8, entry.name);
        if (std.mem.eql(u8, name, "languages.json")) {
            languages = try read(a, io, dir, name);
        } else if (std.mem.eql(u8, name, "styles.json")) {
            styles = try read(a, io, dir, name);
        } else if (std.mem.eql(u8, name, "dynamic.json")) {
            dynamic = try read(a, io, dir, name);
        } else if (std.mem.endsWith(u8, name, ".links.json")) {
            try links.put(a, name[0 .. name.len - ".links.json".len], try read(a, io, dir, name));
        } else if (std.mem.endsWith(u8, name, ".csv")) {
            try tables.append(a, .{ .name = name[0 .. name.len - 4], .csv = try read(a, io, dir, name) });
        }
    }
    var orphans: std.ArrayList([]const u8) = .empty;
    var link_it = links.iterator();
    while (link_it.next()) |kv| {
        var found = false;
        for (tables.items) |*t| if (std.mem.eql(u8, t.name, kv.key_ptr.*)) {
            t.links_json = kv.value_ptr.*;
            found = true;
        };
        if (!found) try orphans.append(a, try std.fmt.allocPrint(a, "{s}.links.json", .{kv.key_ptr.*}));
    }
    std.mem.sort([]const u8, orphans.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return .{
        .languages_json = languages orelse return null,
        .styles_json = styles,
        .dynamic_json = dynamic,
        .tables = tables.items,
        .orphan_links = orphans.items,
    };
}
