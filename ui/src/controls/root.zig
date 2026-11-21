//! Controls for GabKit UI that are built on the runtime and the text API. Only text input exists here; other
//! controls stay in the games.

pub const edit = @import("edit.zig");
pub const unicode = @import("unicode.zig");
pub const text_input = @import("text_input.zig");
pub const Editor = edit.Editor;
pub const TextInput = text_input.TextInput;

test {
    _ = @import("edit.zig");
    _ = @import("unicode.zig");
    _ = @import("text_input.zig");
}
