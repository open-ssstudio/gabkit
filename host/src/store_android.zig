//! Play Billing backend of store.zig: HostCommands become calls on the GkBilling glue class (host/android/glue/billing)
//! and its queued records come back through `poll`. See jni.zig for the threading rules.

const std = @import("std");
const gk_store = @import("gk_store");
const jni = @import("jni.zig");
const methods = @import("glue_methods.zig");
const store = @import("store.zig");

pub const Backend = struct {
    pub fn start(_: *Backend, products: []const gk_store.Product) !void {
        var buf: [2048]u8 = undefined;
        const spec = try store.productSpec(&buf, products);
        try jni.callVoid(methods.billing.start, .{spec});
        try jni.callVoid(methods.billing.query_products, .{});
    }

    pub fn queryProducts(_: *Backend) !void {
        try jni.callVoid(methods.billing.query_products, .{});
    }

    pub fn submit(_: *Backend, cmd: gk_store.HostCommand) !void {
        switch (cmd) {
            .launch_purchase => |p| try jni.callVoid(methods.billing.launch, .{ p.product_id.slice(), p.account_token.slice() }),
            .finish => |f| try jni.callVoid(methods.billing.finish, .{ f.transaction_id.slice(), @as(i32, @intFromEnum(f.mode)) }),
            .query_unfinished => try jni.callVoid(methods.billing.query_unfinished, .{}),
            .restore_purchases => try jni.callVoid(methods.billing.restore, .{}),
        }
    }

    pub fn onForeground(_: *Backend) !void {
        try jni.callVoid(methods.billing.on_foreground, .{});
    }

    pub fn poll(_: *Backend, out: []u8) !?[]u8 {
        return jni.callBytes(methods.billing.poll, .{}, out);
    }
};
