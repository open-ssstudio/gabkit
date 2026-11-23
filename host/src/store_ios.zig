//! StoreKit 2 backend of store.zig: HostCommands become calls into the Swift glue (host/ios/GkStore.swift, C
//! declarations in host/ios/gabkit_glue.h) and its queued records come back through `poll`.
//! unverified: iOS compile. No iOS SDK on the build machine; this file only builds for an iOS target.

const std = @import("std");
const gk_store = @import("gk_store");
const store = @import("store.zig");

const c = struct {
    extern fn gk_store_start(spec: [*:0]const u8) void;
    extern fn gk_store_query_products() void;
    extern fn gk_store_launch(product_id: [*:0]const u8, account_token: [*:0]const u8) void;
    extern fn gk_store_finish(transaction_id: [*:0]const u8, mode: i32) void;
    extern fn gk_store_query_unfinished() void;
    extern fn gk_store_restore() void;
    /// Copies the next record into `out`; returns its length, 0 when none, -1 when `cap` is too small (record dropped).
    extern fn gk_store_poll(out: [*]u8, cap: usize) i64;
};

pub const Backend = struct {
    pub fn start(_: *Backend, products: []const gk_store.Product) !void {
        var buf: [2048]u8 = undefined;
        const spec = try store.productSpec(buf[0 .. buf.len - 1], products);
        buf[spec.len] = 0;
        c.gk_store_start(@ptrCast(&buf));
        c.gk_store_query_products();
    }

    pub fn queryProducts(_: *Backend) !void {
        c.gk_store_query_products();
    }

    pub fn submit(_: *Backend, cmd: gk_store.HostCommand) !void {
        switch (cmd) {
            .launch_purchase => |p| {
                var id: [gk_store.types.max_product_id + 1]u8 = undefined;
                var token: [65]u8 = undefined;
                c.gk_store_launch(try z(&id, p.product_id.slice()), try z(&token, p.account_token.slice()));
            },
            .finish => |f| {
                var id: [gk_store.types.max_transaction_id + 1]u8 = undefined;
                c.gk_store_finish(try z(&id, f.transaction_id.slice()), @intFromEnum(f.mode));
            },
            .query_unfinished => c.gk_store_query_unfinished(),
            .restore_purchases => c.gk_store_restore(),
        }
    }

    pub fn poll(_: *Backend, out: []u8) !?[]u8 {
        const n = c.gk_store_poll(out.ptr, out.len);
        if (n == 0) return null;
        if (n < 0) return error.BufferTooSmall;
        return out[0..@intCast(n)];
    }
};

fn z(buf: []u8, s: []const u8) ![*:0]const u8 {
    if (s.len >= buf.len) return error.NoSpaceLeft;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}
