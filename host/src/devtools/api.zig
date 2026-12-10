//! Development tools for games using the SDL host.
const host = @import("gk_host");
pub const Dev = host.devtools.Dev;
pub const Options = host.devtools.Options;
pub const enabled = host.devtools.enabled;
pub const tune = host.tune;
pub const console = host.console;
pub const logs = host.devtools.logs;
pub const BuildState = host.devtools.BuildState;
/// The rows of a game window: `text`, `value` and `button` (see `Dev.window`).
pub const Rows = host.devtools.Rows;
/// The options of a game window: its title, how many rows it holds and its first width (see `Dev.window`).
pub const WindowOptions = host.devtools.WindowOptions;
/// The drag range of a number row, for `Rows.valueIn`.
pub const Range = host.devtools.game_window.Range;
/// A key that shows and hides the dev tools (see `Options.toggle_keys`).
pub const ToggleKey = host.devtools.ToggleKey;
/// The touch gesture that shows and hides the dev tools (see `Options.touch_open`).
pub const TouchGesture = host.devtools.TouchGesture;
/// When the dev UI takes its touch layout (see `Options.touch_ui`).
pub const TouchUi = host.devtools.TouchUi;
