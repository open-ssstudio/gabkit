//! File helpers over `std.Io`. Every path is relative to a root `Dir` and may not escape it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const Error = error{
    NotFound,
    AlreadyExists,
    InvalidArgument,
    CapacityExceeded,
    Canceled,
    OutOfMemory,
    IoError,
    /// Not produced by file helpers themselves; job runners (e.g. the save store) use it and it survives `translate`.
    CorruptData,
    VersionMismatch,
    /// Another operation on the same resource is in flight.
    Pending,
};

/// Maps any std.Io / filesystem error onto GabKit's names (which `gk_foundation.fromError` understands).
pub fn translate(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.FileNotFound, error.NotFound => error.NotFound,
        error.PathAlreadyExists, error.AlreadyExists => error.AlreadyExists,
        error.StreamTooLong, error.NoSpaceLeft, error.FileTooBig, error.CapacityExceeded => error.CapacityExceeded,
        error.Pending => error.Pending,
        error.CorruptData => error.CorruptData,
        error.VersionMismatch => error.VersionMismatch,
        error.InvalidArgument, error.NameTooLong, error.BadPathName, error.InvalidUtf8 => error.InvalidArgument,
        else => error.IoError,
    };
}

pub const default_read_limit: Io.Limit = .limited(256 * 1024 * 1024);

/// Relative, non-empty (unless `allow_empty`), no `..` components, no backslashes or colons (Windows separators,
/// drive letters and alternate data streams).
pub fn checkPath(path: []const u8, allow_empty: bool) Error!void {
    if (path.len == 0) return if (allow_empty) {} else error.InvalidArgument;
    if (path[0] == '/') return error.InvalidArgument;
    if (std.mem.indexOfAny(u8, path, "\\:") != null) return error.InvalidArgument;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return error.InvalidArgument;
}

pub fn readFile(dir: Dir, io: Io, gpa: Allocator, path: []const u8, limit: Io.Limit) Error![]u8 {
    try checkPath(path, false);
    return dir.readFileAlloc(io, path, gpa, limit) catch |e| translate(e);
}

/// Writes a uniquely named `<path>.<random>.tmp`, syncs it, renames it over `path`, then syncs the parent
/// directory (where the platform supports it), so a reported success survives power loss. The random suffix keeps
/// concurrent writers to one path from sharing a tmp file; the last rename wins with a complete file. A crash can
/// leave an orphan `*.tmp`, which `list` hides and `readFile` never touches. Missing parent directories are created.
pub fn writeAtomic(dir: Dir, io: Io, gpa: Allocator, path: []const u8, data: []const u8) Error!void {
    try checkPath(path, false);
    const parent = Dir.path.dirname(path);
    if (parent) |p| dir.createDirPath(io, p) catch |e| return translate(e);
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const tmp = std.fmt.allocPrint(gpa, "{s}.{x}.tmp", .{ path, rnd }) catch return error.OutOfMemory;
    defer gpa.free(tmp);
    writeTmpThenRename(dir, io, tmp, path, data) catch |e| {
        dir.deleteFile(io, tmp) catch {};
        return translate(e);
    };
    syncDir(dir, io, parent orelse ".") catch |e| return translate(e);
}

fn writeTmpThenRename(dir: Dir, io: Io, tmp: []const u8, path: []const u8, data: []const u8) !void {
    var file = try dir.createFile(io, tmp, .{});
    {
        defer file.close(io);
        try file.writeStreamingAll(io, data);
        try file.sync(io);
    }
    try dir.rename(tmp, dir, path, io);
}

/// Best effort: only cancellation is reported, since not every filesystem allows fsync on a directory.
fn syncDir(dir: Dir, io: Io, sub_path: []const u8) Io.Cancelable!void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    var d = dir.openDir(io, sub_path, .{ .iterate = true }) catch |e| return if (e == error.Canceled) error.Canceled else {};
    defer d.close(io);
    const as_file: Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
    as_file.sync(io) catch |e| return if (e == error.Canceled) error.Canceled else {};
}

/// Replaces an existing `to`.
pub fn rename(dir: Dir, io: Io, from: []const u8, to: []const u8) Error!void {
    try checkPath(from, false);
    try checkPath(to, false);
    dir.rename(from, dir, to, io) catch |e| return translate(e);
}

pub fn delete(dir: Dir, io: Io, path: []const u8) Error!void {
    try checkPath(path, false);
    dir.deleteFile(io, path) catch |e| return translate(e);
}

pub fn exists(dir: Dir, io: Io, path: []const u8) bool {
    checkPath(path, false) catch return false;
    dir.access(io, path, .{}) catch return false;
    return true;
}

pub const Entry = struct {
    name: []u8,
    kind: Io.File.Kind,
};

pub const Listing = struct {
    entries: []Entry,
    gpa: Allocator,

    pub fn deinit(l: *Listing) void {
        for (l.entries) |e| l.gpa.free(e.name);
        l.gpa.free(l.entries);
        l.* = undefined;
    }
};

/// Entries of `path` ("" or "." = the root), sorted by name so iteration order is deterministic. Orphaned
/// `*.tmp` files from an interrupted atomic write are skipped.
pub fn list(dir: Dir, io: Io, gpa: Allocator, path: []const u8) Error!Listing {
    try checkPath(path, true);
    var sub = dir.openDir(io, if (path.len == 0) "." else path, .{ .iterate = true }) catch |e| return translate(e);
    defer sub.close(io);

    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.name);
        out.deinit(gpa);
    }
    var it = sub.iterate();
    while (it.next(io) catch |e| return translate(e)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tmp")) continue;
        const name = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(name);
        try out.append(gpa, .{ .name = name, .kind = entry.kind });
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return .{ .entries = try out.toOwnedSlice(gpa), .gpa = gpa };
}
