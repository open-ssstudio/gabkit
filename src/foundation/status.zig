//! Status codes: the only error representation that crosses the C ABI. Inside Zig, use error unions and map
//! with `fromError` at the boundary.

const std = @import("std");

pub const Status = enum(i32) {
    ok = 0,
    invalid_argument = 1,
    not_found = 2,
    out_of_memory = 3,
    stale_handle = 4,
    capacity_exceeded = 5,
    corrupt_data = 6,
    version_mismatch = 7,
    schema_mismatch = 8,
    io_error = 9,
    pending = 10,
    canceled = 11,
    unsupported = 12,
    already_exists = 13,
    internal = 99,
    _,

    pub fn isOk(s: Status) bool {
        return s == .ok;
    }
};

/// Error names GabKit modules use for expected failures. Modules may define narrower error sets; any error whose
/// name matches one below maps to the same status.
pub const Error = error{
    InvalidArgument,
    NotFound,
    OutOfMemory,
    StaleHandle,
    CapacityExceeded,
    CorruptData,
    VersionMismatch,
    SchemaMismatch,
    IoError,
    Pending,
    Canceled,
    Unsupported,
    AlreadyExists,
};

/// The status of one error name, or null when the name has none. GabKit's own names come first; the std names
/// are the ones file and stream code raises that map onto the same statuses.
fn statusOfName(comptime name: []const u8) ?Status {
    const table = .{
        .{ "InvalidArgument", Status.invalid_argument },
        .{ "NotFound", Status.not_found },
        .{ "FileNotFound", Status.not_found },
        .{ "OutOfMemory", Status.out_of_memory },
        .{ "StaleHandle", Status.stale_handle },
        .{ "CapacityExceeded", Status.capacity_exceeded },
        .{ "NoSpaceLeft", Status.capacity_exceeded },
        .{ "CorruptData", Status.corrupt_data },
        .{ "EndOfStream", Status.corrupt_data },
        .{ "VersionMismatch", Status.version_mismatch },
        .{ "SchemaMismatch", Status.schema_mismatch },
        .{ "IoError", Status.io_error },
        .{ "AccessDenied", Status.io_error },
        .{ "Pending", Status.pending },
        .{ "Canceled", Status.canceled },
        .{ "Unsupported", Status.unsupported },
        .{ "AlreadyExists", Status.already_exists },
        .{ "PathAlreadyExists", Status.already_exists },
    };
    inline for (table) |row| if (comptime std.mem.eql(u8, name, row[0])) return row[1];
    return null;
}

/// Maps an error value to its status. The error set is read at compile time and every name in it must have a
/// status: an unmapped name, or `anyerror`, is a compile error. Narrow the set (or translate, as
/// `gk_io.files.translate` does) before crossing the boundary.
pub fn fromError(err: anytype) Status {
    const E = @TypeOf(err);
    if (@typeInfo(E) != .error_set) @compileError("fromError takes an error value, found " ++ @typeName(E));
    const names = comptime @typeInfo(E).error_set.error_names orelse
        @compileError("fromError needs a known error set, not anyerror: translate the error first");
    inline for (names) |n| {
        if (comptime statusOfName(n) == null)
            @compileError("fromError: error." ++ n ++ " has no status; use a name from gk_foundation.Error or translate it first");
    }
    inline for (names) |n| {
        if (err == @field(E, n)) return comptime statusOfName(n).?;
    }
    unreachable;
}

test fromError {
    try std.testing.expectEqual(Status.not_found, fromError(error.NotFound));
    const Set = error{ CorruptData, VersionMismatch, EndOfStream };
    try std.testing.expectEqual(Status.corrupt_data, fromError(@as(Set, error.CorruptData)));
    try std.testing.expectEqual(Status.corrupt_data, fromError(@as(Set, error.EndOfStream)));
    try std.testing.expectEqual(Status.version_mismatch, fromError(@as(Set, error.VersionMismatch)));
    try std.testing.expectEqual(@as(i32, 0), @intFromEnum(Status.ok));
}

test "every Error name has a status" {
    inline for (@typeInfo(Error).error_set.error_names.?) |n| try std.testing.expect(statusOfName(n) != null);
}
