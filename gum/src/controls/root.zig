//! Gum Forms controls over the tree: see ui.zig.

pub const ui = @import("ui.zig");
pub const scroll = @import("scroll.zig");
pub const ui_test = @import("ui_test.zig");

pub const Ui = ui.Ui;
pub const Event = ui.Event;
pub const EventKind = ui.EventKind;
pub const Kind = ui.Kind;
pub const Config = ui.Config;
pub const Device = ui.Device;

test {
    @import("std").testing.refAllDecls(@This());
}
