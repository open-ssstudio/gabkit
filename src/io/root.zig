//! gk_io: the runtime's std.Io, I/O tickets, atomic file writes. The sim never imports this.

pub const files = @import("files.zig");
pub const Runtime = @import("Runtime.zig");
pub const Ticket = Runtime.Ticket;
pub const Poll = Runtime.Poll;
pub const Env = Runtime.Env;
pub const Error = files.Error;

test {
    @import("std").testing.refAllDecls(@This());
}
