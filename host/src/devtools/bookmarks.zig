//! Bookmarks: the named states the dev tools list. A bookmark is a repro file (the rewind history, docs/formats/history.md)
//! that `Dev.bookmarkSave` or `gk-ctl history save NAME` wrote to `<capture dir>/world/NAME.gkimg`; a play-test mark's
//! `state.gkimg` under `<capture dir>/playtest/<mark>/` is listed too. This file scans those folders into a fixed list and
//! reads what each file says about itself. Opening and saving a bookmark is `Dev`'s job, through the engine's history.
const std = @import("std");

/// The folder `gk-ctl history save` writes into, under the capture directory.
pub const world_dir = "world";
/// The extension of a repro file.
pub const image_suffix = ".gkimg";
/// What `Dev.bookmarkSave` writes beside its image: the tick the game was at (the history's cursor).
pub const sidecar_suffix = ".bookmark.json";
/// The most bookmarks the list holds; the newest ones win, and `State.more` counts the rest.
pub const max_entries = 64;
pub const name_bytes = 96;
pub const path_bytes = 512;
/// How much of a file is read to tell whether it belongs to this build: its header and layout signature.
pub const prefix_bytes = 256 * 1024;

/// Whether a file can be opened by the running game, judged from the start of the file alone.
pub const Compat = enum {
    /// Same World layout and same game build.
    ok,
    /// Same World layout, another game build: it opens, but its recorded inputs may play out differently.
    other_build,
    /// Another World layout: it was written by a build whose World differs from this one, and cannot load in place.
    other_layout,
    /// Not a World image this build reads (damaged, cut short or another image version).
    unreadable,
    /// Nobody could look: the rewind history is off.
    unknown,

    /// True when `Dev.bookmarkJump` may open the file.
    pub fn loadable(c: Compat) bool {
        return c == .ok or c == .other_build;
    }

    /// One plain sentence for the list and the log; empty for `ok`.
    pub fn describe(c: Compat) []const u8 {
        return switch (c) {
            .ok => "",
            .other_build => "another build number: it opens, the run may differ",
            .other_layout => "from another build: its World differs, no load",
            .unreadable => "not a World image this build reads",
            .unknown => "history is off: nothing opens",
        };
    }
};

/// Judges the first bytes of an image; the engine answers, since only it knows the World type.
pub const Inspector = struct {
    userdata: *anyopaque,
    run: *const fn (userdata: *anyopaque, prefix: []const u8) Compat,
};

pub const Kind = enum { bookmark, mark };

pub const Entry = struct {
    kind: Kind,
    name_buf: [name_bytes]u8 = undefined,
    name_len: u8 = 0,
    file_buf: [path_bytes]u8 = undefined,
    file_len: u16 = 0,
    /// The tick the state was saved at, when its sidecar or mark.json says.
    tick: ?u64 = null,
    compat: Compat = .unknown,
    /// File times, newest first in the list.
    mtime: i96 = 0,
    size: u64 = 0,

    pub fn name(e: *const Entry) []const u8 {
        return e.name_buf[0..e.name_len];
    }

    /// The path of the repro file, as the capture directory gave it.
    pub fn file(e: *const Entry) []const u8 {
        return e.file_buf[0..e.file_len];
    }
};

/// A name `Dev.bookmarkSave` accepts: the same rule as `gk-ctl history save`.
pub fn validName(text: []const u8) bool {
    if (text.len == 0 or text.len > name_bytes) return false;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return !std.mem.eql(u8, text, ".") and !std.mem.eql(u8, text, "..");
}

pub fn writeSidecar(buf: []u8, tick: u64) ![]const u8 {
    return std.fmt.bufPrint(buf, "{{\"tick\":{d}}}\n", .{tick});
}

/// The `tick` field of a sidecar or a mark.json; null when the file has none or is not JSON.
pub fn parseTick(bytes: []const u8) ?u64 {
    var scratch: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const Tick = struct { tick: ?u64 = null };
    const parsed = std.json.parseFromSliceLeaky(Tick, fixed.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch return null;
    return parsed.tick;
}

/// The list and what the window around it remembers. Everything is allocated once, by `create`.
pub const State = struct {
    gpa: std.mem.Allocator,
    entries: [max_entries]Entry = undefined,
    len: usize = 0,
    /// Files found past `max_entries`.
    more: usize = 0,
    /// The list is out of date: the window scans again at its next run.
    dirty: bool = true,
    /// A click on a bookmark deletes it instead of opening it.
    delete_on_click: bool = false,
    /// The last result, shown under the buttons.
    status_buf: [160]u8 = undefined,
    status_len: u8 = 0,
    prefix: []u8,

    pub fn create(gpa: std.mem.Allocator) !*State {
        const s = try gpa.create(State);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .prefix = try gpa.alloc(u8, prefix_bytes) };
        return s;
    }

    pub fn destroy(s: *State) void {
        s.gpa.free(s.prefix);
        s.gpa.destroy(s);
    }

    pub fn list(s: *const State) []const Entry {
        return s.entries[0..s.len];
    }

    pub fn status(s: *const State) []const u8 {
        return s.status_buf[0..s.status_len];
    }

    pub fn setStatus(s: *State, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&s.status_buf);
        w.print(fmt, args) catch {};
        s.status_len = @intCast(w.end);
    }

    /// The newest entry called `name`; a bookmark wins over a mark of the same name.
    pub fn find(s: *const State, name: []const u8) ?*const Entry {
        for ([_]Kind{ .bookmark, .mark }) |kind| {
            for (s.list()) |*e| if (e.kind == kind and std.mem.eql(u8, e.name(), name)) return e;
        }
        return null;
    }

    /// Scans `<root>/world` and `<root>/playtest` again. A folder that is missing or unreadable is an empty one.
    pub fn refresh(s: *State, io: std.Io, root: []const u8, inspector: ?Inspector) void {
        s.len = 0;
        s.more = 0;
        s.dirty = false;
        s.scanImages(io, root, inspector);
        s.scanMarks(io, root, inspector);
        // Newest first.
        var i: usize = 1;
        while (i < s.len) : (i += 1) {
            const e = s.entries[i];
            var j = i;
            while (j > 0 and s.entries[j - 1].mtime < e.mtime) : (j -= 1) s.entries[j] = s.entries[j - 1];
            s.entries[j] = e;
        }
    }

    fn scanImages(s: *State, io: std.Io, root: []const u8, inspector: ?Inspector) void {
        var path: [path_bytes]u8 = undefined;
        const base = std.fmt.bufPrint(&path, "{s}/" ++ world_dir, .{root}) catch return;
        var folder = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return;
        defer folder.close(io);
        var it = folder.iterate();
        while (it.next(io) catch null) |item| {
            if (item.kind != .file or !std.mem.endsWith(u8, item.name, image_suffix)) continue;
            const stem = item.name[0 .. item.name.len - image_suffix.len];
            if (!validName(stem)) continue;
            var entry: Entry = .{ .kind = .bookmark };
            @memcpy(entry.name_buf[0..stem.len], stem);
            entry.name_len = @intCast(stem.len);
            const file = std.fmt.bufPrint(&entry.file_buf, "{s}/{s}", .{ base, item.name }) catch continue;
            entry.file_len = @intCast(file.len);
            const stat = folder.statFile(io, item.name, .{}) catch continue;
            entry.mtime = stat.mtime.nanoseconds;
            entry.size = stat.size;
            var side: [64]u8 = undefined;
            const side_name = std.fmt.bufPrint(&side, "{s}" ++ sidecar_suffix, .{stem}) catch continue;
            entry.tick = tickOf(io, folder, side_name);
            entry.compat = s.judge(io, folder, item.name, inspector);
            s.add(entry);
        }
    }

    fn scanMarks(s: *State, io: std.Io, root: []const u8, inspector: ?Inspector) void {
        const mark = @import("mark.zig");
        var path: [path_bytes]u8 = undefined;
        const base = std.fmt.bufPrint(&path, "{s}/" ++ mark.root, .{root}) catch return;
        var folder = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return;
        defer folder.close(io);
        var it = folder.iterate();
        while (it.next(io) catch null) |item| {
            if (item.kind != .directory or item.name.len == 0 or item.name.len > name_bytes) continue;
            var entry: Entry = .{ .kind = .mark };
            @memcpy(entry.name_buf[0..item.name.len], item.name);
            entry.name_len = @intCast(item.name.len);
            const file = std.fmt.bufPrint(&entry.file_buf, "{s}/{s}/" ++ mark.state_file, .{ base, item.name }) catch continue;
            entry.file_len = @intCast(file.len);
            var inner: [path_bytes]u8 = undefined;
            const state_rel = std.fmt.bufPrint(&inner, "{s}/" ++ mark.state_file, .{item.name}) catch continue;
            // A mark taken with the history off has no state, so nothing to open.
            const stat = folder.statFile(io, state_rel, .{}) catch continue;
            entry.mtime = stat.mtime.nanoseconds;
            entry.size = stat.size;
            var manifest_buf: [path_bytes]u8 = undefined;
            const manifest = std.fmt.bufPrint(&manifest_buf, "{s}/" ++ mark.manifest_file, .{item.name}) catch continue;
            entry.tick = tickOf(io, folder, manifest);
            entry.compat = s.judge(io, folder, state_rel, inspector);
            s.add(entry);
        }
    }

    fn tickOf(io: std.Io, folder: std.Io.Dir, name: []const u8) ?u64 {
        var buf: [4096]u8 = undefined;
        const file = folder.openFile(io, name, .{}) catch return null;
        defer file.close(io);
        const n = file.readPositionalAll(io, &buf, 0) catch return null;
        return parseTick(buf[0..n]);
    }

    fn judge(s: *State, io: std.Io, folder: std.Io.Dir, name: []const u8, inspector: ?Inspector) Compat {
        const look = inspector orelse return .unknown;
        const file = folder.openFile(io, name, .{}) catch return .unreadable;
        defer file.close(io);
        const n = file.readPositionalAll(io, s.prefix, 0) catch return .unreadable;
        return look.run(look.userdata, s.prefix[0..n]);
    }

    /// Adds an entry; when the list is full the oldest one makes room if this one is newer.
    fn add(s: *State, entry: Entry) void {
        if (s.len < max_entries) {
            s.entries[s.len] = entry;
            s.len += 1;
            return;
        }
        s.more += 1;
        var oldest: usize = 0;
        for (s.entries[0..s.len], 0..) |e, i| if (e.mtime < s.entries[oldest].mtime) {
            oldest = i;
        };
        if (entry.mtime > s.entries[oldest].mtime) s.entries[oldest] = entry;
    }
};

test "devtools bookmarks names follow the history save rule" {
    try std.testing.expect(validName("boss-desync.1"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName(".."));
    try std.testing.expect(!validName("a b"));
    try std.testing.expect(!validName("a/b"));
    const long: [name_bytes + 1]u8 = @splat('a');
    try std.testing.expect(!validName(&long));
}

test "devtools bookmarks read the tick of a sidecar and of a mark.json" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(?u64, 3410), parseTick(try writeSidecar(&buf, 3410)));
    try std.testing.expectEqual(@as(?u64, 42), parseTick("{\"note\":\"a \\\"tick\\\":7\",\"tick\":42,\"shot\":null}"));
    try std.testing.expectEqual(@as(?u64, null), parseTick("{\"tick\":null}"));
    try std.testing.expectEqual(@as(?u64, null), parseTick("not json"));
}
