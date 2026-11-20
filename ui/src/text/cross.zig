const std = @import("std");
const builtin = @import("builtin");
const text = @import("gk_ui_text");

// These entry points force mobile code generation through the Zig module and its provider.
export fn gk_ui_text_cross_vtable() *const text.api.Engine.VTable {
    return &text.Engine.vtable;
}

export fn gk_ui_text_cross_init(out: *text.Engine, allocator: *const std.mem.Allocator, io: *const std.Io) bool {
    out.* = text.Engine.init(allocator.*, io.*, .{}) catch return false;
    return true;
}

export fn gk_ui_text_cross_deinit(engine: *text.Engine) void {
    engine.deinit();
}

export fn gk_ui_text_cross_reserve(engine: *text.Engine, cap: *const text.Engine.TextCapacity) bool {
    engine.reserveText(cap.*) catch return false;
    return true;
}

export fn gk_ui_text_cross_android_fonts(out: *text.SystemFonts, allocator: *const std.mem.Allocator, io: *const std.Io) bool {
    if (!builtin.abi.isAndroid()) return false;
    out.* = text.SystemFonts.android(allocator.*, io.*) catch return false;
    return true;
}
