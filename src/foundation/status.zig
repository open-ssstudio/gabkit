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

pub fn fromError(err: anyerror) Status {
    return switch (err) {
        error.InvalidArgument => .invalid_argument,
        error.NotFound, error.FileNotFound => .not_found,
        error.OutOfMemory => .out_of_memory,
        error.StaleHandle => .stale_handle,
        error.CapacityExceeded, error.NoSpaceLeft => .capacity_exceeded,
        error.CorruptData, error.EndOfStream => .corrupt_data,
        error.VersionMismatch => .version_mismatch,
        error.SchemaMismatch => .schema_mismatch,
        error.IoError, error.AccessDenied => .io_error,
        error.Pending => .pending,
        error.Canceled => .canceled,
        error.Unsupported => .unsupported,
        error.AlreadyExists, error.PathAlreadyExists => .already_exists,
        else => .internal,
    };
}

test fromError {
    try std.testing.expectEqual(Status.not_found, fromError(error.NotFound));
    try std.testing.expectEqual(Status.internal, fromError(error.Whatever));
    try std.testing.expectEqual(@as(i32, 0), @intFromEnum(Status.ok));
}
