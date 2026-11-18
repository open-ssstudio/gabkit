//! gk_sequencing: SoA columns, recording, clip scheduling, speed-up governor. Format: docs/formats/recording.md.

pub const columnar = @import("columnar.zig");
pub const recording = @import("recording.zig");
pub const clip = @import("clip.zig");
pub const governor = @import("governor.zig");

pub const Columns = columnar.Columns;
pub const Window = columnar.Window;
pub const Recording = recording.Recording;
pub const ClipScheduler = clip.ClipScheduler;
pub const Beat = clip.Beat;
pub const Clip = clip.Clip;
pub const SpeedUpGovernor = governor.SpeedUpGovernor;

test {
    @import("std").testing.refAllDecls(@This());
}
