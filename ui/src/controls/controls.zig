//! Controls for GabKit UI over a `Screen`: button, toggle, check box, radio button (grouped), tab group, scroll view,
//! text input focus and a generic draggable. Built on node `Id`s. The host feeds
//! pointer, hover, wheel and key input and `step(dt)`; the controls write the visual states into the tree and queue
//! `Event`s that the caller drains with `poll`. Nothing calls back into host code.
//!
//! Binding is by the behavior names baked on a document (`.behaviors = .{ "button" }`, found on the node's document or
//! any base) or explicit `bind(id, kind)`. Two spellings select the same kinds; the one a document uses decides the
//! state names (`bind` tries the native names, then the Gum ones):
//!
//! | kind          | native behavior / category | Gum behavior / category                      |
//! |---------------|----------------------------|----------------------------------------------|
//! | button        | `button`                   | `ButtonBehavior` / `ButtonCategory`          |
//! | toggle        | `toggle`                   | `ToggleBehavior` / `ToggleCategory`          |
//! | check box     | `check_box`                | `CheckBoxBehavior` / `CheckBoxCategory`      |
//! | radio button  | `radio_button`             | `RadioButtonBehavior` / `RadioButtonCategory`|
//! | tab group     | `tab_group`                | a `TabCategory` category, no behavior        |
//! | scroll view   | `scroll_view`              | `ScrollViewerBehavior`                       |
//! | text input    | `text_input`               | `TextBoxBehavior`, `PasswordBoxBehavior`     |
//! | draggable     | `draggable`                | none                                         |
//! | slider        | `slider`                   | `SliderBehavior` / `SliderCategory`          |
//! | number field  | `number_field`             | none                                         |
//! | list view     | `list_view`                | none                                         |
//! | dropdown      | `dropdown`                 | none                                         |
//! | tree view     | `tree_view`                | none                                         |
//! | property grid | `property_grid`            | none                                         |
//! | menu bar      | `menu_bar`                 | none                                         |
//! | splitter      | `splitter`                 | none                                         |
//! | colour picker | `color_picker`             | none                                         |
//!
//! States: native `enabled`, `highlighted`, `pushed`, `disabled`, `focused`; Gum `Enabled`, `Highlighted`, `Pushed`,
//! `Disabled`, `Focused`. Checked kinds append `_on`, `_off` or `_indeterminate` (`pushed_on`) or `On`, `Off`,
//! `Indeterminate` (`PushedOn`); a toggle has no indeterminate state and shows `off`. A missing category or state is
//! ignored, as Gum does; a missing `focused` state falls back to the hovered or enabled one. A tab group's category
//! holds `tab1`..`tabN` (Gum `Tab1`..`TabN`) and its tab buttons are nodes named `tab1`.. or `Tab1`.. below it; they
//! are bound as buttons. A scroll view needs a node named `Clip` (Gum `ClipContainerInstance`) holding one named
//! `Inner` (`InnerPanelInstance`); the inner panel is moved with `setPositionOffset`, so scrolling never relayouts.
//!
//! The U4d widgets (`widgets.zig` holds the logic):
//! * Slider: nodes `Track` and `Thumb` (Gum `TrackInstance`, `ThumbInstance`, whose thumb button hands its press to the
//!   slider) anywhere below it; the thumb's layout place is the track's start edge and `setPositionOffset` moves it, so
//!   a drag never relayouts. A press on the track jumps, a press on the thumb grabs it, a drag follows the pointer (no
//!   slop), a tall track is vertical (or `setOrientation`) and grows upwards. `setRange`, `setValue`, `value`. Events
//!   `value_changed` (live) and `value_committed` (release when the value changed, or one key or wheel step). Arrow
//!   keys, Home, End, PageUp and PageDown (ten steps) step it when focused, and so does the wheel over it, but only while it is
//!   focused (otherwise the wheel scrolls the scroll view around it). States as a button
//!   (category `slider`, Gum `SliderCategory` with `Enabled`, `Focused`, `Highlighted`, `HighlightedFocused`).
//! * Number field: a text node `Value` (or the field itself); a horizontal drag scrubs (`setScrub` px per step, Shift ten
//!   times slower through `setPointerMods`), Up and Down step, the wheel over a focused field too, the text is the value
//!   with `setDecimals` digits. A click without a drag (or Enter) raises `edit_request`: the game swaps in a `TextInput`.
//!   Same events and states (category `number_field`).
//! * List view: a scroll view (`Clip`, free-layout `Inner`) that recycles a pool of row items (`list.zig`). `setRows(list,
//!   "Row", .{})` (allocates) creates rows for the viewport (its laid-out `Clip`, or `.viewport`) plus two of margin each
//!   side, `setCount` or `setItems` give the data. Row k lives in pool slot k mod pool size and is placed with a position
//!   offset, so scrolling moves only the rows that left the window and allocates nothing.
//!   Row heights: a row component with a fixed height gives a fixed-height list. A row component sized `.fit` on the
//!   height axis (text wrapping at the list width) gives a dynamic list: every item has a known height or the estimate
//!   (`RowsOptions.estimate`, `setEstimatedRowHeight`), kept in a Fenwick tree so offset to item (`visibleRange`, the
//!   window) and item to offset (`itemOffset`, row placement, `scrollToIndex`) are O(log n), and a height change is
//!   O(log n). A row is measured when it is filled (its layout height is read, the store updated) and the first
//!   visible row, or the target of `scrollToIndex` until the user scrolls, keeps its place on screen while heights
//!   change, so content never jumps; `setRowHeight` gives an exact height for an item the game can measure cheaper. The
//!   pool is sized for rows as short as `RowsOptions.min_row_height` (default the height of the empty row; a hidden list has none, pass it): if more rows are visible
//!   the rest stay blank and `poolShort` counts them; the pool never grows while scrolling. `setCount` reallocates the
//!   store (keeping measured heights) and only grows or cuts at the end; `insertItems` and `removeItems` change the
//!   middle or the front (prepending older chat entries) and move the heights, selection and anchor with the items, so
//!   the screen stays put. A change of the list's width (resize, rotation) measures every height again, anchored.
//!   Scrolling and measuring never allocate once the text engine is warm (it caches
//!   the layouts of the first few hundred distinct rows). After changing items call `invalidateRows` (or `setCount`):
//!   the rows are filled and measured again, anchored. PageUp and PageDown move by the viewport's height.
//!   Fill rows by polling `pollRow` (after input, `step`, `setCount`; its null means the filled rows were measured) or
//!   `visibleRange` + `rowNode`; `setItems` fills a row's `Label` itself. Selection: single, or `setMultiSelect` (Ctrl and Shift clicks with
//!   `setPointerMods`, Shift+arrows); rows take the `list_row` states `normal`, `selected`, `highlighted` (hot row under
//!   the mouse). A press on a row selects it (`selected`, `index`) and activates it (`clicked`, `index`); Up, Down, Home,
//!   End, PageUp, PageDown and Enter work when focused and scroll the selection into view (`scrollToIndex`).
//! * Popups: any hidden node that is a direct child of the screen root, after everything else (`openPopup` and
//!   `setTooltipNode` return `InvalidValue` for any other parent). Last in the root, it paints and hits before
//!   everything: no second screen, no container to swallow input, and a host `hit_policy` still reaches it (only the
//!   root may search children outside its own rectangle). A popup with `dismiss_outside` is modal: input outside it is ignored, a press
//!   outside closes it and is swallowed (no click underneath), Tab stays inside, the focus moves in on open and back on
//!   close, Escape closes the top popup. `popup_closed` fires for each. Popups sit below their anchor (above it when
//!   there is no room) and stay on screen.
//! * Dropdown: a button node with a `Label`; `setDropdown(dd, popup, items)` links a popup holding a list view.
//!   Click, Enter, Space or Down opens it, a pick (click or Enter) closes it and raises `selected` with the index.
//! * Tooltip: `setTooltipNode` names the (hidden, overlay) node, `setTooltip(control, text)` gives a control its text
//!   (borrowed); after `Config.tooltip_delay` of mouse hover near the pointer, hidden by a press or leaving. Mouse only.
//! * A press focuses a slider, number field, list view or dropdown (as a text input), and focusing any control scrolls
//!   the scroll views around it the minimum that shows it.
//!
//! The U4e editor widgets (`tree.zig` and `props.zig` hold the logic; both are recycled lists, so `setRows`, `scrollTo`,
//! `visibleRange`, `rowNode` and the scroll rules above apply; `setCount`, `setItems` and `select` do not, the data
//! gives the count and the selection):
//! * Tree view: `setRows(tree, "TreeRow", .{})` (a FIXED row height) then `setNodes(tree, nodes)` with a flat pre-order
//!   array of `tree.Node` the caller owns (depth, `has_children`, `expanded`, `selected`, label, icon): the tree writes
//!   `expanded` and `selected` into it, so the flags travel with the nodes when the caller moves them, and the node index
//!   is the id in every event (`Event.index`; it changes with a move, so call `setNodes` again). A row component holds
//!   `Indent` (width `depth * Options.indent`), `Expander` (category `expander`, states `collapsed`, `expanded`, `leaf`;
//!   on the node, else on the row), an optional `Icon` (category `icon`, state `i<n>`, hidden for icon 0) and `Label`, and
//!   takes the `list_row` and `drop_target` (`none`, `drop_into`) states. Click the expander, or Left and Right, to fold
//!   (`toggled`, `checked` = expanded, `index` = node); `expandNode`, `revealNode` (expands ancestors, scrolls),
//!   `scrollToNode`; folding allocates nothing, whatever the subtree size. Selection: click, Ctrl click (toggle), Shift
//!   click (range from the anchor), Up, Down, Home, End, PageUp, PageDown with Shift ranges; `selected` (`index` = node,
//!   `checked`), `selectNode`, `activeNode`, `nextSelectedNode`, `selectedNodeCount`. A double click or Enter raises
//!   `activated`; F2, or a second click on the only selected row between 0.4 and 1.5 s after the first, raises
//!   `rename_request` (the host maps F2 to `Key.f2`; `step` advances the clocks). A drag of a row (`Options.reorder`,
//!   on for a mouse and off for touch by default: it replaces drag scrolling, and starts only on a row, not on an
//!   expander or blank space) selects it on press (a press on a selected row keeps the selection so all of it moves), shows a node `DropLine` (a hidden child of `Inner` or of the tree) between rows
//!   or the `drop_into` state on a row, scrolls the list near its top and bottom edges and raises `drop` on release:
//!   `index` = target node, `aux` = `tree.DropPos` (`before` and `after` are siblings, `into` a child), the sources are
//!   the selected nodes. A target below a selected node shows nothing and raises nothing (before or after a selected node
//!   itself is fine); `Node.no_drop_into` turns `into` into before or after; `after` means after the target's whole
//!   subtree, and in the bottom quarter of the last row of a subtree (or below the last row) the pointer's x picks which
//!   ancestor it is after. Collapsing a node deselects the hidden descendants and selects the node if there were any.
//!   The caller applies the move to its array and calls `setNodes`: `tree.planMove`, `permute` and `finishMove` (or
//!   `applyMove` for a plain node array) do it with gather semantics for any number of parallel arrays, allocation free. `treeRowNode`
//!   places a rename `TextInput`; `refreshNodes` shows changed labels.
//! * Property grid: `setRows(grid, "PropRow", .{})` (a FIXED row height) then `setProps(grid, props, popup)` with an
//!   array of `props.Prop` the caller owns (the grid writes `value`, `mixed` and `collapsed` back) and the hidden overlay
//!   node holding a `list_view` (with rows) that every enum row shares for its dropdown. `setRows` binds the controls of
//!   each pool row (`bindTree`), so the row component names its nodes: `Name`, `Expander` (sections), `Check`
//!   (`check_box`), `Num1` to `Num4` (`number_field`; one for int and float, two for vec2, three for vec3 and rotation, four for rect), `Drop`
//!   (`dropdown` with a `Label`), `Swatch` (`button` with a `Color` node whose tint shows the color), `Text`, `Pick` and
//!   `Reset` (`button`s); a row shows the nodes its kind needs and takes the states `list_row` (`normal`,
//!   `highlighted`) and `row_kind` (`section`, `prop`). The grid raises `prop_changed` (live) and `prop_committed` with
//!   `Event.index` = the property, `Event.prop` = the new `props.Value` and `Event.aux` = the edited field of a vector,
//!   rotation or rect (on a mixed property the other components are stale: apply only that one); every edit ends with
//!   `prop_committed`, also a scrub that came back to its start. The controls inside rows raise no events of their own. The caller applies the value and calls `setPropValue(index, value)` (which writes it into the array,
//!   shows it and raises nothing); `setPropMixed` shows `—`. A click on a string or number raises `edit_request`
//!   (`aux` = the field of a vector, rotation or rect; the caller swaps in a `TextInput` over `propRowNode`), a swatch
//!   `color_request`, a pick button `pick_request`, the reset button `reset` (shown while the value differs from
//!   `Prop.default`, or while `Prop.overridden`), a section header toggles (`toggled`). The tooltip of a property is its description. A node
//!   `Divider` bound as a `draggable` resizes the shared name column (`setNameWidth`, `nameWidth`).
//! * Both allocate in `setRows`, `setNodes` and `setProps` (and then only when the data outgrew the capacity of an earlier
//!   call); folding, selection, dragging, editing, scrolling, `poll` and `step` allocate nothing once the text engine
//!   has cached the visible text. A hot reload drops them: call `setRows` and `setNodes` or `setProps` again.
//! The U4e editor widgets (`menus.zig`, `panels.zig` and `color.zig` hold the logic):
//! * Menu bar: a `menu_bar` node whose items `item1`..`itemN` (buttons with a `Label`) show the labels of `setMenuBar`;
//!   the menu popups are given by `setMenuPopups(&.{menu, submenu, subsubmenu}, label_bytes)`: hidden children of the
//!   screen root whose children are the row pool, each row with `Label`, optional `Shortcut`, `Check`, `Dot`, `Arrow`
//!   and the `menu_row` states `normal`, `highlighted`, `disabled`, `separator`. Items are a caller-owned `[]menus.Item`
//!   (kind item, check, radio, separator or submenu; id, label, shortcut text, `checked`, `disabled`, `sub`).
//!   `openContextMenu(items, x, y)` opens one at a pointer position. Events: `menu_activated` (`index` is the item id).
//!   Alt (the host's `Event.alt_tap`, mapped to `Key.alt`) or F10 focuses the bar; `shortcut(press, mods)` runs a bound item
//!   and `menuChar(letter)` is a mnemonic; arrows, Enter and Escape navigate. See the editkit demo for the wiring.
//! * Splitter: a `splitter` node, a row or a column, with children `First`, `Divider` and `Second` (a pane may hold
//!   another splitter). `setSplitter` gives the mode (ratio, fixed first or fixed second pane), the size and the minimum
//!   sizes; the divider (category `divider`) drags without slop, takes arrow keys, Home, End and Enter when focused, and a
//!   double click collapses the first pane. `cursorHint()` says which resize cursor to show. Event `split_changed`.
//! * Colour picker: a `color_picker` node with `Sv`, `SvMarker`, `Hue`, `HueMarker` (and optionally `Alpha`,
//!   `AlphaMarker`, `SvBase`, `SvWhite`, `SvBlack`, `HueBar`, `AlphaBar`, `New`, `Old`, number fields `R`, `G`, `B`, `A`, a
//!   `Palette` row `p1`..`pN` and the caller's `Hex` text field); call `color.registerRamps(screen)` before `init`.
//!   `setColor`, `colorOf`, `setOldColor`, `setPalette`, `colorHex`, `setColorHex`; events `color_changed` and
//!   `color_committed` (`index` is 0xRRGGBBAA).
//! * A node named `VThumb` inside a scroll view or list view is sized and moved as a scroll indicator.
//!
//! Rules carried over from Gum (`FrameworkElement.GetDesiredState`, `InteractiveGue`, `ButtonBase`):
//! * Desired state: disabled; pushed while a pointer pressed it and is still over it; focused; highlighted while a mouse
//!   hovers it and nothing is pressed (never for touch); else enabled.
//! * The handler is the frontmost node under the point; the control is its nearest bound ancestor-or-self. A click needs
//!   the release over the pressed control, which must be enabled. One pointer captures a control: a second pointer on a
//!   pressed button or a held scroll view is ignored until the first ends.
//! * A press that travels more than `Config.slop` (canvas pixels: the slop is scaled by the view's scale, so it is the
//!   same on a 1x and a 3x screen) over a scroll view becomes a scroll drag (inertia on release) and
//!   cancels the press under it. Over a draggable it becomes a drag (`drag_start`, `drag`..., `drag_end`) and cancels
//!   the press; a draggable pressed and released without travel clicks. A press owns its pointer until up or cancel,
//!   wherever the pointer goes.
//! * Toggle and check box flip `checked` (`three_state` cycles false, true, null); a radio button checks itself and
//!   unchecks the others with the same parent and group name (`setRadioGroup`, default "").
//!
//! Keyboard: focusable controls (button, toggle, check box, radio, tab, text input; not draggables, scroll views or
//! tab groups) form a chain in tree pre-order. `key` handles Tab and Shift+Tab, Enter and Space (activate), the arrow
//! keys within a radio group or tab group (the target is focused and checked or selected) and Escape (clears focus).
//! It returns whether it consumed the key. A press on a text input focuses it (inside a scroll view the focus and the
//! `pressed` event wait for the release, so a drag that starts on the field scrolls instead); a press anywhere else
//! drops the focus of a text input. Pointer presses do not focus other controls, so `focused` visuals mean keyboard
//! focus. Arrow keys skip disabled and hidden members of a radio or tab group.
//!
//! Pad and directional navigation (C6): `nav(Nav)` is the one entry for a gamepad or a keyboard: `up`, `down`, `left` and
//! `right` move the focus to the nearest focusable control in that direction (`navigate`), `activate` is Enter, and
//! `back` closes the top menu, popup or tooltip and says whether it did anything. A control that uses a direction itself
//! keeps it: a slider along its own axis, a list view's rows, a tree view's keys. Nothing focuses until `nav` or `focus`
//! is called, so a pointer or a finger never shows a focus. `Config.arrow_focus` also lets `key` move the focus with
//! the arrow keys nothing else used. The focus shows through the `focused` state of the control (the same one a Tab
//! gives).
//!
//! Text input: a node bound `text_input` is the field node of a `TextInput`. Wire it like this: on `focus_changed` for
//! that node call `TextInput.setFocus(event.focused)`; on `pressed` call `TextInput.tap(event.x, event.y)` for the
//! caret; while it is focused offer each key to `TextInput.key` first and call `Controls.key` only when it returns
//! false (Tab then moves focus; Escape cancels the input and `blur` ends the focus); text and IME go straight to
//! the `TextInput`. Call `blur` after `submitted` or `canceled` to drop the focus.
//!
//! Button behaviours and feel (U9, `button.zig`; docs/ui-stack.md "Button behaviours and feel"): `setBehavior` makes a
//! button `tap` (default), `hold_confirm` (`hold_progress`, `held`, `hold_canceled`; no click on release) or `repeat`
//! (`clicked` at once, then `repeated`). `setFeel` gives it hover, press and release reactions (`gk_motion` tweens on the
//! real clock; `setMotions` gives the bank) and sound and haptic ids that come out as `cue` events. `step(dt)` takes the
//! real frame time; `keyUp` ends a keyboard hold; `Config.auto_device` and `pointerDownAs` pick mouse or touch at runtime.
//!
//! Hit testing: `Config.hit_policy` is passed to every `Screen.hitTest`, so a host that lets some nodes (a transparent
//! overlay) pass input through uses the same policy here. Null is the plain frontmost-node test. Hit padding gives way
//! to the real area of any node inside a control, and beats decorative nodes (see `hit.Blocks`).
//!
//! Runtime items: call `bindTree` on an item's root after `Screen.addItem` and `forget` on it before (or after)
//! `Screen.removeItem`; `forget` drops the controls of the subtree and of every removed node, clears the focus, hover
//! and pressed pointers that pointed at them (a lost focus raises `focus_changed`) and their `setEnabled` flags. Without
//! it the dead controls stay in the table (never hit, never focusable) and only cost memory.
//!
//! Hot reload: `HotReload` swaps the screen in place and node ids are ordinals, so after a reload call `rebind` (from
//! the reload callback, or right after `check` reports `.reloaded`). It binds the new tree and carries `checked`,
//! `three_state`, the radio group name, the selected tab, the scroll offset, `setEnabled` flags and the focus over by
//! node path; what no longer exists is dropped. Pointers in flight are cancelled silently and queued events dropped. Re-do
//! `TextInput.init` yourself (see `Report.structure_changed`).
//!
//! Allocation: `init`, `bind`, `bindTree`, `forget`, `rebind`, `setRadioGroup`, `setRows`, `setMultiSelect`, `setCount`
//! of a multi list, `setDropdown`, `setTooltipNode`, `setFeel` (the screen's motion bind table) and the first `setEnabled(id, false)` of
//! a node allocate (a node's path is kept for `rebind`), as do `setMenuPopups`, `setMenuBar`, `setPalette` and binding a menu
//! bar, splitter or colour picker (their part lists). Pointer, hover, wheel, key, `step`, `poll` and the setters
//! allocate nothing once the tree and its layout are warm; the event queue is a fixed ring (`Config.event_capacity`,
//! `dropped` counts overflow). The one exception is state recording for hot reload (`Tree.remember`), which may
//! allocate.

const std = @import("std");
const ui = @import("gk_ui");
const policy = @import("gk_ui_policy");
const input = policy.input;
const scroll = @import("scroll.zig");
const text_input = @import("text_input.zig");
const widgets = @import("widgets.zig");
const lists = @import("list.zig");
const tree = @import("tree.zig");
const props = @import("props.zig");
const menus = @import("menus.zig");
const panels = @import("panels.zig");
const color = @import("color.zig");
const btn = @import("button.zig");
const gtip = @import("tooltips.zig");
const Allocator = std.mem.Allocator;
const Tree = ui.tree.Tree;
const Index = ui.tree.Index;
pub const Id = ui.host.Id;
pub const Key = text_input.Key;
pub const Mods = text_input.Mods;

/// A direction the focus moves in (`Controls.navigate`).
pub const Dir = enum { up, down, left, right };

/// What a gamepad or a keyboard asks of the UI (`Controls.nav`): the four directions, the confirm button (A, Enter, Space)
/// and the cancel button (B, Escape). The same type as `host.pad.Nav`.
pub const Nav = input.Nav;
/// U9: what holding a button does, and its optional feel (see `button.zig`).
pub const Behavior = btn.Behavior;
pub const Feel = btn.Feel;
pub const Pose = btn.Pose;
pub const Reaction = btn.Reaction;
pub const Timing = btn.Timing;
pub const Cue = btn.Cue;
pub const feel_user = btn.feel_user;
/// U12: the global tooltip (`tooltips.zig`).
pub const tooltips = gtip;

pub const Error = ui.tree.Error || ui.layout.Error || error{
    /// `bind`: a scroll view needs its `Clip` and `Inner` nodes, a tab group at least `Tab1`.
    MissingParts,
    /// A tooltip call from inside a tooltip callback (`Hooks.fill` or `Hooks.links`): `closeTooltips`, `openTooltip`,
    /// `tooltipDrill`, `pinTooltip`, `setTooltipCards`. A `fill` writes only its own card's subtree.
    InvalidState,
    /// `setRows`: the list has no viewport yet (it is hidden and not sized in pixels); pass `RowsOptions.viewport`.
    NotLaidOut,
};

pub const Kind = enum {
    button,
    toggle,
    check_box,
    radio_button,
    tab_group,
    scroll_view,
    text_input,
    draggable,
    slider,
    number_field,
    list_view,
    dropdown,
    /// U4e: the tree view and property grid (`tree.zig`, `props.zig`), recycled lists with a data model.
    tree_view,
    property_grid,
    /// U4e: the bar of menus (`menus.zig`), the splitter container and its divider (`panels.zig`), the colour picker and
    /// its areas (`color.zig`). The divider and the areas are bound by their splitter and picker.
    menu_bar,
    splitter,
    divider,
    color_picker,
    color_area,
};

pub const EventKind = enum {
    /// Push on an enabled control.
    pressed,
    /// A press ended without a click: the pointer left the control, or it became a scroll drag or a drag.
    canceled,
    /// Click on a control (every kind but scroll view and tab group), also from Enter or Space.
    clicked,
    /// `checked` changed: `Event.checked` holds the new value.
    toggled,
    /// A radio button became the checked one of its group, or a tab was selected: `Event.index` is its position.
    selected,
    /// A control gained or lost keyboard focus: `Event.focused` says which.
    focus_changed,
    /// A press on a draggable moved past the slop. `x`, `y` is where it was pressed.
    drag_start,
    /// The pointer moved during a drag: `x`, `y` is its position, `dx`, `dy` the change since the previous drag event
    /// (since the press for the first one).
    drag,
    /// The drag ended at `x`, `y`; `canceled` is set when the pointer was taken away.
    drag_end,
    /// A slider or number field value changed (live, also while dragging): `Event.value`.
    value_changed,
    /// A slider or number field interaction ended with a different value: pointer release, or one key or wheel step.
    value_committed,
    /// A number field was clicked without a drag (or got Enter): the game can swap in a `TextInput`.
    edit_request,
    /// A popup closed (an outside press, Escape, a pick or `closePopup`); `Event.node` is the popup node.
    popup_closed,
    /// Tree view: a row was activated by a double click or Enter; `Event.index` is its node.
    activated,
    /// Tree view: F2 or a slow second click on the selected row asks the caller to rename node `Event.index`: swap in a
    /// `TextInput` over `treeRowNode`.
    rename_request,
    /// Tree view: the dragged rows (the selected nodes) were dropped on node `Event.index`; `Event.aux` is a
    /// `tree.DropPos`. The caller applies the move and calls `setNodes` again.
    drop,
    /// Property grid: property `Event.index` changed (live, also while scrubbing); `Event.prop` is the new value.
    prop_changed,
    /// Property grid: the edit of property `Event.index` ended (release, Enter, a pick); `Event.prop` is the value.
    prop_committed,
    /// Property grid: the reset affordance of property `Event.index` was clicked.
    reset,
    /// Property grid: the swatch of color property `Event.index` was clicked: open a color picker.
    color_request,
    /// Property grid: the pick button of asset property `Event.index` was clicked: open an asset picker.
    pick_request,
    /// A menu item was chosen (or its shortcut pressed): `Event.index` is the item's id, `Event.checked` the new mark of
    /// a check or radio item, `Event.node` the first menu popup.
    menu_activated,
    /// A splitter's divider moved, a key moved it, or its first pane collapsed or came back: `Event.value` is the first
    /// pane's size in canvas pixels. `Event.node` is the splitter.
    split_changed,
    /// A colour picker's colour changed (live) or an interaction ended with another colour: `Event.index` is the colour
    /// packed 0xRRGGBBAA (`color.unpack`).
    color_changed,
    color_committed,
    /// A `hold_confirm` button is held: `Event.value` is the progress 0..1, every `step` while holding (the step that
    /// completes it reports 1 and then `held`). An early end reports 0 once, then `hold_canceled`.
    hold_progress,
    /// A `hold_confirm` hold reached its duration; once per press. The release after it raises nothing.
    held,
    /// A `hold_confirm` press ended early: released, left the button, scrolled away, or the button was disabled.
    hold_canceled,
    /// A `repeat` button repeated: `Event.index` counts the repeats of this press from 1 (the press itself raised
    /// `clicked`).
    repeated,
    /// A feel cue the host maps to sound and haptics: `Event.cue` says which trigger, `Event.sound` and `Event.haptic`
    /// are the ids the `Feel` gave it (zero for none).
    cue,
};

pub const Event = struct {
    kind: EventKind,
    /// The control's node (the tab group node for a tab selection).
    node: Id,
    pointer: u32 = 0,
    /// Pointer position in drawable pixels, like `Screen.hitTest`; zero for keyboard events.
    x: f32 = 0,
    y: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    checked: ?bool = null,
    index: u32 = 0,
    focused: bool = false,
    canceled: bool = false,
    value: f32 = 0,
    /// `drop`: the `tree.DropPos`. `edit_request`, `prop_changed` and `prop_committed` of a property grid: the field of a vec2
    /// or rect that was edited (0 for the rest). On a mixed property the caller applies only that component.
    aux: u32 = 0,
    /// `prop_changed` and `prop_committed`: the new value of property `index`.
    prop: props.Value = .none,
    /// `cue`: the trigger and the ids of the feel.
    cue: btn.Cue = .press,
    sound: u32 = 0,
    haptic: u32 = 0,
};

pub const Device = enum {
    /// Hover highlights controls (`highlighted` state).
    mouse,
    /// A finger is over nothing unless it is down; no hover.
    touch,
};

pub const Config = struct {
    /// Pointer travel in canvas pixels (multiplied by the view's scale for the drawable-pixel pointer) after which a
    /// press over a scroll view or draggable becomes a drag.
    slop: f32 = 10,
    /// Passed to every hit test, like the policy a host gives `Screen.hitTest`. Null hits the frontmost node.
    hit_policy: ?ui.hit.Policy = null,
    scroll: scroll.Config = .{},
    device: Device = .touch,
    /// Events held between `poll` calls; further events are dropped and counted in `Controls.dropped`.
    event_capacity: usize = 64,
    /// Seconds a mouse rests on a control with tooltip text before the tooltip shows.
    tooltip_delay: f32 = 0.5,
    /// Bytes reserved for the tooltip text by `setTooltipNode`; longer text is cut.
    tooltip_bytes: usize = 128,
    /// Seconds a mouse rests on a menu item with a submenu before the submenu opens.
    submenu_delay: f32 = 0.3,
    /// The device follows the input: a `hover` call is a mouse, and `pointerDownAs` names the device of a press. Off,
    /// `device` is fixed until `setDevice`.
    auto_device: bool = false,
    /// `key` moves the focus with the arrow keys no control used (`navigate`), and the first arrow key focuses the first
    /// control. Off, only `nav` does. Not while a text input has the focus.
    arrow_focus: bool = false,
};

const NavScore = struct {
    /// The candidate does not overlap the focused control across the direction. Any overlapping candidate beats it.
    off_line: bool,
    distance: f32,

    fn beats(a: NavScore, b: ?NavScore) bool {
        const o = b orelse return true;
        return if (a.off_line != o.off_line) !a.off_line else a.distance < o.distance;
    }
};

/// How far `to` is from `from` going `dir`, or null when it is not that way: its centre and its far edge must lie
/// beyond those of `from`. See `Controls.navigate`.
fn navScore(from: ui.draw.Rect, to: ui.draw.Rect, dir: Dir) ?NavScore {
    const horizontal = dir == .left or dir == .right;
    const forward = dir == .right or dir == .down;
    const a0 = if (horizontal) from.x else from.y;
    const a1 = a0 + if (horizontal) from.w else from.h;
    const b0 = if (horizontal) to.x else to.y;
    const b1 = b0 + if (horizontal) to.w else to.h;
    const ca = (a0 + a1) / 2;
    const cb = (b0 + b1) / 2;
    if (forward) {
        if (cb <= ca or b1 <= a1) return null;
    } else if (cb >= ca or b0 >= a0) return null;
    const gap = @max(if (forward) b0 - a1 else a0 - b1, 0);
    const p0 = if (horizontal) from.y else from.x;
    const p1 = p0 + if (horizontal) from.h else from.w;
    const q0 = if (horizontal) to.y else to.x;
    const q1 = q0 + if (horizontal) to.h else to.w;
    const across = @max(@max(p0, q0) - @min(p1, q1), 0);
    return .{ .off_line = across > 0, .distance = gap + 0.25 * @abs((p0 + p1) / 2 - (q0 + q1) / 2) + across };
}

/// The cursor shape a pointer over a splitter's divider asks for (`Controls.cursorHint`).
pub const Cursor = enum { resize_ew, resize_ns };

const max_pointers = 4;

const Dialect = enum { auto, native, gum };
pub const Base = enum { enabled, highlighted, pushed, disabled, focused };
const Visual = struct { base: Base, checked: ?bool };

pub const Control = struct {
    id: Id,
    kind: Kind,
    dialect: Dialect,
    checked: ?bool = false,
    three_state: bool = false,
    /// Owned when non-empty.
    group: []const u8 = "",
    /// Owned when non-empty.
    tabs: []Id = &.{},
    selected: ?u32 = null,
    clip: Id = 0,
    inner: Id = 0,
    scroll: scroll.Model = .{},
    /// Slider and number field.
    value: widgets.Value = .{},
    /// List view.
    list: lists.List = .{},
    dropdown: widgets.Dropdown = .{},
    /// Tree view and property grid: the model state (allocated by `setNodes` and `setProps`).
    tree: ?*tree.State = null,
    grid: ?*props.State = null,
    /// A control inside a property grid row: its events become the grid property events.
    cell: ?props.Part = null,
    /// Splitter container; colour picker.
    split: panels.Split = .{},
    picker: color.Picker = .{},
    /// A divider's splitter or a colour area's picker (node id), and the area's `color.Part`.
    owner: Id = 0,
    part: u8 = 0,
    /// Scroll view and list view: the optional `VThumb` indicator node.
    thumb: Id = 0,
    /// Borrowed; shown by the tooltip node while the mouse rests on the control.
    tooltip: []const u8 = "",
    /// Button: what holding does (`setBehavior`), and the optional reactions and cues (`setFeel`, borrowed).
    behavior: Behavior = .tap,
    feel: ?*const Feel = null,
    feel_state: btn.State = .rest,
    /// The pose the feel's reactions compose on (see `setFeelRest`) and the paint channels the feel owns.
    feel_rest: Pose = .{},
    feel_used: btn.Used = .{},
    applied: ?Visual = null,
    /// The document lacks the `focused` state for this `checked` value (false, true, null): focus shows as hover or
    /// enabled instead.
    no_focused: [3]bool = .{ false, false, false },
    /// Bound with `bind`, not by a behavior name: `rebind` binds it again.
    explicit: bool = false,
    /// Set while `rebind` carries values over, so one new node takes values from one old control only.
    carried: bool = false,
    /// The node's path from the root for `rebind`; null for runtime items. Owned when non-empty.
    path: ?[]const u8 = null,
    /// Set while `forget` compacts the list.
    drop: bool = false,
};

/// `setEnabled` state of a node, by id: ids carry a generation, so an entry of a removed item never matches a new one.
const Flag = struct { path: ?[]const u8, off: bool };

const Slot = struct {
    id: u32 = 0,
    active: bool = false,
    tracker: input.Tracker = undefined,
    press: ?u32 = null,
    over: bool = false,
    scroll: ?u32 = null,
    scrolling: bool = false,
    drag: ?u32 = null,
    dragging: bool = false,
    /// A slider this pointer moves, and where on the thumb it was grabbed (canvas pixels).
    slide: ?u32 = null,
    grab: f32 = 0,
    /// The press is on a text input inside a scroll view: focus and `pressed` wait for the release.
    deferred: bool = false,
    /// The timing of a hold-to-confirm or repeat press on `press`.
    live: btn.Live = .{},
    last_x: f32 = 0,
    last_y: f32 = 0,
};

pub const Controls = struct {
    gpa: Allocator,
    screen: *ui.Screen,
    cfg: Config,
    list: std.ArrayList(Control) = .empty,
    by_id: std.AutoHashMapUnmanaged(Id, u32) = .empty,
    /// Nodes `setEnabled` was called on with false, and how many of them are off now; their subtrees are disabled with them.
    flags: std.AutoHashMapUnmanaged(Id, Flag) = .empty,
    off_count: usize = 0,
    slots: [max_pointers]Slot = @splat(.{}),
    hover_ctl: ?u32 = null,
    focus_ctl: ?u32 = null,
    time: f32 = 0,
    events: []Event,
    head: usize = 0,
    len: usize = 0,
    /// Events lost because the queue was full.
    dropped: usize = 0,
    /// Modifiers held with the pointer (`setPointerMods`): Ctrl and Shift select in a multi list, Shift scrubs finely.
    mods: Mods = .{},
    popups: [widgets.max_popups]widgets.Popup = undefined,
    popup_len: usize = 0,
    tip: widgets.Tip = .{},
    /// U12 global tooltip session (`setTooltipCards`).
    gt: gtip.State = .{},
    /// A property grid has rows: events of their controls pass through `props.intercept`.
    has_grid: bool = false,
    /// A grid row changed a state in the middle of a list sync: `finish` refreshes the visuals once at its end.
    need_refresh: bool = false,
    menus: menus.State = .{},
    /// The bank the feel motions run in (`setMotions`); null applies the poses at once, without motion (cues still come).
    motions: ?*ui.motion_bind.Motions = null,
    /// Feel motions that could not start (bank full or bind table short).
    feel_dropped: usize = 0,
    /// Rest channels `setFeel` could not take (not finite, scale of zero or less): the identity was used instead.
    feel_rest_rejected: usize = 0,
    /// A keyboard press (Enter or Space on a focused hold or repeat button): the control, the key and its timing.
    kb_ci: ?u32 = null,
    kb_key: Key = .enter,
    kb: btn.Live = .{},

    /// Binds every control the document's behaviors name, applies the initial visual states and allocates the event
    /// queue. `screen` must outlive the controls and not move.
    pub fn init(gpa: Allocator, screen: *ui.Screen, cfg: Config) Error!Controls {
        var c: Controls = .{ .gpa = gpa, .screen = screen, .cfg = cfg, .events = &.{} };
        errdefer c.deinit();
        c.events = try gpa.alloc(Event, @max(cfg.event_capacity, 1));
        try c.bindTree(screen.runtime.publicId(0));
        try c.refreshAll();
        try c.finish();
        return c;
    }

    pub fn deinit(c: *Controls) void {
        c.gt.deinit(c.gpa);
        menus.deinit(c);
        for (c.list.items) |*ctl| c.release(ctl);
        c.list.deinit(c.gpa);
        c.by_id.deinit(c.gpa);
        var it = c.flags.valueIterator();
        while (it.next()) |f| c.freePath(f.path);
        c.flags.deinit(c.gpa);
        if (c.events.len != 0) c.gpa.free(c.events);
        c.* = undefined;
    }

    fn freePath(c: *Controls, path: ?[]const u8) void {
        if (path) |p| if (p.len != 0) c.gpa.free(@constCast(p));
    }

    /// Frees what a control owns.
    fn release(c: *Controls, ctl: *Control) void {
        c.freePath(ctl.path);
        if (ctl.tabs.len != 0) c.gpa.free(ctl.tabs);
        if (ctl.group.len != 0) c.gpa.free(@constCast(ctl.group));
        lists.release(c, &ctl.list);
        tree.release(c, ctl);
        props.release(c, ctl);
        ctl.* = undefined;
    }

    /// The node's path from the root, `/` separated, for `rebind`; null for runtime items, whose ids are not stable.
    fn pathOf(c: *Controls, index: Index) Allocator.Error!?[]const u8 {
        const rt = &c.screen.runtime;
        if (index >= rt.static_count) return null;
        var len: usize = 0;
        var cur = index;
        while (rt.nodes[cur].parent) |parent| : (cur = parent) len += rt.nodes[cur].p.name.len + 1;
        if (len == 0) return "";
        const buf = try c.gpa.alloc(u8, len - 1);
        var end = buf.len;
        cur = index;
        while (rt.nodes[cur].parent) |parent| : (cur = parent) {
            const name = rt.nodes[cur].p.name;
            end -= name.len;
            @memcpy(buf[end..][0..name.len], name);
            if (end > 0) {
                end -= 1;
                buf[end] = '/';
            }
        }
        return buf;
    }

    // ── events ───────────────────────────────────────────────────────────────────────────────

    /// Next queued event, oldest first.
    pub fn poll(c: *Controls) ?Event {
        if (c.len == 0) return null;
        const e = c.events[c.head];
        c.head = (c.head + 1) % c.events.len;
        c.len -= 1;
        return e;
    }

    pub fn clearEvents(c: *Controls) void {
        c.head = 0;
        c.len = 0;
    }

    /// Internal: shared with `widgets.zig`, not part of the API. The events of controls inside a property grid are
    /// translated (or swallowed while a row is being filled) by `props.intercept`.
    pub fn emit(c: *Controls, e: Event) void {
        if (c.has_grid and props.intercept(c, e)) return;
        c.push(e);
    }

    /// Internal: the queue itself, without the property grid filter.
    pub fn push(c: *Controls, e: Event) void {
        if (c.len == c.events.len) {
            c.dropped += 1;
            return;
        }
        c.events[(c.head + c.len) % c.events.len] = e;
        c.len += 1;
    }

    // ── binding ──────────────────────────────────────────────────────────────────────────────

    const Named = struct { []const u8, Kind, Dialect };
    const behavior_names = [_]Named{
        .{ "button", .button, .native },
        .{ "toggle", .toggle, .native },
        .{ "check_box", .check_box, .native },
        .{ "radio_button", .radio_button, .native },
        .{ "tab_group", .tab_group, .native },
        .{ "scroll_view", .scroll_view, .native },
        .{ "text_input", .text_input, .native },
        .{ "draggable", .draggable, .native },
        .{ "slider", .slider, .native },
        .{ "number_field", .number_field, .native },
        .{ "list_view", .list_view, .native },
        .{ "dropdown", .dropdown, .native },
        .{ "tree_view", .tree_view, .native },
        .{ "property_grid", .property_grid, .native },
        .{ "menu_bar", .menu_bar, .native },
        .{ "splitter", .splitter, .native },
        .{ "color_picker", .color_picker, .native },
        .{ "SliderBehavior", .slider, .gum },
        .{ "ButtonBehavior", .button, .gum },
        .{ "ToggleBehavior", .toggle, .gum },
        .{ "CheckBoxBehavior", .check_box, .gum },
        .{ "RadioButtonBehavior", .radio_button, .gum },
        .{ "ScrollViewerBehavior", .scroll_view, .gum },
        .{ "TextBoxBehavior", .text_input, .gum },
        .{ "PasswordBoxBehavior", .text_input, .gum },
    };

    fn behaviorFor(rt: *const Tree, index: Index) ?struct { Kind, Dialect } {
        var doc = rt.nodes[index].state_doc;
        while (doc) |d| {
            const document = rt.model.documents[d];
            for (document.behaviors) |name| {
                for (behavior_names) |known| if (std.mem.eql(u8, known[0], name)) return .{ known[1], known[2] };
            }
            if (index != 0) for (document.states) |category| {
                if (std.mem.eql(u8, category.name, "TabCategory")) return .{ .tab_group, .gum };
            };
            doc = document.base orelse rt.model.nodes[document.root].component;
        }
        return null;
    }

    /// Binds the controls of the subtree of `root` by their documents' behavior names. A node already bound is kept.
    /// Call it for a runtime item after `Screen.addItem`.
    pub fn bindTree(c: *Controls, root: Id) Error!void {
        const rt = &c.screen.runtime;
        const start = rt.slot(root) orelse return error.UnknownNode;
        var i: ?Index = start;
        while (i) |index| : (i = nextInSubtree(rt, start, index)) {
            const found = behaviorFor(rt, index) orelse continue;
            c.bindWith(rt.publicId(index), found[0], found[1], false) catch |err| switch (err) {
                error.MissingParts => {},
                else => return err,
            };
        }
        // Pickers need their number fields bound, so they are attached once the whole subtree is.
        for (0..c.list.items.len) |k| {
            if (c.list.items[k].kind == .color_picker and !c.list.items[k].picker.attached) try color.attach(c, @intCast(k));
        }
    }

    /// Binds `id` as control `kind` (a node bound twice is kept as it was). Fails with `MissingParts` when a scroll
    /// view or tab group lacks the nodes it needs.
    pub fn bind(c: *Controls, id: Id, kind: Kind) Error!void {
        try c.bindWith(id, kind, .auto, true);
    }

    fn bindWith(c: *Controls, id: Id, kind: Kind, dialect: Dialect, explicit: bool) Error!void {
        const rt = &c.screen.runtime;
        const index = rt.slot(id) orelse return error.UnknownNode;
        if (c.by_id.contains(id)) return;
        const mark = c.list.items.len;
        const path = try c.pathOf(index);
        c.list.append(c.gpa, .{ .id = id, .kind = kind, .dialect = dialect, .path = path, .explicit = explicit }) catch |err| {
            c.freePath(path);
            return err;
        };
        // Whatever fails below, the entries from `mark` on (this control and any tab buttons) go again.
        errdefer c.truncateTo(mark);
        try c.by_id.put(c.gpa, id, @intCast(mark));
        switch (kind) {
            .slider => {
                const track = findNamed(rt, index, "Track", "TrackInstance") orelse return error.MissingParts;
                const thumb = findNamed(rt, index, "Thumb", "ThumbInstance") orelse return error.MissingParts;
                c.list.items[mark].value = .{ .track = rt.publicId(track), .thumb = rt.publicId(thumb) };
            },
            .number_field => {
                const text = findNamed(rt, index, "Value", "Value") orelse index;
                if (rt.nodes[text].p.text == null) return error.MissingParts;
                c.list.items[mark].value = .{ .step = 1, .text = rt.publicId(text) };
                try c.screen.node(rt.publicId(text)).reserveText(64, null);
                try widgets.writeText(c, @intCast(mark));
            },
            .scroll_view, .list_view, .tree_view, .property_grid => {
                const clip = findNamed(rt, index, "Clip", "ClipContainerInstance") orelse return error.MissingParts;
                const inner = findNamed(rt, clip, "Inner", "InnerPanelInstance") orelse
                    findNamed(rt, index, "Inner", "InnerPanelInstance") orelse return error.MissingParts;
                c.list.items[mark].clip = rt.publicId(clip);
                c.list.items[mark].inner = rt.publicId(inner);
                // Only a direct child: a view nested inside this one has its own indicator.
                if (panels.childNamed(c, index, "VThumb")) |thumb| c.list.items[mark].thumb = thumb;
            },
            .tab_group => {
                var tabs: std.ArrayList(Id) = .empty;
                errdefer tabs.deinit(c.gpa);
                var n: usize = 1;
                while (true) : (n += 1) {
                    var native: [16]u8 = undefined;
                    var gum: [16]u8 = undefined;
                    const a = std.fmt.bufPrint(&native, "tab{d}", .{n}) catch break;
                    const b = std.fmt.bufPrint(&gum, "Tab{d}", .{n}) catch break;
                    const tab = findNamed(rt, index, a, b) orelse break;
                    try tabs.append(c.gpa, rt.publicId(tab));
                }
                if (tabs.items.len == 0) return error.MissingParts;
                c.list.items[mark].tabs = try tabs.toOwnedSlice(c.gpa);
            },
            .menu_bar => c.list.items[mark].tabs = try c.collectNamed(index, "item{d}", "Item{d}") orelse return error.MissingParts,
            .splitter => c.list.items[mark].split = try panels.parts(c, index),
            .color_picker => {
                c.list.items[mark].picker = try color.parts(c, index);
                if (try c.collectNamed(index, "p{d}", "P{d}")) |swatches| c.list.items[mark].tabs = swatches;
            },
            else => {},
        }
        try c.warm(&c.list.items[mark]);
        for (c.list.items[mark].tabs) |tab| try c.bindWith(tab, .button, .auto, false);
        switch (kind) {
            .splitter => try c.bindPart(mark, c.list.items[mark].split.divider, .divider, 0),
            .color_picker => {
                const p = c.list.items[mark].picker;
                try c.bindPart(mark, p.sv, .color_area, @backingInt(color.Part.sv));
                try c.bindPart(mark, p.hue, .color_area, @backingInt(color.Part.hue));
                if (p.alpha) |a| try c.bindPart(mark, a, .color_area, @backingInt(color.Part.alpha));
            },
            else => {},
        }
    }

    /// Binds a part of control `owner` (a divider, a colour area) and remembers whose it is.
    fn bindPart(c: *Controls, owner: usize, id: Id, kind: Kind, part: u8) Error!void {
        try c.bindWith(id, kind, .auto, false);
        const pi = c.by_id.get(id) orelse return;
        c.list.items[pi].owner = c.list.items[owner].id;
        c.list.items[pi].part = part;
    }

    /// The nodes named by `native` or `gum` for 1, 2, ... below `index` (an owned slice), or null when there is none.
    fn collectNamed(c: *Controls, index: Index, comptime native: []const u8, comptime gum: []const u8) Error!?[]Id {
        const rt = &c.screen.runtime;
        var found: std.ArrayList(Id) = .empty;
        errdefer found.deinit(c.gpa);
        var n: usize = 1;
        while (true) : (n += 1) {
            var a: [24]u8 = undefined;
            var b: [24]u8 = undefined;
            const an = std.fmt.bufPrint(&a, native, .{n}) catch break;
            const bn = std.fmt.bufPrint(&b, gum, .{n}) catch break;
            const node = findNamed(rt, index, an, bn) orelse break;
            try found.append(c.gpa, rt.publicId(node));
        }
        if (found.items.len == 0) return null;
        return try found.toOwnedSlice(c.gpa);
    }

    /// Drops the controls from index `n` on, as a failed bind does.
    fn truncateTo(c: *Controls, n: usize) void {
        while (c.list.items.len > n) {
            var ctl = c.list.pop().?;
            _ = c.by_id.remove(ctl.id);
            c.release(&ctl);
        }
    }

    /// Grows the tree's state scratch buffers to the largest selection this control makes, so pointer and key input
    /// never allocates. Missing states are fine.
    fn warm(c: *Controls, ctl: *Control) Error!void {
        const rt = &c.screen.runtime;
        var buf: [64]u8 = undefined;
        for ([_]Dialect{ .native, .gum }) |dialect| {
            for (std.enums.values(Base)) |base| for ([_]?bool{ false, true, null }) |checked_value| {
                const named = names(ctl.kind, dialect, .{ .base = base, .checked = checked_value }, &buf) orelse continue;
                rt.checkState(ctl.id, named[0], named[1]) catch |err| switch (err) {
                    error.UnknownState, error.UnknownNode => {},
                    else => return err,
                };
            };
        }
        if (ctl.kind == .tab_group) for (ctl.tabs, 0..) |_, i| {
            inline for (.{ Dialect.native, Dialect.gum }) |dialect| {
                const named = tabState(dialect, i, &buf);
                rt.checkState(ctl.id, named[0], named[1]) catch |err| switch (err) {
                    error.UnknownState, error.UnknownNode => {},
                    else => return err,
                };
            }
        };
    }

    /// Pre-order successor inside the subtree of `root`.
    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn nextInSubtree(rt: *const Tree, root: Index, index: Index) ?Index {
        if (rt.nodes[index].first) |child| return child;
        var cur = index;
        while (cur != root) {
            if (rt.nodes[cur].next) |sibling| return sibling;
            cur = rt.nodes[cur].parent orelse return null;
        }
        return null;
    }

    /// First descendant of `root` (not `root`) named `a` or `b`, in pre-order.
    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn findNamed(rt: *const Tree, root: Index, a: []const u8, b: []const u8) ?Index {
        var i = nextInSubtree(rt, root, root);
        while (i) |index| : (i = nextInSubtree(rt, root, index)) {
            const name = rt.nodes[index].p.name;
            if (std.mem.eql(u8, name, a) or std.mem.eql(u8, name, b)) return index;
        }
        return null;
    }

    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn controlOf(c: *const Controls, id: Id) ?u32 {
        return c.by_id.get(id);
    }

    /// The kind a node is bound as.
    pub fn kindOf(c: *const Controls, id: Id) ?Kind {
        return c.list.items[c.controlOf(id) orelse return null].kind;
    }

    fn isPressable(k: Kind) bool {
        return switch (k) {
            .button, .toggle, .check_box, .radio_button, .text_input, .draggable, .slider, .number_field, .list_view, .dropdown, .tree_view, .property_grid, .divider, .color_area => true,
            .tab_group, .scroll_view, .menu_bar, .splitter, .color_picker => false,
        };
    }

    fn isFocusKind(k: Kind) bool {
        return switch (k) {
            .button, .toggle, .check_box, .radio_button, .text_input, .slider, .number_field, .list_view, .dropdown, .tree_view, .divider => true,
            else => false,
        };
    }

    /// Controls that keep key input after a press, like a text input: a press elsewhere drops their focus.
    fn takesPressFocus(k: Kind) bool {
        return switch (k) {
            .text_input, .slider, .number_field, .list_view, .dropdown, .tree_view, .divider => true,
            else => false,
        };
    }

    /// Kinds with a `Clip` and an `Inner` panel and scroll physics. Internal, shared with `widgets.zig`.
    pub fn scrolls(k: Kind) bool {
        return k == .scroll_view or isList(k);
    }

    /// Kinds that recycle rows with `list.zig`. Internal, shared with `list.zig`.
    pub fn isList(k: Kind) bool {
        return k == .list_view or k == .tree_view or k == .property_grid;
    }

    /// Kinds that show the five button states.
    fn hasVisual(k: Kind) bool {
        return switch (k) {
            .button, .toggle, .check_box, .radio_button, .slider, .number_field, .dropdown, .divider => true,
            else => false,
        };
    }

    /// Nearest control of a pressable kind at or above the handler node.
    /// Internal: shared with `tooltips.zig`, not part of the API.
    pub fn findPress(c: *const Controls, handler: Id) ?u32 {
        return c.findUp(handler, false);
    }

    fn findScroll(c: *const Controls, handler: Id) ?u32 {
        return c.findUp(handler, true);
    }

    fn findUp(c: *const Controls, handler: Id, want_scroll: bool) ?u32 {
        const rt = &c.screen.runtime;
        var cur: ?Index = rt.slot(handler);
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            const ci = c.by_id.get(rt.publicId(index)) orelse continue;
            const k = c.list.items[ci].kind;
            if (if (want_scroll) scrolls(k) else isPressable(k)) {
                // A Gum slider's thumb is a button inside the slider: the slider takes the press.
                if (!want_scroll and k == .button) if (c.sliderOwning(ci)) |slider| return slider;
                return ci;
            }
        }
        return null;
    }

    fn sliderOwning(c: *const Controls, button: u32) ?u32 {
        const rt = &c.screen.runtime;
        const node = c.list.items[button].id;
        var cur: ?Index = rt.nodes[rt.slot(node) orelse return null].parent;
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            const ci = c.by_id.get(rt.publicId(index)) orelse continue;
            const ctl = c.list.items[ci];
            if (ctl.kind == .slider and isWithin(rt, node, ctl.value.thumb)) return ci;
        }
        return null;
    }

    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn hitAt(c: *Controls, x: f32, y: f32) Error!?Id {
        return c.screen.hitTestWith(x, y, c.cfg.hit_policy, .{ .ptr = c, .blocks = blocksPadding });
    }

    /// A real hit on a control's own node (or inside it) behind a padded control takes the tap; everything else, a
    /// backdrop, a panel, a scroll view and the rows' backgrounds in it, gives way to the padded control's hit padding.
    /// What is painted in front of the padded control wins in any case (`hit.zig`).
    fn blocksPadding(ptr: *anyopaque, id: Id) bool {
        const c: *const Controls = @ptrCast(@alignCast(ptr));
        return c.findPress(id) != null;
    }

    const Under = struct { ctl: ?u32, handler: ?Id };

    /// The control under the point, none outside the scope of a modal popup.
    fn underAt(c: *Controls, x: f32, y: f32) Error!Under {
        const h = try c.hitAt(x, y);
        if (!widgets.insideScope(c, h)) return .{ .ctl = null, .handler = null };
        return .{ .ctl = if (h) |handler| c.findPress(handler) else null, .handler = h };
    }

    fn pressUnder(c: *Controls, x: f32, y: f32) Error!?u32 {
        return (try c.underAt(x, y)).ctl;
    }

    /// Sets the hovered control; a list under the mouse also tracks its hot row.
    fn setHover(c: *Controls, under: Under) void {
        if (c.hover_ctl) |old| if (old != under.ctl and isList(c.list.items[old].kind)) {
            c.list.items[old].list.hot = null;
        };
        c.hover_ctl = under.ctl;
        if (under.ctl) |n| if (isList(c.list.items[n].kind)) {
            c.list.items[n].list.hot = lists.rowAt(c, n, under.handler.?);
        };
    }

    /// The control a press at (`x`, `y`) would go to, for cursor shapes and tooltips.
    pub fn controlAt(c: *Controls, x: f32, y: f32) Error!?Id {
        return c.list.items[try c.pressUnder(x, y) orelse return null].id;
    }

    // ── pointer input ────────────────────────────────────────────────────────────────────────

    /// Internal: shared with `tooltips.zig`, not part of the API.
    pub fn slotFor(c: *Controls, id: u32) ?*Slot {
        for (&c.slots) |*s| if (s.active and s.id == id) return s;
        return null;
    }

    fn pos(x: f32, y: f32) input.Vec2 {
        return .{ .x = x, .y = y };
    }

    /// A pointer went down at (`x`, `y`) in drawable pixels. `id` names the pointer until `pointerUp` or `pointerCancel`.
    pub fn pointerDown(c: *Controls, id: u32, x: f32, y: f32) Error!void {
        c.gt.begin();
        defer c.gt.end();
        if (c.slotFor(id) != null) try c.pointerCancel(id);
        if (c.kb_ci != null) try btn.keyEnd(c);
        const s = for (&c.slots) |*s| {
            if (!s.active) break s;
        } else return;
        // The hit test lays the tree out first, so the scale is current for the slop.
        const handler = try c.hitAt(x, y);
        // A press ends a keyboard session on the menu bar (one that is inside an open menu does not).
        if (!menus.isOpen(c)) c.menus.bar_focus = null;
        try widgets.tipPress(c);
        // The tooltips see the press only when the controls would: behind a modal popup it opens no card.
        const scoped = widgets.insideScope(c, handler);
        c.gt.press(c, id, x, y, if (scoped) handler else null);
        if (!scoped) {
            // A press outside a modal popup closes it and does not also click what is underneath.
            c.menus.bar_focus = null;
            try widgets.dismissModal(c);
            try c.refreshAll();
            try c.finish();
            return;
        }
        if (handler != null and widgets.modalNode(c) != null and c.gt.inShownCard(c, handler.?)) {
            // A press on a tooltip card under a modal popup belongs to the card: it neither clicks nor dismisses.
            try c.refreshAll();
            try c.finish();
            return;
        }
        // A press inside a menu waits for its release.
        if (try menus.press(c, handler)) {
            try c.refreshAll();
            try c.finish();
            return;
        }
        const slop = c.cfg.slop * c.screen.runtime.scale;
        s.* = .{ .id = id, .active = true, .last_x = x, .last_y = y };
        s.tracker = input.Tracker.init(.{
            .max_tap_distance = slop,
            .max_tap_time = 0.3,
            .min_swipe_distance = slop,
            .max_swipe_time = 0.5,
            .move_threshold = slop * slop,
        });
        s.tracker.down(pos(x, y), c.time, false);
        var target: ?u32 = null;
        if (handler) |h| {
            // A control captures one pointer: a second pointer on a pressed button or a held scroll view is ignored
            // until the first releases or cancels, so one press is at most one click and a drag has one driver.
            if (c.findPress(h)) |p| if (c.enabled(c.list.items[p].id) and !c.isCaptured(p, null)) {
                target = p;
                s.over = true;
                switch (c.list.items[p].kind) {
                    .slider, .color_area, .divider => s.slide = p,
                    .draggable => {
                        s.press = p;
                        s.drag = p;
                    },
                    .number_field => {
                        // A scrub is a drag of the field: `drag` carries it, a click that never drags edits.
                        s.press = p;
                        s.drag = p;
                        widgets.beginScrub(c, p);
                        props.beginScrub(c, p);
                    },
                    .tree_view => {
                        // A drag of a row reorders (a mouse gesture; `tree.Options.reorder` off leaves it to scrolling).
                        s.press = p;
                        if (tree.reorders(c, p)) s.drag = p;
                    },
                    else => s.press = p,
                }
            } else if (!c.enabled(c.list.items[p].id)) btn.cue(c, p, .rejected);
            // A number field scrubs horizontally and leaves a mostly vertical drag to the scroll view around it.
            if ((s.drag == null or c.list.items[s.drag.?].kind == .number_field) and s.slide == null) if (c.findScroll(h)) |sc| if (c.enabled(c.list.items[sc].id) and !c.isCaptured(null, sc)) {
                s.scroll = sc;
                c.list.items[sc].scroll.stop();
            };
            if (target) |p| {
                const kind = c.list.items[p].kind;
                if (kind == .text_input) {
                    // Inside a scroll view the press may become a scroll: focus and `pressed` wait for the release.
                    if (s.scroll != null) s.deferred = true else try c.setFocus(p);
                } else if (takesPressFocus(kind)) try c.setFocus(p);
            }
        }
        if (c.focus_ctl) |f| if (takesPressFocus(c.list.items[f].kind) and target != f) try c.setFocus(null);
        if (target) |p| if (!s.deferred) c.emit(.{ .kind = .pressed, .node = c.list.items[p].id, .pointer = id, .x = x, .y = y });
        if (target) |p| if (c.list.items[p].kind == .button) try btn.begin(c, &s.live, p, id, x, y, s.scroll != null);
        if (target) |p| if (c.list.items[p].kind == .tree_view) {
            try tree.press(c, p, handler.?);
            // A press on an expander or on blank space below the rows drags nothing.
            if (!tree.hasPress(c, p)) s.drag = null;
        };
        if (s.slide) |p| s.grab = try c.slidePress(p, handler.?, x, y);
        try c.refreshAll();
        try c.finish();
    }

    /// A pressed pointer moved. A pointer that is not down is ignored: use `hover` for the mouse.
    pub fn pointerMove(c: *Controls, id: u32, x: f32, y: f32) Error!void {
        c.gt.move(c, id, x, y);
        if (c.cfg.device == .mouse or c.menus.down) try menus.hover(c, x, y);
        const at = try c.underAt(x, y);
        const under = at.ctl;
        if (c.cfg.device == .mouse) c.setHover(at);
        if (c.slotFor(id)) |s| {
            s.tracker.move(pos(x, y), c.time);
            s.over = if (s.press) |p| under == p else false;
            if (!s.over and (s.live.active or s.live.wait)) if (s.press) |p| btn.interrupt(c, &s.live, p, id);
            if (s.slide) |p| try c.slideMove(p, x, y, s.grab);
            if (s.drag) |dp| if (!s.dragging and s.scroll != null and c.list.items[dp].kind == .number_field and s.tracker.isMoved()) {
                const start = s.tracker.start;
                if (@abs(y - start.y) > @abs(x - start.x)) {
                    // Handed to the scroll view: the scrub is over before it began.
                    try props.endScrub(c, dp);
                    s.drag = null;
                }
            };
            if (s.drag != null and !s.dragging and s.tracker.isMoved()) {
                s.dragging = true;
                s.last_x = s.tracker.start.x;
                s.last_y = s.tracker.start.y;
                const p = s.drag.?;
                s.press = null;
                s.over = false;
                const node = c.list.items[p].id;
                c.emit(.{ .kind = .canceled, .node = node, .pointer = id, .x = x, .y = y });
                switch (c.list.items[p].kind) {
                    .draggable => c.emit(.{ .kind = .drag_start, .node = node, .pointer = id, .x = s.last_x, .y = s.last_y }),
                    .tree_view => tree.dragBegin(c, p),
                    else => {},
                }
            }
            if (s.dragging) {
                const p = s.drag.?;
                if (c.list.items[p].kind == .number_field) {
                    try widgets.scrub(c, p, x - s.last_x);
                } else if (c.list.items[p].kind == .tree_view) {
                    try tree.dragMove(c, p, x, y);
                } else c.emit(.{ .kind = .drag, .node = c.list.items[p].id, .pointer = id, .x = x, .y = y, .dx = x - s.last_x, .dy = y - s.last_y });
                s.last_x = x;
                s.last_y = y;
            }
            if (!s.scrolling and !s.dragging and s.scroll != null and s.tracker.isMoved()) {
                s.scrolling = true;
                s.last_x = s.tracker.start.x;
                s.last_y = s.tracker.start.y;
                c.list.items[s.scroll.?].scroll.beginDrag();
                c.list.items[s.scroll.?].list.pin = null;
                if (s.press) |p| {
                    s.press = null;
                    s.over = false;
                    if (!s.deferred) btn.cancel(c, &s.live, p, id, x, y);
                }
            }
            if (s.scrolling) {
                const scale = c.screen.runtime.scale;
                c.list.items[s.scroll.?].scroll.drag((x - s.last_x) / scale, (y - s.last_y) / scale);
                s.last_x = x;
                s.last_y = y;
            }
        }
        try c.refreshAll();
        try c.finish();
    }

    pub fn pointerUp(c: *Controls, id: u32, x: f32, y: f32) Error!void {
        c.gt.begin();
        defer c.gt.end();
        c.gt.release(c, id, x, y, false);
        if (try menus.release(c, x, y)) {
            try c.refreshAll();
            try c.finish();
            return;
        }
        const at = try c.underAt(x, y);
        const under = at.ctl;
        const field = c.pressedField(id);
        if (c.slotFor(id)) |s| {
            _ = s.tracker.up(pos(x, y), c.time);
            s.active = false;
            if (s.slide) |p| {
                try c.slideEnd(p);
            } else if (s.dragging) {
                const p = s.drag.?;
                if (c.list.items[p].kind == .number_field) {
                    widgets.commit(c, p);
                } else if (c.list.items[p].kind == .tree_view) {
                    try tree.dragEnd(c, p, x, y);
                } else c.emit(.{ .kind = .drag_end, .node = c.list.items[p].id, .pointer = id, .x = x, .y = y });
            } else if (s.scrolling) {
                c.list.items[s.scroll.?].scroll.release(c.cfg.scroll);
            } else if (s.press) |p| {
                const ctl = &c.list.items[p];
                const inside = under == p and c.enabled(ctl.id);
                if (inside) {
                    if (s.deferred) {
                        try c.setFocus(p);
                        c.emit(.{ .kind = .pressed, .node = ctl.id, .pointer = id, .x = x, .y = y });
                    }
                    // A hold never clicks and a repeat clicked on the press: only `tap` clicks on the release.
                    if (ctl.kind == .button and ctl.behavior != .tap) try btn.release(c, &s.live, p, id, x, y, true) else try c.activate(p, id, x, y);
                } else if (!s.deferred) btn.cancel(c, &s.live, p, id, x, y);
            }
        }
        if (field) |f| try props.endScrub(c, f);
        if (c.cfg.device == .mouse) c.setHover(at);
        try c.refreshAll();
        try c.finish();
    }

    /// The number field a pointer pressed, if any.
    fn pressedField(c: *Controls, id: u32) ?u32 {
        const s = c.slotFor(id) orelse return null;
        const p = s.drag orelse return null;
        return if (c.list.items[p].kind == .number_field) p else null;
    }

    /// The pointer was taken away (window focus lost, gesture stolen): no click, no fling.
    pub fn pointerCancel(c: *Controls, id: u32) Error!void {
        c.gt.begin();
        defer c.gt.end();
        c.gt.release(c, id, 0, 0, true);
        const field = c.pressedField(id);
        defer if (field) |f| props.endScrub(c, f) catch {};
        menus.cancel(c);
        if (c.slotFor(id)) |s| {
            s.tracker.cancel();
            s.active = false;
            if (s.scrolling) {
                const m = &c.list.items[s.scroll.?].scroll;
                m.dragging = false;
                m.stop();
            }
            if (s.slide) |p| try c.slideEnd(p);
            if (s.dragging) {
                const p = s.drag.?;
                if (c.list.items[p].kind == .number_field) {
                    widgets.commit(c, p);
                } else if (c.list.items[p].kind == .tree_view) {
                    tree.dragCancel(c, p);
                } else c.emit(.{ .kind = .drag_end, .node = c.list.items[p].id, .pointer = id, .x = s.last_x, .y = s.last_y, .canceled = true });
            }
            if (s.press) |p| if (!s.deferred) btn.cancel(c, &s.live, p, id, 0, 0);
        }
        try c.refreshAll();
        try c.finish();
    }

    /// A press on a control that follows the pointer at once (slider thumb, colour area, splitter divider): returns the
    /// grab offset for `slideMove`.
    fn slidePress(c: *Controls, ci: u32, handler: Id, x: f32, y: f32) Error!f32 {
        return switch (c.list.items[ci].kind) {
            .color_area => color.press(c, ci, x, y),
            .divider => panels.press(c, ci, x, y),
            else => widgets.sliderPress(c, ci, handler, x, y),
        };
    }

    fn slideMove(c: *Controls, ci: u32, x: f32, y: f32, grab: f32) Error!void {
        switch (c.list.items[ci].kind) {
            .color_area => try color.move(c, ci, x, y),
            .divider => try panels.move(c, ci, x, y, grab),
            else => try widgets.sliderMove(c, ci, x, y, grab),
        }
    }

    fn slideEnd(c: *Controls, ci: u32) Error!void {
        switch (c.list.items[ci].kind) {
            .color_area => color.release(c, ci),
            .divider => try panels.release(c, ci),
            else => widgets.commit(c, ci),
        }
    }

    /// A mouse with no button down is at (`x`, `y`): highlights the control under it and, after `tooltip_delay`, shows
    /// its tooltip. Ignored for touch.
    pub fn hover(c: *Controls, x: f32, y: f32) Error!void {
        c.gt.begin();
        defer c.gt.end();
        if (c.cfg.auto_device and c.cfg.device != .mouse) try c.applyDevice(.mouse);
        if (c.cfg.device != .mouse) return;
        try menus.hover(c, x, y);
        const at = try c.underAt(x, y);
        c.setHover(at);
        try props.hoverSync(c, at.ctl);
        try widgets.tipHover(c, at.ctl, x, y);
        c.gt.hover(c, x, y, if (widgets.insideScope(c, at.handler)) at.handler else null);
        try c.refreshAll();
        try c.finish();
    }

    /// The mouse left the window.
    pub fn hoverLeave(c: *Controls) Error!void {
        c.gt.begin();
        defer c.gt.end();
        c.setHover(.{ .ctl = null, .handler = null });
        try widgets.tipHover(c, null, 0, 0);
        c.gt.leave(c);
        try c.refreshAll();
        try c.finish();
    }

    /// `pointerDown` from a known device: with `Config.auto_device` the device follows (a finger shows no hover, a
    /// mouse does), without it the press just goes through.
    pub fn pointerDownAs(c: *Controls, device: Device, id: u32, x: f32, y: f32) Error!void {
        c.gt.begin();
        defer c.gt.end();
        if (c.cfg.auto_device and c.cfg.device != device) try c.applyDevice(device);
        try c.pointerDown(id, x, y);
    }

    pub fn setDevice(c: *Controls, device: Device) Error!void {
        c.gt.begin();
        defer c.gt.end();
        try c.applyDevice(device);
        if (c.gt.takeDeferred()) |e| return e;
    }

    /// `setDevice` inside an input call: a tooltip error is left for the enclosing call's `finish`.
    fn applyDevice(c: *Controls, device: Device) Error!void {
        c.cfg.device = device;
        if (device == .touch) {
            c.setHover(.{ .ctl = null, .handler = null });
            try widgets.hideTip(c);
        }
        c.gt.deviceChanged(c);
        try c.refreshAll();
    }

    /// The modifier keys held with the pointer, for Ctrl and Shift clicks in a multi-select list and Shift scrubbing
    /// a number field. The host sets it before the pointer events it applies to.
    pub fn setPointerMods(c: *Controls, mods: Mods) void {
        c.mods = mods;
    }

    /// Scrolls the scroll view under (`x`, `y`) by (`dx`, `dy`) canvas pixels, positive towards the end of the
    /// content (a mouse wheel notch is typically `-notches * 48`). A focused slider or number field under the point
    /// steps one notch instead (up raises the value).
    pub fn wheel(c: *Controls, x: f32, y: f32, dx: f32, dy: f32) Error!void {
        const h = try c.hitAt(x, y) orelse return;
        if (!widgets.insideScope(c, h)) return;
        // A scrub in progress keeps its row: rows rebound under it would take the edit to another property.
        for (c.slots) |s| if (s.active and s.dragging and s.drag != null and c.list.items[s.drag.?].kind == .number_field) return;
        if (c.focus_ctl) |f| {
            const ctl = c.list.items[f];
            if ((ctl.kind == .slider or ctl.kind == .number_field) and c.enabled(ctl.id) and isWithin(&c.screen.runtime, h, ctl.id)) {
                try widgets.wheelValue(c, f, dy);
                return;
            }
        }
        const sc = c.findScroll(h) orelse return;
        if (!c.enabled(c.list.items[sc].id)) return;
        const m = &c.list.items[sc].scroll;
        c.list.items[sc].list.pin = null;
        m.scrollTo(m.x + dx, m.y + dy);
        try c.finish();
    }

    // ── activation ───────────────────────────────────────────────────────────────────────────

    /// Internal: shared with `button.zig`, not part of the API.
    pub fn activate(c: *Controls, ci: u32, pointer: u32, x: f32, y: f32) Error!void {
        const ctl = &c.list.items[ci];
        switch (ctl.kind) {
            .tab_group, .scroll_view, .slider, .menu_bar, .splitter, .color_picker, .color_area => {},
            .divider => if (c.controlOf(ctl.owner)) |sp| try panels.toggleCollapse(c, sp),
            .number_field => c.emit(.{ .kind = .edit_request, .node = ctl.id, .pointer = pointer, .x = x, .y = y }),
            .list_view => try lists.clickRow(c, ci, x, y),
            .tree_view => try tree.click(c, ci, x, y),
            .property_grid => try props.click(c, ci, x, y),
            .dropdown => {
                c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y });
                try widgets.openDropdown(c, ci);
            },
            .text_input, .draggable => c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y }),
            .button => {
                c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y });
                btn.cue(c, ci, .click);
                try c.selectTabFor(ctl.id);
                try menus.barClicked(c, ctl.id);
                try color.swatchClicked(c, ctl.id);
            },
            .toggle, .check_box => {
                c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y });
                const next: ?bool = if (ctl.three_state)
                    (if (ctl.checked == false) true else if (ctl.checked == true) null else false)
                else
                    ctl.checked != true;
                try c.setCheckedAt(ci, next);
            },
            .radio_button => {
                c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y });
                try c.setCheckedAt(ci, true);
            },
        }
    }

    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn isWithin(rt: *const Tree, node: Id, ancestor: Id) bool {
        const top = rt.slot(ancestor) orelse return false;
        var cur: ?Index = rt.slot(node);
        while (cur) |index| : (cur = rt.nodes[index].parent) if (index == top) return true;
        return false;
    }

    fn selectTabFor(c: *Controls, button: Id) Error!void {
        const rt = &c.screen.runtime;
        for (c.list.items, 0..) |g, gi| {
            if (g.kind != .tab_group) continue;
            for (g.tabs, 0..) |t, i| if (isWithin(rt, button, t)) {
                try c.selectTabAt(@intCast(gi), @intCast(i));
                return;
            };
        }
    }

    fn tabState(dialect: Dialect, i: usize, buf: *[64]u8) struct { []const u8, []const u8 } {
        const state = (if (dialect == .gum) std.fmt.bufPrint(buf, "Tab{d}", .{i + 1}) else std.fmt.bufPrint(buf, "tab{d}", .{i + 1})) catch unreachable;
        return .{ if (dialect == .gum) "TabCategory" else "tab_group", state };
    }

    fn selectTabAt(c: *Controls, gi: u32, i: u32) Error!void {
        const g = &c.list.items[gi];
        if (g.selected == i) return;
        g.selected = i;
        var buf: [64]u8 = undefined;
        for (candidates(g.dialect)) |dialect| {
            const named = tabState(dialect, i, &buf);
            if (try c.setState(g.id, named[0], named[1])) {
                if (g.dialect == .auto) g.dialect = dialect;
                break;
            }
        }
        c.emit(.{ .kind = .selected, .node = g.id, .index = i });
    }

    fn parentOf(c: *const Controls, id: Id) ?Index {
        const rt = &c.screen.runtime;
        return rt.nodes[rt.slot(id) orelse return null].parent;
    }

    fn sameGroup(c: *const Controls, a: *const Control, b: *const Control) bool {
        return a.kind == .radio_button and b.kind == .radio_button and c.parentOf(a.id) == c.parentOf(b.id) and
            std.mem.eql(u8, a.group, b.group);
    }

    /// Internal: shared with `props.zig`, not part of the API. The visual follows at the end of `finish` when
    /// `need_refresh` is set.
    pub fn setCheckedAt(c: *Controls, ci: u32, v: ?bool) Error!void {
        const ctl = &c.list.items[ci];
        if (ctl.checked == v) return;
        ctl.checked = v;
        ctl.applied = null;
        const node = ctl.id;
        var index: u32 = 0;
        if (ctl.kind == .radio_button and v == true) {
            // position within the group in tree order, then uncheck the others
            var before: u32 = 0;
            var seen_self = false;
            for (c.list.items, 0..) |*o, oi| {
                if (oi == ci) {
                    seen_self = true;
                    continue;
                }
                if (!c.sameGroup(&c.list.items[ci], o)) continue;
                if (!seen_self) before += 1;
                if (o.checked == true) try c.setCheckedAt(@intCast(oi), false);
            }
            index = before;
        }
        c.emit(.{ .kind = .toggled, .node = node, .checked = v });
        if (c.list.items[ci].kind == .radio_button and v == true) c.emit(.{ .kind = .selected, .node = node, .index = index });
    }

    // ── keyboard and focus ───────────────────────────────────────────────────────────────────

    /// Handles a key press; returns whether it was consumed. See the module comment for the keys.
    pub fn key(c: *Controls, k: Key, mods: Mods) Error!bool {
        c.gt.begin();
        defer c.gt.end();
        if (k == .escape and try c.gt.back(c)) return true;
        const before = c.focus_ctl;
        const consumed = try c.keyImpl(k, mods) or try c.arrowFocus(k, mods);
        // A keyboard or controller move of the focus is the focus trigger of the global tooltip.
        if (c.focus_ctl != before) try c.gt.focusChanged(c);
        return consumed;
    }

    fn keyImpl(c: *Controls, k: Key, mods: Mods) Error!bool {
        try c.validateFocus();
        if (try menus.key(c, k, mods)) {
            try c.refreshAll();
            try c.finish();
            return true;
        }
        if (k == .escape and c.popup_len > 0) {
            try widgets.closeTop(c);
            return true;
        }
        if (k == .tab) return c.moveFocus(mods.shift);
        const f = c.focus_ctl orelse return false;
        const ctl = &c.list.items[f];
        if (k == .escape) {
            try c.setFocus(null);
            return true;
        }
        if (ctl.kind == .text_input) return false;
        switch (ctl.kind) {
            .slider, .number_field => if (try widgets.valueKey(c, f, k)) return true,
            .list_view => return lists.listKey(c, f, k, mods),
            .tree_view => return tree.key(c, f, k, mods),
            .divider => if (try panels.key(c, f, k, mods)) return true,
            .dropdown => if (k == .down) {
                try widgets.openDropdown(c, f);
                return true;
            },
            else => {},
        }
        switch (k) {
            .enter, .space => {
                if (ctl.kind == .button and ctl.behavior != .tap) {
                    // The OS repeating the key while it is down must not begin the press again.
                    // A button a pointer holds is not pressed a second time.
                    if (c.kb_ci == null and !c.isCaptured(f, null)) try btn.keyBegin(c, f, k);
                    try c.refreshAll();
                    try c.finish();
                    return true;
                }
                try c.activate(f, 0, 0, 0);
                try c.refreshAll();
                try c.finish();
                return true;
            },
            .left, .up => return c.arrow(f, true),
            .right, .down => return c.arrow(f, false),
            else => return false,
        }
    }

    /// The key that began a keyboard hold or repeat (Enter or Space on a focused hold-to-confirm or repeat button) went
    /// up: the hold completes or cancels, the repeat stops. Returns whether it ended one. A host that never calls it
    /// leaves keyboard holds running until the focus moves or a pointer goes down.
    pub fn keyUp(c: *Controls, k: Key) Error!bool {
        if (c.kb_ci == null or c.kb_key != k) return false;
        try btn.keyEnd(c);
        try c.refreshAll();
        try c.finish();
        return true;
    }

    fn arrowFocus(c: *Controls, k: Key, mods: Mods) Error!bool {
        if (!c.cfg.arrow_focus or mods.shift or mods.ctrl or mods.alt) return false;
        const dir: Dir = switch (k) {
            .up => .up,
            .down => .down,
            .left => .left,
            .right => .right,
            else => return false,
        };
        if (c.focus_ctl) |f| if (c.list.items[f].kind == .text_input) return false;
        return c.navigate(dir);
    }

    /// One press of a gamepad or keyboard action; returns whether the UI used it. A direction goes to what has the focus
    /// when that control uses it (a slider along its axis, the rows of a list view, a tree view's keys, an open menu),
    /// and otherwise `navigate` moves the focus; with no focus yet, the first control takes it. `activate` is Enter on
    /// the focused control. `back` closes the top tooltip, menu or popup, or ends a text input's focus, and returns false
    /// when there was nothing to close: the game then goes back itself. Call it again for a held direction's repeats.
    pub fn nav(c: *Controls, n: Nav) Error!bool {
        c.gt.begin();
        defer c.gt.end();
        const before = c.focus_ctl;
        const consumed = try c.navImpl(n);
        if (c.focus_ctl != before) try c.gt.focusChanged(c);
        return consumed;
    }

    /// The release of `activate` (A, Enter, Space): ends a hold or a repeat the press began, like `keyUp`. Any other
    /// action returns false.
    pub fn navUp(c: *Controls, n: Nav) Error!bool {
        return n == .activate and try c.keyUp(.enter);
    }

    /// `nav` for an action that came from the keyboard (`host.pad.Step.from_key`): a text input that has the focus owns
    /// the arrow keys, Enter and Space, so they are not used. `back` still is.
    pub fn navKey(c: *Controls, n: Nav) Error!bool {
        if (n != .back) if (c.focus_ctl) |f| if (c.list.items[f].kind == .text_input) return false;
        return c.nav(n);
    }

    fn navImpl(c: *Controls, n: Nav) Error!bool {
        const k: Key = switch (n) {
            .activate => return c.keyImpl(.enter, .{}),
            .back => return c.navBack(),
            .up => .up,
            .down => .down,
            .left => .left,
            .right => .right,
        };
        try c.validateFocus();
        if (try menus.key(c, k, .{})) {
            try c.refreshAll();
            try c.finish();
            return true;
        }
        const vertical = k == .up or k == .down;
        if (c.focus_ctl) |f| switch (c.list.items[f].kind) {
            // A slider keeps the keys along its own axis; the other two leave it.
            .slider => if (vertical == widgets.isVertical(c, f) and try widgets.valueKey(c, f, k)) return true,
            // A list or tree keeps a key only when it moved, expanded or collapsed something: at the ends, on an empty
            // list or on a leaf with left or right the focus leaves.
            .list_view, .tree_view => if (c.list.items[f].kind == .tree_view or vertical) {
                const before = c.rowState(f);
                const used = if (c.list.items[f].kind == .tree_view) try tree.key(c, f, k, .{}) else try lists.listKey(c, f, k, .{});
                if (used and !std.meta.eql(before, c.rowState(f))) return true;
            },
            else => {},
        };
        return c.navigate(switch (k) {
            .up => .up,
            .down => .down,
            .left => .left,
            else => .right,
        });
    }

    /// What a key can change in a list or tree view: the cursor or active row, whether it is expanded and the number of visible rows.
    fn rowState(c: *const Controls, f: u32) struct { cursor: ?u32, active: ?u32, expanded: bool, count: u32 } {
        const ctl = &c.list.items[f];
        const t = ctl.tree orelse return .{ .cursor = ctl.list.cursor, .active = null, .expanded = false, .count = ctl.list.count };
        // A lazily filled node expands before it has rows, so its `expanded` flag is part of the state.
        const expanded = if (t.active) |a| t.nodes[a].expanded else false;
        return .{ .cursor = ctl.list.cursor, .active = t.active, .expanded = expanded, .count = ctl.list.count };
    }

    fn navBack(c: *Controls) Error!bool {
        if (try c.gt.back(c)) return true;
        try c.validateFocus();
        if (try menus.key(c, .escape, .{})) {
            try c.refreshAll();
            try c.finish();
            return true;
        }
        if (c.popup_len > 0) {
            try widgets.closeTop(c);
            return true;
        }
        const f = c.focus_ctl orelse return false;
        if (c.list.items[f].kind != .text_input) return false;
        try c.setFocus(null);
        return true;
    }

    /// Moves the focus to the nearest focusable control in a direction and scrolls it into view; returns whether one
    /// took it. With no focus yet the first focusable control (tree order) takes it, whatever the direction. A control
    /// is a candidate when it lies further along `dir` than the focused one (its centre and its far edge). One that
    /// overlaps the focused one across `dir` always beats one that does not, so a grid with a gap in it moves straight
    /// over the gap and never to a diagonal. The nearest wins by the gap along `dir`, plus a quarter of the offset between
    /// the centres, which picks the cell it overlaps most in a ragged row. Nothing wraps. A modal
    /// popup keeps the search inside it. To send a direction somewhere the layout would not, check `focused` and call
    /// `focus` before `nav`.
    pub fn navigate(c: *Controls, dir: Dir) Error!bool {
        try c.validateFocus();
        const rt = &c.screen.runtime;
        const modal = widgets.modalNode(c);
        const scope: Index = if (modal) |m| rt.slot(m) orelse 0 else 0;
        const here: ?ui.draw.Rect = if (c.focus_ctl) |f| (try c.screen.read(c.list.items[f].id)).rect else null;
        var best: ?u32 = null;
        var best_score: ?NavScore = null;
        var i: ?Index = scope;
        while (i) |index| : (i = nextInSubtree(rt, scope, index)) {
            const ci = c.by_id.get(rt.publicId(index)) orelse continue;
            if (ci == c.focus_ctl or !c.focusable(ci)) continue;
            const from = here orelse {
                best = ci;
                break;
            };
            const score = navScore(from, (try c.screen.read(c.list.items[ci].id)).rect, dir) orelse continue;
            if (score.beats(best_score)) {
                best = ci;
                best_score = score;
            }
        }
        const t = best orelse return false;
        try c.setFocus(t);
        try widgets.reveal(c, t);
        return true;
    }

    /// The focused control's node.
    pub fn focused(c: *const Controls) ?Id {
        const id = c.list.items[c.focus_ctl orelse return null].id;
        return if (c.screen.runtime.slot(id) != null) id else null;
    }

    /// Focuses a bound, enabled, visible, focusable control and scrolls the scroll views around it to show it (a pointer
    /// press does not scroll: the control is under the pointer). Returns whether it took the focus.
    pub fn focus(c: *Controls, id: Id) Error!bool {
        const ci = c.controlOf(id) orelse return false;
        if (!c.focusable(ci)) return false;
        try c.setFocus(ci);
        try widgets.reveal(c, ci);
        return true;
    }

    /// Drops the focus (a text input's included).
    pub fn blur(c: *Controls) Error!void {
        try c.setFocus(null);
    }

    fn setFocus(c: *Controls, ci: ?u32) Error!void {
        if (c.focus_ctl == ci) return;
        if (c.kb_ci != null) try btn.keyEnd(c);
        if (c.focus_ctl) |old| c.emit(.{ .kind = .focus_changed, .node = c.list.items[old].id });
        c.focus_ctl = ci;
        if (ci) |now| {
            // A control with the focus takes the keyboard from the menu bar.
            c.menus.bar_focus = null;
            c.emit(.{ .kind = .focus_changed, .node = c.list.items[now].id, .focused = true });
        }
        try c.refreshAll();
    }

    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn visible(c: *const Controls, id: Id) bool {
        const rt = &c.screen.runtime;
        var cur: ?Index = rt.slot(id);
        if (cur == null) return false;
        while (cur) |index| : (cur = rt.nodes[index].parent) if (!rt.nodes[index].p.visible) return false;
        return true;
    }

    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn focusable(c: *const Controls, ci: u32) bool {
        const ctl = &c.list.items[ci];
        return isFocusKind(ctl.kind) and c.enabled(ctl.id) and c.visible(ctl.id);
    }

    /// Drops a focus that is disabled, hidden or outside the open modal popup, so the next move starts from the first control
    /// of the popup.
    fn validateFocus(c: *Controls) Error!void {
        const f = c.focus_ctl orelse return;
        if (!widgets.focusInside(c, c.list.items[f].id) or !c.focusable(f)) try c.setFocus(null);
    }

    fn moveFocus(c: *Controls, back: bool) Error!bool {
        const rt = &c.screen.runtime;
        var first: ?u32 = null;
        var last: ?u32 = null;
        var before: ?u32 = null;
        var after: ?u32 = null;
        var seen = false;
        // A modal popup traps the chain.
        const scope: Index = if (widgets.modalNode(c)) |m| rt.slot(m) orelse 0 else 0;
        var i: ?Index = scope;
        while (i) |index| : (i = nextInSubtree(rt, scope, index)) {
            const ci = c.by_id.get(rt.publicId(index)) orelse continue;
            if (!c.focusable(ci)) continue;
            if (first == null) first = ci;
            last = ci;
            if (c.focus_ctl == ci) {
                seen = true;
            } else if (!seen) {
                before = ci;
            } else if (after == null) after = ci;
        }
        const target = if (back) before orelse last else after orelse first;
        const t = target orelse return false;
        try c.setFocus(t);
        try widgets.reveal(c, t);
        return true;
    }

    /// Moves within the radio group or tab group of control `f`. `back` goes to the previous member.
    fn arrow(c: *Controls, f: u32, back: bool) Error!bool {
        const rt = &c.screen.runtime;
        const cur = &c.list.items[f];
        if (cur.kind == .radio_button) {
            const parent = rt.nodes[rt.slot(cur.id) orelse return false].parent orelse return false;
            var prev: ?u32 = null;
            var next: ?u32 = null;
            var first: ?u32 = null;
            var last: ?u32 = null;
            var seen = false;
            var child = rt.nodes[parent].first;
            while (child) |index| : (child = rt.nodes[index].next) {
                const ci = c.by_id.get(rt.publicId(index)) orelse continue;
                if (!c.sameGroup(cur, &c.list.items[ci]) or !c.focusable(ci)) continue;
                if (first == null) first = ci;
                last = ci;
                if (ci == f) {
                    seen = true;
                } else if (!seen) {
                    prev = ci;
                } else if (next == null) next = ci;
            }
            const t = (if (back) prev orelse last else next orelse first) orelse return false;
            try c.setFocus(t);
            try widgets.reveal(c, t);
            try c.setCheckedAt(t, true);
            try c.refreshAll();
            return true;
        }
        for (c.list.items, 0..) |g, gi| {
            if (g.kind != .tab_group) continue;
            const at = for (g.tabs, 0..) |t, i| {
                if (isWithin(rt, cur.id, t)) break i;
            } else continue;
            // The next enabled, visible tab in that direction, wrapping; the tab itself is not a candidate.
            const count = g.tabs.len;
            var hop: usize = 1;
            while (hop < count) : (hop += 1) {
                const n = if (back) (at + count - hop) % count else (at + hop) % count;
                const tab = c.controlOf(g.tabs[n]) orelse continue;
                if (!c.focusable(tab)) continue;
                try c.setFocus(tab);
                try widgets.reveal(c, tab);
                try c.selectTabAt(@intCast(gi), @intCast(n));
                return true;
            }
            return false;
        }
        return false;
    }

    // ── lifetime of bindings ─────────────────────────────────────────────────────────────────

    /// The new index of control `old` once the dropped ones are gone, or null when it is dropped itself.
    fn survivor(c: *const Controls, old: ?u32) ?u32 {
        const o = old orelse return null;
        if (c.list.items[o].drop) return null;
        var before: u32 = 0;
        for (c.list.items[0..o]) |ctl| before += @intFromBool(ctl.drop);
        return o - before;
    }

    /// Unbinds the controls in the subtree of `root` and every control whose node is gone, with their `setEnabled`
    /// flags; clears the focus, hover and pressed pointers that pointed at them (a lost focus raises `focus_changed`).
    /// Call it for a runtime item before `Screen.removeItem`, or after it (then `root` is stale and only the dead
    /// controls go). The controls that stay keep their order.
    pub fn forget(c: *Controls, root: Id) Error!void {
        const rt = &c.screen.runtime;
        const live_root = rt.slot(root) != null;
        var any = false;
        for (c.list.items) |*ctl| {
            ctl.drop = rt.slot(ctl.id) == null or (live_root and isWithin(rt, ctl.id, root));
            any = any or ctl.drop;
        }
        var again = true;
        while (again) {
            again = false;
            var it = c.flags.iterator();
            while (it.next()) |e| {
                if (rt.slot(e.key_ptr.*) != null and !(live_root and isWithin(rt, e.key_ptr.*, root))) continue;
                if (e.value_ptr.off) c.off_count -= 1;
                c.freePath(e.value_ptr.path);
                c.flags.removeByPtr(e.key_ptr);
                again = true;
                break;
            }
        }
        // A dropped dropdown takes its open popup with it, and its list falls back to plain clicks.
        for (c.list.items) |*ctl| {
            if (ctl.kind == .dropdown and ctl.drop) if (ctl.dropdown.popup) |popup| try widgets.closePopupBlurring(c, popup);
        }
        for (c.list.items) |*ctl| if (ctl.kind == .list_view) if (ctl.list.owner) |owner| {
            if (c.by_id.get(owner)) |oi| {
                if (!c.list.items[oi].drop) continue;
            }
            ctl.list.owner = null;
        };
        var kept: usize = 0;
        for (c.popups[0..c.popup_len]) |popup| {
            if (rt.slot(popup.node) == null or (live_root and isWithin(rt, popup.node, root))) continue;
            c.popups[kept] = popup;
            kept += 1;
        }
        c.popup_len = kept;
        try c.gt.forget(c, root);
        if (c.tip.node) |n| if (rt.slot(n) == null or (live_root and isWithin(rt, n, root))) {
            c.tip = .{};
        };
        // The menus lose their bar or popups: set them up again.
        {
            var gone = false;
            const st = &c.menus;
            if (st.bar) |b| gone = rt.slot(b) == null or (live_root and isWithin(rt, b, root));
            for (st.levels[0..st.level_len]) |l| {
                if (rt.slot(l.popup) == null or (live_root and isWithin(rt, l.popup, root))) gone = true;
            }
            if (gone) {
                // A menu left open would be an orphan modal popup.
                if (menus.isOpen(c)) try menus.close(c);
                menus.reset(c);
            }
        }
        if (!any) return;
        if (c.focus_ctl) |f| if (c.list.items[f].drop) c.emit(.{ .kind = .focus_changed, .node = c.list.items[f].id });
        // A keyboard press on a dropped button ends like a cancelled press; one on a button that stays follows its index.
        if (c.kb_ci) |k| {
            if (c.list.items[k].drop) {
                c.kb_ci = null;
                btn.cancel(c, &c.kb, k, 0, 0, 0);
            } else c.kb_ci = c.survivor(k);
        }
        c.focus_ctl = c.survivor(c.focus_ctl);
        c.hover_ctl = c.survivor(c.hover_ctl);
        c.tip.ctl = c.survivor(c.tip.ctl);
        for (&c.slots) |*s| {
            if (!s.active) continue;
            // What a pointer cancel would have said about a press or drag that dies with its control.
            if (s.dragging and c.survivor(s.drag) == null)
                c.emit(.{ .kind = .drag_end, .node = c.list.items[s.drag.?].id, .pointer = s.id, .x = s.last_x, .y = s.last_y, .canceled = true });
            if (s.press) |p| if (c.list.items[p].drop and !s.deferred) btn.cancel(c, &s.live, p, s.id, s.last_x, s.last_y);
            if (c.survivor(s.press) == null) {
                s.press = null;
                s.over = false;
                s.deferred = false;
            }
            if (s.scroll != null and c.survivor(s.scroll) == null) {
                s.scroll = null;
                s.scrolling = false;
            }
            if (s.drag != null and c.survivor(s.drag) == null) {
                s.drag = null;
                s.dragging = false;
            }
            if (s.slide != null and c.survivor(s.slide) == null) s.slide = null;
        }
        for (&c.slots) |*s| {
            if (!s.active) continue;
            s.press = c.survivor(s.press);
            s.scroll = c.survivor(s.scroll);
            s.drag = c.survivor(s.drag);
            s.slide = c.survivor(s.slide);
        }
        var w: usize = 0;
        for (c.list.items, 0..) |*ctl, i| {
            if (ctl.drop) {
                // The node may outlive its control: it returns to its rest pose.
                btn.clear(c, @intCast(i));
                c.release(ctl);
            } else {
                c.list.items[w] = ctl.*;
                w += 1;
            }
        }
        c.list.shrinkRetainingCapacity(w);
        c.by_id.clearRetainingCapacity();
        for (c.list.items, 0..) |ctl, i| c.by_id.putAssumeCapacity(ctl.id, @intCast(i));
        try c.refreshAll();
        try c.finish();
    }

    /// Re-binds the screen after a hot reload swapped it in place (see the module comment). On an error the controls
    /// are left partly bound: `deinit` them.
    pub fn rebind(c: *Controls) Error!void {
        const rt = &c.screen.runtime;
        var old = c.list;
        c.list = .empty;
        defer {
            for (old.items) |*o| c.release(o);
            old.deinit(c.gpa);
        }
        var old_flags = c.flags;
        c.flags = .empty;
        c.off_count = 0;
        defer {
            var it = old_flags.valueIterator();
            while (it.next()) |f| c.freePath(f.path);
            old_flags.deinit(c.gpa);
        }
        const focus_path: ?[]const u8 = if (c.focus_ctl) |f| old.items[f].path else null;
        c.by_id.clearRetainingCapacity();
        c.hover_ctl = null;
        c.focus_ctl = null;
        // The presses die with the old controls: their indices mean nothing in the new list.
        c.kb_ci = null;
        c.kb = .{};
        c.popup_len = 0;
        menus.reset(c);
        c.tip = .{};
        c.gt.rebind();
        for (&c.slots) |*s| s.active = false;
        try c.bindTree(rt.publicId(0));
        for (old.items) |*o| {
            if (!o.explicit) continue;
            const id = rt.find(o.path orelse continue) orelse continue;
            c.bindWith(id, o.kind, o.dialect, true) catch |err| switch (err) {
                error.MissingParts => {},
                else => return err,
            };
        }
        for (old.items) |*o| {
            const path = o.path orelse continue;
            const id = rt.find(path) orelse continue;
            const ci = c.by_id.get(id) orelse continue;
            const n = &c.list.items[ci];
            if (n.kind != o.kind or n.carried) continue;
            n.carried = true;
            n.behavior = o.behavior;
            n.feel = o.feel;
            if (o.feel != null) btn.adopt(c, ci, o.feel_rest, o.feel_used);
            n.checked = o.checked;
            n.three_state = o.three_state;
            if (n.group.len != 0) c.gpa.free(@constCast(n.group));
            n.group = o.group;
            o.group = "";
            n.scroll.x = o.scroll.x;
            n.scroll.y = o.scroll.y;
            n.tooltip = o.tooltip;
            if (n.kind == .dropdown) n.dropdown.selected = o.dropdown.selected;
            if (n.kind == .list_view) {
                n.list.cursor = o.list.cursor;
                if (o.list.multi) {
                    // The selection bits move to the new list; `setCount` resizes them.
                    n.list.multi = true;
                    n.list.bits = o.list.bits;
                    o.list.bits = &.{};
                    n.list.anchor = o.list.anchor;
                }
            }
            if (n.kind == .slider or n.kind == .number_field) {
                const ids = n.value;
                n.value = o.value;
                n.value.track = ids.track;
                n.value.thumb = ids.thumb;
                n.value.text = ids.text;
                if (n.kind == .number_field) try widgets.writeText(c, ci);
            }
            if (n.kind == .splitter) {
                const ids = n.split;
                n.split = o.split;
                n.split.first = ids.first;
                n.split.second = ids.second;
                n.split.divider = ids.divider;
                n.split.horizontal = ids.horizontal;
                if (n.split.configured) try panels.apply(c, ci);
            }
            if (n.kind == .color_picker) {
                n.picker.h = o.picker.h;
                n.picker.s = o.picker.s;
                n.picker.v = o.picker.v;
                n.picker.alpha_value = o.picker.alpha_value;
                n.picker.palette = o.picker.palette;
                try color.sync(c, ci);
            }
            if (n.kind == .tab_group) if (o.selected) |sel| if (sel < n.tabs.len) try c.selectTabAt(ci, sel);
        }
        var flags = old_flags.iterator();
        while (flags.next()) |e| {
            if (!e.value_ptr.off) continue;
            const id = rt.find(e.value_ptr.path orelse continue) orelse continue;
            try c.setEnabled(id, false);
        }
        if (focus_path) |path| if (rt.find(path)) |id| if (c.by_id.get(id)) |ci| if (c.focusable(ci)) {
            c.focus_ctl = ci;
        };
        c.clearEvents();
        // The game rebuilds its text inputs unfocused: tell it which control still has the focus.
        if (c.focus_ctl) |f| c.emit(.{ .kind = .focus_changed, .node = c.list.items[f].id, .focused = true });
        try c.refreshAll();
        try c.finish();
    }

    // ── programmatic API ─────────────────────────────────────────────────────────────────────

    /// What holding button `id` does (default `tap`). A different behaviour ends the button's running presses (pointer
    /// and keyboard) with the cancel events of the old one (`canceled`, and `hold_canceled` for a hold in progress); a
    /// pointer that is still down then does nothing more. The same behaviour changes nothing. Only buttons have
    /// behaviours; `InvalidValue` for another kind or for a behaviour with a negative or non-finite number.
    pub fn setBehavior(c: *Controls, id: Id, b: Behavior) Error!void {
        if (!b.valid()) return error.InvalidValue;
        const ci = c.controlOf(id) orelse return error.UnknownNode;
        if (c.list.items[ci].kind != .button) return error.InvalidValue;
        if (std.meta.eql(c.list.items[ci].behavior, b)) return;
        btn.endPresses(c, ci);
        c.list.items[ci].behavior = b;
        try c.refreshAll();
        try c.finish();
    }

    pub fn behaviorOf(c: *const Controls, id: Id) ?Behavior {
        return c.list.items[c.controlOf(id) orelse return null].behavior;
    }

    /// Gives button `id` a feel (null removes it: the node returns to its rest pose). `feel` is borrowed. The rest pose
    /// is read now, per channel: where a running motion on it ends, else the node's paint (`setFeelRest` changes it; call
    /// it after an intro or any game paint change on a channel the feel uses). The feel owns only the paint channels it
    /// uses; a feel it replaces first puts the node back to rest. Allocates
    /// to size the screen's motion bind table (`Screen.reserveMotionBinds`) for four channels per feel button; needs
    /// `setMotions` to animate (without a bank the poses apply at once). `InvalidValue` for a pose with a zero, negative
    /// or non-finite scale or a non-finite offset or rotation, or a negative or non-finite duration.
    pub fn setFeel(c: *Controls, id: Id, feel: ?*const Feel) Error!void {
        const ci = c.controlOf(id) orelse return error.UnknownNode;
        if (c.list.items[ci].kind != .button) return error.InvalidValue;
        if (feel) |f| if (!f.valid()) return error.InvalidValue;
        btn.clear(c, ci);
        const ctl = &c.list.items[ci];
        ctl.feel = null;
        ctl.feel_rest = .{};
        ctl.feel_used = .{};
        ctl.feel_state = .rest;
        if (feel) |f| {
            ctl.feel = f;
            errdefer ctl.feel = null;
            try btn.reserve(c);
            // The node moves to what it shows now (hovered, pressed) without a hover cue: the mouse did not just arrive.
            btn.install(c, ci, f, c.desired(ci).base);
        }
        ctl.applied = null;
        try c.refreshAll();
    }

    /// The rest pose of button `id`'s feel (the poses compose on it; a null tint is white). The node moves to it, with
    /// the current reaction on top. `InvalidValue` for a button without a feel or an invalid pose.
    pub fn setFeelRest(c: *Controls, id: Id, rest: Pose) Error!void {
        const ci = c.controlOf(id) orelse return error.UnknownNode;
        if (c.list.items[ci].kind != .button or c.list.items[ci].feel == null or !rest.valid()) return error.InvalidValue;
        btn.setRest(c, ci, rest);
    }

    /// The motion bank the feels run in. The host steps it (`bank.step(dt_game, dt_real)`, then `screen.applyMotions()`);
    /// it must outlive the controls and the screen (the screen's `deinit` releases its motions from the bank) and keep
    /// its address. Feel motions run on the real clock and carry `feel_user`.
    pub fn setMotions(c: *Controls, bank: ?*ui.motion_bind.Motions) void {
        c.motions = bank;
    }

    /// Binds `id` as a button with a behaviour and feel in one call.
    pub fn bindButton(c: *Controls, id: Id, b: Behavior, feel: ?*const Feel) Error!void {
        try c.bind(id, .button);
        try c.setBehavior(id, b);
        if (feel != null) try c.setFeel(id, feel);
    }

    /// `IsEnabled`: a disabled node disables the controls in its subtree (the `disabled` state) and drops their
    /// focus. The first `setEnabled(id, false)` of a node allocates (its path is kept for `rebind`); toggling it again
    /// does not.
    pub fn setEnabled(c: *Controls, id: Id, on: bool) Error!void {
        const rt = &c.screen.runtime;
        const index = rt.slot(id) orelse return error.UnknownNode;
        if (c.flags.getPtr(id)) |f| {
            if (f.off == !on) return;
            f.off = !on;
            if (on) c.off_count -= 1 else c.off_count += 1;
        } else if (!on) {
            const path = try c.pathOf(index);
            errdefer c.freePath(path);
            try c.flags.put(c.gpa, id, .{ .path = path, .off = true });
            c.off_count += 1;
        } else return;
        try c.validateFocus();
        try c.refreshAll();
    }

    pub fn isEnabled(c: *const Controls, id: Id) bool {
        return c.enabled(id);
    }

    fn enabled(c: *const Controls, id: Id) bool {
        const rt = &c.screen.runtime;
        var cur: ?Index = rt.slot(id);
        if (cur == null) return false;
        if (c.off_count == 0) return true;
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            if (c.flags.get(rt.publicId(index))) |f| if (f.off) return false;
        }
        return true;
    }

    /// `IsChecked` setter: raises `toggled` (and `selected` for a radio button) when it changes.
    pub fn setChecked(c: *Controls, id: Id, v: ?bool) Error!void {
        const ci = c.controlOf(id) orelse return;
        switch (c.list.items[ci].kind) {
            .toggle, .check_box, .radio_button => {},
            else => return,
        }
        try c.setCheckedAt(ci, v);
        try c.refreshAll();
    }

    pub fn checked(c: *const Controls, id: Id) ?bool {
        const ci = c.controlOf(id) orelse return false;
        return c.list.items[ci].checked;
    }

    pub fn setThreeState(c: *Controls, id: Id, three_state: bool) void {
        if (c.controlOf(id)) |ci| c.list.items[ci].three_state = three_state;
    }

    /// Radio buttons of one parent with the same name are exclusive (default ""). Allocates.
    pub fn setRadioGroup(c: *Controls, id: Id, name: []const u8) Error!void {
        const ci = c.controlOf(id) orelse return;
        const owned = try c.gpa.dupe(u8, name);
        if (c.list.items[ci].group.len != 0) c.gpa.free(@constCast(c.list.items[ci].group));
        c.list.items[ci].group = owned;
    }

    pub fn selectTab(c: *Controls, group: Id, index: u32) Error!void {
        const gi = c.controlOf(group) orelse return;
        const g = &c.list.items[gi];
        if (g.kind != .tab_group or index >= g.tabs.len) return;
        try c.selectTabAt(gi, index);
    }

    pub fn selectedTab(c: *const Controls, group: Id) ?u32 {
        return c.list.items[c.controlOf(group) orelse return null].selected;
    }

    pub fn scrollTo(c: *Controls, id: Id, x: f32, y: f32) Error!void {
        const ci = c.controlOf(id) orelse return;
        if (!scrolls(c.list.items[ci].kind)) return;
        c.list.items[ci].list.pin = null;
        c.list.items[ci].scroll.scrollTo(x, y);
        try c.finish();
    }

    /// The scroll offset in canvas pixels, after the last range update.
    pub fn scrollOffset(c: *const Controls, id: Id) ?[2]f32 {
        const ctl = c.list.items[c.controlOf(id) orelse return null];
        if (!scrolls(ctl.kind)) return null;
        return .{ ctl.scroll.x, ctl.scroll.y };
    }

    // ── widgets ──────────────────────────────────────────────────────────────────────────────

    /// Slider and number field: the range and the step (0 is continuous). Raises `value_changed` when the value had to
    /// move into the range.
    pub fn setRange(c: *Controls, id: Id, min: f32, max: f32, increment: f32) Error!void {
        try widgets.setRange(c, id, min, max, increment);
    }

    /// Sets the value (clamped, snapped to the step); raises `value_changed` when it changes.
    pub fn setValue(c: *Controls, id: Id, v: f32) Error!void {
        try widgets.setValue(c, id, v);
    }

    pub fn value(c: *const Controls, id: Id) ?f32 {
        return widgets.valueOf(c, id);
    }

    /// Number field: digits after the point.
    pub fn setDecimals(c: *Controls, id: Id, decimals: u8) Error!void {
        try widgets.setDecimals(c, id, decimals);
    }

    /// Slider: horizontal, vertical, or by the track's aspect (the default). A vertical slider grows upwards.
    pub fn setOrientation(c: *Controls, id: Id, o: widgets.Orientation) Error!void {
        try widgets.setOrientation(c, id, o);
    }

    /// Number field: canvas pixels of horizontal drag per step (default 8; ten times that with Shift).
    pub fn setScrub(c: *Controls, id: Id, px: f32) Error!void {
        try widgets.setScrub(c, id, px);
    }

    /// List view: creates the pool of rows of `component` (see `lists.RowsOptions`). Allocates. Fails with
    /// `NotLaidOut` for a hidden list without a pixel size unless `options.viewport` is given.
    pub fn setRows(c: *Controls, list: Id, component: []const u8, options: lists.RowsOptions) Error!void {
        try lists.setRows(c, list, component, options);
    }

    /// List view: the number of items.
    pub fn setCount(c: *Controls, list: Id, n: u32) Error!void {
        try lists.setCount(c, list, n);
    }

    /// List view of plain strings: the list fills each row's `Label`; the slice must outlive the list.
    pub fn setItems(c: *Controls, list: Id, items: []const []const u8) Error!void {
        try lists.setItems(c, list, items);
    }

    pub fn setMultiSelect(c: *Controls, list: Id, on: bool) Error!void {
        try lists.setMultiSelect(c, list, on);
    }

    /// The items that are on screen: `first` and how many.
    pub fn visibleRange(c: *Controls, list: Id) ?lists.Range {
        return lists.visibleRange(c, list);
    }

    /// The row node that shows item `index` now, if any.
    pub fn rowNode(c: *const Controls, list: Id, index: u32) ?Id {
        return lists.rowNode(c, list, index);
    }

    /// The next row that shows a new item and has not been filled; loop until null after input, `step`, `setCount`.
    /// A dynamic list measures the filled rows when nothing is left, so the null means it is laid out.
    pub fn pollRow(c: *Controls, list: Id) Error!?lists.RowRef {
        return lists.pollRow(c, list);
    }

    /// Items were added before item `at` (prepending older entries, inserting in the middle): the measured heights, the
    /// selection and the scroll anchor move with their items. See `lists.insertItems`.
    pub fn insertItems(c: *Controls, list: Id, at: u32, n: u32, items: ?[]const []const u8) Error!void {
        try lists.insertItems(c, list, at, n, items);
    }

    /// Items were removed: the counterpart of `insertItems`.
    pub fn removeItems(c: *Controls, list: Id, at: u32, n: u32, items: ?[]const []const u8) Error!void {
        try lists.removeItems(c, list, at, n, items);
    }

    /// Dynamic list: forgets every measured height; the rows are measured again, anchored.
    pub fn resetHeights(c: *Controls, list: Id) Error!void {
        try lists.resetHeights(c, list);
    }

    /// How many times a list row was bound to a new item.
    pub fn rebindCount(c: *const Controls, list: Id) u64 {
        return lists.rebindCount(c, list);
    }

    /// Dynamic list: the height assumed for items that are not measured yet.
    pub fn setEstimatedRowHeight(c: *Controls, list: Id, h: f32) Error!void {
        try lists.setEstimatedRowHeight(c, list, h);
    }

    /// Dynamic list: an exact height for an item the game can measure itself, cheaper than measuring its row.
    pub fn setRowHeight(c: *Controls, list: Id, index: u32, h: f32) Error!void {
        try lists.setRowHeight(c, list, index, h);
    }

    pub fn contentHeight(c: *const Controls, list: Id) ?f32 {
        return lists.contentHeight(c, list);
    }

    /// The top edge of item `index` in the list's content (`count` gives the content height).
    pub fn itemOffset(c: *const Controls, list: Id, index: u32) ?f32 {
        return lists.itemOffset(c, list, index);
    }

    /// The known or estimated height of item `index`.
    pub fn itemHeight(c: *const Controls, list: Id, index: u32) ?f32 {
        return lists.itemHeight(c, list, index);
    }

    /// Items visible beyond what the row pool holds (dynamic rows shorter than `RowsOptions.min_row_height`).
    pub fn poolShort(c: *const Controls, list: Id) u32 {
        return lists.poolShort(c, list);
    }

    /// Marks every row of a list unfilled and unmeasured: fill them again (`pollRow`), their heights follow.
    pub fn invalidateRows(c: *Controls, list: Id) void {
        lists.invalidateRows(c, list);
    }

    /// Selects one row (null clears). Raises `selected` when it changes.
    pub fn select(c: *Controls, list: Id, index: ?u32) Error!void {
        try lists.select(c, list, index);
    }

    /// The selected row, or the active row of a multi selection.
    pub fn selectedIndex(c: *const Controls, list: Id) ?u32 {
        return c.list.items[lists.listControl(c, list) orelse return null].list.cursor;
    }

    pub fn isSelected(c: *const Controls, list: Id, index: u32) bool {
        return lists.isSelected(&c.list.items[lists.listControl(c, list) orelse return false].list, index);
    }

    pub fn selectedCount(c: *const Controls, list: Id) u32 {
        return lists.selectedCount(&c.list.items[lists.listControl(c, list) orelse return 0].list);
    }

    /// Scrolls the minimum to show the row completely.
    pub fn scrollToIndex(c: *Controls, list: Id, index: u32) Error!void {
        try lists.scrollToIndex(c, list, index);
    }

    /// Opens `node` as a popup (see `widgets.PopupOptions`). The node is a hidden child of the overlay root.
    pub fn openPopup(c: *Controls, node: Id, options: widgets.PopupOptions) Error!void {
        try widgets.openPopup(c, node, options);
        // Controls inside (a colour picker's markers) follow the size the popup has now.
        try c.finish();
    }

    pub fn closePopup(c: *Controls, node: Id) Error!void {
        try widgets.closePopup(c, node);
    }

    pub fn isPopupOpen(c: *const Controls, node: Id) bool {
        return widgets.isOpen(c, node);
    }

    pub fn setDropdown(c: *Controls, dropdown: Id, popup: Id, items: []const []const u8) Error!void {
        try widgets.setDropdown(c, dropdown, popup, items);
    }

    /// Sets the dropdown's current item; raises `selected` when it changes.
    pub fn setDropdownSelected(c: *Controls, dropdown: Id, index: ?u32) Error!void {
        try widgets.setDropdownSelected(c, dropdown, index);
    }

    pub fn dropdownSelected(c: *const Controls, dropdown: Id) ?u32 {
        return widgets.dropdownSelected(c, dropdown);
    }

    /// Tooltip text for a bound control (borrowed); empty removes it.
    pub fn setTooltip(c: *Controls, id: Id, text: []const u8) void {
        if (c.controlOf(id)) |ci| c.list.items[ci].tooltip = text;
    }

    /// The node that shows tooltips (hidden, in the overlay, text on it or on a `Label` below it).
    pub fn setTooltipNode(c: *Controls, node: Id) Error!void {
        try widgets.setTooltipNode(c, node);
    }

    /// U12 global tooltip: one hidden root child per card depth (first card first, in paint order), the game's `hooks`
    /// and the session options. Replaces an earlier setup (its open cards close). Allocates nothing.
    pub fn setTooltipCards(c: *Controls, nodes: []const Id, hooks: gtip.Hooks, options: gtip.Options) Error!void {
        try c.gt.setCards(c, nodes, hooks, options);
    }

    /// Makes `node` (or a node inside it that the pointer is on) the source of subject `info.subject`. Allocates.
    pub fn setTooltipSource(c: *Controls, node: Id, info: gtip.SourceInfo) Error!void {
        try c.gt.setSource(c, node, info);
    }

    pub fn clearTooltipSource(c: *Controls, node: Id) Error!void {
        try c.gt.clearSource(c, node);
    }

    /// Opens the card of the source at `node` now (an inspect button, a key). False when it is no source or a card is pinned.
    pub fn openTooltip(c: *Controls, node: Id) Error!bool {
        return c.gt.openAt(c, node);
    }

    pub fn closeTooltips(c: *Controls) Error!void {
        if (c.gt.reentrant()) return error.InvalidState;
        try c.gt.closeAll(c);
    }

    /// Pins (or unpins) the card at `depth`: it and the cards under it stay until unpinned, a tap or press elsewhere,
    /// or Escape.
    pub fn pinTooltip(c: *Controls, depth: u8, on: bool) Error!void {
        try c.gt.pin(c, depth, on);
    }

    /// Opens the nested card for link `link` of the card at `depth` (a controller button). False when there is none.
    pub fn tooltipDrill(c: *Controls, depth: u8, link: u8) Error!bool {
        return c.gt.drill(c, depth, link);
    }

    /// The number of open cards.
    pub fn tooltipDepth(c: *const Controls) u8 {
        return c.gt.s.len;
    }

    pub fn tooltipSubject(c: *const Controls, depth: u8) ?gtip.Subject {
        return if (depth < c.gt.s.len) c.gt.s.cards[depth].subject else null;
    }

    pub fn tooltipPinned(c: *const Controls, depth: u8) bool {
        return depth < c.gt.s.len and c.gt.s.cards[depth].pinned;
    }

    // ── editor widgets: tree view and property grid ──────────────────────────────────────────

    /// Tree view: gives it its nodes, a flat pre-order array the caller owns (see `tree.Node`); the array is borrowed and
    /// its `expanded` and `selected` flags are written by the tree. Allocates only when the node count outgrows the
    /// earlier capacity. Call it again after the caller changed the array (a move, a rename, new nodes).
    pub fn setNodes(c: *Controls, id: Id, nodes: []tree.Node) Error!void {
        try tree.setNodes(c, id, nodes);
    }

    pub fn setTreeOptions(c: *Controls, id: Id, o: tree.Options) Error!void {
        try tree.setOptions(c, id, o);
    }

    /// Expands or collapses a node (raises `toggled` with `checked` = expanded). Allocates nothing.
    pub fn expandNode(c: *Controls, id: Id, node: u32, on: bool) Error!void {
        try tree.expand(c, id, node, on);
    }

    pub fn isNodeExpanded(c: *const Controls, id: Id, node: u32) bool {
        return tree.isExpanded(c, id, node);
    }

    /// Expands every ancestor of `node` and scrolls it into view.
    pub fn revealNode(c: *Controls, id: Id, node: u32) Error!void {
        try tree.reveal(c, id, node);
    }

    /// Scrolls the minimum to show a visible node.
    pub fn scrollToNode(c: *Controls, id: Id, node: u32) Error!void {
        try tree.scrollTo(c, id, node);
    }

    /// Selects one node (null clears); raises `selected`. The node must be visible: `revealNode` first.
    pub fn selectNode(c: *Controls, id: Id, node: ?u32) Error!void {
        try tree.selectNode(c, id, node);
    }

    /// The active node (the last one selected or moved to).
    pub fn activeNode(c: *const Controls, id: Id) ?u32 {
        return tree.active(c, id);
    }

    /// The next selected node after `after` (the first for null): iterate the selection, for the sources of a `drop`.
    pub fn nextSelectedNode(c: *const Controls, id: Id, after: ?u32) ?u32 {
        return tree.nextSelected(c, id, after);
    }

    pub fn selectedNodeCount(c: *const Controls, id: Id) u32 {
        return tree.selectedCount(c, id);
    }

    /// The row node that shows `node` now, for placing a rename `TextInput` over it.
    pub fn treeRowNode(c: *const Controls, id: Id, node: u32) ?Id {
        return tree.rowNode(c, id, node);
    }

    /// Labels or icons of the nodes changed in place: show them again.
    pub fn refreshNodes(c: *Controls, id: Id) Error!void {
        try tree.refresh(c, id);
    }

    /// Property grid: gives it its properties, a caller-owned array (see `props.Prop`) that is borrowed; `setPropValue`
    /// writes the values back into it. `popup` is the hidden overlay node (holding a `list_view` with rows) that enum
    /// properties share for their dropdown. Call `setRows` first. Allocates only when the count outgrows the capacity.
    pub fn setProps(c: *Controls, id: Id, list: []props.Prop, popup: ?Id) Error!void {
        try props.setProps(c, id, list, popup);
    }

    /// The caller applied an edit (or the data changed elsewhere): shows `value` in property `index` and clears its mixed
    /// display. Raises no event.
    pub fn setPropValue(c: *Controls, id: Id, index: u32, v: props.Value) Error!void {
        try props.setValue(c, id, index, v, false);
    }

    /// Shows property `index` as mixed (`—`): the multi-selection holds different values.
    pub fn setPropMixed(c: *Controls, id: Id, index: u32) Error!void {
        try props.setValue(c, id, index, .none, true);
    }

    /// The row node that shows property `index` now (for placing a `TextInput` after `edit_request`).
    pub fn propRowNode(c: *const Controls, id: Id, index: u32) ?Id {
        return props.rowNode(c, id, index);
    }

    /// Shows properties again after their descriptions changed in place (a new selection).
    pub fn refreshProps(c: *Controls, id: Id) Error!void {
        try props.refresh(c, id);
    }

    /// Collapses or expands a section header; raises `toggled`.
    pub fn setSectionCollapsed(c: *Controls, id: Id, index: u32, collapsed: bool) Error!void {
        try props.setCollapsed(c, id, index, collapsed);
    }

    /// The width of the shared name column in canvas pixels; the `Divider` node drags it.
    pub fn setNameWidth(c: *Controls, id: Id, w: f32) Error!void {
        try props.setNameWidth(c, id, w);
    }

    pub fn nameWidth(c: *const Controls, id: Id) ?f32 {
        return props.nameWidth(c, id);
    }

    // ── U4e: menus, splitters, colour picker ─────────────────────────────────────────────────

    /// Menus: gives them their popup nodes, one per level (see `menus.setPopups`). Allocates.
    pub fn setMenuPopups(c: *Controls, popups: []const Id, label_bytes: usize) Error!void {
        try menus.setPopups(c, popups, label_bytes);
    }

    /// Menus: the `menu_bar` node's items show the labels of `bar_menus` and open their menus. Borrowed.
    pub fn setMenuBar(c: *Controls, bar: Id, bar_menus: []const menus.Menu) Error!void {
        try menus.setBar(c, bar, bar_menus);
    }

    /// The table of key presses the menu items' shortcut texts are written from and `shortcut` runs. Borrowed.
    pub fn setShortcuts(c: *Controls, table: []const menus.Shortcut) void {
        menus.setShortcuts(c, table);
    }

    /// A key press that may be a menu shortcut: the caller offers it before `key`. Raises `menu_activated` for the bound
    /// item and returns true; false when the press has no binding.
    pub fn shortcut(c: *Controls, press: menus.Press, mods: Mods) Error!bool {
        return menus.shortcut(c, press, mods);
    }

    /// Opens a context menu at (`x`, `y`) in drawable pixels, like a pointer event (the right button). `items` is
    /// borrowed and must outlive the menu; `Controls` toggles the `checked` mark of its check and radio items.
    pub fn openContextMenu(c: *Controls, items: []menus.Item, x: f32, y: f32) Error!void {
        try menus.openContext(c, items, x, y);
    }

    pub fn closeMenu(c: *Controls) Error!void {
        try menus.close(c);
    }

    pub fn isMenuOpen(c: *const Controls) bool {
        return menus.isOpen(c);
    }

    /// A typed ASCII letter: a mnemonic in an open menu or on the focused bar. Returns whether the menus took it.
    pub fn menuChar(c: *Controls, ch: u8) Error!bool {
        const taken = try menus.char(c, ch);
        if (taken) {
            try c.refreshAll();
            try c.finish();
        }
        return taken;
    }

    /// Splitter: the sizing mode, the share or pixel size of the first pane and the minimum sizes. Without it the
    /// panes keep the sizes the document gives them until the divider moves.
    pub fn setSplitter(c: *Controls, id: Id, o: panels.Options) Error!void {
        try panels.configure(c, id, o);
    }

    /// Splitter: the first pane's size along the split after layout, canvas pixels.
    pub fn splitterSize(c: *Controls, id: Id) Error!?f32 {
        return panels.firstSize(c, id);
    }

    pub fn splitterRatio(c: *Controls, id: Id) Error!?f32 {
        return panels.ratio(c, id);
    }

    pub fn splitterCollapsed(c: *const Controls, id: Id) ?panels.Collapsed {
        return panels.collapsed(c, id);
    }

    /// The resize cursor to show while the pointer is over a splitter's divider or is dragging one; null otherwise.
    pub fn cursorHint(c: *const Controls) ?Cursor {
        var divider: ?u32 = null;
        for (c.slots) |s| if (s.active) if (s.slide) |p| if (c.list.items[p].kind == .divider) {
            divider = p;
        };
        if (divider == null) if (c.hover_ctl) |h| if (c.list.items[h].kind == .divider) {
            divider = h;
        };
        const d = divider orelse return null;
        return if (panels.horizontalSplit(c, d)) .resize_ew else .resize_ns;
    }

    /// Colour picker: sets the colour (straight RGBA8); raises `color_changed` when it moved.
    pub fn setColor(c: *Controls, picker: Id, rgba: [4]u8) Error!void {
        try color.setColor(c, picker, rgba);
    }

    pub fn colorOf(c: *const Controls, picker: Id) ?[4]u8 {
        return color.colorOf(c, picker);
    }

    /// Colour picker: the old colour next to the new one.
    pub fn setOldColor(c: *Controls, picker: Id, rgba: [4]u8) Error!void {
        try color.setOldColor(c, picker, rgba);
    }

    /// Colour picker: the swatches of the palette row (`Palette/p1`..); the slice is borrowed.
    pub fn setPalette(c: *Controls, picker: Id, colors: []const [4]u8) Error!void {
        try color.setPalette(c, picker, colors);
    }

    /// "#RRGGBB", or "#RRGGBBAA" when not opaque, for the picker's hex field; `buf` needs 9 bytes.
    pub fn colorHex(c: *const Controls, picker: Id, buf: []u8) ?[]const u8 {
        return color.hex(c, picker, buf);
    }

    /// A hex entry (`#RGB`, `#RRGGBB`, `#RRGGBBAA`): sets the colour and raises `color_changed` and
    /// `color_committed`. False when the text is no colour.
    pub fn setColorHex(c: *Controls, picker: Id, text: []const u8) Error!bool {
        return color.setHex(c, picker, text);
    }

    /// Advances time: drag-speed sampling, scroll inertia and the tooltip delay.
    pub fn step(c: *Controls, dt: f32) Error!void {
        c.gt.begin();
        defer c.gt.end();
        c.time += dt;
        for (c.list.items) |*ctl| {
            if (scrolls(ctl.kind)) _ = ctl.scroll.step(dt, c.cfg.scroll);
        }
        for (c.list.items, 0..) |*ctl, i| if (ctl.kind == .tree_view and ctl.tree != null) try tree.dragStep(c, @intCast(i), dt);
        try widgets.tipStep(c, dt);
        try menus.step(c, dt);
        try btn.step(c, dt);
        c.gt.step(c, dt);
        try c.finish();
    }

    // ── tree sync ────────────────────────────────────────────────────────────────────────────

    fn candidates(dialect: Dialect) []const Dialect {
        return switch (dialect) {
            .auto => &.{ .native, .gum },
            .native => &.{.native},
            .gum => &.{.gum},
        };
    }

    /// Selects a state; false when the node has no such category or state.
    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn setState(c: *Controls, id: Id, category: []const u8, state: []const u8) Error!bool {
        c.screen.runtime.setState(id, category, state) catch |err| switch (err) {
            error.UnknownState, error.UnknownNode => return false,
            else => return err,
        };
        return true;
    }

    fn names(k: Kind, dialect: Dialect, v: Visual, buf: *[64]u8) ?struct { []const u8, []const u8 } {
        const gum = dialect == .gum;
        const category: []const u8 = switch (k) {
            .button => if (gum) "ButtonCategory" else "button",
            .toggle => if (gum) "ToggleCategory" else "toggle",
            .check_box => if (gum) "CheckBoxCategory" else "check_box",
            .radio_button => if (gum) "RadioButtonCategory" else "radio_button",
            .slider => if (gum) "SliderCategory" else "slider",
            .number_field => "number_field",
            .dropdown => "dropdown",
            .divider => "divider",
            else => return null,
        };
        const base: []const u8 = switch (v.base) {
            .enabled => if (gum) "Enabled" else "enabled",
            .highlighted => if (gum) "Highlighted" else "highlighted",
            .pushed => if (gum) "Pushed" else "pushed",
            .disabled => if (gum) "Disabled" else "disabled",
            .focused => if (gum) "Focused" else "focused",
        };
        const suffix: []const u8 = switch (k) {
            .button, .slider, .number_field, .dropdown, .divider => "",
            .toggle => if (v.checked == true) (if (gum) "On" else "_on") else (if (gum) "Off" else "_off"),
            else => if (v.checked) |on|
                (if (on) (if (gum) "On" else "_on") else (if (gum) "Off" else "_off"))
            else if (gum) "Indeterminate" else "_indeterminate",
        };
        return .{ category, std.fmt.bufPrint(buf, "{s}{s}", .{ base, suffix }) catch return null };
    }

    fn applyVisual(c: *Controls, ctl: *Control, v: Visual) Error!bool {
        var buf: [64]u8 = undefined;
        for (candidates(ctl.dialect)) |dialect| {
            const named = names(ctl.kind, dialect, v, &buf) orelse return false;
            if (try c.setState(ctl.id, named[0], named[1])) {
                if (ctl.dialect == .auto) ctl.dialect = dialect;
                return true;
            }
        }
        return false;
    }

    fn pushedOn(c: *const Controls, ci: u32) bool {
        if (c.kb_ci == ci) return true;
        for (c.slots) |s| if (s.active and ((s.press == ci and s.over) or s.slide == ci or (s.dragging and s.drag == ci))) return true;
        return false;
    }

    fn anyPress(c: *const Controls) bool {
        for (c.slots) |s| if (s.active and (s.press != null or s.dragging or s.slide != null)) return true;
        return false;
    }

    /// True when an active pointer (or the keyboard) already holds the pressed control `press` or the scroll view `scroll_view`.
    fn isCaptured(c: *const Controls, press: ?u32, scroll_view: ?u32) bool {
        if (press != null and c.kb_ci == press) return true;
        for (c.slots) |s| {
            if (!s.active) continue;
            if (press != null and (s.press == press or s.drag == press or s.slide == press)) return true;
            if (scroll_view != null and s.scroll == scroll_view) return true;
        }
        return false;
    }

    fn checkedIndex(v: ?bool) usize {
        return if (v) |b| @intFromBool(b) else 2;
    }

    fn desired(c: *const Controls, ci: u32) Visual {
        const ctl = c.list.items[ci];
        // A menu bar item shows pushed while its menu is open and highlighted while the keyboard is on it.
        const bar: menus.BarVisual = if (ctl.kind == .button) menus.barVisual(c, ctl.id) else .plain;
        const base: Base = if (!c.enabled(ctl.id)) .disabled else if (c.pushedOn(ci) or bar == .open) .pushed else if (c.focus_ctl == ci and !ctl.no_focused[checkedIndex(ctl.checked)]) .focused else if ((c.hover_ctl == ci and !c.anyPress()) or bar == .focus) .highlighted else .enabled;
        return .{ .base = base, .checked = ctl.checked };
    }

    /// Internal: shared with `tooltips.zig`, not part of the API.
    pub fn refreshAll(c: *Controls) Error!void {
        for (c.list.items, 0..) |*ctl, i| {
            if (!hasVisual(ctl.kind)) continue;
            var v = c.desired(@intCast(i));
            if (ctl.applied) |a| if (a.base == v.base and a.checked == v.checked) continue;
            ctl.applied = v;
            btn.follow(c, @intCast(i), v.base, true);
            if (try c.applyVisual(ctl, v) or v.base != .focused) continue;
            // No `focused` state for this value in the document: show what the control would without focus, now and
            // whenever it has this value.
            ctl.no_focused[checkedIndex(v.checked)] = true;
            v = c.desired(@intCast(i));
            ctl.applied = v;
            _ = try c.applyVisual(ctl, v);
        }
    }

    /// Keeps every scroll view inside its range and writes its offset into the inner panel; a list view then binds
    /// its rows to the window, and a slider moves its thumb.
    /// Internal: shared with `widgets.zig`, not part of the API.
    pub fn finish(c: *Controls) Error!void {
        try c.finishLayout();
        // An error of the global tooltip (a failing `fill`) comes out here: the input call has done all its work.
        if (c.gt.takeDeferred()) |e| return e;
    }

    fn finishLayout(c: *Controls) Error!void {
        const rt = &c.screen.runtime;
        _ = try ui.layout.ensure(rt, c.screen.view);
        for (c.list.items, 0..) |*ctl, i| {
            if (ctl.kind == .slider) try widgets.placeThumb(c, @intCast(i));
            if (ctl.kind == .color_picker) try color.place(c, @intCast(i));
            if (ctl.kind == .splitter and try panels.fit(c, @intCast(i))) _ = try ui.layout.ensure(rt, c.screen.view);
            if (!scrolls(ctl.kind)) continue;
            const clip = rt.slot(ctl.clip) orelse continue;
            const inner = rt.slot(ctl.inner) orelse continue;
            const rows = isList(ctl.kind) and ctl.list.row_h > 0;
            // A list's content height is its height store's, not its inner panel's.
            ctl.scroll.setMax(rt.nodes[inner].rect.w - rt.nodes[clip].rect.w, if (rows) lists.maxY(c, @intCast(i)) else rt.nodes[inner].rect.h - rt.nodes[clip].rect.h);
            if (rows) try lists.syncRows(c, @intCast(i));
            try c.screen.node(ctl.inner).setPositionOffset(.{ 0 - ctl.scroll.x, 0 - ctl.scroll.y });
            if (ctl.thumb != 0) try c.placeIndicator(ctl, clip);
        }
        if (c.need_refresh) {
            c.need_refresh = false;
            try c.refreshAll();
        }
    }

    // ponytail: the indicator is not a control (no drag, no track click); a scrollbar control would bind `VThumb` as a slider.
    /// The scroll indicator: a node named `VThumb` (anchored at the top end of the clip, 2 pixels in) is hidden while
    /// everything fits, else sized to the visible share of the content (at least 16 pixels) and moved along the clip.
    /// It only shows the position; it is not a control.
    fn placeIndicator(c: *Controls, ctl: *Control, clip: Index) Error!void {
        const clip_h = c.screen.runtime.nodes[clip].rect.h;
        const range = ctl.scroll.max_y;
        const handle = c.screen.node(ctl.thumb);
        try handle.set(.visible, range > 0.5);
        if (range <= 0.5) return;
        const track = @max(clip_h - 4, 0);
        const size = std.math.clamp(track * clip_h / (clip_h + range), @min(16, track), track);
        try handle.set(.h, .{ .px = size });
        try handle.setPositionOffset(.{ 0, (track - size) * ctl.scroll.y / range });
    }
};
