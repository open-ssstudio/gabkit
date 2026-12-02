//! gk_touch: touch controls as logic (docs/touch.md). A `Pad` turns `Event.finger` into stick values and button edges
//! each tick; the game draws from `Pad.visual`. Pure: no host import, no allocation, no clock.

const layout = @import("layout.zig");
const pad = @import("pad.zig");

pub const Anchor = layout.Anchor;
pub const Pos = layout.Pos;
pub const Placed = layout.Placed;
pub const Rect = layout.Rect;
pub const Viewport = layout.Viewport;
pub const StickDef = layout.StickDef;
pub const ButtonDef = layout.ButtonDef;
pub const ButtonKind = layout.ButtonKind;
pub const Fire = layout.Fire;
pub const Layout = layout.Layout;

pub const Pad = pad.Pad;
pub const OwnerKind = pad.OwnerKind;
pub const Owner = pad.Owner;
pub const StickSample = pad.StickSample;
pub const ButtonSample = pad.ButtonSample;
pub const StickVisual = pad.StickVisual;
pub const ButtonVisual = pad.ButtonVisual;
pub const max_flick_ticks = pad.max_flick_ticks;
pub const max_runtime_exclusions = pad.max_runtime_exclusions;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("pad_test.zig");
}
