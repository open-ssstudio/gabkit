//! Controls for GabKit UI that are built on the runtime and the text API: `Controls` (button, toggle, check box, radio
//! button, tab group, scroll view, draggable, keyboard focus) and `TextInput` (single-line or multi-line, scrolling to the
//! caret) with its `Editor`.

pub const edit = @import("edit.zig");
pub const unicode = @import("unicode.zig");
pub const text_input = @import("text_input.zig");
pub const scroll = @import("scroll.zig");
pub const controls = @import("controls.zig");
pub const widgets = @import("widgets.zig");
pub const lists = @import("list.zig");
pub const tree = @import("tree.zig");
pub const props = @import("props.zig");
pub const menus = @import("menus.zig");
pub const panels = @import("panels.zig");
pub const window = @import("window.zig");
pub const color = @import("color.zig");
pub const tooltips = @import("tooltips.zig");
/// The time ruler, track list and key rows of a timeline dock, for tools that edit clips.
pub const timeline = @import("timeline.zig");
pub const Editor = edit.Editor;
pub const TextInput = text_input.TextInput;
pub const Controls = controls.Controls;
pub const Key = text_input.Key;
pub const Mods = text_input.Mods;

test {
    _ = @import("edit.zig");
    _ = @import("unicode.zig");
    _ = @import("text_input.zig");
    _ = @import("scroll.zig");
    _ = @import("controls.zig");
    _ = @import("widgets.zig");
    _ = @import("list.zig");
    _ = @import("tree.zig");
    _ = @import("props.zig");
    _ = @import("menus.zig");
    _ = @import("panels.zig");
    _ = @import("window.zig");
    _ = @import("color.zig");
    _ = @import("tooltips.zig");
    _ = @import("timeline_test.zig");
}
