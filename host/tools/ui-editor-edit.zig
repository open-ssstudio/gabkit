//! Files, history and value helpers of the UI editor's editing (U5c): reading and atomically writing a `.ui.zon`, finding the
//! file of a document, the undo history, and the small conversions between inspector values and schema values.
const std = @import("std");
const host = @import("gk_host");
const ui = host.ui;
const schema = ui.schema;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_history = 200;

pub fn readFile(a: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20));
}

/// Writes `bytes` to a temporary file in the directory of `path`, then renames it over `path`. The modification time is
/// set past `floor` (and `floor` moves up to it), so two writes within one file-system clock tick still differ for a poller
/// that compares times.
pub fn writeAtomic(a: Allocator, io: Io, path: []const u8, bytes: []const u8, floor: *i96) !void {
    const cwd = Io.Dir.cwd();
    const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
    defer a.free(tmp);
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = bytes });
    errdefer cwd.deleteFile(io, tmp) catch {};
    const file = try cwd.openFile(io, tmp, .{ .mode = .write_only });
    defer file.close(io);
    const now = Io.Timestamp.now(io, .real).nanoseconds;
    const at = @max(now, floor.* + 2_000_000);
    floor.* = at;
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = at } } });
    try cwd.rename(tmp, cwd, path, io);
}

/// One undoable edit: the file's text before and after, and where it was made.
pub const Entry = struct {
    path: []u8,
    doc: []u8,
    /// The edited node's source path.
    node: []u8,
    label: []u8,
    before: []u8,
    after: []u8,

    fn deinit(en: Entry, a: Allocator) void {
        a.free(en.path);
        a.free(en.doc);
        a.free(en.node);
        a.free(en.label);
        a.free(en.before);
        a.free(en.after);
    }
};

pub const History = struct {
    a: Allocator,
    list: std.ArrayList(Entry) = .empty,
    /// `list[0..applied]` is done; the rest can be redone.
    applied: usize = 0,

    pub fn deinit(h: *History) void {
        h.clear();
        h.list.deinit(h.a);
    }

    pub fn clear(h: *History) void {
        for (h.list.items) |en| en.deinit(h.a);
        h.list.clearRetainingCapacity();
        h.applied = 0;
    }

    /// Records a new edit; a redo branch is cut off, the oldest step goes past `max_history`.
    pub fn push(h: *History, path: []const u8, doc: []const u8, node: []const u8, label: []const u8, before: []const u8, after: []const u8) !void {
        const en: Entry = .{
            .path = try h.a.dupe(u8, path),
            .doc = try h.a.dupe(u8, doc),
            .node = try h.a.dupe(u8, node),
            .label = try h.a.dupe(u8, label),
            .before = try h.a.dupe(u8, before),
            .after = try h.a.dupe(u8, after),
        };
        errdefer en.deinit(h.a);
        while (h.list.items.len > h.applied) h.list.pop().?.deinit(h.a);
        try h.list.append(h.a, en);
        if (h.list.items.len > max_history) h.list.orderedRemove(0).deinit(h.a);
        h.applied = h.list.items.len;
    }

    /// Forgets the steps of one file (it changed on disk); returns how many.
    pub fn dropPath(h: *History, path: []const u8) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < h.list.items.len) {
            if (std.mem.eql(u8, h.list.items[i].path, path)) {
                h.list.orderedRemove(i).deinit(h.a);
                if (i < h.applied) h.applied -= 1;
                removed += 1;
            } else i += 1;
        }
        return removed;
    }

    pub fn undoEntry(h: *const History) ?*const Entry {
        return if (h.applied > 0) &h.list.items[h.applied - 1] else null;
    }

    pub fn redoEntry(h: *const History) ?*const Entry {
        return if (h.applied < h.list.items.len) &h.list.items[h.applied] else null;
    }
};

/// The names of an enum's fields, in declaration order.
pub fn enumNames(comptime E: type) []const []const u8 {
    const names = comptime std.meta.fieldNames(E);
    comptime var out: [names.len][]const u8 = undefined;
    inline for (names, 0..) |n, i| out[i] = n;
    const final = out;
    return &final;
}

pub fn enumIndex(comptime E: type, v: E) u32 {
    inline for (comptime std.meta.fieldNames(E), 0..) |n, i| if (@field(E, n) == v) return @intCast(i);
    return 0;
}

pub fn enumAt(comptime E: type, index: u32) ?E {
    inline for (comptime std.meta.fieldNames(E), 0..) |n, i| if (i == index) return @field(E, n);
    return null;
}

/// "#RRGGBB", or "#RRGGBBAA" when the alpha is not opaque.
pub fn formatColor(buf: []u8, c: [4]u8) []const u8 {
    return (if (c[3] == 255)
        std.fmt.bufPrint(buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ c[0], c[1], c[2] })
    else
        std.fmt.bufPrint(buf, "#{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ c[0], c[1], c[2], c[3] })) catch "#FFFFFF";
}

/// "#RRGGBB" or "#RRGGBBAA", the `#` optional.
pub fn parseHex(text: []const u8) ?[4]u8 {
    var s = std.mem.trim(u8, text, " ");
    if (s.len != 0 and s[0] == '#') s = s[1..];
    if (s.len != 6 and s.len != 8) return null;
    var c: [4]u8 = .{ 0, 0, 0, 255 };
    var i: usize = 0;
    while (i * 2 < s.len) : (i += 1) c[i] = std.fmt.parseInt(u8, s[i * 2 ..][0..2], 16) catch return null;
    return c;
}

/// What a refused edit tells the user.
pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.Unmappable => "this node has no source field for it",
        error.CoupledAxis => "a state of this document patches the other offset axis",
        error.InvalidValue => "the value is not valid for it",
        error.Required => "the source requires it",
        error.NodeNotFound => "the node was not found in the file (changed on disk?)",
        error.NotARecord => "a field on the way is not a record",
        error.ParseZon => "the edit would leave a file that does not parse",
        error.BakeRejected => "the bake rejects the new value",
        error.NoDocumentFile => "no file holds this document",
        else => @errorName(err),
    };
}
