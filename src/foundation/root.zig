//! gk_foundation: status codes, error detail, bit and integer helpers. No dependencies.

pub const status = @import("status.zig");
pub const Status = status.Status;
pub const Error = status.Error;
pub const fromError = status.fromError;
pub const ErrorDetail = @import("detail.zig").ErrorDetail;
pub const bits = @import("bits.zig");
pub const math = @import("math.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
