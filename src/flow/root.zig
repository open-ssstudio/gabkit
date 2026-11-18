//! gk_flow: tick-driven state machines, stage-event selection, badges, time scale.

pub const badges = @import("badges.zig");
pub const Badges = badges.Badges;
pub const stage_event = @import("stage_event.zig");
pub const hsm = @import("hsm.zig");

pub const time_scale = @import("time_scale.zig");
pub const TimeScale = time_scale;

test {
    @import("std").testing.refAllDecls(@This());
}
