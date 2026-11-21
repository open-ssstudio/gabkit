//! Non-blocking loopback sockets for live control: the C shim in net.c, compiled only when the host has the
//! `agent_control` option. Without it every call here is dead code, so no C symbol is referenced.
const enabled = @import("host_options").agent_control;

pub const Handle = i64;
pub const invalid: Handle = -1;

extern fn gk_net_listen(port: u16, bound: *u16) Handle;
extern fn gk_net_accept(listener: Handle) Handle;
extern fn gk_net_recv(sock: Handle, buf: [*]u8, len: usize) i64;
extern fn gk_net_send(sock: Handle, buf: [*]const u8, len: usize) i64;
extern fn gk_net_close(sock: Handle) void;
extern fn gk_net_shutdown() void;
extern fn gk_net_pid() u32;
extern fn gk_net_write_private(path: [*:0]const u8, data: [*]const u8, len: usize) c_int;

/// Listens on 127.0.0.1; port 0 picks a free one. Returns the socket and the port.
pub fn listen(port: u16) error{Listen}!struct { Handle, u16 } {
    if (!enabled) return error.Listen;
    var bound: u16 = 0;
    const h = gk_net_listen(port, &bound);
    return if (h < 0) error.Listen else .{ h, bound };
}

/// A waiting connection, or null.
pub fn accept(listener: Handle) ?Handle {
    if (!enabled) return null;
    const h = gk_net_accept(listener);
    return if (h < 0) null else h;
}

/// Bytes read; 0 when nothing is waiting; `error.Eof` when the peer shut down its sending side (it may still read);
/// `error.Closed` when the socket failed.
pub fn recv(sock: Handle, buf: []u8) error{ Closed, Eof }!usize {
    if (!enabled) return error.Closed;
    const n = gk_net_recv(sock, buf.ptr, buf.len);
    return if (n == -2) error.Eof else if (n < 0) error.Closed else @intCast(n);
}

/// Bytes sent, possibly 0; `error.Closed` when the socket failed.
pub fn send(sock: Handle, bytes: []const u8) error{Closed}!usize {
    if (!enabled) return error.Closed;
    const n = gk_net_send(sock, bytes.ptr, bytes.len);
    return if (n < 0) error.Closed else @intCast(n);
}

pub fn close(sock: Handle) void {
    if (!enabled) return;
    gk_net_close(sock);
}

/// After the last socket is closed; undoes what `listen` set up on Windows.
pub fn shutdown() void {
    if (!enabled) return;
    gk_net_shutdown();
}

pub fn pid() u32 {
    if (!enabled) return 0;
    return gk_net_pid();
}

pub fn writePrivate(path: [:0]const u8, bytes: []const u8) bool {
    if (!enabled) return false;
    return gk_net_write_private(path.ptr, bytes.ptr, bytes.len) == 0;
}
