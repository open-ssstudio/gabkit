//! MAX backend of ads.zig: calls on the GkAds glue class (host/android/glue/ads), records back through `poll`.

const jni = @import("jni.zig");
const methods = @import("glue_methods.zig");
const Format = @import("glue_wire.zig").AdFormat;

pub const Backend = struct {
    pub fn init(_: *Backend, config: []const u8) !void {
        try jni.callVoid(methods.ads.init, .{config});
    }

    pub fn load(_: *Backend, format: Format) !void {
        try jni.callVoid(methods.ads.load, .{@tagName(format)});
    }

    pub fn show(_: *Backend, format: Format, placement: []const u8, custom_data: []const u8) !void {
        try jni.callVoid(methods.ads.show, .{ @tagName(format), placement, custom_data });
    }

    pub fn showPrivacyOptions(_: *Backend) !void {
        try jni.callVoid(methods.ads.show_privacy_options, .{});
    }

    pub fn showDebugger(_: *Backend) !void {
        try jni.callVoid(methods.ads.show_debugger, .{});
    }

    pub fn setUserId(_: *Backend, user_id: []const u8) !void {
        try jni.callVoid(methods.ads.set_user_id, .{user_id});
    }

    pub fn poll(_: *Backend, out: []u8) !?[]u8 {
        return jni.callBytes(methods.ads.poll, .{}, out);
    }
};
