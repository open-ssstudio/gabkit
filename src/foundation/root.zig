//! gk_foundation: status codes, error detail, bit and integer helpers, the plain-data walk. No dependencies.

pub const status = @import("status.zig");
pub const Status = status.Status;
pub const Error = status.Error;
pub const fromError = status.fromError;
pub const ErrorDetail = @import("detail.zig").ErrorDetail;
pub const bits = @import("bits.zig");
pub const math = @import("math.zig");
pub const plain = @import("plain.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
