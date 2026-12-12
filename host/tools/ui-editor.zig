//! GabKit UI editor, viewer shell (U5b): the editor is itself a `.ui.zon` project (`tools/ui-editor/*.ui.zon`, the editkit skin)
//! on the U4e widgets. It opens a project directory, bakes it in-process with `ui.HotReload`, and shows any screen or component
//! through the real runtime: the document is drawn into an offscreen target, which the canvas panel shows as a texture
//! (zoomed, scrollable), with the selection and hover boxes over it. The outline lists the document's source nodes, the
//! inspector their authored values and resolved box (read-only), the console the bake diagnostics.
//!
//!   zig build ui-editor -- [PROJECT_DIR | FILE.ui.zon] [--doc NAME]   a window (no project: a copy of tools/dataviews in the scratch directory)
//!   zig build ui-editor -- --shot FILE.png                            the whole editor offscreen at 1x and 2x (FILE-2x.png)
//!   zig build ui-editor -- --check                                    scripted input with asserts and a counted-allocation run
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
/// Most `--material-layout` arguments the editor takes.
const max_layout_args = 16;
const schema = ui.schema;
const zon_edit = ui.zon_edit;
const edit = @import("ui-editor-edit.zig");
const tlm = @import("ui-editor-timeline.zig");
const ea = @import("ui-editor-assets.zig");
const gk_loc = @import("gk_loc");

const Bridge = ui.LocBridge(gk_loc.Catalog);
const Id = ui.host.Id;
const Allocator = std.mem.Allocator;
const blob = @embedFile("ui-editor.uib");
const white_png = @embedFile("white.png");
const icons_png = @embedFile("icons.png");
const usage = "usage: zig build ui-editor -- [PROJECT_DIR | FILE.ui.zon] [--doc NAME] [--palette FILE.json] [--loc DIR] [--font-map FILE.zon] [--material-layout NAME.layout.zon]... [--shot FILE.png [--shot-node PATH] [--shot-pick texture|palette|key] [--shot-lang CODE|pseudo|length|keys] [--shot-timeline]] [--check] [--editkit=DIR] [--copy-to DIR] [--scratch DIR]\n";
const text_size: f32 = 13;
const wheel_step: f32 = 48;
const bg: ui.draw.Color = .{ .r = 22, .g = 23, .b = 27, .a = 255 };
/// What the viewed document is cleared to before it draws.
const doc_clear: ui.draw.Color = .{ .r = 34, .g = 36, .b = 42, .a = 255 };
const none: u32 = std.math.maxInt(u32);
/// Canvas of a component without one, and the zoom range.
const default_canvas: [2]f32 = .{ 640, 360 };
const zoom_min: f32 = 0.25;
const zoom_max: f32 = 4;
const zoom_steps = [_]f32{ 0.25, 0.33, 0.5, 0.67, 0.75, 1, 1.25, 1.5, 2, 3, 4 };
/// Pixels around the zoomed canvas in the scroll view.
const margin: f32 = 24;
const max_log = 300;
const default_project = "tools/dataviews";
/// Where the default project is copied to (under the scratch directory), so a run never edits the tracked files.
const default_copy = "ui-editor-default";
/// Largest canvas side, in pixels: the offscreen target must fit every GPU's texture limit.
const max_canvas: f32 = 4096;

// ── command line ─────────────────────────────────────────────────────────────────────────────

const Options = struct {
    project: ?[]const u8 = null,
    doc: ?[]const u8 = null,
    /// A palette JSON for projects whose tints are tokens (`ui-bake --palette`).
    palette: ?[]const u8 = null,
    /// The loc source or baked catalog directory (default `<project>/loc`) and the font map (default `<project>/fonts.zon`).
    loc: ?[]const u8 = null,
    font_map: ?[]const u8 = null,
    shot: ?[]const u8 = null,
    /// For `--shot`: the node to select, the picker to open on it (texture, palette, key) and the language to show (a locale code,
    /// pseudo, length or keys).
    shot_node: ?[]const u8 = null,
    shot_pick: ?PickKind = null,
    shot_lang: ?[]const u8 = null,
    /// For `--shot`: show the Timeline tab with the first clip, a block selected, the playhead part way and Rec on.
    shot_timeline: bool = false,
    check: bool = false,
    /// The editkit project with its generated icon atlas (the build passes its staged copy; `tools/editkit` alone does not
    /// bake): `--check` works on a copy of it.
    editkit: ?[]const u8 = null,
    scratch: []const u8 = "artifacts/scratch-editor",
    /// Edit a copy of the project in this directory (its previous contents are deleted first), so a run never touches the
    /// original. Without a project the copy is implied.
    copy_to: ?[]const u8 = null,
    /// `project` is a copy the editor made (`main` sets it): the status bar says so at startup.
    is_copy: bool = false,
    /// `--material-layout` files: the custom shaders the screens may name (docs/ui-stack.md, "Materials").
    layouts: [max_layout_args][]const u8 = undefined,
    layout_count: usize = 0,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.startsWith(u8, arg, "--gk-")) break;
            if (std.mem.eql(u8, arg, "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, arg, "--shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot = args[i];
            } else if (std.mem.eql(u8, arg, "--shot-timeline")) {
                o.shot_timeline = true;
            } else if (std.mem.eql(u8, arg, "--shot-node")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot_node = args[i];
            } else if (std.mem.eql(u8, arg, "--shot-pick")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot_pick = std.meta.stringToEnum(PickKind, args[i]) orelse return error.InvalidArguments;
            } else if (std.mem.eql(u8, arg, "--shot-lang")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot_lang = args[i];
            } else if (std.mem.eql(u8, arg, "--doc")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.doc = args[i];
            } else if (std.mem.eql(u8, arg, "--palette")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.palette = args[i];
            } else if (std.mem.eql(u8, arg, "--loc")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.loc = args[i];
            } else if (std.mem.eql(u8, arg, "--font-map")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.font_map = args[i];
            } else if (std.mem.eql(u8, arg, "--material-layout")) {
                i += 1;
                if (i >= args.len or o.layout_count == max_layout_args) return error.InvalidArguments;
                o.layouts[o.layout_count] = args[i];
                o.layout_count += 1;
            } else if (std.mem.eql(u8, arg, "--copy-to")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.copy_to = args[i];
            } else if (std.mem.eql(u8, arg, "--scratch")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.scratch = args[i];
            } else if (std.mem.startsWith(u8, arg, "--editkit=")) {
                o.editkit = arg["--editkit=".len..];
            } else if (!std.mem.startsWith(u8, arg, "--") and o.project == null) {
                o.project = arg;
            } else return error.InvalidArguments;
        }
        return o;
    }

    fn startProject(o: Options) []const u8 {
        return o.project orelse default_project;
    }
};

// ── menus ────────────────────────────────────────────────────────────────────────────────────

/// Menu ids from here up are the language items (`Cmd` ids are below).
const lang_base: u32 = 100;
/// The id of "Keys (no catalog)": locale `i` is `lang_base + i`, below this.
const lang_keys: u32 = lang_base + 1000;
/// Items of the Language menu, "Keys" and the preview locales included: past it the translations are left out (and said).
const max_langs = 32;

const Cmd = enum(u32) {
    open = 1,
    reload,
    quit,
    zoom_in,
    zoom_out,
    zoom_100,
    zoom_fit,
    preset_doc,
    preset_720,
    preset_1080,
    preset_portrait,
    preset_landscape,
    undo,
    redo,
    new_doc,
    add_container,
    add_sprite,
    add_nine,
    add_text,
    add_instance,
    duplicate,
    rename,
    delete,
    move_up,
    move_down,
};

const Preset = enum {
    document,
    p1280x720,
    p1920x1080,
    phone_portrait,
    phone_landscape,

    fn size(p: Preset) ?[2]f32 {
        return switch (p) {
            .document => null,
            .p1280x720 => .{ 1280, 720 },
            .p1920x1080 => .{ 1920, 1080 },
            .phone_portrait => .{ 750, 1334 },
            .phone_landscape => .{ 2340, 1080 },
        };
    }

    fn cmd(p: Preset) Cmd {
        return switch (p) {
            .document => .preset_doc,
            .p1280x720 => .preset_720,
            .p1920x1080 => .preset_1080,
            .phone_portrait => .preset_portrait,
            .phone_landscape => .preset_landscape,
        };
    }
};

fn item(c: Cmd, label: []const u8) kit.menus.Item {
    return .{ .id = @intFromEnum(c), .label = label };
}

/// The caller owns the menu content; `Controls` toggles the marks of check and radio items in it.
const MenuData = struct {
    file: [5]kit.menus.Item = undefined,
    /// Undo, Redo, then the structure edits (`context` is the latter, the hierarchy's context menu).
    edit: [12]kit.menus.Item = undefined,
    add_sub: [4]kit.menus.Item = undefined,
    context: []kit.menus.Item = &.{},
    view: [12]kit.menus.Item = undefined,
    /// The View > Language items: one per catalog locale, then "Keys" (no catalog); `view[11].sub` is the used part.
    lang: [max_langs]kit.menus.Item = undefined,
    menus: [3]kit.menus.Menu = undefined,
    shortcuts: [10]kit.menus.Shortcut = undefined,

    fn init(m: *MenuData) void {
        const sep: kit.menus.Item = .{ .kind = .separator };
        m.file = .{ item(.open, "Open..."), item(.new_doc, "New document"), item(.reload, "Reload"), sep, item(.quit, "Quit") };
        m.add_sub = .{ item(.add_container, "Container"), item(.add_sprite, "Sprite"), item(.add_nine, "Nine-slice"), item(.add_text, "Text") };
        m.edit = .{
            .{ .id = @intFromEnum(Cmd.undo), .label = "Undo", .disabled = true },
            .{ .id = @intFromEnum(Cmd.redo), .label = "Redo", .disabled = true },
            sep,
            .{ .kind = .submenu, .label = "Add Child", .sub = &m.add_sub },
            item(.add_instance, "Add Component Instance..."),
            sep,
            item(.duplicate, "Duplicate"),
            .{ .id = @intFromEnum(Cmd.rename), .label = "Rename", .shortcut = "F2" },
            .{ .id = @intFromEnum(Cmd.delete), .label = "Delete", .shortcut = "Del" },
            sep,
            item(.move_up, "Move Up"),
            item(.move_down, "Move Down"),
        };
        m.context = m.edit[3..];
        m.view = .{
            item(.zoom_in, "Zoom In"),
            item(.zoom_out, "Zoom Out"),
            item(.zoom_100, "Zoom 100%"),
            item(.zoom_fit, "Zoom to Fit"),
            sep,
            .{ .kind = .radio, .id = @intFromEnum(Cmd.preset_doc), .label = "Canvas: Document", .checked = true },
            .{ .kind = .radio, .id = @intFromEnum(Cmd.preset_720), .label = "Canvas: 1280 x 720" },
            .{ .kind = .radio, .id = @intFromEnum(Cmd.preset_1080), .label = "Canvas: 1920 x 1080" },
            .{ .kind = .radio, .id = @intFromEnum(Cmd.preset_portrait), .label = "Canvas: Phone 750 x 1334" },
            .{ .kind = .radio, .id = @intFromEnum(Cmd.preset_landscape), .label = "Canvas: Phone 2340 x 1080" },
            sep,
            .{ .kind = .submenu, .label = "Language", .sub = m.lang[0..0], .disabled = true },
        };
        m.menus = .{ .{ .label = "File", .items = &m.file }, .{ .label = "Edit", .items = &m.edit }, .{ .label = "View", .items = &m.view } };
        const ctrl: kit.Mods = .{ .ctrl = true };
        m.shortcuts = .{
            .{ .press = .{ .char = 'o' }, .mods = ctrl, .id = @intFromEnum(Cmd.open) },
            .{ .press = .{ .char = 'r' }, .mods = ctrl, .id = @intFromEnum(Cmd.reload) },
            .{ .press = .{ .char = 'q' }, .mods = ctrl, .id = @intFromEnum(Cmd.quit) },
            .{ .press = .{ .char = '=' }, .mods = ctrl, .id = @intFromEnum(Cmd.zoom_in) },
            .{ .press = .{ .char = '-' }, .mods = ctrl, .id = @intFromEnum(Cmd.zoom_out) },
            .{ .press = .{ .char = '0' }, .mods = ctrl, .id = @intFromEnum(Cmd.zoom_100) },
            .{ .press = .{ .char = 'z' }, .mods = ctrl, .id = @intFromEnum(Cmd.undo) },
            .{ .press = .{ .char = 'z' }, .mods = .{ .ctrl = true, .shift = true }, .id = @intFromEnum(Cmd.redo) },
            .{ .press = .{ .char = 'y' }, .mods = ctrl, .id = @intFromEnum(Cmd.redo) },
            .{ .press = .{ .char = 'd' }, .mods = ctrl, .id = @intFromEnum(Cmd.duplicate) },
        };
    }

    fn markPreset(m: *MenuData, p: Preset) void {
        for (m.view[5..10], 0..) |*it, i| it.checked = i == @intFromEnum(p);
    }
};

// ── the editor ───────────────────────────────────────────────────────────────────────────────

// Node paths of the editor screen.
const p_main = "Main";
const p_left = "Main/First/Left";
const p_rest = "Main/Second/Rest";
const p_mid = p_rest ++ "/First/Mid";
const p_docs = p_left ++ "/First/Docs/List";
const p_tree = p_left ++ "/Second/Outline/Tree";
const p_view = p_mid ++ "/First/Canvas/View";
const p_log = p_mid ++ "/Second/Bottom/Log";
const p_right = p_rest ++ "/Second/Right";
const p_grid = p_right ++ "/Props";
const p_states = p_right ++ "/States";

/// A node of the document's source, in pre-order (the hierarchy panel shows the same order).
const Src = struct {
    /// Index into the project model's nodes.
    rec: u32,
    parent: u32,
    depth: u16,
    /// The runtime node this source node became (an index into `doc.runtime.nodes`), or `none`.
    rt: u32 = none,
    /// Names from below the root, slash-joined; "" for the root.
    path: []const u8,
    /// A spec generated the node (`.generated = true` on it or an ancestor in the file): the editor shows it read-only. Advisory,
    /// read from the file at each reload; `zon_edit` enforces it on every write.
    generated: bool = false,
};

const DocInfo = struct { name: []const u8, screen: bool };

/// A status bar text: written only when it changed, so an idle editor dirties nothing.
const Label = struct {
    id: Id = 0,
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn put(l: *Label, e: *Editor, line: []const u8) !void {
        const cut = line[0..@min(line.len, l.buf.len)];
        if (std.mem.eql(u8, cut, l.buf[0..l.len])) return;
        @memcpy(l.buf[0..cut.len], cut);
        l.len = cut.len;
        try e.screen.node(l.id).set(.text, .{ .literal = cut });
    }
};

/// A box over the canvas (selection or hover): its node and what it shows now.
const Box = struct {
    id: Id = 0,
    shown: bool = false,
    rect: [4]f32 = @splat(0),
};

/// A runtime value the editor wrote to preview an edit, and what it was.
const Orig = struct { prop: schema.Property, value: schema.Value };

/// The runtime writes of a live edit (a scrub, typing, a canvas drag) on one node. They are undone, or dropped when the
/// file takes over; `HotReload` would otherwise carry them across the next reload.
const Preview = struct {
    rt: u32 = none,
    origs: std.ArrayList(Orig) = .empty,
    arena: std.heap.ArenaAllocator,
};

/// One property change of an edit: set it, or clear it (null).
const Op = struct { prop: schema.Property, value: ?schema.Value };

const scrub_lock_why = "The runtime shows an in-between pose while a scrub is active, so nothing is written from it. Press Stop to edit.";
const generated_why = "a spec generated it: change the spec and generate again";

// ── states (U6b) ─────────────────────────────────────────────────────────────────────────────

const Ease = @FieldType(schema.Transition, "ease");

/// The easings a transition may name, in declaration order (`unset` and `custom_curve` are not authorable).
const ease_values = blk: {
    var out: [64]Ease = undefined;
    var n: usize = 0;
    for (std.meta.fieldNames(Ease)) |name| {
        const v: Ease = @field(Ease, name);
        if (v == .unset or v == .custom_curve) continue;
        out[n] = v;
        n += 1;
    }
    const final: [n]Ease = out[0..n].*;
    break :blk final;
};

const ease_names = blk: {
    var out: [ease_values.len][]const u8 = undefined;
    for (ease_values, 0..) |v, i| out[i] = @tagName(v);
    const final = out;
    break :blk final;
};

fn easeIndex(v: Ease) u32 {
    for (ease_values, 0..) |x, i| if (x == v) return @intCast(i);
    return 0;
}

/// The state previewed in one category: editor-only, never written to a file. `from` is the state the category showed before
/// (null: its authored default), where a scrub starts. The strings are owned.
/// A previewed state. `stale`: it no longer exists in the document (an undo, a redo or a reload removed it); the entry is
/// kept so that a redo brings the preview back, and recorded edits are refused until another state is picked.
const Pv = struct { cat: []u8, name: []u8, from: ?[]u8 = null, stale: bool = false };

/// What the asset picker chooses.
const PickKind = enum { texture, palette, key };

/// The asset picker's state (U6c): what it picks for which node, the rows the search leaves, and the preview geometry.
const AssetPick = struct {
    kind: PickKind = .texture,
    /// The source node a choice is written to.
    node: u32 = 0,
    /// The nine-slice border is edited too (the node is a nine-slice).
    nine: bool = false,
    /// The rows shown: their text and the index into the asset list each stands for.
    labels: std.ArrayList([]const u8) = .empty,
    rows: std.ArrayList(u32) = .empty,
    /// The texture previewed: its size, and the thumb's rectangle in the preview box.
    tex_wh: [2]u32 = .{ 0, 0 },
    thumb: [4]f32 = @splat(0),
};

/// The nodes of the asset picker.
const PickNodes = struct { pop: Id, title: Id, search: Id, list: Id, thumb: Id, chip: Id, lines: [4]Id, info: Id, border_label: Id, border: Id };

const StKind = enum { category, default, state, patch };

/// One row of the States tree. The strings are copies owned by the model's arena.
const StRow = struct { kind: StKind, cat: []const u8 = "", name: []const u8 = "", node: []const u8 = "", prop: schema.Property = .x };

/// The States tree's rows and nodes (parallel arrays). Two are kept: the next one is built while the tree still shows the
/// current one, whose expansion it carries over.
const StModel = struct {
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(StRow) = .empty,
    nodes: std.ArrayList(kit.tree.Node) = .empty,
};

/// The scrub session: the runtime holds the previewed state's transition at `t` (0 to 1 of `span` seconds). Without a session
/// the pose is the end of the transition: `t` is 1.
const Scrub = struct { active: bool = false, playing: bool = false, t: f32 = 1, span: f32 = 0 };

/// A state edit of the open document's file (`Change.state`).
const StateEdit = union(enum) {
    add_category: []const u8,
    rename_category: struct { old: []const u8, new: []const u8 },
    delete_category: []const u8,
    add_state: struct { cat: []const u8, name: []const u8 },
    rename_state: struct { cat: []const u8, old: []const u8, new: []const u8 },
    delete_state: struct { cat: []const u8, name: []const u8 },
    duplicate_state: struct { cat: []const u8, name: []const u8 },
    remove_patch: struct { cat: []const u8, name: []const u8, node: []const u8, prop: schema.Property },
    category_transition: struct { cat: []const u8, t: ?schema.Transition },
    state_transition: struct { cat: []const u8, name: []const u8, t: ?schema.Transition },
};

/// The uncategorized group is "" in the model and `none` in `zon_edit`.
fn zcat(cat: []const u8) []const u8 {
    return if (cat.len == 0) zon_edit.Source.none_group else cat;
}

/// The uncategorized group reads "(uncategorized)", and a state of it is shown by its name alone.
fn catLabel(cat: []const u8) []const u8 {
    return if (cat.len == 0) "(uncategorized)" else cat;
}

/// A label that does not fit `buf` ends in an ellipsis.
fn fitLabel(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch blk: {
        if (buf.len >= 3) @memcpy(buf[buf.len - 3 ..], "...");
        break :blk buf;
    };
}

/// `cat.name`, or `name` for the uncategorized group.
fn qual(buf: []u8, cat: []const u8, name: []const u8) []const u8 {
    return if (cat.len == 0) name else fitLabel(buf, "{s}.{s}", .{ cat, name });
}

/// The transition entering a state: its own, else its category's default (null: instant by default).
fn stateTransition(g: schema.Category, st: schema.State) ?schema.Transition {
    return st.transition orelse g.transition;
}

/// What the canvas may do to the selected node.
const Caps = struct {
    move: bool = false,
    why: []const u8 = "",
    w: bool = false,
    h: bool = false,
};

const CursorKind = enum { arrow, move, resize_ew, resize_ns };

/// The handles of the selection box: north-west, north, north-east, west, east, south-west, south, south-east.
const handle_dirs = [8][2]i8{ .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 }, .{ 1, 0 }, .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 } };
const handle_reach: f32 = 6;
const drag_slop: f32 = 3;

fn handleEnabled(c: Caps, d: [2]i8) bool {
    if (d[0] != 0 and !(c.w and (d[0] > 0 or c.move))) return false;
    if (d[1] != 0 and !(c.h and (d[1] > 0 or c.move))) return false;
    return true;
}

/// What a press on the selection grabbed: a handle, or the body.
const Grab = struct { resize: bool, dir: [2]i8 = .{ 0, 0 } };

/// A canvas drag in progress: the numbers are the node's x, y, width and height (canvas pixels) at the press and now.
const Drag = struct {
    grab: Grab,
    /// The press, in editor pixels.
    start: [2]f32,
    moved: bool = false,
    blocked: bool = false,
    /// Why a blocked drag is blocked.
    why: []const u8 = "",
    src: u32,
    rt: u32,
    orig: [4]f32,
    cur: [4]f32,
    pivot: [2]f32,
};

const Editor = struct {
    a: Allocator,
    io: std.Io,
    engine: *host.text.Engine,
    /// Names of the text styles added for the viewed project (the engine keeps the pointers).
    styles: std.heap.ArenaAllocator,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    menu: MenuData = undefined,
    open_field: kit.TextInput,
    /// The text editor shown over an inspector value (`PropEdit`).
    prop_input: kit.TextInput,
    ids: struct { tree: Id, docs: Id, grid: Id, log: Id, view: Id, clip: Id, inner: Id, stage: Id, shot: Id, hit: Id, open_pop: Id, open_path: Id, main: Id, left: Id, rest: Id, mid: Id, prop_edit: Id, drop_pop: Id, drop_list: Id, pick_pop: Id, pick_list: Id, tabs: Id, st_tree: Id, tgrid: Id, ease_pop: Id, ease_list: Id, st_rec: Id, st_slider: Id, st_play: Id, st_stop: Id, st_add_cat: Id, st_add: Id, st_rename: Id, st_dup: Id, st_del: Id },
    labels: struct { doc: Label, size: Label, zoom: Label, sel: Label, hover: Label, cursor: Label } = undefined,
    /// The States panel's recording indicator and the scrub time.
    st_ind: Label = undefined,
    st_t: Label = undefined,
    sel_box: Box = .{},
    hover_box: Box = .{},

    // The viewed project.
    dir: []u8 = &.{},
    palette: ?[]const u8 = null,
    reload: ?ui.HotReload = null,
    doc: ui.Screen = undefined,
    doc_live: bool = false,
    doc_name: []u8 = &.{},
    docs: std.ArrayList(DocInfo) = .empty,
    docs_arena: std.heap.ArenaAllocator,
    /// Bumped when the doc's baked textures may have changed (the drawer reloads them).
    tex_gen: u32 = 0,
    last_report: ui.reload.Report = .{},

    // Outline and mapping (rebuilt on every open and reload).
    outline: std.heap.ArenaAllocator,
    src: std.ArrayList(Src) = .empty,
    nodes: std.ArrayList(kit.tree.Node) = .empty,
    rt_to_src: []u32 = &.{},
    sel: ?u32 = null,
    /// The selected node's path; kept when the selection is cleared by a failed rebuild, so a reload can restore it.
    sel_path: std.ArrayList(u8) = .empty,
    hover: ?u32 = null,
    cursor: ?[2]f32 = null,

    // The view.
    preset: Preset = .document,
    zoom: f32 = 1,
    /// The document's drawable size in pixels (the offscreen target's size).
    canvas: [2]f32 = default_canvas,
    canvas_tex: ui.draw.TextureId = 0,
    tex_size: [2]u32 = .{ 0, 0 },
    stage_px: [4]f32 = @splat(0),
    ui_scale: f32 = 1,

    // Console and inspector.
    log: std.ArrayList([]u8) = .empty,
    log_items: std.ArrayList([]const u8) = .empty,
    props: std.ArrayList(kit.props.Prop) = .empty,
    prop_arena: std.heap.ArenaAllocator,
    /// While the rows of a node are listed: it is generated (rows read-only), or inherits (its overrides are marked).
    props_ro: bool = false,
    props_inherits: bool = false,

    events: usize = 0,
    quit: bool = false,
    /// The last error `report` logged, so a failure that repeats every frame prints once.
    last_err: ?anyerror = null,
    last_where: []const u8 = "",
    /// The row `selectDoc` just selected: the `selected` event it raises is ours, and `onEvent` skips that one.
    pending_doc: ?u32 = null,
    stage_shown: bool = true,

    // Editing (U5c): the grid's bindings, the undo history, the live preview and the canvas drag.
    /// The schema property each row of `props` edits (null: read-only).
    binds: std.ArrayList(?schema.Property) = .empty,
    editing: ?struct { index: u32, field: u32, grid: Id } = null,
    /// The source node whose name is being typed over its tree row (shares `prop_input`).
    renaming: ?u32 = null,
    /// "Add component instance": the node that gets it, and the components offered (owned by `pick_arena`).
    pick_parent: u32 = 0,
    pick_names: std.ArrayList([]const u8) = .empty,
    pick_arena: std.heap.ArenaAllocator,
    history: edit.History,
    /// Each file's text as the editor last wrote or read it: another text on disk is a change from outside.
    known: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Document name to the file that holds it.
    doc_files: std.StringHashMapUnmanaged([]u8) = .empty,
    mtime_floor: i96 = 0,
    preview: Preview,
    drag: ?Drag = null,
    handles: [8]Id = undefined,
    handle_on: [8]bool = @splat(false),
    handle_rect: [4]f32 = @splat(0),
    caps: Caps = .{},
    cursor_kind: CursorKind = .arrow,
    flash: [200]u8 = undefined,
    flash_len: usize = 0,
    flash_ttl: f32 = 0,
    /// Set while the editor reloads after its own write: the console does not log it again.
    quiet_reload: bool = false,
    /// `--check` only: called between a bake that rejects a write and the write-back, to play an outside writer.
    race_hook: ?*const fn (*Editor, []const u8) void = null,
    undo_label: [160]u8 = undefined,
    redo_label: [160]u8 = undefined,
    hex_buf: [16]u8 = undefined,
    /// Agent commands: the text of the document's file at `snapshot`.
    snapshot: ?[]u8 = null,

    // Assets (U6c): the project's textures, palette, text styles and loc catalog, the language preview and the picker.
    assets: ?ea.Assets = null,
    /// Localizes the open document with the previewed language; null without a loc catalog.
    bridge: ?Bridge = null,
    /// The previewed language: an index into the loc's locales, or `locales.len` for "keys" (the document shows its keys). Editor-only.
    lang: u32 = 0,
    /// The `--loc` and `--font-map` options.
    loc_opt: ?[]const u8 = null,
    font_opt: ?[]const u8 = null,
    /// The `--material-layout` files, passed to every bake and read by the inspector's Material section.
    layout_paths: [max_layout_args][]const u8 = undefined,
    layout_count: usize = 0,
    /// The palette path the editor found by convention (`<project>/palette.json`); `palette` points at it then.
    palette_own: ?[]u8 = null,
    /// The palette came from `--palette` (a reload passes it again) and not from `<project>/palette.json` (a reload looks again).
    palette_given: bool = false,
    /// The style names behind the Style row's items (`prop_arena`).
    style_pick: []const []const u8 = &.{},
    /// The selected node's text row is a loc key.
    text_key: bool = false,
    pn: PickNodes = undefined,
    ap: AssetPick = .{},
    ap_arena: std.heap.ArenaAllocator,
    ap_input: kit.TextInput,
    border_input: kit.TextInput,
    ap_info: Label = undefined,
    ap_title: Label = undefined,
    chip_hex: [16]u8 = undefined,
    /// The preview texture slot and the project-relative path the drawer shows in it (`prev_gen` changes with the path).
    prev_tex: ui.draw.TextureId = 0,
    prev_gen: u32 = 0,
    prev_path: ?[]u8 = null,
    /// The text keys last said missing from the catalog (so a reload does not repeat it).
    missing_note: [240]u8 = undefined,
    missing_len: usize = 0,

    // The States panel (U6b).
    /// The previewed states, one per category, the most recently picked last (it is where edits are recorded).
    pv: std.ArrayList(Pv) = .empty,
    /// Edits go to the previewed state's patches (the toolbar switch of the States panel); off, they go to the base.
    recording: bool = true,
    st: [2]StModel,
    st_cur: u1 = 0,
    /// The selected row of the States tree (an index into `st[st_cur].rows`).
    st_sel: ?u32 = null,
    /// The States tree row whose name is being typed (shares `prop_input`).
    st_renaming: ?u32 = null,
    /// The name `duplicate_state` made, for the caller to select (owned).
    st_fresh: ?[]u8 = null,
    /// The next States tree selection event is the editor's own (selectStateRow): it does not preview.
    st_quiet: bool = false,
    /// The recording target last said in the console (empty: not recording).
    rec_note: [200]u8 = undefined,
    rec_note_len: usize = 0,
    /// The transition grid: the rows of the selected category or state.
    t_props: std.ArrayList(kit.props.Prop) = .empty,
    t_arena: std.heap.ArenaAllocator,
    scrub: Scrub = .{},

    // The timeline dock (M7).
    tl: tlm.Dock,
    tl_time: Label = undefined,
    tl_play: Label = undefined,
    /// The Timeline tab was showing at the last step, and the lanes' width then.
    tl_shown: bool = false,
    tl_lanes_w: f32 = 0,

    fn create(a: Allocator, io: std.Io, device: kit.controls.Device, o: Options) !*Editor {
        const e = try a.create(Editor);
        errdefer a.destroy(e);
        e.* = .{
            .a = a,
            .io = io,
            .engine = undefined,
            .styles = .init(a),
            .project = undefined,
            .screen = undefined,
            .controls = undefined,
            .open_field = undefined,
            .prop_input = undefined,
            .history = .{ .a = a },
            .preview = .{ .arena = .init(a) },
            .ids = undefined,
            .outline = .init(a),
            .prop_arena = .init(a),
            .docs_arena = .init(a),
            .pick_arena = .init(a),
            .ap_arena = .init(a),
            .ap_input = undefined,
            .border_input = undefined,
            .loc_opt = o.loc,
            .font_opt = o.font_map,
            .layout_paths = o.layouts,
            .layout_count = o.layout_count,
            .st = .{ .{ .arena = .init(a) }, .{ .arena = .init(a) } },
            .t_arena = .init(a),
            .tl = .init(a),
        };
        e.menu.init();
        errdefer e.styles.deinit();
        errdefer e.t_arena.deinit();
        errdefer e.tl.deinit();
        errdefer for (&e.st) |*m| m.arena.deinit();
        errdefer e.docs_arena.deinit();
        errdefer e.pick_arena.deinit();
        errdefer e.ap_arena.deinit();
        errdefer e.outline.deinit();
        errdefer e.prop_arena.deinit();
        errdefer e.preview.arena.deinit();
        errdefer e.history.deinit();
        e.engine = try a.create(host.text.Engine);
        errdefer a.destroy(e.engine);
        e.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer e.engine.deinit();
        _ = try e.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = text_size, .mode = .sdf });
        e.project = try ui.Project.load(a, blob);
        errdefer e.project.deinit();
        e.screen = try e.project.create(a, "UiEditor", .{ .pixels = .{ 1280, 720 }, .engine = e.engine.apiEngine() });
        errdefer e.screen.deinit();
        try e.bindUi(device);
        errdefer e.controls.deinit();
        errdefer e.open_field.deinit();
        errdefer e.prop_input.deinit();
        errdefer e.ap_input.deinit();
        errdefer e.border_input.deinit();
        e.syncEditMenu();
        e.logf("GabKit UI editor", .{});
        e.openProject(o.startProject(), o.doc, o.palette) catch |err| {
            e.logf("cannot open {s}: {s}", .{ o.startProject(), @errorName(err) });
        };
        if (o.is_copy) e.say("editing a copy in {s}", .{o.startProject()});
        return e;
    }

    fn destroy(e: *Editor) void {
        const a = e.a;
        e.closeProject();
        for (e.log.items) |l| a.free(l);
        e.log.deinit(a);
        e.log_items.deinit(a);
        e.props.deinit(a);
        e.prop_arena.deinit();
        e.docs.deinit(a);
        e.docs_arena.deinit();
        e.pick_names.deinit(a);
        e.pick_arena.deinit();
        e.ap.labels.deinit(a);
        e.ap.rows.deinit(a);
        e.ap_arena.deinit();
        if (e.prev_path) |p| a.free(p);
        if (e.palette_own) |p| a.free(p);
        e.sel_path.deinit(a);
        e.nodes.deinit(a);
        e.outline.deinit();
        e.binds.deinit(a);
        e.history.deinit();
        e.clearKnown();
        e.known.deinit(a);
        e.clearDocFiles();
        e.doc_files.deinit(a);
        e.preview.origs.deinit(a);
        e.preview.arena.deinit();
        e.pvClear();
        e.pv.deinit(a);
        for (&e.st) |*m| {
            m.rows.deinit(a);
            m.nodes.deinit(a);
            m.arena.deinit();
        }
        e.t_props.deinit(a);
        e.t_arena.deinit();
        e.tl.deinit();
        if (e.st_fresh) |n| a.free(n);
        if (e.snapshot) |t| a.free(t);
        e.prop_input.deinit();
        e.open_field.deinit();
        e.ap_input.deinit();
        e.border_input.deinit();
        e.controls.deinit();
        e.screen.deinit();
        e.project.deinit();
        // The engine keeps the style names the arena holds.
        e.engine.deinit();
        e.styles.deinit();
        a.destroy(e.engine);
        a.destroy(e);
    }

    fn find(e: *Editor, path: []const u8) Id {
        return e.screen.runtime.find(path) orelse std.debug.panic("ui-editor screen has no node {s}", .{path});
    }

    /// Finds the nodes, binds the controls and fills what never changes.
    fn bindUi(e: *Editor, device: kit.controls.Device) !void {
        e.ids = .{
            .tree = e.find(p_tree),
            .docs = e.find(p_docs),
            .grid = e.find(p_grid),
            .log = e.find(p_log),
            .view = e.find(p_view),
            .clip = e.find(p_view ++ "/Clip"),
            .inner = e.find(p_view ++ "/Clip/Inner"),
            .stage = e.find(p_view ++ "/Clip/Inner/Stage"),
            .shot = e.find(p_view ++ "/Clip/Inner/Stage/Shot"),
            .hit = e.find(p_view ++ "/Clip/Inner/Stage/Hit"),
            .open_pop = e.find("OpenPop"),
            .open_path = e.find("OpenPop/Path"),
            .main = e.find(p_main),
            .left = e.find(p_left),
            .rest = e.find(p_rest),
            .mid = e.find(p_mid),
            .prop_edit = e.find("PropEdit"),
            .drop_pop = e.find("DropPop"),
            .drop_list = e.find("DropPop/List"),
            .pick_pop = e.find("PickPop"),
            .pick_list = e.find("PickPop/List"),
            .tabs = e.find(p_right),
            .st_tree = e.find(p_states ++ "/Tree"),
            .tgrid = e.find(p_states ++ "/Foot/TGrid"),
            .ease_pop = e.find("EasePop"),
            .ease_list = e.find("EasePop/List"),
            .st_rec = e.find(p_states ++ "/Foot/Rec"),
            .st_slider = e.find(p_states ++ "/Foot/Scrub/Slider"),
            .st_play = e.find(p_states ++ "/Foot/Scrub/Play"),
            .st_stop = e.find(p_states ++ "/Foot/Scrub/Stop"),
            .st_add_cat = e.find(p_states ++ "/Bar/AddCat"),
            .st_add = e.find(p_states ++ "/Bar/AddState"),
            .st_rename = e.find(p_states ++ "/Bar/Rename"),
            .st_dup = e.find(p_states ++ "/Bar/Dup"),
            .st_del = e.find(p_states ++ "/Bar/Del"),
        };
        const ap = "AssetPop/";
        e.pn = .{
            .pop = e.find("AssetPop"),
            .title = e.find(ap ++ "Title"),
            .search = e.find(ap ++ "Search"),
            .list = e.find(ap ++ "List"),
            .thumb = e.find(ap ++ "PrevBox/Thumb"),
            .chip = e.find(ap ++ "PrevBox/Chip"),
            .lines = .{ e.find(ap ++ "PrevBox/L0"), e.find(ap ++ "PrevBox/L1"), e.find(ap ++ "PrevBox/L2"), e.find(ap ++ "PrevBox/L3") },
            .info = e.find(ap ++ "Info"),
            .border_label = e.find(ap ++ "BorderLabel"),
            .border = e.find(ap ++ "Border"),
        };
        e.ap_info = .{ .id = e.pn.info };
        e.ap_title = .{ .id = e.pn.title };
        try e.screen.node(e.pn.info).reserveText(300, null);
        try e.screen.node(e.pn.title).reserveText(64, null);
        e.st_ind = .{ .id = e.find(p_states ++ "/Foot/Ind") };
        e.st_t = .{ .id = e.find(p_states ++ "/Foot/Scrub/T") };
        try e.screen.node(e.st_ind.id).reserveText(300, null);
        try e.screen.node(e.st_t.id).reserveText(16, null);
        for (&e.handles, 0..) |*h, i| {
            var nb: [128]u8 = undefined;
            h.* = e.find(std.fmt.bufPrint(&nb, p_view ++ "/Clip/Inner/Stage/H{d}", .{i}) catch unreachable);
        }
        e.sel_box.id = e.find(p_view ++ "/Clip/Inner/Stage/Sel");
        e.hover_box.id = e.find(p_view ++ "/Clip/Inner/Stage/Hover");
        const names = [_][]const u8{ "Doc", "Size", "Zoom", "Sel", "Hover", "Cursor" };
        inline for (names, 0..) |n, i| {
            const id = e.find("Status/" ++ n);
            try e.screen.node(id).reserveText(300, null);
            @field(e.labels, std.meta.fieldNames(@TypeOf(e.labels))[i]) = .{ .id = id };
        }
        e.controls = try kit.Controls.init(e.a, &e.screen, .{ .device = device });
        errdefer e.controls.deinit();
        const c = &e.controls;
        try c.setMenuPopups(&.{ e.find("Menu0"), e.find("Menu1"), e.find("Menu2") }, 64);
        c.setShortcuts(&e.menu.shortcuts);
        try c.setMenuBar(e.find("MenuBar"), &e.menu.menus);
        try c.setSplitter(e.ids.main, .{ .mode = .fixed_first, .value = 230, .min_first = 120, .min_second = 420 });
        try c.setSplitter(e.ids.left, .{ .mode = .fixed_first, .value = 150, .min_first = 60, .min_second = 80 });
        try c.setSplitter(e.ids.rest, .{ .mode = .fixed_second, .value = 290, .min_first = 300, .min_second = 200 });
        try c.setSplitter(e.ids.mid, .{ .mode = .fixed_second, .value = 130, .min_first = 120, .min_second = 50 });
        // Fixed, generous viewports: the pools do not grow with the window.
        try c.setRows(e.ids.docs, "EkListRow", .{ .viewport = 1400, .label_bytes = 64 });
        try c.setRows(e.ids.tree, "EdTreeRow", .{ .viewport = 1400, .label_bytes = 96 });
        try c.setTreeOptions(e.ids.tree, .{ .indent = 12, .reorder = true });
        try c.setRows(e.ids.grid, "EdPropRow", .{ .viewport = 1400, .label_bytes = 96 });
        try c.setNameWidth(e.ids.grid, 96);
        try c.setRows(e.ids.log, "EkListRowPlain", .{ .viewport = 1400, .label_bytes = 128 });
        e.open_field = try kit.TextInput.init(e.a, textConfig(&e.screen, e.ids.open_path, 512));
        e.prop_input = try kit.TextInput.init(e.a, textConfig(&e.screen, e.ids.prop_edit, 512));
        try c.setRows(e.ids.drop_list, "EkListRowPlain", .{ .viewport = 168 });
        try c.setRows(e.ids.ease_list, "EkListRowPlain", .{ .viewport = 168 });
        try c.setRows(e.ids.st_tree, "EdTreeRow", .{ .viewport = 1400, .label_bytes = 96 });
        try c.setTreeOptions(e.ids.st_tree, .{ .indent = 12, .reorder = false });
        try c.setRows(e.ids.tgrid, "EdPropRow", .{ .viewport = 400, .label_bytes = 64 });
        try c.setNameWidth(e.ids.tgrid, 96);
        try c.setRange(e.ids.st_slider, 0, 1, 0);
        try c.setChecked(e.ids.st_rec, true);
        try c.setRows(e.ids.pick_list, "EkListRowPlain", .{ .viewport = 220, .label_bytes = 96 });
        try c.setRows(e.pn.list, "EkListRowPlain", .{ .viewport = 200, .label_bytes = 160 });
        e.ap_input = try kit.TextInput.init(e.a, textConfig(&e.screen, e.pn.search, 128));
        errdefer e.ap_input.deinit();
        e.border_input = try kit.TextInput.init(e.a, textConfig(&e.screen, e.pn.border, 16));
        errdefer e.border_input.deinit();
        try c.setTooltipNode(e.find("Tip"));
        try e.tlBind();
        // The canvas image: a runtime texture the drawer fills with the offscreen target.
        e.canvas_tex = try e.screen.registerTexture("doc-canvas", @intFromFloat(default_canvas[0]), @intFromFloat(default_canvas[1]), null);
        e.tex_size = .{ @intFromFloat(default_canvas[0]), @intFromFloat(default_canvas[1]) };
        try e.screen.node(e.ids.shot).setTexture(e.canvas_tex);
        e.prev_tex = try e.screen.registerTexture("asset-preview", 16, 16, null);
        try e.screen.node(e.pn.thumb).setTexture(e.prev_tex);
        c.clearEvents();
    }

    fn textConfig(screen: *ui.Screen, field: Id, capacity: usize) kit.text_input.Config {
        const rt = &screen.runtime;
        return .{
            .screen = screen,
            .value = rt.findFrom(field, "Clip/Value").?,
            .field = field,
            .caret = rt.findFrom(field, "Clip/Caret").?,
            .selection = rt.findFrom(field, "Clip/Selection").?,
            .placeholder = rt.findFrom(field, "Placeholder").?,
            .capacity = capacity,
        };
    }

    /// The editor's own view: `pixels` drawable pixels, `scale` of them per editor pixel (the pixel density).
    fn setView(e: *Editor, pixels: [2]f32, scale: f32) void {
        e.ui_scale = scale;
        e.screen.setCanvas(pixels, .{ pixels[0] / scale, pixels[1] / scale });
    }

    // ── console ──────────────────────────────────────────────────────────────────────────────

    fn logf(e: *Editor, comptime fmt: []const u8, args: anytype) void {
        var buf: [768]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        e.logText(text);
    }

    /// Adds `text` (one console line per line of text) and shows the end.
    fn logText(e: *Editor, text: []const u8) void {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r ");
            if (trimmed.len == 0) continue;
            const owned = e.a.dupe(u8, trimmed) catch return;
            e.log.append(e.a, owned) catch {
                e.a.free(owned);
                return;
            };
            if (e.log.items.len > max_log) e.a.free(e.log.orderedRemove(0));
        }
        e.log_items.clearRetainingCapacity();
        for (e.log.items) |l| e.log_items.append(e.a, l) catch return;
        e.controls.setItems(e.ids.log, e.log_items.items) catch return;
        if (e.log_items.items.len != 0) e.controls.scrollToIndex(e.ids.log, @intCast(e.log_items.items.len - 1)) catch {};
    }

    // ── projects and documents ───────────────────────────────────────────────────────────────

    /// Logs an error at an editor boundary (an input, an update or a frame) and carries on; a repeat prints once.
    fn report(e: *Editor, comptime where: []const u8, err: anyerror) void {
        if (e.last_err) |last| if (last == err and std.mem.eql(u8, e.last_where, where)) return;
        e.last_err = err;
        e.last_where = where;
        e.logf("{s} failed: {s}", .{ where, @errorName(err) });
    }

    /// A step of the kind `where` (a prefix of what `report` was given) succeeded: the next failure logs again.
    fn ok(e: *Editor, prefix: []const u8) void {
        if (std.mem.startsWith(u8, e.last_where, prefix)) e.last_err = null;
    }

    /// Empties the outline, the document list and the inspector: nothing may keep pointing into a model that goes away.
    fn clearOutline(e: *Editor) void {
        _ = e.outline.reset(.free_all);
        e.src = .empty;
        e.nodes.clearRetainingCapacity();
        e.rt_to_src = &.{};
        e.sel = null;
        e.hover = null;
        e.controls.setNodes(e.ids.tree, e.nodes.items) catch {};
        e.props.clearRetainingCapacity();
        _ = e.prop_arena.reset(.retain_capacity);
        e.controls.setProps(e.ids.grid, e.props.items, null) catch {};
        e.clearStates();
    }

    fn clearDocs(e: *Editor) void {
        e.docs.clearRetainingCapacity();
        _ = e.docs_arena.reset(.free_all);
        e.controls.setCount(e.ids.docs, 0) catch {};
    }

    fn closeProject(e: *Editor) void {
        e.dropAssets();
        e.clearOutline();
        e.clearDocs();
        if (e.reload) |*r| {
            if (e.doc_live) {
                r.remove(&e.doc);
                e.tl.handle = null;
                e.doc.deinit();
                e.doc_live = false;
            }
            r.deinit();
            e.reload = null;
        }
        e.a.free(e.dir);
        e.dir = &.{};
        e.a.free(e.doc_name);
        e.doc_name = &.{};
        e.clearDocFiles();
    }

    /// Opens a project directory, or the directory of a `.ui.zon` file with that file's document. A failed bake leaves
    /// the open project as it was and fills the console. Reopening the same directory keeps the document and the selection
    /// unless `doc` names another. `palette` belongs to this project only.
    /// The palette to hand to `openProject` when the same project is opened again: only one the user gave.
    fn paletteArg(e: *const Editor) ?[]const u8 {
        return if (e.palette_given) e.palette else null;
    }

    fn openProject(e: *Editor, path: []const u8, doc: ?[]const u8, palette: ?[]const u8) !void {
        var dir: []const u8 = path;
        var stem: ?[]const u8 = doc;
        if (std.mem.endsWith(u8, path, ".ui.zon")) {
            dir = std.fs.path.dirname(path) orelse ".";
            if (stem == null) stem = std.fs.path.basename(path)[0 .. std.fs.path.basename(path).len - ".ui.zon".len];
        }
        var adopted = false;
        // The palette: the one given, else `<project>/palette.json` when there is one. Copied: it outlives the argument.
        const eff_palette: ?[]u8 = blk: {
            if (palette) |p| break :blk try e.a.dupe(u8, p);
            const conv = try std.fs.path.join(e.a, &.{ dir, "palette.json" });
            if (std.Io.Dir.cwd().access(e.io, conv, .{})) |_| break :blk conv else |_| e.a.free(conv);
            break :blk null;
        };
        errdefer if (!adopted) if (eff_palette) |p| e.a.free(p);
        var diag: std.Io.Writer.Allocating = .init(e.a);
        defer diag.deinit();
        var next = ui.HotReload.init(e.a, e.io, .{ .dir = dir, .palette = eff_palette, .material_layouts = e.layout_paths[0..e.layout_count] }, &diag.writer) catch |err| {
            e.logf("open {s} failed: {s}", .{ dir, @errorName(err) });
            e.logText(diag.written());
            return err;
        };
        errdefer if (!adopted) next.deinit();
        const owned_dir = try e.a.dupe(u8, dir);
        errdefer if (!adopted) e.a.free(owned_dir);
        // The new bake is good: from here the old project goes.
        const same_dir = std.mem.eql(u8, e.dir, dir);
        const saved_sel: ?[]u8 = if (same_dir and e.sel_path.items.len != 0) try e.a.dupe(u8, e.sel_path.items) else null;
        defer if (saved_sel) |p| e.a.free(p);
        const saved_doc: ?[]u8 = if (same_dir and e.doc_name.len != 0) try e.a.dupe(u8, e.doc_name) else null;
        defer if (saved_doc) |d| e.a.free(d);
        e.closeProject();
        // Another project: its undo steps and file texts do not apply.
        if (!same_dir) {
            e.history.clear();
            e.clearKnown();
            e.syncEditMenu();
        }
        e.reload = next;
        e.dir = owned_dir;
        if (e.palette_own) |old| e.a.free(old);
        e.palette_own = eff_palette;
        e.palette = eff_palette;
        e.palette_given = palette != null;
        e.last_err = null;
        adopted = true;
        e.logf("opened {s}", .{dir});
        try e.ensureStyles();
        e.loadAssets();
        try e.rebuildDocs();
        const want = stem orelse saved_doc;
        const name = if (want) |w| (if (e.docIndex(w) != null) w else null) else null;
        const pick = name orelse e.firstDoc() orelse return error.NoDocuments;
        try e.openDoc(pick);
        if (saved_sel) |p| if (saved_doc != null and std.mem.eql(u8, saved_doc.?, e.doc_name)) {
            if (e.findPath(p)) |s| try e.selectEx(s, false, false);
        };
    }

    /// The text engine's styles are fixed once a reload checks them: add every style the project names that it lacks, at a
    /// plain size (the editor shows layout, not the game's font catalog).
    fn ensureStyles(e: *Editor) !void {
        const model = e.reload.?.project().model;
        var names = try ui.fonts.collectStyleNames(e.a, model);
        defer names.deinit(e.a);
        for (names.keys()) |name| if (try e.addStyleNamed(name)) e.logf("text style \"{s}\" is not in the editor: shown at 16 px", .{name});
    }

    /// Registers text style `name` (16 px) when the engine lacks it, so a document may name it. True when it was added.
    fn addStyleNamed(e: *Editor, name: []const u8) !bool {
        if (e.engine.apiEngine().style(name)) |_| return false else |_| {}
        const owned = try e.styles.allocator().dupe(u8, name);
        _ = try e.engine.addStyle(.{ .name = owned, .fonts = host.text.bundled_fonts, .size = 16, .mode = .sdf });
        return true;
    }

    /// The document list, with names copied out of the model (a reload frees it). On failure the list is empty.
    fn rebuildDocs(e: *Editor) !void {
        errdefer e.clearDocs();
        const model = e.reload.?.project().model;
        e.docs.clearRetainingCapacity();
        _ = e.docs_arena.reset(.free_all);
        for (model.documents) |d| try e.docs.append(e.a, .{ .name = try e.docs_arena.allocator().dupe(u8, d.name), .screen = d.kind == .screen });
        try e.controls.setCount(e.ids.docs, @intCast(e.docs.items.len));
        try e.fillRows();
        if (e.doc_live) if (e.docIndex(e.doc_name)) |i| try e.selectDoc(i);
    }

    /// Marks row `i` of the document list: the `selected` event that raises is ours, not a click, and is dropped.
    fn selectDoc(e: *Editor, i: u32) !void {
        if (e.controls.selectedIndex(e.ids.docs) == i) return;
        e.pending_doc = i;
        try e.controls.select(e.ids.docs, i);
    }

    fn docIndex(e: *Editor, name: []const u8) ?u32 {
        for (e.docs.items, 0..) |d, i| if (std.mem.eql(u8, d.name, name)) return @intCast(i);
        return null;
    }

    fn firstDoc(e: *Editor) ?[]const u8 {
        for (e.docs.items) |d| if (d.screen) return d.name;
        return if (e.docs.items.len != 0) e.docs.items[0].name else null;
    }

    fn openDoc(e: *Editor, name: []const u8) !void {
        var rl = &e.reload.?;
        const same = std.mem.eql(u8, e.doc_name, name);
        if (e.doc_live) {
            e.detachDoc();
            rl.remove(&e.doc);
            e.tl.handle = null;
            e.doc.deinit();
            e.doc_live = false;
        }
        // The old runtime tree is gone: the outline, mapping and hover that point into it go with it.
        e.clearOutline();
        const owned = try e.a.dupe(u8, name);
        e.a.free(e.doc_name);
        e.doc_name = owned;
        if (!same) {
            e.sel_path.clearRetainingCapacity();
            e.pvClear();
        }
        rl.create(e.a, &e.doc, owned, .{ .pixels = default_canvas, .engine = e.engine.apiEngine() }, null, null) catch |err| {
            e.logf("cannot create {s}: {s}", .{ name, @errorName(err) });
            e.sel_path.clearRetainingCapacity();
            try e.afterDocChange();
            return err;
        };
        e.doc_live = true;
        e.tex_gen +%= 1;
        try e.attachDoc();
        try e.afterDocChange();
        if (e.docIndex(name)) |i| try e.selectDoc(i);
        e.logf("document {s} ({d} nodes)", .{ name, e.src.items.len });
    }

    /// The canvas, the outline, the selection and the inspector follow the document that is now open. A selection that
    /// still exists (by path) comes back without scrolling the hierarchy.
    fn afterDocChange(e: *Editor) !void {
        // A swapped runtime tree has none of the preview's writes: forget them.
        e.dropPreview();
        // The previewed states that still exist are selected again; a scrub session ends.
        e.reapplyPreview();
        e.drag = null;
        // An open value editor is bound to a row of the grid that is about to be rebuilt: close it (the rows come with the selection).
        e.closePropEditor() catch {};
        // The picker's target node is a source index of the tree that is about to be rebuilt.
        if (e.controls.isPopupOpen(e.ids.pick_pop)) e.controls.closePopup(e.ids.pick_pop) catch {};
        e.closeAssetPop() catch {};
        try e.applyCanvas();
        try e.rebuildOutline();
        e.scanKeys();
        try e.rebuildStates();
        try e.syncStatesUi();
        e.tlRebuild() catch |err| e.report("timeline", err);
        if (e.sel_path.items.len != 0) if (e.findPath(e.sel_path.items)) |s| {
            try e.selectEx(s, false, false);
            return e.syncOverlay(true);
        };
        try e.select(null, false);
        try e.syncOverlay(true);
    }

    /// Whole pixels from 1 to `max_canvas`; zero, NaN and absurd sizes are not drawables.
    fn clampSide(v: f32) f32 {
        return if (!(v >= 1)) 1 else @min(@floor(v), max_canvas);
    }

    fn canvasSize(e: *Editor) [2]f32 {
        const s = e.preset.size() orelse e.doc.runtime.document.canvas orelse default_canvas;
        return .{ clampSide(s[0]), clampSide(s[1]) };
    }

    /// Sizes the document's view, the canvas texture and the stage for the preset and zoom.
    fn applyCanvas(e: *Editor) !void {
        if (!e.doc_live) return;
        const size = e.canvasSize();
        e.canvas = size;
        e.doc.view = ui.layout.defaultView(&e.doc.runtime, size);
        const w: u32 = @intFromFloat(size[0]);
        const h: u32 = @intFromFloat(size[1]);
        if (w != e.tex_size[0] or h != e.tex_size[1]) {
            try e.screen.replaceTexture(e.canvas_tex, w, h, null);
            e.tex_size = .{ w, h };
        }
        try e.layoutStage(true);
    }

    /// Stage and scroll content sizes from the canvas, the zoom and the viewport; only writes what changed.
    fn layoutStage(e: *Editor, force: bool) !void {
        const sw = @round(e.canvas[0] * e.zoom);
        const sh = @round(e.canvas[1] * e.zoom);
        const clip = (try e.screen.read(e.ids.clip)).rect;
        const iw = @max(@floor(clip.w), sw + 2 * margin);
        const ih = @max(@floor(clip.h), sh + 2 * margin);
        const now: [4]f32 = .{ sw, sh, iw, ih };
        if (!force and std.mem.eql(f32, &now, &e.stage_px)) return;
        e.stage_px = now;
        try e.screen.node(e.ids.stage).set(.w, .{ .px = sw });
        try e.screen.node(e.ids.stage).set(.h, .{ .px = sh });
        try e.screen.node(e.ids.inner).set(.w, .{ .px = iw });
        try e.screen.node(e.ids.inner).set(.h, .{ .px = ih });
        try e.controls.finish();
    }

    fn setPreset(e: *Editor, p: Preset) !void {
        e.preset = p;
        e.menu.markPreset(p);
        try e.applyCanvas();
        try e.rebuildProps();
        try e.syncOverlay(true);
    }

    fn setZoom(e: *Editor, z: f32) !void {
        e.zoom = std.math.clamp(z, zoom_min, zoom_max);
        try e.layoutStage(false);
        try e.syncOverlay(true);
    }

    fn stepZoom(z: f32, dir: i32) f32 {
        if (dir > 0) {
            for (zoom_steps) |s| if (s > z * 1.001) return s;
            return zoom_max;
        }
        var i: usize = zoom_steps.len;
        while (i > 0) {
            i -= 1;
            if (zoom_steps[i] < z / 1.001) return zoom_steps[i];
        }
        return zoom_min;
    }

    fn zoomStep(e: *Editor, dir: i32) !void {
        try e.setZoom(stepZoom(e.zoom, dir));
    }

    fn zoomFit(e: *Editor) !void {
        const clip = (try e.screen.read(e.ids.clip)).rect;
        const fit = @min((clip.w - 2 * margin) / e.canvas[0], (clip.h - 2 * margin) / e.canvas[1]);
        try e.setZoom(@floor(@max(fit, zoom_min) * 100) / 100);
    }

    // ── outline and the runtime-to-source mapping ───────────────────────────────────────────

    /// Lists the document's source nodes (the records of its own range in the baked model: instances stay leaves of the
    /// component they name, their mounted children are the document's own nodes) and maps each to the runtime node it
    /// became: the parent's runtime node, below the mount path when there is one, then the first unclaimed child of that
    /// name. Everything below an instance in the runtime tree belongs to that instance's source node.
    fn rebuildOutline(e: *Editor) !void {
        if (!e.doc_live) return e.clearOutline();
        // `buildOutline` fails before it swaps; `setNodes` fails after, and then the new state is simply emptied.
        e.buildOutline() catch |err| {
            e.clearOutline();
            return err;
        };
        e.controls.setNodes(e.ids.tree, e.nodes.items) catch |err| {
            e.clearOutline();
            return err;
        };
    }

    /// Builds into fresh storage and swaps it in, as its last step, only when it is whole (the errdefers never see storage the
    /// editor owns). Names are copied out of the model, so the lists stay valid when a reload frees it. Folding carries over by
    /// path.
    fn buildOutline(e: *Editor) !void {
        var next = std.heap.ArenaAllocator.init(e.a);
        errdefer next.deinit();
        const arena = next.allocator();
        var src: std.ArrayList(Src) = .empty;
        var nodes: std.ArrayList(kit.tree.Node) = .empty;
        errdefer nodes.deinit(e.a);
        const rt = &e.doc.runtime;
        const model = rt.model;
        const di = for (model.documents, 0..) |d, i| {
            if (std.mem.eql(u8, d.name, e.doc_name)) break i;
        } else return error.UnknownElement;
        const first = model.documents[di].root;
        const end = model.nodes[first].end;
        var stack: std.ArrayList(struct { end: u32, idx: u32 }) = .empty;
        // What the old outline had folded, by path.
        var folded: std.StringHashMapUnmanaged(bool) = .empty;
        if (e.src.items.len == e.nodes.items.len) {
            try folded.ensureTotalCapacity(arena, @intCast(e.src.items.len));
            for (e.src.items, e.nodes.items) |old, node| folded.putAssumeCapacity(old.path, node.expanded);
        }
        var i = first;
        while (i < end) : (i += 1) {
            while (stack.items.len != 0 and stack.items[stack.items.len - 1].end <= i) _ = stack.pop();
            const parent: u32 = if (stack.items.len != 0) stack.items[stack.items.len - 1].idx else none;
            const local = model.nodes[i].local;
            const path: []const u8 = if (parent == none) "" else if (src.items[parent].path.len == 0)
                try arena.dupe(u8, local.name)
            else
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ src.items[parent].path, local.name });
            const idx: u32 = @intCast(src.items.len);
            try src.append(arena, .{ .rec = i, .parent = parent, .depth = @intCast(stack.items.len), .path = path });
            try stack.append(arena, .{ .end = model.nodes[i].end, .idx = idx });
            const label = if (model.nodes[i].component) |c|
                try std.fmt.allocPrint(arena, "{s}  [{s}]", .{ local.name, model.documents[c].name })
            else
                try arena.dupe(u8, local.name);
            // The old outline (when it is this document's) says what was folded.
            const was = folded.get(path) orelse true;
            try nodes.append(e.a, .{
                .depth = @intCast(stack.items.len - 1),
                .label = label,
                .expanded = was,
                .icon = if (model.nodes[i].component != null) 2 else if (local.text != null) 4 else if (local.sprite != null or local.nine != null) 3 else 1,
            });
        }
        kit.tree.fixChildren(nodes.items);
        e.markGenerated(arena, src.items);
        // Runtime side.
        const map = try arena.alloc(u32, rt.static_count);
        @memset(map, none);
        for (src.items, 0..) |*s, k| {
            if (k == 0) {
                s.rt = 0;
                map[0] = 0;
                continue;
            }
            const parent_rt = src.items[s.parent].rt;
            if (parent_rt == none) continue;
            const mount = model.nodes[s.rec].local.mount;
            const target: u32 = if (mount.len == 0) parent_rt else blk: {
                const id = rt.findFrom(rt.publicId(parent_rt), mount) orelse continue;
                break :blk rt.slot(id) orelse continue;
            };
            const name = model.nodes[s.rec].local.name;
            var child = rt.nodes[target].first;
            while (child) |c| : (child = rt.nodes[c].next) {
                if (c < map.len and map[c] == none and std.mem.eql(u8, rt.nodes[c].p.name, name)) {
                    s.rt = c;
                    map[c] = @intCast(k);
                    break;
                }
            }
        }
        // Whole: swap it in.
        e.nodes.deinit(e.a);
        e.nodes = nodes;
        e.outline.deinit();
        e.outline = next;
        e.src = src;
        e.rt_to_src = map;
        e.sel = null;
        e.hover = null;
    }

    /// Reads the document's file and marks the source nodes a spec generated (`.generated = true` on them or an ancestor). A
    /// file that cannot be read or no longer matches the outline marks none: `zon_edit` refuses those edits itself.
    fn markGenerated(e: *Editor, arena: Allocator, items: []Src) void {
        const path = e.docFile() catch return;
        const text = edit.readFile(arena, e.io, path) catch return;
        const z = arena.dupeSentinel(u8, text, 0) catch return;
        var diag: ui.zon.Diagnostics = .{ .arena = arena };
        const doc = ui.zon.parse(e.a, path, z, &diag) catch return;
        var at: usize = 0;
        walkGenerated(&doc.root, false, items, &at);
        if (at != items.len) for (items) |*i| {
            i.generated = false;
        };
    }

    fn walkGenerated(n: *const schema.Node, inherited: bool, items: []Src, at: *usize) void {
        if (at.* >= items.len) return;
        const g = inherited or n.generated;
        items[at.*].generated = g;
        at.* += 1;
        for (n.children) |*c| walkGenerated(c, g, items, at);
    }

    /// The source node a runtime node belongs to: itself, else the nearest ancestor that is one.
    fn srcOf(e: *Editor, id: Id) ?u32 {
        var at: ?u32 = e.doc.runtime.slot(id);
        while (at) |i| : (at = e.doc.runtime.nodes[i].parent) {
            if (i < e.rt_to_src.len and e.rt_to_src[i] != none) return e.rt_to_src[i];
        }
        return null;
    }

    fn findPath(e: *Editor, path: []const u8) ?u32 {
        for (e.src.items, 0..) |s, i| if (std.mem.eql(u8, s.path, path)) return @intCast(i);
        return null;
    }

    fn selectedPath(e: *Editor) ?[]const u8 {
        const s = e.sel orelse return null;
        return e.src.items[s].path;
    }

    /// Selects the source node at `path`; false (nothing selected) when there is none.
    fn selectPath(e: *Editor, path: []const u8) !bool {
        const s = e.findPath(path) orelse return false;
        try e.select(s, false);
        return true;
    }

    /// The selection moves to source node `s` (or none); `from_tree` when the tree view already shows it.
    fn select(e: *Editor, s: ?u32, from_tree: bool) !void {
        try e.selectEx(s, from_tree, true);
    }

    fn selectEx(e: *Editor, s: ?u32, from_tree: bool, reveal: bool) !void {
        e.sel = s;
        e.sel_path.clearRetainingCapacity();
        if (s) |i| {
            try e.sel_path.appendSlice(e.a, e.src.items[i].path);
            if (!from_tree) {
                // A node under a folded ancestor shows in the tree only once that is opened: a click opens it, a restored
                // selection (reveal false) leaves the folding alone and is selected on the canvas only.
                e.controls.selectNode(e.ids.tree, i) catch |err| {
                    if (err != error.InvalidValue) return err;
                    if (reveal) {
                        try e.controls.revealNode(e.ids.tree, i);
                        try e.controls.selectNode(e.ids.tree, i);
                    }
                };
                if (reveal) try e.controls.revealNode(e.ids.tree, i);
            }
        } else if (!from_tree) try e.controls.selectNode(e.ids.tree, null);
        try e.rebuildProps();
        try e.syncOverlay(false);
    }

    /// The document pixel under editor pixel (x, y), when it is over the canvas image.
    fn docPoint(e: *Editor, x: f32, y: f32) !?[2]f32 {
        if (!e.doc_live) return null;
        const p = ui.layout.deviceToCanvas(&e.screen.runtime, .{ x, y });
        const stage = (try e.screen.read(e.ids.stage)).rect;
        const lx = (p[0] - stage.x) / e.zoom;
        const ly = (p[1] - stage.y) / e.zoom;
        if (lx < 0 or ly < 0 or lx >= e.canvas[0] or ly >= e.canvas[1]) return null;
        return .{ lx, ly };
    }

    /// The deepest source node under document pixel `p`.
    fn pickAt(e: *Editor, p: [2]f32) !?u32 {
        const hit = (try e.doc.hitTest(p[0], p[1], null)) orelse return null;
        return e.srcOf(hit);
    }

    /// The editor pixel where document pixel (x, y) shows.
    fn docToEditor(e: *Editor, x: f32, y: f32) ![2]f32 {
        const stage = (try e.screen.read(e.ids.stage)).rect;
        return ui.layout.canvasToDevice(&e.screen.runtime, .{ stage.x + x * e.zoom, stage.y + y * e.zoom });
    }

    // ── overlay ──────────────────────────────────────────────────────────────────────────────

    fn placeBox(e: *Editor, box: *Box, s: ?u32, force: bool) !void {
        var shown = false;
        var rect: [4]f32 = box.rect;
        if (e.doc_live) if (s) |i| if (e.src.items[i].rt != none) {
            const rt = &e.doc.runtime;
            const info = try e.doc.read(rt.publicId(e.src.items[i].rt));
            if (info.visible) {
                const tl = ui.layout.canvasToDevice(rt, .{ info.rect.x, info.rect.y });
                rect = .{ @round(tl[0] * e.zoom), @round(tl[1] * e.zoom), @max(1, @round(info.rect.w * rt.scale * e.zoom)), @max(1, @round(info.rect.h * rt.scale * e.zoom)) };
                shown = true;
            }
        };
        if (!force and shown == box.shown and (!shown or std.mem.eql(f32, &rect, &box.rect))) return;
        const node = e.screen.node(box.id);
        if (shown) {
            try node.set(.x, rect[0]);
            try node.set(.y, rect[1]);
            try node.set(.w, .{ .px = rect[2] });
            try node.set(.h, .{ .px = rect[3] });
        }
        try node.set(.visible, shown);
        box.shown = shown;
        box.rect = rect;
    }

    fn syncOverlay(e: *Editor, force: bool) !void {
        try e.placeBox(&e.sel_box, e.sel, force);
        try e.placeHandles(force);
        try e.placeBox(&e.hover_box, if (e.hover == e.sel) null else e.hover, force);
    }

    fn syncStatus(e: *Editor) !void {
        var buf: [320]u8 = undefined;
        const l = &e.labels;
        if (e.doc_live) {
            const kind = if (e.docIndex(e.doc_name)) |i| (if (e.docs.items[i].screen) "screen" else "component") else "";
            try l.doc.put(e, std.fmt.bufPrint(&buf, "{s} ({s})", .{ e.doc_name, kind }) catch "");
            try l.size.put(e, std.fmt.bufPrint(&buf, "canvas {d:.0} x {d:.0}", .{ e.canvas[0], e.canvas[1] }) catch "");
        } else {
            try l.doc.put(e, "no document");
            try l.size.put(e, "");
        }
        try l.zoom.put(e, std.fmt.bufPrint(&buf, "{d:.0}%", .{e.zoom * 100}) catch "");
        var rb: [160]u8 = undefined;
        var qb: [128]u8 = undefined;
        const rec = if (e.recTarget()) |t| fitLabel(&rb, "   recording into {s}{s}", .{ qual(&qb, t.cat, t.name), if (t.stale) " (gone)" else "" }) else "";
        try l.sel.put(e, if (e.sel) |s| std.fmt.bufPrint(&buf, "selected: {s}{s}", .{ pathLabel(e.src.items[s].path), rec }) catch "" else rec);
        if (e.flash_ttl > 0) {
            try l.hover.put(e, e.flash[0..e.flash_len]);
        } else try l.hover.put(e, if (e.hover) |s| std.fmt.bufPrint(&buf, "hover: {s}", .{pathLabel(e.src.items[s].path)}) catch "" else "");
        try l.cursor.put(e, if (e.cursor) |p| std.fmt.bufPrint(&buf, "{d:.0}, {d:.0}", .{ p[0], p[1] }) catch "" else "");
    }

    fn pathLabel(path: []const u8) []const u8 {
        return if (path.len == 0) "/" else path;
    }

    // ── inspector ────────────────────────────────────────────────────────────────────────────

    /// A read-only row.
    fn addProp(e: *Editor, p: kit.props.Prop) !void {
        var q = p;
        q.read_only = true;
        q.decimals = 1;
        try e.props.append(e.a, q);
        try e.binds.append(e.a, null);
    }

    /// An editable row bound to the schema property `prop`: its edits are written to the source.
    fn addBound(e: *Editor, p: kit.props.Prop, prop: schema.Property) !void {
        // A node a spec generated is read-only; so is every row while a scrub is parked (see `scrubLocked`).
        if (e.props_ro or e.scrub.active) return e.addProp(p);
        var q = p;
        if (e.recPatched(prop)) {
            q.overridden = true;
            q.desc = "patched by the state being recorded; reset removes the patch";
        } else if (e.props_inherits and e.recTarget() == null) if (e.overridesHere(prop)) {
            // An instance's own override of the property: the reset affordance removes it.
            q.overridden = true;
            q.desc = "overridden on this instance; reset removes the override and the component's value shows again";
        };
        if (e.tlDrives(prop) != null) {
            // The timeline's clip has a track for it: the canvas shows the clip's value at the playhead, the row the authored
            // one (Rec off) or the pose (Rec on).
            q.driven = true;
            if (!q.overridden) q.desc = if (e.tlRecording()) "animated by the clip in the timeline: an edit keys it at the playhead" else "animated by the clip in the timeline: the row shows the authored value, which an edit changes; turn Rec on to key it";
        }
        try e.props.append(e.a, q);
        try e.binds.append(e.a, prop);
    }

    /// Whether the selected node (an instance, or the root of an extending document) overrides `prop` on itself.
    fn overridesHere(e: *Editor, prop: schema.Property) bool {
        const s = e.sel orelse return false;
        for (e.doc.runtime.model.nodes[e.src.items[s].rec].local.overrides) |o| if (o.node.len == 0 and o.prop == prop) return true;
        return false;
    }

    fn section(e: *Editor, name: []const u8) !void {
        try e.addProp(.{ .name = name, .kind = .section });
    }

    fn arenaStr(e: *Editor, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(e.prop_arena.allocator(), fmt, args);
    }

    /// The node's material: its preset, shader and every parameter of the shader's layout with the node's own value.
    fn materialRows(e: *Editor, preset: ui.uib.Material, block: *const [16]u32) !void {
        try e.section("Material");
        try e.rowStr("Preset", "{s}", .{preset.name});
        try e.rowStr("Shader", "{s}", .{preset.shader});
        const layout = e.materialLayout(preset.shader) orelse
            return e.rowStr("Parameters", "{s}", .{"unknown: pass the shader's --material-layout"});
        for (layout.members) |m| {
            const words = block[m.offset / 4 ..][0..m.kind.lanes()];
            var text: std.Io.Writer.Allocating = .init(e.prop_arena.allocator());
            if (m.kind == .other) try text.writer.print("{d} bytes", .{m.size});
            for (words, 0..) |w, i| {
                if (i != 0) try text.writer.writeAll(", ");
                switch (m.kind.scalar()) {
                    .float => try text.writer.print("{d}", .{@as(f32, @bitCast(w))}),
                    .int => try text.writer.print("{d}", .{@as(i32, @bitCast(w))}),
                    .uint, .other => try text.writer.print("{d}", .{w}),
                }
            }
            const filled = std.mem.eql(u8, m.name, ui.material_layout.node_size_name) or std.mem.eql(u8, m.name, ui.material_layout.time_name);
            try e.rowStr(m.name, "{s}{s}  ({s})", .{ text.written(), if (filled) " (filled at run time)" else "", @tagName(m.kind) });
        }
    }

    /// A built-in's layout, or the `--material-layout` file of shader `name` read into the inspector's arena.
    fn materialLayout(e: *Editor, name: []const u8) ?ui.material_layout.Layout {
        if (ui.material_layout.builtin(name)) |b| return b.layout;
        const a = e.prop_arena.allocator();
        for (e.layout_paths[0..e.layout_count]) |path| {
            const source = std.Io.Dir.cwd().readFileAllocOptions(e.io, path, a, .limited(1 << 20), .of(u8), 0) catch continue;
            // A bad file is the bake's diagnostic (`HotReload`); the inspector only skips it.
            var sink: std.Io.Writer.Discarding = .init(&.{});
            const layout = ui.material_layout.read(e.a, a, path, source, &.{}, &sink.writer) catch continue;
            if (std.mem.eql(u8, layout.name, name)) return layout;
        }
        return null;
    }

    fn rowStr(e: *Editor, name: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try e.addProp(.{ .name = name, .kind = .string, .value = .{ .string = try e.arenaStr(fmt, args) } });
    }

    fn rowVec2(e: *Editor, name: []const u8, v: [2]f32) !void {
        try e.addProp(.{ .name = name, .kind = .vec2, .value = .{ .vec2 = v } });
    }

    fn rowBool(e: *Editor, name: []const u8, v: bool) !void {
        try e.addProp(.{ .name = name, .kind = .bool, .value = .{ .bool = v } });
    }

    fn rowTint(e: *Editor, name: []const u8, tint: []const u8) !void {
        if (parseColor(tint)) |c| {
            try e.addProp(.{ .name = name, .kind = .color, .value = .{ .color = c } });
        } else try e.rowStr(name, "{s}", .{tint});
    }

    fn rowNum(e: *Editor, name: []const u8, prop: schema.Property, v: f32, min: f32, max: f32, def: ?f32) !void {
        try e.addBound(.{
            .name = name,
            .kind = .float,
            .value = .{ .float = v },
            .default = if (def) |d| .{ .float = d } else null,
            .min = min,
            .max = max,
            .step = 1,
            .decimals = 1,
        }, prop);
    }

    fn rowFlag(e: *Editor, name: []const u8, prop: schema.Property, v: bool, def: bool) !void {
        try e.addBound(.{ .name = name, .kind = .bool, .value = .{ .bool = v }, .default = .{ .bool = def } }, prop);
    }

    fn rowChoice(e: *Editor, name: []const u8, prop: schema.Property, comptime E: type, v: E, def: E) !void {
        const names = comptime edit.enumNames(E);
        try e.addBound(.{ .name = name, .kind = .choice, .value = .{ .choice = edit.enumIndex(E, v) }, .default = .{ .choice = edit.enumIndex(E, def) }, .items = names }, prop);
    }

    fn rowText(e: *Editor, name: []const u8, prop: schema.Property, s: []const u8) !void {
        try e.addBound(.{ .name = name, .kind = .string, .value = .{ .string = try e.arenaStr("{s}", .{s}) } }, prop);
    }

    /// A tint: a colour row when it is a hex value, else (a palette name) a string row. `authored` is the text the source writes
    /// (the baked model only has the colour a palette name stands for): a name shows beside the swatch. A project palette adds
    /// the pick button.
    fn rowColor(e: *Editor, name: []const u8, tint: []const u8, authored: ?[]const u8) !void {
        if (parseColor(tint)) |c| {
            const named = if (authored) |t| parseColor(t) == null else false;
            try e.addBound(.{
                .name = name,
                .kind = .color,
                .value = .{ .color = c },
                .default = .{ .color = .{ 255, 255, 255, 255 } },
                .pick = e.hasPalette(),
                .label = if (named) authored.? else "",
                .desc = if (named) "a palette color: Pick chooses another, a click on the swatch types a hex value" else "",
            }, .tint);
        } else try e.rowText(name, .tint, tint);
    }

    /// A texture path: the text, and the pick button for the project's textures.
    fn rowTexture(e: *Editor, tex: []const u8) !void {
        try e.addBound(.{ .name = "Texture", .kind = .asset, .value = .{ .string = try e.arenaStr("{s}", .{tex}) } }, .tex);
    }

    /// The text style: a dropdown of the project's styles (the font map's and the documents'); a name outside them is flagged.
    fn rowStyle(e: *Editor, current: []const u8) !void {
        const styles = if (e.assets) |a| a.styles else &[_][]const u8{};
        if (styles.len == 0) return e.rowText("Style", .style, current);
        const a = e.prop_arena.allocator();
        const names = try a.alloc([]const u8, styles.len + 1);
        const items = try a.alloc([]const u8, styles.len + 1);
        var at: ?usize = null;
        for (styles, 0..) |st, i| {
            names[i] = st;
            items[i] = st;
            if (std.mem.eql(u8, st, current)) at = i;
        }
        var n = styles.len;
        const unknown = at == null;
        if (unknown) {
            names[n] = try a.dupe(u8, current);
            items[n] = try std.fmt.allocPrint(a, "{s} (unknown)", .{current});
            at = n;
            n += 1;
        }
        e.style_pick = names[0..n];
        try e.addBound(.{
            .name = if (unknown) "Style (unknown)" else "Style",
            .kind = .choice,
            .value = .{ .choice = @intCast(at.?) },
            .items = items[0..n],
            .desc = if (unknown) "this style is not in the font map or in any document of the project" else "",
        }, .style);
    }

    /// A failure while listing leaves the grid empty, never half a list.
    fn rebuildProps(e: *Editor) !void {
        // With Rec off the rows show and edit the authored values, not the timeline's pose: the clip lets go of the node
        // while the rows read it (a property track writes the node itself), and takes the playhead again after.
        if (e.tl.handle != null and !e.tlRecording()) {
            if (e.doc_live) _ = e.doc.stop(e.tl.handle.?, true);
            e.tl.handle = null;
            defer e.tlEngage() catch |err| e.say("cannot preview clip {s}: {s}", .{ e.tl.clip_name.items, @errorName(err) });
            return e.rebuildPropsNow();
        }
        return e.rebuildPropsNow();
    }

    fn rebuildPropsNow(e: *Editor) !void {
        _ = e.prop_arena.reset(.retain_capacity);
        e.props.clearRetainingCapacity();
        e.binds.clearRetainingCapacity();
        var failed: ?anyerror = null;
        if (e.doc_live) {
            const built = if (e.sel) |s| e.propsOfNode(s) else e.propsOfDocument();
            built catch |err| {
                e.props.clearRetainingCapacity();
                e.binds.clearRetainingCapacity();
                failed = err;
            };
        }
        try e.controls.setProps(e.ids.grid, e.props.items, e.ids.drop_pop);
        e.syncStructMenu();
        if (failed) |err| return err;
    }

    fn propsOfDocument(e: *Editor) !void {
        const model = e.doc.runtime.model;
        const di = e.docIndex(e.doc_name) orelse return;
        const d = model.documents[di];
        try e.section("Document");
        try e.rowStr("Name", "{s}", .{d.name});
        try e.rowStr("Kind", "{s}", .{@tagName(d.kind)});
        if (d.canvas) |c| try e.rowVec2("Canvas", c) else try e.rowStr("Canvas", "none (preview {d:.0} x {d:.0})", .{ default_canvas[0], default_canvas[1] });
        if (d.base) |b| try e.rowStr("Extends", "{s}", .{model.documents[b].name});
        try e.rowStr("Scaler", "{s}", .{@tagName(d.scaler)});
        try e.rowStr("Nodes", "{d} source, {d} runtime", .{ e.src.items.len, e.doc.runtime.static_count });
        try e.section("View");
        try e.rowVec2("Drawable", e.canvas);
        try e.rowStr("Zoom", "{d:.0}%", .{e.zoom * 100});
    }

    /// The selected node: its facts, its resolved box, and the editable values. The values come from the runtime node, so a
    /// node that overrides a component's value (an instance) shows what the screen shows; an edit is written where the source
    /// keeps it.
    fn propsOfNode(e: *Editor, s: u32) !void {
        const rt = &e.doc.runtime;
        const model = rt.model;
        const rec = e.src.items[s].rec;
        const n = model.nodes[rec].local;
        const a = e.prop_arena.allocator();
        const np: schema.Node = if (e.src.items[s].rt != none) rt.nodes[e.src.items[s].rt].p else n;
        e.props_ro = e.src.items[s].generated;
        e.props_inherits = model.nodes[rec].component != null or (s == 0 and (model.documents[e.docIndex(e.doc_name) orelse 0].base != null));
        defer {
            e.props_ro = false;
            e.props_inherits = false;
        }
        if (e.scrub.active) {
            try e.section("Scrubbing");
            try e.addProp(.{ .name = "Read-only", .kind = .string, .value = .{ .string = "Stop the scrub to edit" }, .desc = scrub_lock_why });
        }
        if (e.props_ro) {
            try e.section("Generated");
            try e.addProp(.{ .name = "Read-only", .kind = .string, .value = .{ .string = "a spec generated this node" }, .desc = generated_why });
        }
        e.text_key = false;
        // The authored text of the tint (a palette name stays a name): only when the node's own field is what the rows show.
        const authored_tint: ?[]const u8 = if (e.hasPalette() and !e.props_ro and e.recTarget() == null and !e.statePatched(s, .tint) and (np.sprite != null or np.nine != null or np.text != null)) e.authoredOf(a, s, .tint) else null;
        try e.section("Node");
        try e.rowStr("Name", "{s}", .{n.name});
        try e.rowStr("Path", "{s}", .{pathLabel(e.src.items[s].path)});
        if (model.nodes[rec].component) |c| try e.rowStr("Instance of", "{s}", .{model.documents[c].name});
        if (n.mount.len != 0) try e.rowStr("Mount", "{s}", .{n.mount});
        const kind: []const u8 = if (np.text != null) "text" else if (np.sprite != null) "sprite" else if (np.nine != null) "nine-slice" else "container";
        try e.rowStr("Renderable", "{s}", .{kind});
        if (e.src.items[s].rt != none) {
            const info = try e.doc.read(rt.publicId(e.src.items[s].rt));
            try e.section("Box (resolved)");
            try e.rowVec2("Position", .{ info.rect.x, info.rect.y });
            try e.rowVec2("Size", .{ info.rect.w, info.rect.h });
            try e.rowBool("Shown", info.visible);
        }
        try e.section("Layout");
        var buf: [64]u8 = undefined;
        inline for (.{ .{ "Width", .w, np.size.w }, .{ "Height", .h, np.size.h } }) |t| {
            switch (t[2]) {
                .px => |v| try e.rowNum(t[0], t[1], v, 0, 100000, null),
                else => {
                    const mode = fmtAxis(&buf, t[2]);
                    try e.addProp(.{
                        .name = t[0],
                        .kind = .string,
                        .value = .{ .string = try e.arenaStr("{s}", .{mode}) },
                        .desc = try e.arenaStr("size mode: {s}. Only a px size is edited here.", .{mode}),
                    });
                },
            }
        }
        try e.rowNum("X", .x, np.offset[0], -100000, 100000, 0);
        try e.rowNum("Y", .y, np.offset[1], -100000, 100000, 0);
        try e.rowChoice("Anchor", .anchor, schema.Anchor, np.anchor, .top_start);
        if (np.pivot[0] != 0 or np.pivot[1] != 0) try e.rowVec2("Pivot", np.pivot);
        try e.addBound(.{ .name = "Padding", .kind = .vec2, .value = .{ .vec2 = np.padding }, .default = .{ .vec2 = .{ 0, 0 } }, .min = -10000, .max = 10000, .step = 1, .decimals = 1 }, .padding);
        try e.addBound(.{ .name = "Hit padding", .kind = .vec2, .value = .{ .vec2 = np.hit_padding }, .default = .{ .vec2 = .{ 0, 0 } }, .min = 0, .max = 10000, .step = 1, .decimals = 1, .desc = "Grows the touch and click area by x, y canvas pixels on each side; the layout does not change." }, .hit_padding);
        switch (np.layout) {
            .free => {},
            .row, .column => |st| try e.rowStr("Layout", "{s}, gap {d}", .{ @tagName(np.layout), st.gap }),
        }
        if (np.min.w != null or np.min.h != null) try e.rowStr("Min", "{d}, {d}", .{ np.min.w orelse 0, np.min.h orelse 0 });
        if (np.max.w != null or np.max.h != null) try e.rowStr("Max", "{d}, {d}", .{ np.max.w orelse 0, np.max.h orelse 0 });
        try e.rowFlag("Visible", .visible, np.visible, true);
        try e.rowFlag("Clip", .clip, np.clip, false);
        try e.rowFlag("Soft mask", .mask, np.mask, false);
        if (np.mask) {
            try e.rowFlag("Mask shows graphic", .mask_show_graphic, np.mask_show_graphic, false);
            try e.rowFlag("Mask invert", .mask_invert, np.mask_invert, false);
        }
        try e.addBound(.{ .name = "View 3D id", .kind = .int, .value = .{ .int = np.view3d }, .default = .{ .int = 0 }, .min = 0, .max = 65535, .step = 1 }, .view3d);
        if (np.ignore_layout) try e.rowBool("Ignore layout", true);
        try e.addBound(.{ .name = "Alpha", .kind = .int, .value = .{ .int = np.alpha }, .default = .{ .int = 255 }, .min = 0, .max = 255, .step = 1 }, .alpha);
        try e.rowNum("Rotation", .rotation, np.rotation, -360, 360, 0);
        if (np.sprite) |sp| {
            try e.section("Sprite");
            try e.rowTexture(sp.tex);
            if (sp.region) |r| try e.addProp(.{ .name = "Region", .kind = .rect, .value = .{ .rect = .{ @floatFromInt(r[0]), @floatFromInt(r[1]), @floatFromInt(r[2]), @floatFromInt(r[3]) } }, .decimals = 0 });
            try e.rowColor("Tint", sp.tint, authored_tint);
            if (e.src.items[s].rt != none) {
                const node = &rt.nodes[e.src.items[s].rt];
                if (node.material != 0) try e.materialRows(rt.model.materials[node.material - 1], &rt.material_blocks.items[node.material_slot]);
            }
        }
        if (np.nine) |ns| {
            try e.section("Nine-slice");
            try e.rowTexture(ns.tex);
            try e.rowNum("Border", .border, ns.border, 0, 1000, null);
            try e.rowColor("Tint", ns.tint, authored_tint);
        }
        if (np.sprite != null or np.nine != null) {
            if (np.filter) |f| try e.rowStr("Filter", "{s}", .{@tagName(f)});
            try e.rowFlag("Flip X", .flip_x, np.flip_x, false);
            try e.rowFlag("Flip Y", .flip_y, np.flip_y, false);
            if (np.fill) |f| {
                try e.section("Fill");
                try e.addBound(.{ .name = "Amount", .kind = .float, .value = .{ .float = f.amount }, .default = .{ .float = 1 }, .min = 0, .max = 1, .step = 0.05, .decimals = 2, .desc = "the fraction drawn; the game drives it at run time" }, .fill_amount);
                try e.rowStr("Mode", "{s}", .{@tagName(f.kind)});
                if (f.kind == .radial) try e.rowStr("Sweep", "from {d} degrees, {s}", .{ f.start_angle, if (f.clockwise) "clockwise" else "counterclockwise" });
            }
            if (np.tile) |t| {
                try e.section("Tile");
                try e.addBound(.{ .name = "Offset", .kind = .vec2, .value = .{ .vec2 = t.offset }, .default = .{ .vec2 = .{ 0, 0 } }, .min = -1000, .max = 1000, .step = 0.05, .decimals = 2, .desc = "the scroll in repeats; 1 is one whole tile" }, .tile_offset);
                try e.rowStr("Scale", "{d} canvas px per texel", .{t.scale});
            }
        }
        if (np.text) |t| {
            try e.section("Text");
            e.text_key = t.str == .key;
            switch (t.str) {
                .literal => |str| try e.addBound(.{ .name = "Text", .kind = .string, .value = .{ .string = try e.arenaStr("{s}", .{str}) }, .pick = e.hasLoc(), .desc = if (e.hasLoc()) "Pick chooses a loc key instead of this literal text" else "" }, .text),
                .key => |k| {
                    const missing = if (e.assets) |*as| (if (as.loc) |*l| !l.has(k) else false) else false;
                    try e.addBound(.{
                        .name = if (missing) "Key (missing)" else "Key",
                        .kind = .string,
                        .value = .{ .string = try e.arenaStr("{s}", .{k}) },
                        .pick = e.hasLoc(),
                        .desc = if (missing) "this key is not in the loc catalog: the text shows the key" else "",
                    }, .text);
                },
                .rich => |str| try e.rowStr("Rich", "{s}", .{str}),
                .rich_key => |k| try e.rowStr("Rich key", "{s}", .{k.key}),
                .baked_rich => |b| try e.rowStr("Rich", "{s}", .{b.key orelse "(baked)"}),
            }
            try e.rowStyle(t.style);
            try e.rowChoice("Align", .halign, ui.text_api.HAlign, t.halign, .start);
            try e.rowChoice("V align", .valign, schema.VAlign, t.valign, .start);
            try e.rowChoice("Wrap", .wrap, ui.text_api.Wrap, t.wrap, .word);
            try e.rowColor("Tint", t.tint, authored_tint);
        }
        if (n.state.len != 0) {
            try e.section("State");
            for (n.state) |sel| try e.rowStr(if (sel.category.len == 0) "(none)" else try a.dupe(u8, sel.category), "{s}", .{sel.name});
        }
        if (n.overrides.len != 0) {
            try e.section("Overrides");
            for (n.overrides) |p| {
                const name = if (p.node.len == 0) @tagName(p.prop) else try std.fmt.allocPrint(a, "{s}.{s}", .{ p.node, @tagName(p.prop) });
                try e.rowStr(name, "{s}", .{fmtValue(&buf, p.value)});
            }
        }
    }

    // ── editing: files, preview, commit, undo ────────────────────────────────────────────────

    /// A message for the status bar (a few seconds) and the console.
    fn say(e: *Editor, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&e.flash, fmt, args) catch e.flash[0..];
        e.flash_len = text.len;
        e.flash_ttl = 4;
        e.logText(text);
    }

    /// A refused edit: the console and status bar say why, the rows show the data again, the file is as it was.
    fn refuse(e: *Editor, what: []const u8, err: anyerror) void {
        e.say("{s}: refused, {s}", .{ what, edit.explain(err) });
        e.rebuildProps() catch {};
        e.syncOverlay(true) catch {};
    }

    fn clearDocFiles(e: *Editor) void {
        var it = e.doc_files.iterator();
        while (it.next()) |kv| {
            e.a.free(kv.key_ptr.*);
            e.a.free(kv.value_ptr.*);
        }
        e.doc_files.clearRetainingCapacity();
    }

    fn clearKnown(e: *Editor) void {
        var it = e.known.iterator();
        while (it.next()) |kv| {
            e.a.free(kv.key_ptr.*);
            e.a.free(kv.value_ptr.*);
        }
        e.known.clearRetainingCapacity();
    }

    /// The file of the open document: the project's `.ui.zon` files are read and the one whose document has this name wins.
    fn docFile(e: *Editor) ![]const u8 {
        if (e.doc_files.get(e.doc_name)) |p| return p;
        try e.scanDocFiles();
        return e.doc_files.get(e.doc_name) orelse error.NoDocumentFile;
    }

    fn scanDocFiles(e: *Editor) !void {
        e.clearDocFiles();
        var dir = try std.Io.Dir.cwd().openDir(e.io, e.dir, .{ .iterate = true });
        defer dir.close(e.io);
        var walk = try dir.walk(e.a);
        defer walk.deinit();
        while (try walk.next(e.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ui.zon")) continue;
            const source = dir.readFileAllocOptions(e.io, entry.path, e.a, .limited(16 << 20), .of(u8), 0) catch continue;
            defer e.a.free(source);
            var arena = std.heap.ArenaAllocator.init(e.a);
            defer arena.deinit();
            var diag: ui.zon.Diagnostics = .{ .arena = arena.allocator() };
            const doc = ui.zon.parse(e.a, entry.path, source, &diag) catch continue;
            const name = try e.a.dupe(u8, doc.name);
            errdefer e.a.free(name);
            const path = try std.fs.path.join(e.a, &.{ e.dir, entry.path });
            errdefer e.a.free(path);
            const slot = try e.doc_files.getOrPut(e.a, name);
            if (slot.found_existing) {
                // Two files name one document: the first walked keeps it; the key and value of this one go.
                e.a.free(name);
                e.a.free(path);
            } else slot.value_ptr.* = path;
        }
    }

    /// Notes `text` as what the file holds now (what the editor wrote or read).
    fn remember(e: *Editor, path: []const u8, text: []const u8) !void {
        const copy = try e.a.dupe(u8, text);
        errdefer e.a.free(copy);
        if (e.known.getPtr(path)) |slot| {
            e.a.free(slot.*);
            slot.* = copy;
            return;
        }
        const owned = try e.a.dupe(u8, path);
        errdefer e.a.free(owned);
        try e.known.put(e.a, owned, copy);
    }

    /// A file that is not what the editor last wrote changed on disk: its undo steps no longer apply.
    fn checkOutside(e: *Editor, path: []const u8, disk: []const u8) !void {
        if (e.known.get(path)) |k| if (!std.mem.eql(u8, k, disk)) {
            const n = e.history.dropPath(path);
            e.syncEditMenu();
            e.say("{s} changed on disk: {d} undo steps dropped", .{ std.fs.path.basename(path), n });
        };
        try e.remember(path, disk);
    }

    /// Names from the root to source node `s`, for `zon_edit.Source.findNode`: a mounted child is `mount/name`.
    fn segments(e: *Editor, a: Allocator, s: u32) ![]const []const u8 {
        const model = e.doc.runtime.model;
        var chain: std.ArrayList(u32) = .empty;
        var at: u32 = s;
        while (true) {
            try chain.append(a, at);
            if (at == 0) break;
            at = e.src.items[at].parent;
        }
        const out = try a.alloc([]const u8, chain.items.len);
        var i: usize = 0;
        while (chain.pop()) |k| : (i += 1) {
            const local = model.nodes[e.src.items[k].rec].local;
            out[i] = if (k != 0 and local.mount.len != 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ local.mount, local.name }) else local.name;
        }
        return out;
    }

    /// Looks at the project's files now and takes the outcome; the console does not log it as a reload of its own.
    fn reloadNow(e: *Editor) !ui.reload.Outcome {
        const r = &e.reload.?;
        e.quiet_reload = true;
        defer e.quiet_reload = false;
        const outcome = r.check();
        return e.afterReload(outcome);
    }

    // ── states ──

    /// The state `sel` of the document `doc` (or the documents it extends), as the runtime resolves it.
    fn findState(model: ui.uib.Model, doc: ?u32, sel: schema.Selection) ?schema.State {
        var current = doc;
        while (current) |di| {
            const d = model.documents[di];
            for (d.states) |group| {
                if (!std.mem.eql(u8, group.name, sel.category)) continue;
                for (group.states) |state| if (std.mem.eql(u8, state.name, sel.name)) return state;
            }
            current = d.base orelse model.nodes[d.root].component;
        }
        return null;
    }

    /// The path of source node `s` below its ancestor `a`, as a state patch names it: by plain names, or (`keyed`) with the
    /// mount of a mounted child. "" when `s` is `a`. Null when it does not fit `buf`.
    fn relPath(e: *Editor, buf: []u8, a: u32, s: u32, keyed: bool) ?[]const u8 {
        const model = e.doc.runtime.model;
        var end: usize = buf.len;
        var k = s;
        while (k != a) : (k = e.src.items[k].parent) {
            const local = model.nodes[e.src.items[k].rec].local;
            const mount: []const u8 = if (keyed) local.mount else "";
            const need = local.name.len + (if (mount.len != 0) mount.len + 1 else 0) + @intFromBool(end != buf.len);
            if (need > end) return null;
            if (end != buf.len) {
                end -= 1;
                buf[end] = '/';
            }
            end -= local.name.len;
            @memcpy(buf[end..][0..local.name.len], local.name);
            if (mount.len != 0) {
                end -= 1;
                buf[end] = '/';
                end -= mount.len;
                @memcpy(buf[end..][0..mount.len], mount);
            }
            if (k == 0) return null;
        }
        return buf[end..];
    }

    /// Whether the active state of source node `s` or of an ancestor patches `prop` of `s`: the runtime shows the state's
    /// value, so an edit written to the source would be overridden (and a drag would write the state's value over it).
    fn statePatched(e: *Editor, s: u32, prop: schema.Property) bool {
        return e.statePatchedExcept(s, prop, null);
    }

    /// `statePatched`, leaving out the selections of category `skip` (the one being recorded into).
    fn statePatchedExcept(e: *Editor, s: u32, prop: schema.Property, skip: ?[]const u8) bool {
        const rt = &e.doc.runtime;
        const edited: ?u32 = e.docIndex(e.doc_name);
        // A previewed state (U6b) is selected on the root: it patches like an authored selection there.
        for (e.pv.items) |p| {
            if (skip) |k| if (std.mem.eql(u8, k, p.cat)) continue;
            if (e.selectionPatches(0, s, rt.nodes[0].state_doc, .{ .category = p.cat, .name = p.name }, prop, 0)) return true;
        }
        var a = s;
        while (true) {
            const ra = e.src.items[a].rt;
            if (ra != none) for (rt.nodes[ra].p.state) |sel| {
                // Only the edited document's own category is the one being recorded into: a nested component's category
                // of the same name belongs to that component and still patches.
                if (skip) |k| if (std.mem.eql(u8, k, sel.category) and rt.nodes[ra].state_doc == edited) continue;
                if (e.selectionPatches(a, s, rt.nodes[ra].state_doc, sel, prop, 0)) return true;
            };
            if (a == 0) return false;
            a = e.src.items[a].parent;
        }
    }

    /// Whether state `sel` selected on source node `a` (a state of document `doc`) patches `prop` of its descendant-or-self `s`,
    /// through its own patches or through the selections it makes on nodes between them.
    fn selectionPatches(e: *Editor, a: u32, s: u32, doc: ?u32, sel: schema.Selection, prop: schema.Property, depth: u32) bool {
        if (depth > 8) return false;
        const rt = &e.doc.runtime;
        const state = findState(rt.model, doc, sel) orelse return false;
        // A path that does not fit the buffer cannot be compared: it counts as patched, so the edit is refused. A mounted child
        // is reached only through its mount path at runtime, so the keyed path is the only spelling that names it.
        var kb: [512]u8 = undefined;
        const keyed = e.relPath(&kb, a, s, true) orelse return true;
        for (state.set) |patch| {
            if (patch.prop == .state) {
                // A selection made on a node on the way from `a` to `s`: that node's state patches `s` in turn.
                var k = s;
                while (true) {
                    var tb: [512]u8 = undefined;
                    const at = e.relPath(&tb, a, k, true) orelse return true;
                    if (std.mem.eql(u8, patch.node, at) and e.src.items[k].rt != none) {
                        const rk = e.src.items[k].rt;
                        for (patch.value.state) |inner| {
                            if (e.selectionPatches(k, s, rt.nodes[rk].state_doc, inner, prop, depth + 1)) return true;
                        }
                    }
                    if (k == a) break;
                    k = e.src.items[k].parent;
                }
            } else if (patch.prop == prop and std.mem.eql(u8, patch.node, keyed)) return true;
        }
        return false;
    }

    // ── states (U6b): preview, recording, the States panel ───────────────────────────────────

    fn pvFind(e: *Editor, cat: []const u8) ?usize {
        for (e.pv.items, 0..) |p, i| if (std.mem.eql(u8, p.cat, cat)) return i;
        return null;
    }

    /// The preview of `cat` when its state still exists.
    fn pvLive(e: *Editor, cat: []const u8) ?usize {
        const i = e.pvFind(cat) orelse return null;
        return if (e.pv.items[i].stale) null else i;
    }

    /// Moves the entry of `cat` to position `index` (the end when it is past it).
    fn pvPlace(e: *Editor, cat: []const u8, index: usize) void {
        const i = e.pvFind(cat) orelse return;
        const entry = e.pv.orderedRemove(i);
        e.pv.insertAssumeCapacity(@min(index, e.pv.items.len), entry);
    }

    fn pvFree(e: *Editor, p: Pv) void {
        e.a.free(p.cat);
        e.a.free(p.name);
        if (p.from) |f| e.a.free(f);
    }

    fn pvClear(e: *Editor) void {
        for (e.pv.items) |p| e.pvFree(p);
        e.pv.clearRetainingCapacity();
        e.scrub = .{};
    }

    fn pvRemove(e: *Editor, cat: []const u8) void {
        if (e.pvFind(cat)) |i| e.pvFree(e.pv.orderedRemove(i));
    }

    /// Makes `name` the previewed state of `cat` (the newest). `from` is where a scrub starts (null: the authored default).
    /// The arguments may point into the entry this replaces.
    fn pvSet(e: *Editor, cat: []const u8, name: []const u8, from: ?[]const u8) !void {
        const c = try e.a.dupe(u8, cat);
        errdefer e.a.free(c);
        const n = try e.a.dupe(u8, name);
        errdefer e.a.free(n);
        const f: ?[]u8 = if (from) |x| try e.a.dupe(u8, x) else null;
        errdefer if (f) |x| e.a.free(x);
        try e.pv.ensureUnusedCapacity(e.a, 1);
        e.pvRemove(cat);
        e.pv.appendAssumeCapacity(.{ .cat = c, .name = n, .from = f });
    }

    /// The state edits go into: the newest previewed state, while recording is on.
    fn recTarget(e: *Editor) ?Pv {
        if (!e.recording or !e.doc_live or e.pv.items.len == 0) return null;
        return e.pv.items[e.pv.items.len - 1];
    }

    /// " in cat.state" while recording, for the label of an undo step.
    fn recSuffix(e: *Editor, buf: []u8) []const u8 {
        const t = e.recTarget() orelse return "";
        var qb: [256]u8 = undefined;
        return fitLabel(buf, " in {s}", .{qual(&qb, t.cat, t.name)});
    }

    /// Whether the recorded state patches `prop` of the selected node itself.
    fn recPatched(e: *Editor, prop: schema.Property) bool {
        const t = e.recTarget() orelse return false;
        const s = e.sel orelse return false;
        const rt = &e.doc.runtime;
        const state = findState(rt.model, rt.nodes[0].state_doc, .{ .category = t.cat, .name = t.name }) orelse return false;
        var kb: [512]u8 = undefined;
        const rel = e.relPath(&kb, 0, s, true) orelse return false;
        for (state.set) |patch| if (patch.prop == prop and std.mem.eql(u8, patch.node, rel)) return true;
        return false;
    }

    /// The transition entering state `name` of `cat`: the state's own, else its category's default. Null when instant.
    fn transitionOf(e: *Editor, cat: []const u8, name: []const u8) ?schema.Transition {
        const rt = &e.doc.runtime;
        var current: ?u32 = rt.nodes[0].state_doc;
        while (current) |di| {
            const d = rt.model.documents[di];
            for (d.states) |g| {
                if (!std.mem.eql(u8, g.name, cat)) continue;
                for (g.states) |st| if (std.mem.eql(u8, st.name, name)) {
                    const tr = stateTransition(g, st) orelse return null;
                    return if (tr.instant()) null else tr;
                };
            }
            current = d.base orelse rt.model.nodes[d.root].component;
        }
        return null;
    }

    /// Seconds a scrub of the newest previewed state spans (delay plus duration); 0 when it is instant.
    fn scrubSpan(e: *Editor) f32 {
        if (!e.doc_live or e.pv.items.len == 0) return 0;
        const p = e.pv.items[e.pv.items.len - 1];
        const tr = e.transitionOf(p.cat, p.name) orelse return 0;
        if (tr.clip.len != 0) return e.stateClipLength(tr.clip) orelse 0;
        return (tr.delay_ms + tr.duration_ms) / 1000;
    }

    /// Seconds of clip `name` of the document that declares the root's states, or of a document it extends.
    fn stateClipLength(e: *Editor, name: []const u8) ?f32 {
        const rt = &e.doc.runtime;
        var current: ?u32 = rt.nodes[0].state_doc;
        while (current) |di| {
            const d = rt.model.documents[di];
            for (d.clip_names, d.clips(rt.model)) |n, c| if (std.mem.eql(u8, n, name)) return c.length;
            current = d.base orelse rt.model.nodes[d.root].component;
        }
        return null;
    }

    /// The clip selecting a state of `cat` played waits at its start (the document is never stepped): show its end, as
    /// `finishTransitions` does for a tween.
    fn finishStateClip(e: *Editor, cat: []const u8) void {
        if (e.doc.stateClip(cat)) |h| e.doc.seek(h, 1e9, .{}) catch {};
    }

    /// After the runtime tree is new or reloaded: the previewed states that still exist are selected again (a reload carries
    /// them too; selecting twice is the same), the others are marked stale, and every transition is finished.
    fn reapplyPreview(e: *Editor) void {
        e.scrub = .{};
        if (!e.doc_live) return e.pvClear();
        const rt = &e.doc.runtime;
        var i: usize = 0;
        while (i < e.pv.items.len) {
            const p = e.pv.items[i];
            if (findState(rt.model, rt.nodes[0].state_doc, .{ .category = p.cat, .name = p.name }) != null) {
                if (rt.setState(rt.publicId(0), p.cat, p.name)) |_| {
                    e.pv.items[i].stale = false;
                    i += 1;
                    continue;
                } else |_| {}
            }
            // Gone (an undo, a redo or a reload removed it): kept, so a redo brings it back and the editor can say why
            // recording stopped.
            e.pv.items[i].stale = true;
            i += 1;
        }
        e.doc.finishTransitions(null);
        for (e.pv.items) |p| e.finishStateClip(p.cat);
    }

    /// Previews state `name` of `cat`: the runtime selects it, the canvas and the inspector show it. Nothing is written.
    fn pickState(e: *Editor, cat: []const u8, name: []const u8) !void {
        if (!e.doc_live) return;
        e.endPreview(true);
        const rt = &e.doc.runtime;
        const from: ?[]const u8 = if (e.pvLive(cat)) |i| (if (std.mem.eql(u8, e.pv.items[i].name, name)) e.pv.items[i].from else e.pv.items[i].name) else null;
        rt.setState(rt.publicId(0), cat, name) catch |err| return e.refuse("Preview", err);
        e.doc.finishTransitions(null);
        e.finishStateClip(cat);
        try e.pvSet(cat, name, from);
        // Gone states of other categories were only kept to explain a refused edit: the new pick is the target now.
        var k: usize = 0;
        while (k + 1 < e.pv.items.len) {
            if (e.pv.items[k].stale) e.pvFree(e.pv.orderedRemove(k)) else k += 1;
        }
        e.scrub = .{};
        try e.afterPreviewChange();
    }

    /// Clears the preview of `cat`: only a new runtime tree shows the authored default, so the document is opened again.
    fn pickDefault(e: *Editor, cat: []const u8) !void {
        if (e.pvFind(cat) == null) return;
        e.endPreview(true);
        e.pvRemove(cat);
        const name = try e.a.dupe(u8, e.doc_name);
        defer e.a.free(name);
        try e.openDoc(name);
    }

    fn afterPreviewChange(e: *Editor) !void {
        try e.rebuildProps();
        try e.rebuildStates();
        try e.syncStatesUi();
        try e.syncOverlay(true);
    }

    fn statesTabActive(e: *Editor) bool {
        return e.controls.selectedTab(e.ids.tabs) == 1;
    }

    // ── the States tree ──

    fn stRows(e: *Editor) []const StRow {
        return e.st[e.st_cur].rows.items;
    }

    fn stRow(e: *Editor, i: u32) ?StRow {
        const rows = e.stRows();
        return if (i < rows.len) rows[i] else null;
    }

    fn sameRow(a: StRow, b: StRow) bool {
        return a.kind == b.kind and a.prop == b.prop and std.mem.eql(u8, a.cat, b.cat) and std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.node, b.node);
    }

    /// Lists the document's own categories, states and patches. A node keeps its expansion and the selection its row.
    fn rebuildStates(e: *Editor) !void {
        const prev = e.st_cur;
        const next: u1 = prev +% 1;
        const old = &e.st[prev];
        const nm = &e.st[next];
        _ = nm.arena.reset(.retain_capacity);
        nm.rows.clearRetainingCapacity();
        nm.nodes.clearRetainingCapacity();
        const a = nm.arena.allocator();
        const sel_row: ?StRow = if (e.st_sel) |i| (if (i < old.rows.items.len) old.rows.items[i] else null) else null;
        e.st_sel = null;
        if (e.doc_live) if (e.docIndex(e.doc_name)) |di| {
            const d = e.doc.runtime.model.documents[di];
            var vbuf: [96]u8 = undefined;
            for (d.states) |g| {
                const cat = try a.dupe(u8, g.name);
                const crow: StRow = .{ .kind = .category, .cat = cat };
                try nm.rows.append(e.a, crow);
                try nm.nodes.append(e.a, .{ .depth = 0, .has_children = true, .expanded = oldExpanded(old, crow) orelse true, .no_drop_into = true, .label = if (cat.len == 0) "(uncategorized)" else cat });
                const drow: StRow = .{ .kind = .default, .cat = cat };
                try nm.rows.append(e.a, drow);
                try nm.nodes.append(e.a, .{ .depth = 1, .no_drop_into = true, .label = if (e.pvLive(g.name) == null) "(default)  \u{b7} previewed" else "(default)" });
                for (g.states) |st| {
                    const name = try a.dupe(u8, st.name);
                    const srow: StRow = .{ .kind = .state, .cat = cat, .name = name };
                    const on = if (e.pvLive(g.name)) |i| std.mem.eql(u8, e.pv.items[i].name, st.name) else false;
                    try nm.rows.append(e.a, srow);
                    try nm.nodes.append(e.a, .{ .depth = 1, .has_children = st.set.len != 0, .expanded = oldExpanded(old, srow) orelse false, .no_drop_into = true, .label = if (on) try std.fmt.allocPrint(a, "{s}  \u{b7} previewed", .{name}) else name });
                    for (st.set) |patch| {
                        const node = try a.dupe(u8, patch.node);
                        try nm.rows.append(e.a, .{ .kind = .patch, .cat = cat, .name = name, .node = node, .prop = patch.prop });
                        try nm.nodes.append(e.a, .{ .depth = 2, .no_drop_into = true, .label = try std.fmt.allocPrint(a, "{s}.{s} = {s}", .{ if (node.len == 0) "(root)" else node, @tagName(patch.prop), fmtValue(&vbuf, patch.value) }) });
                    }
                }
            }
        };
        if (sel_row) |want| for (nm.rows.items, 0..) |r, i| if (sameRow(r, want)) {
            nm.nodes.items[i].selected = true;
            e.st_sel = @intCast(i);
            break;
        };
        try e.controls.setNodes(e.ids.st_tree, nm.nodes.items);
        e.st_cur = next;
        old.rows.clearRetainingCapacity();
        old.nodes.clearRetainingCapacity();
        _ = old.arena.reset(.retain_capacity);
        try e.rebuildTGrid();
    }

    fn oldExpanded(old: *const StModel, row: StRow) ?bool {
        for (old.rows.items, 0..) |r, i| if (sameRow(r, row)) return old.nodes.items[i].expanded;
        return null;
    }

    fn clearStates(e: *Editor) void {
        const cur = &e.st[e.st_cur];
        cur.rows.clearRetainingCapacity();
        cur.nodes.clearRetainingCapacity();
        e.st_sel = null;
        e.controls.setNodes(e.ids.st_tree, cur.nodes.items) catch {};
        e.t_props.clearRetainingCapacity();
        e.controls.setProps(e.ids.tgrid, e.t_props.items, null) catch {};
    }

    /// The category `cat` of the open document's own states.
    fn ownCategory(e: *Editor, cat: []const u8) ?schema.Category {
        const di = e.docIndex(e.doc_name) orelse return null;
        for (e.doc.runtime.model.documents[di].states) |g| if (std.mem.eql(u8, g.name, cat)) return g;
        return null;
    }

    /// The transition of the selected category or state as the grid shows it (the state's own, else the category's default),
    /// and whether it is authored on that row itself.
    fn rowTransition(e: *Editor, row: StRow) ?struct { t: schema.Transition, own: bool } {
        const g = e.ownCategory(row.cat) orelse return null;
        switch (row.kind) {
            .category => return .{ .t = g.transition orelse .{}, .own = g.transition != null },
            .state => for (g.states) |st| if (std.mem.eql(u8, st.name, row.name)) {
                return .{ .t = stateTransition(g, st) orelse .{}, .own = st.transition != null };
            },
            else => {},
        }
        return null;
    }

    /// The clips of the open document that a transition may play (the ones that play on their own).
    fn docClips(e: *Editor) []const []const u8 {
        const di = e.docIndex(e.doc_name) orelse return &.{};
        return e.doc.runtime.model.documents[di].clip_names;
    }

    /// The transition grid: duration, delay and easing of the selected row. Rows are 0 section, 1 duration, 2 delay, 3 easing,
    /// and 4 the clip played in their place when the document has clips.
    fn rebuildTGrid(e: *Editor) !void {
        _ = e.t_arena.reset(.retain_capacity);
        e.t_props.clearRetainingCapacity();
        if (e.doc_live) if (e.st_sel) |i| if (e.stRow(i)) |row| if (e.rowTransition(row)) |rt| {
            const a = e.t_arena.allocator();
            var qb: [256]u8 = undefined;
            const title = if (row.kind == .category) try std.fmt.allocPrint(a, "Transition of {s} (ms)", .{catLabel(row.cat)}) else try std.fmt.allocPrint(a, "Transition into {s} (ms)", .{qual(&qb, row.cat, row.name)});
            const why: []const u8 = if (rt.own) "authored on this row; reset removes it" else "inherited from the category default";
            try e.t_props.append(e.a, .{ .name = title, .kind = .section });
            inline for (.{ .{ "Time", rt.t.duration_ms }, .{ "Delay", rt.t.delay_ms } }) |f| {
                try e.t_props.append(e.a, .{ .name = f[0], .kind = .float, .value = .{ .float = f[1] }, .default = .{ .float = 0 }, .min = 0, .max = 60000, .step = 10, .decimals = 0, .overridden = rt.own, .desc = why });
            }
            try e.t_props.append(e.a, .{ .name = "Ease", .kind = .choice, .value = .{ .choice = easeIndex(rt.t.ease) }, .default = .{ .choice = easeIndex(.linear) }, .items = &ease_names, .overridden = rt.own, .desc = why });
            const clips = e.docClips();
            if (clips.len != 0) {
                const items = try a.alloc([]const u8, clips.len + 1);
                items[0] = "none";
                @memcpy(items[1..], clips);
                var at: u32 = 0;
                for (clips, 1..) |name, k| if (std.mem.eql(u8, name, rt.t.clip)) {
                    at = @intCast(k);
                };
                try e.t_props.append(e.a, .{ .name = "Clip", .kind = .choice, .value = .{ .choice = at }, .default = .{ .choice = 0 }, .items = items, .overridden = rt.own, .desc = "a clip plays in place of the time, delay and ease" });
            }
        };
        try e.controls.setProps(e.ids.tgrid, e.t_props.items, e.ids.ease_pop);
    }

    /// Indicator, record switch, scrub controls and time.
    fn syncStatesUi(e: *Editor) !void {
        var buf: [200]u8 = undefined;
        var qb: [160]u8 = undefined;
        const line: []const u8 = if (e.pv.items.len == 0)
            "no state previewed: edits go to the base"
        else blk: {
            const p = e.pv.items[e.pv.items.len - 1];
            const who = qual(&qb, p.cat, p.name);
            break :blk if (p.stale)
                fitLabel(&buf, "{s} no longer exists: pick a state (recording is off until then)", .{who})
            else if (e.recording)
                fitLabel(&buf, "recording into {s}", .{who})
            else
                fitLabel(&buf, "previewing {s}: edits go to the base", .{who});
        };
        try e.st_ind.put(e, line);
        // Every change of the recording target is said in the console.
        {
            var tb: [200]u8 = undefined;
            var tq: [160]u8 = undefined;
            const now: []const u8 = if (e.pv.items.len == 0 or !e.recording) "" else blk: {
                const last = e.pv.items[e.pv.items.len - 1];
                break :blk fitLabel(&tb, "{s}{s}", .{ qual(&tq, last.cat, last.name), if (last.stale) " (gone)" else "" });
            };
            if (!std.mem.eql(u8, now, e.rec_note[0..e.rec_note_len])) {
                if (now.len != 0) e.logf("recording into {s}", .{now}) else e.logf("not recording: edits go to the base", .{});
                e.rec_note_len = @min(now.len, e.rec_note.len);
                @memcpy(e.rec_note[0..e.rec_note_len], now[0..e.rec_note_len]);
            }
        }
        try e.syncStatus();
        const can = e.scrubSpan() > 0;
        try e.controls.setEnabled(e.ids.st_slider, can);
        try e.controls.setEnabled(e.ids.st_play, can);
        try e.controls.setEnabled(e.ids.st_stop, can);
        if (e.controls.checked(e.ids.st_rec) != e.recording) try e.controls.setChecked(e.ids.st_rec, e.recording);
        try e.controls.setValue(e.ids.st_slider, e.scrub.t);
        try e.putScrubTime();
    }

    fn putScrubTime(e: *Editor) !void {
        var buf: [16]u8 = undefined;
        try e.st_t.put(e, std.fmt.bufPrint(&buf, "{d:.2}", .{e.scrub.t}) catch "");
    }

    // ── scrub ──

    /// Starts a scrub session on the newest previewed state: the runtime shows the state it came from (the previous preview
    /// of the category, else the authored default), then the transition into the previewed state starts and waits at t = 0.
    fn scrubStart(e: *Editor) !bool {
        if (e.scrub.active) return true;
        const span = e.scrubSpan();
        if (!(span > 0)) return false;
        const last = e.pv.items[e.pv.items.len - 1];
        const cat = try e.a.dupe(u8, last.cat);
        defer e.a.free(cat);
        const name = try e.a.dupe(u8, last.name);
        defer e.a.free(name);
        const from: ?[]u8 = if (last.from) |f| try e.a.dupe(u8, f) else null;
        defer if (from) |f| e.a.free(f);
        e.endPreview(true);
        const rt = &e.doc.runtime;
        var from_ok = false;
        if (from) |f| {
            if (rt.setState(rt.publicId(0), cat, f)) |_| from_ok = true else |_| {}
        }
        if (from_ok) {
            e.doc.finishTransitions(null);
            e.finishStateClip(cat);
        } else {
            // The authored default: only a new runtime tree shows it.
            e.pvRemove(cat);
            const doc = try e.a.dupe(u8, e.doc_name);
            defer e.a.free(doc);
            try e.openDoc(doc);
        }
        const rt2 = &e.doc.runtime;
        rt2.setState(rt2.publicId(0), cat, name) catch |err| {
            e.refuse("Scrub", err);
            return false;
        };
        try e.pvSet(cat, name, if (from_ok) from else null);
        e.scrub = .{ .active = true, .t = 0, .span = span };
        e.doc.seekTransitions(0);
        try e.putScrubTime();
        try e.rebuildProps();
        return true;
    }

    /// Shows the transition at `t` (0 to 1 of its span) through the runtime's own blend.
    fn scrubSeek(e: *Editor, t: f32) !void {
        e.scrub.t = std.math.clamp(t, 0, 1);
        e.doc.seekTransitions(e.scrub.t * e.scrub.span);
        // A transition that names a clip plays it: the scrub moves the clip.
        if (e.pv.items.len != 0) if (e.doc.stateClip(e.pv.items[e.pv.items.len - 1].cat)) |h| e.doc.seek(h, e.scrub.t * e.scrub.span, .{}) catch {};
        try e.putScrubTime();
    }

    /// Ends the session with the previewed state in place (the end of its transition).
    fn scrubEnd(e: *Editor) !void {
        if (!e.scrub.active) return;
        try e.scrubFinish();
        try e.rebuildProps();
    }

    /// `scrubEnd` without the inspector rebuild.
    fn scrubFinish(e: *Editor) !void {
        if (!e.scrub.active) return;
        e.doc.finishTransitions(null);
        if (e.pv.items.len != 0) e.finishStateClip(e.pv.items[e.pv.items.len - 1].cat);
        e.scrub = .{};
        try e.controls.setValue(e.ids.st_slider, 1);
        try e.putScrubTime();
    }

    fn scrubPlay(e: *Editor) !void {
        if (!try e.scrubStart()) return e.say("the previewed state has no transition to play", .{});
        if (e.scrub.t >= 1) {
            try e.scrubSeek(0);
            try e.controls.setValue(e.ids.st_slider, 0);
        }
        e.scrub.playing = true;
    }

    /// One frame of Play.
    fn scrubStep(e: *Editor, dt: f32) !void {
        if (!e.scrub.playing) return;
        e.scrub.t += dt / @max(e.scrub.span, 0.001);
        if (e.scrub.t >= 1) {
            e.scrub.t = 1;
            e.scrub.playing = false;
        }
        try e.scrubSeek(e.scrub.t);
        try e.controls.setValue(e.ids.st_slider, e.scrub.t);
        // The slider raised value_changed for it: nothing else reads the queue while the scrub plays.
        while (e.controls.poll()) |ev| try e.onEvent(ev);
        if (!e.scrub.playing) try e.rebuildProps();
    }

    fn onSlider(e: *Editor, v: f32) !void {
        if (@abs(v - e.scrub.t) <= 1e-6) return;
        if (!e.scrub.active and !try e.scrubStart()) return e.controls.setValue(e.ids.st_slider, e.scrub.t);
        e.scrub.playing = false;
        try e.scrubSeek(v);
    }

    // ── editing the states ──

    /// A name for a new category (`cat` null) or state of `cat`: `base`, `base2`, ... not taken yet. The caller frees it.
    fn freshStateName(e: *Editor, base: []const u8, cat: ?[]const u8) ![]u8 {
        const Taken = struct {
            e: *Editor,
            cat: ?[]const u8,

            fn call(t: @This(), name: []const u8) bool {
                const di = t.e.docIndex(t.e.doc_name) orelse return false;
                for (t.e.doc.runtime.model.documents[di].states) |g| {
                    if (t.cat) |c| {
                        if (!std.mem.eql(u8, g.name, c)) continue;
                        for (g.states) |st| if (std.mem.eql(u8, st.name, name)) return true;
                    } else if (std.mem.eql(u8, g.name, name)) return true;
                }
                return false;
            }
        };
        return zon_edit.Source.uniqueName(e.a, base, false, Taken{ .e = e, .cat = cat }, Taken.call);
    }

    /// Applies a state edit to the file text being edited; `duplicate_state` leaves the fresh name in `st_fresh`.
    fn applyStateEdit(e: *Editor, src: *zon_edit.Source, st: StateEdit) !void {
        switch (st) {
            .add_category => |n| try src.addCategory(n),
            .rename_category => |r| try src.renameCategory(zcat(r.old), r.new),
            .delete_category => |n| try src.deleteCategory(zcat(n)),
            .add_state => |s| src.addState(zcat(s.cat), s.name) catch |err| switch (err) {
                // The first state of a document, or of a category the model lists but the file does not hold.
                error.CategoryNotFound => {
                    try src.addCategory(zcat(s.cat));
                    try src.addState(zcat(s.cat), s.name);
                },
                else => return err,
            },
            .rename_state => |r| try src.renameState(zcat(r.cat), r.old, r.new),
            .delete_state => |s| try src.deleteState(zcat(s.cat), s.name),
            .duplicate_state => |s| {
                const fresh = try src.duplicateState(zcat(s.cat), s.name);
                if (e.st_fresh) |old| e.a.free(old);
                e.st_fresh = fresh;
            },
            .remove_patch => |p| try src.removePatch(zcat(p.cat), p.name, p.node, p.prop),
            .category_transition => |c| try src.setCategoryTransition(zcat(c.cat), c.t),
            .state_transition => |s| try src.setStateTransition(zcat(s.cat), s.name, s.t),
        }
    }

    /// One labelled undo step for a state edit (the file text is the undo record, as for every edit).
    fn commitState(e: *Editor, st: StateEdit, label: []const u8) bool {
        if (!e.doc_live) return false;
        return e.commitChange(e.sel orelse 0, .{ .state = st }, label) catch |err| {
            e.refuseState(label, err);
            return false;
        };
    }

    fn refuseState(e: *Editor, what: []const u8, err: anyerror) void {
        switch (err) {
            error.Referenced => e.say("cannot {s}: a node's .state selection, an override or an exposure of this document names it (change those first)", .{what}),
            error.CategoryNotFound => e.say("cannot {s}: the document's own .states has no such category (it may come from a component)", .{what}),
            error.StateNotFound => e.say("cannot {s}: the document's own .states has no such state (it may come from a component)", .{what}),
            else => e.refuse(what, err),
        }
    }

    /// The category the next new state goes to: the selected row's, else the first category, else the uncategorized group.
    fn targetCategory(e: *Editor) []const u8 {
        if (e.st_sel) |i| if (e.stRow(i)) |r| return r.cat;
        const rows = e.stRows();
        return if (rows.len != 0) rows[0].cat else "";
    }

    fn stateAddCategory(e: *Editor) !void {
        const name = try e.freshStateName("category", null);
        defer e.a.free(name);
        var lb: [128]u8 = undefined;
        const label = fitLabel(&lb, "Add category {s}", .{name});
        if (e.commitState(.{ .add_category = name }, label)) {
            try e.selectStateRow(.{ .kind = .category, .cat = name });
        }
    }

    fn stateAdd(e: *Editor) !void {
        const cat = try e.a.dupe(u8, e.targetCategory());
        defer e.a.free(cat);
        const name = try e.freshStateName("state", cat);
        defer e.a.free(name);
        var lb: [160]u8 = undefined;
        var qb: [256]u8 = undefined;
        const label = fitLabel(&lb, "Add state {s}", .{qual(&qb, cat, name)});
        if (e.commitState(.{ .add_state = .{ .cat = cat, .name = name } }, label)) {
            try e.pickState(cat, name);
            try e.selectStateRow(.{ .kind = .state, .cat = cat, .name = name });
        }
    }

    fn stateDuplicate(e: *Editor) !void {
        const row = (if (e.st_sel) |i| e.stRow(i) else null) orelse return e.say("select a state to duplicate", .{});
        if (row.kind != .state) return e.say("select a state to duplicate", .{});
        const cat = try e.a.dupe(u8, row.cat);
        defer e.a.free(cat);
        const name = try e.a.dupe(u8, row.name);
        defer e.a.free(name);
        var lb: [160]u8 = undefined;
        var qb: [256]u8 = undefined;
        const label = fitLabel(&lb, "Duplicate state {s}", .{qual(&qb, cat, name)});
        if (e.commitState(.{ .duplicate_state = .{ .cat = cat, .name = name } }, label)) if (e.st_fresh) |fresh| {
            const f = try e.a.dupe(u8, fresh);
            defer e.a.free(f);
            try e.pickState(cat, f);
            try e.selectStateRow(.{ .kind = .state, .cat = cat, .name = f });
        };
    }

    fn stateDelete(e: *Editor) !void {
        const row = (if (e.st_sel) |i| e.stRow(i) else null) orelse return e.say("select a category, state or patch to delete", .{});
        if (row.kind == .default) return e.say("the default is the authored state: nothing to delete", .{});
        const cat = try e.a.dupe(u8, row.cat);
        defer e.a.free(cat);
        const name = try e.a.dupe(u8, row.name);
        defer e.a.free(name);
        const node = try e.a.dupe(u8, row.node);
        defer e.a.free(node);
        var lb: [200]u8 = undefined;
        var qb: [256]u8 = undefined;
        switch (row.kind) {
            .category => {
                const label = fitLabel(&lb, "Delete category {s}", .{catLabel(cat)});
                _ = e.commitState(.{ .delete_category = cat }, label);
            },
            .state => {
                const label = fitLabel(&lb, "Delete state {s}", .{qual(&qb, cat, name)});
                _ = e.commitState(.{ .delete_state = .{ .cat = cat, .name = name } }, label);
            },
            .patch => {
                const label = fitLabel(&lb, "Delete patch {s}.{s} of {s}", .{ if (node.len == 0) "(root)" else node, @tagName(row.prop), qual(&qb, cat, name) });
                _ = e.commitState(.{ .remove_patch = .{ .cat = cat, .name = name, .node = node, .prop = row.prop } }, label);
            },
            .default => unreachable,
        }
    }

    /// Selects the row `want` names in the States tree (after a rebuild), without acting on it (no preview).
    fn selectStateRow(e: *Editor, want: StRow) !void {
        for (e.stRows(), 0..) |r, i| if (sameRow(r, want)) {
            e.st_sel = @intCast(i);
            try e.controls.revealNode(e.ids.st_tree, @intCast(i));
            e.st_quiet = true;
            try e.controls.selectNode(e.ids.st_tree, @intCast(i));
            try e.rebuildTGrid();
            return;
        };
    }

    /// The States tree selected row `i`: a state previews, the default clears the category's preview.
    fn onStateRow(e: *Editor, i: u32) !void {
        const row = e.stRow(i) orelse return;
        e.st_sel = i;
        try e.rebuildTGrid();
        switch (row.kind) {
            .state => {
                const cat = try e.a.dupe(u8, row.cat);
                defer e.a.free(cat);
                const name = try e.a.dupe(u8, row.name);
                defer e.a.free(name);
                // Already the preview: nothing changes (a rebuild's own selection comes back here).
                if (e.pvFind(cat)) |k| if (std.mem.eql(u8, e.pv.items[k].name, name) and k == e.pv.items.len - 1) return;
                try e.pickState(cat, name);
            },
            .default => {
                const cat = try e.a.dupe(u8, row.cat);
                defer e.a.free(cat);
                try e.pickDefault(cat);
            },
            else => {},
        }
    }

    /// The name editor over the States tree row `i` (it shares the inspector's text editor).
    fn beginStateRename(e: *Editor, i: u32) !void {
        if (!e.doc_live or e.editing != null or e.renaming != null or e.st_renaming != null) return;
        const row = e.stRow(i) orelse return;
        if (row.kind != .category and row.kind != .state) return e.say("only a category or a state is renamed", .{});
        if (row.kind == .category and row.cat.len == 0) return e.say("the uncategorized group has no name to change", .{});
        var tr = e.controls.treeRowNode(e.ids.st_tree, i);
        if (tr == null) {
            e.controls.revealNode(e.ids.st_tree, i) catch {};
            tr = e.controls.treeRowNode(e.ids.st_tree, i);
        }
        const target = tr orelse return;
        const r = (try e.screen.read(target)).rect;
        const box = e.screen.node(e.ids.prop_edit);
        try box.set(.x, r.x + 2);
        try box.set(.y, r.y + (r.h - 22) / 2);
        try box.set(.w, .{ .px = @max(r.w - 4, 100) });
        try box.set(.visible, true);
        e.prop_input.setValue(if (row.kind == .category) row.cat else row.name);
        e.st_renaming = i;
        _ = try e.controls.focus(e.ids.prop_edit);
        e.prop_input.setFocus(true);
        _ = e.prop_input.key(.select_all, .{});
    }

    fn endStateRename(e: *Editor, commit_it: bool) !void {
        const i = e.st_renaming orelse return;
        if (!commit_it) return e.closePropEditor();
        const name = try e.a.dupe(u8, std.mem.trim(u8, e.prop_input.value(), " "));
        defer e.a.free(name);
        try e.closePropEditor();
        const row = e.stRow(i) orelse return;
        const cat = try e.a.dupe(u8, row.cat);
        defer e.a.free(cat);
        const old = try e.a.dupe(u8, row.name);
        defer e.a.free(old);
        var lb: [200]u8 = undefined;
        var qb: [256]u8 = undefined;
        if (row.kind == .category) {
            if (name.len == 0 or std.mem.eql(u8, name, cat)) return;
            const label = fitLabel(&lb, "Rename category {s} to {s}", .{ catLabel(cat), name });
            // The renamed preview keeps its place among the previewed states: the newest is the recording target.
            const at = e.pvFind(cat);
            const prev_name: ?[]u8 = if (at) |k| try e.a.dupe(u8, e.pv.items[k].name) else null;
            defer if (prev_name) |p| e.a.free(p);
            if (e.commitState(.{ .rename_category = .{ .old = cat, .new = name } }, label)) {
                if (at) |k| {
                    e.pvRemove(cat);
                    try e.pickState(name, prev_name.?);
                    e.pvPlace(name, k);
                }
                try e.selectStateRow(.{ .kind = .category, .cat = name });
            }
        } else {
            if (name.len == 0 or std.mem.eql(u8, name, old)) return;
            const label = fitLabel(&lb, "Rename state {s} to {s}", .{ qual(&qb, cat, old), name });
            const at: ?usize = if (e.pvFind(cat)) |k| (if (std.mem.eql(u8, e.pv.items[k].name, old)) k else null) else null;
            if (e.commitState(.{ .rename_state = .{ .cat = cat, .old = old, .new = name } }, label)) {
                if (at) |k| {
                    try e.pickState(cat, name);
                    e.pvPlace(cat, k);
                }
                try e.selectStateRow(.{ .kind = .state, .cat = cat, .name = name });
            }
        }
    }

    /// The transition fields: the end of an edit of grid row `index` writes the whole transition of the selected row.
    fn commitTransition(e: *Editor, index: u32, v: kit.props.Value) !void {
        const i = e.st_sel orelse return;
        const row = e.stRow(i) orelse return;
        var tr = (e.rowTransition(row) orelse return).t;
        // A clip and a timed blend exclude each other: setting one clears the other.
        if (index != 4) tr.clip = "" else tr = .{};
        switch (index) {
            1 => tr.duration_ms = switch (v) {
                .float => |f| @floatCast(f),
                else => return,
            },
            2 => tr.delay_ms = switch (v) {
                .float => |f| @floatCast(f),
                else => return,
            },
            3 => tr.ease = switch (v) {
                .choice => |c| if (c < ease_values.len) ease_values[c] else return,
                else => return,
            },
            4 => {
                const clips = e.docClips();
                tr.clip = switch (v) {
                    .choice => |c| if (c == 0) "" else if (c <= clips.len) clips[c - 1] else return,
                    else => return,
                };
            },
            else => return,
        }
        try e.writeTransition(row, tr);
    }

    fn resetTransition(e: *Editor) !void {
        const row = (if (e.st_sel) |i| e.stRow(i) else null) orelse return;
        try e.writeTransition(row, null);
    }

    fn writeTransition(e: *Editor, row: StRow, tr: ?schema.Transition) !void {
        const cat = try e.a.dupe(u8, row.cat);
        defer e.a.free(cat);
        const name = try e.a.dupe(u8, row.name);
        defer e.a.free(name);
        var lb: [200]u8 = undefined;
        var qb: [256]u8 = undefined;
        const what: []const u8 = if (tr == null) "Reset transition of" else "Set transition of";
        const change: StateEdit = if (row.kind == .category) .{ .category_transition = .{ .cat = cat, .t = tr } } else .{ .state_transition = .{ .cat = cat, .name = name, .t = tr } };
        const label = if (row.kind == .category) fitLabel(&lb, "{s} category {s}", .{ what, catLabel(cat) }) else fitLabel(&lb, "{s} {s}", .{ what, qual(&qb, cat, name) });
        _ = e.commitState(change, label);
        try e.rebuildTGrid();
    }

    // ── preview: runtime writes while an edit is live ──

    fn dupeValue(a: Allocator, v: schema.Value) !schema.Value {
        return switch (v) {
            .string => |s| .{ .string = try a.dupe(u8, s) },
            .text => |t| switch (t) {
                .literal => |s| .{ .text = .{ .literal = try a.dupe(u8, s) } },
                else => v,
            },
            else => v,
        };
    }

    /// Writes `value` to the runtime node (no file yet). The first write of a property keeps what it was.
    fn previewSet(e: *Editor, rt_idx: u32, prop: schema.Property, value: schema.Value) !void {
        const rt = &e.doc.runtime;
        if (e.preview.rt != none and e.preview.rt != rt_idx) e.endPreview(true);
        e.preview.rt = rt_idx;
        var recorded = false;
        for (e.preview.origs.items) |o| {
            if (o.prop == prop) recorded = true;
        }
        if (!recorded) if (schema.property(rt.nodes[rt_idx].p, prop)) |cur| {
            try e.preview.origs.append(e.a, .{ .prop = prop, .value = try dupeValue(e.preview.arena.allocator(), cur) });
        };
        try rt.setValue(rt.publicId(rt_idx), prop, value);
    }

    /// The tree remembers every written property to carry it across a reload: forget them before the file takes over.
    fn releaseWritten(e: *Editor) void {
        if (e.preview.rt == none or !e.doc_live or e.preview.rt >= e.doc.runtime.static_count) return;
        const n = &e.doc.runtime.nodes[e.preview.rt];
        for (e.preview.origs.items) |o| n.written &= ~(@as(u64, 1) << @intFromEnum(o.prop));
    }

    fn dropPreview(e: *Editor) void {
        e.preview.rt = none;
        e.preview.origs.clearRetainingCapacity();
        _ = e.preview.arena.reset(.retain_capacity);
    }

    /// Ends a preview; `restore` puts the runtime values back.
    fn endPreview(e: *Editor, restore: bool) void {
        if (e.preview.rt == none) return;
        const rt = &e.doc.runtime;
        if (e.doc_live and e.preview.rt < rt.static_count) {
            if (restore) for (e.preview.origs.items) |o| {
                rt.setValue(rt.publicId(e.preview.rt), o.prop, o.value) catch {};
            };
            e.releaseWritten();
        }
        e.dropPreview();
    }

    // ── commit ──

    /// Applies `ops` to source node `s`, writes the file atomically, reloads, and records one undo step. False when the
    /// text did not change. An error leaves the file as it was (a write the bake rejects is written back) and the runtime
    /// values restored.
    /// One edit of the open document's file: a property write, or a change to the tree under node `s`.
    const Change = union(enum) {
        props: []const Op,
        /// A new child of `s`, at `index`.
        add: struct { new: zon_edit.NewNode, index: usize },
        duplicate,
        delete,
        /// `s` becomes child `index` (counted after it leaves its old list) of source node `parent`.
        move: struct { parent: u32, index: usize },
        rename: []const u8,
        /// An edit of the document's states or transitions (U6b); applies to the document, not to node `s`.
        state: StateEdit,
        /// An edit `apply` makes to the source (the timeline's clip edits); applies to the document, not to node `s`.
        custom: struct { ctx: *anyopaque, apply: *const fn (*anyopaque, *zon_edit.Source) anyerror!void },
    };

    // ── structure: add, duplicate, delete, rename, move ──────────────────────────────────────

    /// The position of source node `s` among its siblings; null for the root.
    fn siblingPos(e: *Editor, s: u32) ?struct { index: u32, count: u32 } {
        if (s == 0 or s >= e.src.items.len) return null;
        const parent = e.src.items[s].parent;
        var count: u32 = 0;
        var index: u32 = 0;
        for (e.src.items, 0..) |n, i| if (i != 0 and n.parent == parent) {
            if (i == s) index = count;
            count += 1;
        };
        return .{ .index = index, .count = count };
    }

    fn childCount(e: *Editor, parent: u32) u32 {
        var count: u32 = 0;
        for (e.src.items, 0..) |n, i| if (i != 0 and n.parent == parent) {
            count += 1;
        };
        return count;
    }

    fn nodeName(e: *Editor, s: u32) []const u8 {
        return e.doc.runtime.model.nodes[e.src.items[s].rec].local.name;
    }

    /// Whether `parent` has a child called `name`.
    fn hasChild(e: *Editor, parent: u32, name: []const u8) bool {
        for (e.src.items, 0..) |n, i| if (i != 0 and n.parent == parent and std.mem.eql(u8, e.nodeName(@intCast(i)), name)) return true;
        return false;
    }

    /// `base`, or `base2`, `base3` ... the first no child of `parent` has (the rule of `zon_edit`). Allocated in `a`.
    fn freshName(e: *Editor, a: Allocator, parent: u32, base: []const u8) ![]const u8 {
        const Taken = struct {
            ed: *Editor,
            parent: u32,
            fn call(t: @This(), name: []const u8) bool {
                return t.ed.hasChild(t.parent, name);
            }
        };
        return zon_edit.Source.uniqueName(a, base, false, Taken{ .ed = e, .parent = parent }, Taken.call);
    }

    /// Enables the structure items of the Edit and context menus for the selection.
    fn syncStructMenu(e: *Editor) void {
        const m = &e.menu;
        const live = e.doc_live and e.src.items.len != 0;
        const target: ?u32 = if (!live) null else (e.sel orelse 0);
        const target_ok = target != null and !e.src.items[target.?].generated;
        const sel_ok = live and e.sel != null and !e.src.items[e.sel.?].generated;
        const non_root = sel_ok and e.sel.? != 0;
        // Deleting, copying or renaming a node with generated content below it would do that to the content too.
        const whole = sel_ok and !e.subtreeGenerated(e.sel.?);
        const pos = if (sel_ok) e.siblingPos(e.sel.?) else null;
        for (&m.add_sub) |*it| it.disabled = !target_ok;
        m.edit[3].disabled = !target_ok;
        m.edit[4].disabled = !target_ok or !e.hasComponents();
        m.edit[6].disabled = !non_root or !whole;
        m.edit[7].disabled = !(whole or (sel_ok and e.sel.? == 0));
        m.edit[8].disabled = !non_root or !whole;
        m.edit[10].disabled = pos == null or pos.?.index == 0;
        m.edit[11].disabled = pos == null or pos.?.index + 1 >= pos.?.count;
    }

    /// Whether a generated node is the node or below it (the source order is pre-order, so the subtree is the run of
    /// following nodes whose parent is `s` or later).
    fn subtreeGenerated(e: *Editor, s: u32) bool {
        if (e.src.items[s].generated) return true;
        var i = s + 1;
        while (i < e.src.items.len and e.src.items[i].parent >= s) : (i += 1) if (e.src.items[i].generated) return true;
        return false;
    }

    fn hasComponents(e: *Editor) bool {
        if (e.reload == null) return false;
        for (e.docs.items) |d| if (!d.screen and !std.mem.eql(u8, d.name, e.doc_name)) return true;
        return false;
    }

    fn pathText(e: *Editor, s: u32) []const u8 {
        return if (s == 0) e.nodeName(0) else e.src.items[s].path;
    }

    /// The first text style the project uses, else the editor's own.
    fn firstStyle(e: *Editor, a: Allocator) ![]const u8 {
        const model = e.reload.?.project().model;
        var names = try ui.fonts.collectStyleNames(e.a, model);
        defer names.deinit(e.a);
        return if (names.keys().len != 0) try a.dupe(u8, names.keys()[0]) else "ui";
    }

    /// A new child of the selection (the root when nothing is selected), last among its children.
    fn addChild(e: *Editor, kind: zon_edit.NodeKind) !void {
        if (!e.doc_live) return;
        const parent = e.sel orelse 0;
        var buf: [256]u8 = undefined;
        const base: []const u8 = switch (kind) {
            .container => "Container",
            .sprite => "Sprite",
            .nine => "Nine",
            .text => "Text",
        };
        var scratch = std.heap.ArenaAllocator.init(e.a);
        defer scratch.deinit();
        const name = try e.freshName(scratch.allocator(), parent, base);
        const label = std.fmt.bufPrint(&buf, "Add {s} to {s}", .{ name, e.pathText(parent) }) catch buf[0..];
        const style = try e.firstStyle(scratch.allocator());
        const new: zon_edit.NewNode = .{ .plain = .{ .name = name, .kind = kind, .style = style } };
        _ = e.commitChange(parent, .{ .add = .{ .new = new, .index = e.childCount(parent) } }, label) catch |err| return e.refuse(label, err);
    }

    /// Opens the list of project components for "Add component instance".
    fn openPicker(e: *Editor) !void {
        if (!e.doc_live) return;
        const parent = e.sel orelse 0;
        if (e.src.items[parent].generated) return e.refuse("Add component instance", error.Generated);
        _ = e.pick_arena.reset(.retain_capacity);
        e.pick_names.clearRetainingCapacity();
        for (e.docs.items) |d| {
            if (d.screen or std.mem.eql(u8, d.name, e.doc_name)) continue;
            try e.pick_names.append(e.a, try e.pick_arena.allocator().dupe(u8, d.name));
        }
        if (e.pick_names.items.len == 0) return e.say("the project has no other component to instance", .{});
        e.pick_parent = parent;
        try e.controls.setItems(e.ids.pick_list, e.pick_names.items);
        const w = e.screen.view.reference[0];
        try e.controls.openPopup(e.ids.pick_pop, .{ .at = .{ @max(8, (w - 220) / 2), 80 } });
    }

    /// An instance of component `component` as the last child of the node the picker was opened for.
    fn addInstance(e: *Editor, component: []const u8) !void {
        const parent = e.pick_parent;
        if (parent >= e.src.items.len) return;
        var buf: [256]u8 = undefined;
        var scratch = std.heap.ArenaAllocator.init(e.a);
        defer scratch.deinit();
        // A component named `Kit/ItemCell` makes a node `ItemCell`: node names have no `/` or `.`.
        const base = try zon_edit.Source.nameFromComponent(scratch.allocator(), component);
        const name = try e.freshName(scratch.allocator(), parent, base);
        const label = std.fmt.bufPrint(&buf, "Add {s} to {s}", .{ name, e.pathText(parent) }) catch buf[0..];
        const new: zon_edit.NewNode = .{ .instance = .{ .name = name, .component = component } };
        _ = e.commitChange(parent, .{ .add = .{ .new = new, .index = e.childCount(parent) } }, label) catch |err| return e.refuse(label, err);
    }

    fn duplicateSelected(e: *Editor) !void {
        const s = e.sel orelse return;
        var buf: [256]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "Duplicate {s}", .{e.pathText(s)}) catch buf[0..];
        _ = e.commitChange(s, .duplicate, label) catch |err| return e.refuse(label, err);
    }

    fn deleteSelected(e: *Editor) !void {
        const s = e.sel orelse return;
        var buf: [256]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "Delete {s}", .{e.pathText(s)}) catch buf[0..];
        _ = e.commitChange(s, .delete, label) catch |err| return e.refuse(label, err);
    }

    /// One step among the siblings: `dir` -1 moves the selection up, 1 down.
    fn moveSelected(e: *Editor, dir: i32) !void {
        const s = e.sel orelse return;
        var buf: [256]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "Move {s} {s}", .{ e.pathText(s), if (dir < 0) "up" else "down" }) catch buf[0..];
        const pos = e.siblingPos(s) orelse return e.refuse(label, error.RootNode);
        const to: i64 = @as(i64, pos.index) + dir;
        if (to < 0 or to >= pos.count) return;
        _ = e.commitChange(s, .{ .move = .{ .parent = e.src.items[s].parent, .index = @intCast(to) } }, label) catch |err| return e.refuse(label, err);
    }

    /// The tree's drag ended on node `target` at `pos`: the dragged node moves there.
    fn onDrop(e: *Editor, target: u32, pos_raw: u32) !void {
        const tree = e.ids.tree;
        if (!e.doc_live or target >= e.src.items.len) return;
        if (e.controls.selectedNodeCount(tree) != 1) return e.say("move one node at a time", .{});
        const s = e.controls.nextSelectedNode(tree, null) orelse return;
        if (s >= e.src.items.len) return;
        const pos: kit.tree.DropPos = std.enums.fromInt(kit.tree.DropPos, pos_raw) orelse return;
        var buf: [256]u8 = undefined;
        var parent: u32 = undefined;
        var index: u32 = undefined;
        const label_into = std.fmt.bufPrint(&buf, "Move {s} into {s}", .{ e.pathText(s), e.pathText(target) }) catch buf[0..];
        switch (pos) {
            // The kit's drop "into" is the first child (a drop just under an expanded node maps to it).
            .into => {
                parent = target;
                index = 0;
            },
            .before, .after => {
                const at = e.siblingPos(target) orelse return e.refuse(label_into, error.RootNode);
                parent = e.src.items[target].parent;
                index = at.index + @as(u32, if (pos == .after) 1 else 0);
            },
        }
        // The index counts the children once the node has left its old list.
        if (e.src.items[s].parent == parent) if (e.siblingPos(s)) |own| {
            if (own.index < index) index -= 1;
        };
        var label_buf: [256]u8 = undefined;
        const label = if (pos == .into) label_into else (std.fmt.bufPrint(&label_buf, "Move {s} {s} {s}", .{ e.pathText(s), if (pos == .before) "before" else "after", e.pathText(target) }) catch label_buf[0..]);
        _ = e.commitChange(s, .{ .move = .{ .parent = parent, .index = index } }, label) catch |err| return e.refuse(label, err);
    }

    /// The name editor over the tree row of node `s` (it shares the inspector's text editor).
    fn beginRename(e: *Editor, s: u32) !void {
        if (!e.doc_live or e.editing != null or e.renaming != null or s >= e.src.items.len) return;
        if (if (s == 0) e.src.items[0].generated else e.subtreeGenerated(s)) return e.refuse("Rename", error.Generated);
        var row = e.controls.treeRowNode(e.ids.tree, s);
        if (row == null) {
            e.controls.revealNode(e.ids.tree, s) catch {};
            row = e.controls.treeRowNode(e.ids.tree, s);
        }
        const target = row orelse return;
        const r = (try e.screen.read(target)).rect;
        const box = e.screen.node(e.ids.prop_edit);
        try box.set(.x, r.x + 2);
        try box.set(.y, r.y + (r.h - 22) / 2);
        try box.set(.w, .{ .px = @max(r.w - 4, 100) });
        try box.set(.visible, true);
        e.prop_input.setValue(e.nodeName(s));
        e.renaming = s;
        _ = try e.controls.focus(e.ids.prop_edit);
        e.prop_input.setFocus(true);
        _ = e.prop_input.key(.select_all, .{});
    }

    fn endRename(e: *Editor, commit_it: bool) !void {
        const s = e.renaming orelse return;
        if (!commit_it) return e.closePropEditor();
        // The editor's text goes away with the editor: keep a copy for the edit.
        const name = try e.a.dupe(u8, std.mem.trim(u8, e.prop_input.value(), " "));
        defer e.a.free(name);
        try e.closePropEditor();
        if (s >= e.src.items.len or std.mem.eql(u8, name, e.nodeName(s))) return;
        var buf: [256]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "Rename {s} to {s}", .{ e.pathText(s), name }) catch buf[0..];
        _ = e.commitChange(s, .{ .rename = name }, label) catch |err| return e.refuse(label, err);
    }

    /// File > New document: a screen with a root, in the project directory, which opens.
    fn newDocument(e: *Editor) !void {
        if (e.reload == null or e.dir.len == 0) return e.say("open a project first", .{});
        var n: u32 = 1;
        var name_buf: [64]u8 = undefined;
        var file_buf: [96]u8 = undefined;
        var text_buf: [256]u8 = undefined;
        var name: []const u8 = undefined;
        while (true) : (n += 1) {
            name = if (n == 1) "NewScreen" else try std.fmt.bufPrint(&name_buf, "NewScreen{d}", .{n});
            if (e.docIndex(name) != null) continue;
            const file = try std.fmt.bufPrint(&file_buf, "{s}.ui.zon", .{name});
            const text = try std.fmt.bufPrint(&text_buf, ".{{\n    .kind = .screen,\n    .name = \"{s}\",\n    .canvas = .{{ 1280, 720 }},\n    .root = .{{ .name = \"Root\" }},\n}}\n", .{name});
            edit.writeNew(e.io, e.dir, file, text) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return e.say("New document: cannot create {s}: {s}", .{ file, @errorName(err) }),
            };
            break;
        }
        const dir = try e.a.dupe(u8, e.dir);
        defer e.a.free(dir);
        const keep = try e.a.dupe(u8, name);
        defer e.a.free(keep);
        e.openProject(dir, keep, e.paletteArg()) catch |err| return e.say("New document: cannot open it: {s}", .{@errorName(err)});
        e.say("created {s}.ui.zon", .{keep});
    }

    /// The right button: the context menu of what is under the pointer (a tree row or a canvas node selects first).
    fn secondaryDown(e: *Editor, x: f32, y: f32) !void {
        if (!e.doc_live or e.modalOpen()) return;
        const over = (try e.controls.hitAt(x, y)) orelse return;
        if (kit.Controls.isWithin(&e.screen.runtime, over, e.ids.tree)) {
            // A press selects the row; cancelling it keeps the release from counting as a click or a rename.
            try e.controls.pointerDown(1, x, y);
            try e.controls.pointerCancel(1);
        } else if (over == e.ids.hit) {
            if (try e.docPoint(x, y)) |p| try e.select(try e.pickAt(p), false);
        } else return;
        try e.handleEvents();
        e.syncStructMenu();
        try e.controls.openContextMenu(e.menu.context, x, y);
        try e.handleEvents();
    }

    fn commit(e: *Editor, s: u32, ops: []const Op, label: []const u8) !bool {
        if (e.tlRecording()) return e.tlRecord(s, ops, label);
        return e.commitChange(s, .{ .props = ops }, label);
    }

    /// Applies `change` to the file through `zon_edit` (which re-parses the result), writes it, and reloads: a bake that
    /// rejects it takes the old text back, unless the file changed meanwhile. A structural edit leaves the selection on the
    /// node it made, or the parent of the one it removed; the undo step selects what the edit started from.
    fn commitChange(e: *Editor, s: u32, change: Change, label: []const u8) !bool {
        errdefer e.endPreview(true);
        if (!e.doc_live or e.reload == null) return error.NoDocumentFile;
        // An edit of properties starts from the end pose, never from a parked scrub's in-between one (the inspector refuses
        // its own edits while a scrub is active, so the rebuild cannot cut one short).
        if (change == .props) try e.scrubEnd();
        if (change == .props) if (e.recTarget()) |t| if (t.stale) {
            var qb: [256]u8 = undefined;
            e.say("cannot record: {s} no longer exists (an undo, a redo or a reload removed it); pick a state again or turn recording off", .{qual(&qb, t.cat, t.name)});
            return false;
        };
        const path = try e.a.dupe(u8, try e.docFile());
        defer e.a.free(path);
        const disk = try edit.readFile(e.a, e.io, path);
        defer e.a.free(disk);
        try e.checkOutside(path, disk);
        var scratch = std.heap.ArenaAllocator.init(e.a);
        defer scratch.deinit();
        const node_path = try scratch.allocator().dupe(u8, e.src.items[s].path);
        const segs = try e.segments(scratch.allocator(), s);
        var src = try zon_edit.Source.init(e.a, disk);
        defer src.deinit();
        const ref = src.findNode(segs) orelse return error.NodeNotFound;
        // The node to select once the file is reloaded (a source ordinal), and what undo selects.
        var after: ?u32 = null;
        var undo_path: []const u8 = node_path;
        switch (change) {
            .props => |ops| {
                if (e.recTarget()) |t| {
                    // Recording: the edit is the state's patch of this node and property, not the base value.
                    var kb: [512]u8 = undefined;
                    const rel = e.relPath(&kb, 0, s, true) orelse return error.InvalidName;
                    for (ops) |op| {
                        if (op.value) |v| try src.setPatch(zcat(t.cat), t.name, rel, op.prop, v) else try src.removePatch(zcat(t.cat), t.name, rel, op.prop);
                    }
                } else {
                    for (ops) |op| if (e.statePatched(s, op.prop)) return error.StatePatched;
                    for (ops) |op| {
                        if (op.value) |v| try src.setProperty(ref, op.prop, v) else try src.clearProperty(ref, op.prop);
                    }
                }
            },
            .state => |st| try e.applyStateEdit(&src, st),
            .custom => |cu| try cu.apply(cu.ctx, &src),
            .add => |a| {
                after = (try src.insertChild(ref, a.index, a.new)).ordinal;
                undo_path = node_path;
            },
            .duplicate => after = (try src.duplicateNode(ref)).ordinal,
            .delete => {
                try src.removeNode(ref);
                after = e.src.items[s].parent;
            },
            .move => |m| {
                const parent = src.findNode(try e.segments(scratch.allocator(), m.parent)) orelse return error.NodeNotFound;
                after = (try src.moveNode(ref, parent, m.index)).ordinal;
            },
            .rename => |name| {
                try src.renameNode(ref, name);
                after = s;
            },
        }
        if (std.mem.eql(u8, src.text(), disk)) {
            e.endPreview(true);
            return false;
        }
        try edit.writeAtomic(e.a, e.io, path, src.text(), &e.mtime_floor);
        try e.remember(path, src.text());
        e.releaseWritten();
        const outcome = try e.reloadNow();
        if (outcome == .failed) {
            if (e.race_hook) |hook| hook(e, path);
            // Only the text this edit wrote is taken back: a file somebody else replaced meanwhile stays as it is.
            const held = e.fileHolds(path, src.text());
            if (held == .differs) return error.ChangedOnDisk;
            // A file that cannot be read is treated like a write-back that fails: it may still hold the rejected text.
            const back: anyerror!void = if (held == .unreadable) error.Unreadable else edit.writeAtomic(e.a, e.io, path, disk, &e.mtime_floor);
            back catch |err| {
                // The rejected text may stay in the file; Undo puts the old text back (it checks the file first).
                e.logf("cannot take back the rejected edit of {s}: {s}", .{ std.fs.path.basename(path), @errorName(err) });
                try e.history.push(path, e.doc_name, node_path, undo_path, label, disk, src.text());
                e.syncEditMenu();
                return error.WriteBackFailed;
            };
            try e.remember(path, disk);
            _ = try e.reloadNow();
            return error.BakeRejected;
        }
        e.dropPreview();
        // The file now holds the edit: the selection follows the node it made.
        const result_path: []const u8 = if (after) |o| (if (o < e.src.items.len) try scratch.allocator().dupe(u8, e.src.items[o].path) else node_path) else node_path;
        try e.history.push(path, e.doc_name, result_path, undo_path, label, disk, src.text());
        e.syncEditMenu();
        if (after) |o| if (o < e.src.items.len) try e.select(o, false);
        e.say("saved {s}", .{std.fs.path.basename(path)});
        return true;
    }

    const Held = enum { holds, differs, unreadable };

    /// Whether file `path` reads as exactly `text` now.
    fn fileHolds(e: *Editor, path: []const u8, text: []const u8) Held {
        const now = edit.readFile(e.a, e.io, path) catch return .unreadable;
        defer e.a.free(now);
        return if (std.mem.eql(u8, now, text)) .holds else .differs;
    }

    fn syncEditMenu(e: *Editor) void {
        const u = e.history.undoEntry();
        e.menu.edit[0].disabled = u == null;
        e.menu.edit[0].label = if (u) |en| (std.fmt.bufPrint(&e.undo_label, "Undo {s}", .{en.label}) catch "Undo") else "Undo";
        const r = e.history.redoEntry();
        e.menu.edit[1].disabled = r == null;
        e.menu.edit[1].label = if (r) |en| (std.fmt.bufPrint(&e.redo_label, "Redo {s}", .{en.label}) catch "Redo") else "Redo";
    }

    /// Undoes the last step, or redoes the next one: the file gets the text before or after, the view reloads, the edited node
    /// is selected again.
    fn stepHistory(e: *Editor, undo: bool) !void {
        const en = (if (undo) e.history.undoEntry() else e.history.redoEntry()) orelse return;
        const a = e.a;
        const path = try a.dupe(u8, en.path);
        defer a.free(path);
        const doc = try a.dupe(u8, en.doc);
        defer a.free(doc);
        // Undo selects what the edit started from, redo what it made.
        const target = try a.dupe(u8, if (undo) en.undo_node else en.node);
        defer a.free(target);
        const label = try a.dupe(u8, en.label);
        defer a.free(label);
        const from = try a.dupe(u8, if (undo) en.after else en.before);
        defer a.free(from);
        const to = try a.dupe(u8, if (undo) en.before else en.after);
        defer a.free(to);
        const disk = try edit.readFile(a, e.io, path);
        defer a.free(disk);
        if (!std.mem.eql(u8, disk, from)) {
            const n = e.history.dropPath(path);
            e.syncEditMenu();
            try e.remember(path, disk);
            e.say("{s} changed on disk: {d} undo steps dropped", .{ std.fs.path.basename(path), n });
            return;
        }
        e.endPreview(true);
        try edit.writeAtomic(a, e.io, path, to, &e.mtime_floor);
        try e.remember(path, to);
        const outcome = try e.reloadNow();
        if (outcome == .failed) {
            const verb = if (undo) "undo" else "redo";
            if (e.race_hook) |hook| hook(e, path);
            const held = e.fileHolds(path, to);
            if (held == .differs) {
                e.say("cannot {s} {s}: the bake rejects the file, and {s} changed on disk meanwhile (left as found)", .{ verb, label, std.fs.path.basename(path) });
                return;
            }
            const back: anyerror!void = if (held == .unreadable) error.Unreadable else edit.writeAtomic(a, e.io, path, from, &e.mtime_floor);
            back catch |err| {
                // The file may hold the rejected text: the step counts as taken, so the opposite step restores the other one.
                if (undo) e.history.applied -= 1 else e.history.applied += 1;
                e.syncEditMenu();
                e.logf("cannot take back the rejected {s} of {s}: {s}", .{ verb, label, @errorName(err) });
                e.say("cannot {s} {s}: the bake rejects the file, which may still hold the rejected text ({s} puts it back)", .{ verb, label, if (undo) "redo" else "undo" });
                return;
            };
            try e.remember(path, from);
            _ = try e.reloadNow();
            e.say("cannot {s} {s}: the bake rejects the file", .{ verb, label });
            return;
        }
        if (undo) e.history.applied -= 1 else e.history.applied += 1;
        e.syncEditMenu();
        if (!std.mem.eql(u8, e.doc_name, doc)) {
            e.sel_path.clearRetainingCapacity();
            try e.sel_path.appendSlice(a, target);
            try e.openDoc(doc);
        }
        if (!try e.selectPath(target)) try e.select(null, false);
        e.say("{s} {s}", .{ if (undo) "undid" else "redid", label });
    }

    // ── values ──

    fn toValue(e: *Editor, prop: schema.Property, v: kit.props.Value) ?schema.Value {
        return switch (prop) {
            .w, .h => switch (v) {
                .float => |f| .{ .size = .{ .px = @floatCast(f) } },
                else => null,
            },
            .x, .y, .rotation, .border, .fill_amount => switch (v) {
                .float => |f| .{ .number = @floatCast(f) },
                else => null,
            },
            .alpha => switch (v) {
                .int => |i| .{ .byte = @intCast(std.math.clamp(i, 0, 255)) },
                else => null,
            },
            .view3d => switch (v) {
                .int => |i| .{ .count = @intCast(std.math.clamp(i, 0, 65535)) },
                else => null,
            },
            .visible, .clip, .mask, .mask_show_graphic, .mask_invert, .flip_x, .flip_y => switch (v) {
                .bool => |b| .{ .boolean = b },
                else => null,
            },
            .text => switch (v) {
                .string => |s| if (e.text_key) .{ .text = .{ .key = s } } else .{ .text = .{ .literal = s } },
                else => null,
            },
            .tex => switch (v) {
                .string => |s| .{ .string = s },
                else => null,
            },
            .style => switch (v) {
                .string => |s| .{ .string = s },
                .choice => |i| if (i < e.style_pick.len) .{ .string = e.style_pick[i] } else null,
                else => null,
            },
            .tint => switch (v) {
                .color => |c| .{ .string = edit.formatColor(&e.hex_buf, c) },
                .string => |s| .{ .string = s },
                else => null,
            },
            .anchor => switch (v) {
                .choice => |i| if (edit.enumAt(schema.Anchor, i)) |x| .{ .anchor = x } else null,
                else => null,
            },
            .halign => switch (v) {
                .choice => |i| if (edit.enumAt(ui.text_api.HAlign, i)) |x| .{ .halign = x } else null,
                else => null,
            },
            .valign => switch (v) {
                .choice => |i| if (edit.enumAt(schema.VAlign, i)) |x| .{ .valign = x } else null,
                else => null,
            },
            .wrap => switch (v) {
                .choice => |i| if (edit.enumAt(ui.text_api.Wrap, i)) |x| .{ .wrap = x } else null,
                else => null,
            },
            .padding, .hit_padding, .tile_offset => switch (v) {
                .vec2 => |p| .{ .pair = p },
                else => null,
            },
            else => null,
        };
    }

    /// The row's value from the text typed over it, or null when it does not read.
    fn editedValue(text: []const u8, p: *const kit.props.Prop, field: u32) ?kit.props.Value {
        switch (p.kind) {
            .string, .asset => return .{ .string = text },
            .color => return if (edit.parseHex(text)) |c| .{ .color = c } else null,
            .int, .float, .vec2 => {
                const n = std.fmt.parseFloat(f32, std.mem.trim(u8, text, " ")) catch return null;
                if (!std.math.isFinite(n)) return null;
                const clamped = std.math.clamp(n, p.min, p.max);
                return switch (p.value) {
                    .int => .{ .int = @intFromFloat(@round(clamped)) },
                    .float => .{ .float = clamped },
                    .vec2 => |old| blk: {
                        var x = old;
                        x[@min(field, 1)] = clamped;
                        break :blk .{ .vec2 = x };
                    },
                    else => null,
                };
            },
            else => return null,
        }
    }

    // ── the grid's events ──

    /// A live value (a scrub, a check, a choice): shown on the canvas only.
    /// While a scrub is active the runtime shows an in-between pose, which no row or drag may write: a number field scrubs from
    /// the value its row held when pressed, so the rows are read-only for the whole session (also a paused Play). A write that
    /// still arrives (a stale row) is refused and the rows are rebuilt from the data.
    fn scrubLocked(e: *Editor, say_it: bool) !bool {
        if (!e.scrub.active) return false;
        if (say_it) {
            e.say("{s}", .{scrub_lock_why});
            try e.rebuildProps();
        }
        return true;
    }

    fn onPropValue(e: *Editor, ev: kit.controls.Event, commit_it: bool) !void {
        if (try e.scrubLocked(commit_it)) return;
        if (ev.index >= e.binds.items.len) return;
        const bind = e.binds.items[ev.index] orelse return;
        const s = e.sel orelse return;
        if (commit_it) return e.commitProp(ev.index, ev.prop);
        const val = e.toValue(bind, ev.prop) orelse return;
        const rt_i = e.src.items[s].rt;
        if (rt_i == none) return;
        // The runtime refusing a preview (an unknown style, say) just means it is not shown.
        e.previewSet(rt_i, bind, val) catch return;
        try e.syncOverlay(false);
    }

    /// The end of an edit of row `index`: one write to the file.
    fn commitProp(e: *Editor, index: u32, v: kit.props.Value) !void {
        const s = e.sel orelse return;
        if (index >= e.binds.items.len) return;
        const bind = e.binds.items[index] orelse return;
        const val = e.toValue(bind, v) orelse return;
        var buf: [200]u8 = undefined;
        var sb: [512]u8 = undefined;
        const label = fitLabel(&buf, "Set {s} on {s}{s}", .{ e.props.items[index].name, pathLabel(e.src.items[s].path), e.recSuffix(&sb) });
        const ops = [_]Op{.{ .prop = bind, .value = val }};
        _ = e.commit(s, &ops, label) catch |err| return e.refuse(label, err);
    }

    /// The reset button of row `index`: the property is removed from the source.
    fn onReset(e: *Editor, index: u32) !void {
        if (try e.scrubLocked(true)) return;
        const s = e.sel orelse return;
        if (index >= e.binds.items.len) return;
        const bind = e.binds.items[index] orelse return;
        // While recording, Reset removes the state's patch: a property it does not patch has nothing to reset (the base and
        // an instance's overrides are reset with recording off).
        if (e.recTarget()) |t| if (!t.stale and !e.recPatched(bind)) {
            var qb: [256]u8 = undefined;
            return e.say("nothing to reset: {s} does not patch {s} (turn recording off to reset the base value)", .{ qual(&qb, t.cat, t.name), e.props.items[index].name });
        };
        var buf: [200]u8 = undefined;
        var sb: [512]u8 = undefined;
        const label = fitLabel(&buf, "Reset {s} on {s}{s}", .{ e.props.items[index].name, pathLabel(e.src.items[s].path), e.recSuffix(&sb) });
        const ops = [_]Op{.{ .prop = bind, .value = null }};
        _ = e.commit(s, &ops, label) catch |err| return e.refuse(label, err);
    }

    /// Opens the text editor over the value of row `index` (a string, a colour, one field of a number row).
    fn beginPropEdit(e: *Editor, grid: Id, index: u32, field: u32) !void {
        if (grid == e.ids.grid and try e.scrubLocked(true)) return;
        const list = if (grid == e.ids.tgrid) e.t_props.items else if (grid == e.tl.ids.grid) e.tl.props.items else e.props.items;
        if (index >= list.len or e.editing != null or e.renaming != null or e.st_renaming != null) return;
        const p = &list[index];
        const row = e.controls.propRowNode(grid, index) orelse return;
        var name_buf: [8]u8 = undefined;
        const part: []const u8 = switch (p.kind) {
            .string, .asset => "Text",
            .color => "Swatch",
            else => std.fmt.bufPrint(&name_buf, "Num{d}", .{field + 1}) catch return,
        };
        const target = e.screen.runtime.findFrom(row, part) orelse return;
        const r = (try e.screen.read(target)).rect;
        var buf: [64]u8 = undefined;
        const initial: []const u8 = switch (p.value) {
            .string => |s| s,
            .int => |v| std.fmt.bufPrint(&buf, "{d}", .{v}) catch "",
            .float => |v| std.fmt.bufPrint(&buf, "{d}", .{v}) catch "",
            .vec2 => |v| std.fmt.bufPrint(&buf, "{d}", .{v[@min(field, 1)]}) catch "",
            .color => |c| edit.formatColor(&buf, c),
            else => return,
        };
        const box = e.screen.node(e.ids.prop_edit);
        try box.set(.x, r.x);
        try box.set(.y, r.y + (r.h - 22) / 2);
        try box.set(.w, .{ .px = @max(r.w, 100) });
        try box.set(.visible, true);
        e.prop_input.setValue(initial);
        e.editing = .{ .index = index, .field = field, .grid = grid };
        _ = try e.controls.focus(e.ids.prop_edit);
        e.prop_input.setFocus(true);
        _ = e.prop_input.key(.select_all, .{});
    }

    /// Hides the value editor; its row binding goes.
    fn closePropEditor(e: *Editor) !void {
        if (e.editing == null and e.renaming == null and e.st_renaming == null) return;
        e.editing = null;
        e.renaming = null;
        e.st_renaming = null;
        try e.screen.node(e.ids.prop_edit).set(.visible, false);
        try e.controls.blur();
    }

    fn endPropEdit(e: *Editor, commit_it: bool) !void {
        const ed = e.editing orelse return;
        try e.closePropEditor();
        if (ed.grid == e.ids.tgrid) {
            if (!commit_it or ed.index >= e.t_props.items.len) return e.rebuildTGrid();
            const text = e.prop_input.value();
            const v = editedValue(text, &e.t_props.items[ed.index], ed.field) orelse {
                e.say("not a valid value: {s}", .{text});
                return e.rebuildTGrid();
            };
            return e.commitTransition(ed.index, v);
        }
        if (ed.grid == e.tl.ids.grid) {
            if (!commit_it or ed.index >= e.tl.props.items.len) return e.tlGrid();
            const text = e.prop_input.value();
            const v = editedValue(text, &e.tl.props.items[ed.index], ed.field) orelse {
                e.say("not a valid value: {s}", .{text});
                return e.tlGrid();
            };
            return e.tlGridCommit(ed.index, v);
        }
        if (!commit_it) {
            e.endPreview(true);
            return e.rebuildProps();
        }
        if (ed.index >= e.props.items.len) return;
        const text = e.prop_input.value();
        const v = editedValue(text, &e.props.items[ed.index], ed.field) orelse {
            e.say("not a valid value: {s}", .{text});
            e.endPreview(true);
            return e.rebuildProps();
        };
        try e.commitProp(ed.index, v);
    }

    /// Typing shows on the canvas as it is typed.
    fn previewEdit(e: *Editor) !void {
        const ed = e.editing orelse return;
        if (ed.grid != e.ids.grid) return;
        if (ed.index >= e.props.items.len or ed.index >= e.binds.items.len) return;
        const bind = e.binds.items[ed.index] orelse return;
        const s = e.sel orelse return;
        const v = editedValue(e.prop_input.value(), &e.props.items[ed.index], ed.field) orelse return;
        const val = e.toValue(bind, v) orelse return;
        const rt_i = e.src.items[s].rt;
        if (rt_i == none) return;
        e.previewSet(rt_i, bind, val) catch return;
        try e.syncOverlay(false);
    }

    // ── canvas drags ──

    /// What the canvas may do to the selected node: move it (a free parent, not the root), resize the axes that are px.
    fn capsOf(e: *Editor, s: u32) Caps {
        var c: Caps = .{};
        if (!e.doc_live) return c;
        const si = e.src.items[s];
        if (si.rt == none) return c;
        if (si.generated) {
            c.why = generated_why;
            return c;
        }
        const rt = &e.doc.runtime;
        const n = &rt.nodes[si.rt];
        // A stretched node is sized by its parent's edges, not by its px size.
        const stretched = n.p.anchor == .stretch;
        c.w = !stretched and n.p.size.w == .px;
        c.h = !stretched and n.p.size.h == .px;
        const parent = n.parent orelse {
            c.why = "the root fills the canvas";
            return c;
        };
        c.move = true;
        if (!n.p.ignore_layout) switch (rt.nodes[parent].p.layout) {
            .free => {},
            .row => {
                c.move = false;
                c.why = "it is placed by a row layout";
            },
            .column => {
                c.move = false;
                c.why = "it is placed by a column layout";
            },
        };
        return c;
    }

    /// The point in the canvas image (editor pixels from the stage's corner) under editor pixel (x, y).
    fn stageLocal(e: *Editor, x: f32, y: f32) ![2]f32 {
        const p = ui.layout.deviceToCanvas(&e.screen.runtime, .{ x, y });
        const stage = (try e.screen.read(e.ids.stage)).rect;
        return .{ p[0] - stage.x, p[1] - stage.y };
    }

    fn grabAt(e: *Editor, x: f32, y: f32) !?Grab {
        if (!e.sel_box.shown) return null;
        const l = try e.stageLocal(x, y);
        const r = e.sel_box.rect;
        for (handle_dirs, 0..) |d, i| {
            if (!e.handle_on[i]) continue;
            const cx = r[0] + @as(f32, @floatFromInt(d[0] + 1)) * r[2] / 2;
            const cy = r[1] + @as(f32, @floatFromInt(d[1] + 1)) * r[3] / 2;
            if (@abs(l[0] - cx) <= handle_reach and @abs(l[1] - cy) <= handle_reach) return .{ .resize = true, .dir = d };
        }
        if (l[0] >= r[0] and l[0] <= r[0] + r[2] and l[1] >= r[1] and l[1] <= r[1] + r[3]) return .{ .resize = false };
        return null;
    }

    fn cursorFor(e: *Editor, g: Grab) CursorKind {
        if (!g.resize) return if (e.caps.move) .move else .arrow;
        if (g.dir[1] == 0) return .resize_ew;
        if (g.dir[0] == 0) return .resize_ns;
        return .move;
    }

    fn modalOpen(e: *Editor) bool {
        return e.controls.isMenuOpen() or e.controls.isPopupOpen(e.ids.open_pop) or e.controls.isPopupOpen(e.ids.drop_pop) or e.controls.isPopupOpen(e.ids.pick_pop) or e.controls.isPopupOpen(e.ids.ease_pop) or e.controls.isPopupOpen(e.pn.pop) or
            e.controls.isPopupOpen(e.tl.ids.ease_pop) or e.controls.isPopupOpen(e.tl.ids.clip_pop) or e.controls.isPopupOpen(e.tl.ids.speed_pop);
    }

    /// A press on the selection's body or a handle starts a drag (and is the drag's, not a click's); false for any other press.
    fn dragStart(e: *Editor, x: f32, y: f32) !bool {
        const s = e.sel orelse return false;
        if (e.drag != null or !e.doc_live or e.editing != null or e.modalOpen()) return false;
        const over = (try e.screen.hitTest(x, y, null)) orelse return false;
        if (over != e.ids.hit) return false;
        const rt_i = e.src.items[s].rt;
        if (rt_i == none) return false;
        // A parked scrub shows an in-between pose: a press on the stage with a selection ends it first, so the handle or body
        // hit is judged on the final rectangle and the drag starts from the end of the transition.
        if (e.scrub.active and e.sel_box.shown) {
            try e.scrubEnd();
            try e.syncOverlay(false);
        }
        const g = (try e.grabAt(x, y)) orelse return false;
        // With Rec off a resize writes the authored size, so it starts from it, not from the size a clip poses: the clip lets
        // go of the node while it is read, as in `rebuildProps`.
        const np = if (g.resize and e.tl.handle != null and !e.tlRecording()) np: {
            _ = e.doc.stop(e.tl.handle.?, true);
            e.tl.handle = null;
            defer e.tlEngage() catch |err| e.say("cannot preview clip {s}: {s}", .{ e.tl.clip_name.items, @errorName(err) });
            break :np e.doc.runtime.nodes[rt_i].p;
        } else e.doc.runtime.nodes[rt_i].p;
        const w0: f32 = switch (np.size.w) {
            .px => |v| v,
            else => 0,
        };
        const h0: f32 = switch (np.size.h) {
            .px => |v| v,
            else => 0,
        };
        const orig: [4]f32 = .{ np.offset[0], np.offset[1], w0, h0 };
        e.drag = .{
            .grab = g,
            .start = ui.layout.deviceToCanvas(&e.screen.runtime, .{ x, y }),
            .src = s,
            .rt = rt_i,
            .orig = orig,
            .cur = orig,
            .pivot = np.pivot,
            .blocked = false,
        };
        const d = &e.drag.?;
        if (!g.resize and !e.caps.move) {
            d.blocked = true;
            d.why = e.caps.why;
        } else if (e.recTarget()) |t| if (t.stale) {
            d.blocked = true;
            d.why = "the state being recorded no longer exists (pick a state again)";
        };
        if (!d.blocked and e.dragPatched(s, g)) {
            d.blocked = true;
            d.why = "its active state patches it";
        }
        e.cursor_kind = e.cursorFor(g);
        return true;
    }

    /// Whether the active state of the node patches a property this grab would write. While recording, the recorded
    /// category's own patches are the drag's to write; those of any other category still win over it.
    fn dragPatched(e: *Editor, s: u32, g: Grab) bool {
        const skip: ?[]const u8 = if (e.recTarget()) |t| t.cat else null;
        // A patched pivot or anchor moves the box the drag measures from.
        if (e.statePatchedExcept(s, .pivot, skip) or e.statePatchedExcept(s, .anchor, skip)) return true;
        if (!g.resize) return e.statePatchedExcept(s, .x, skip) or e.statePatchedExcept(s, .y, skip);
        const free = e.caps.move;
        if (g.dir[0] != 0 and (e.statePatchedExcept(s, .w, skip) or (free and e.statePatchedExcept(s, .x, skip)))) return true;
        if (g.dir[1] != 0 and (e.statePatchedExcept(s, .h, skip) or (free and e.statePatchedExcept(s, .y, skip)))) return true;
        return false;
    }

    fn dragMove(e: *Editor, x: f32, y: f32) !void {
        const d = &e.drag.?;
        const p = ui.layout.deviceToCanvas(&e.screen.runtime, .{ x, y });
        const ex = p[0] - d.start[0];
        const ey = p[1] - d.start[1];
        if (!d.moved) {
            if (@abs(ex) < drag_slop and @abs(ey) < drag_slop) return;
            d.moved = true;
            if (d.blocked) {
                e.say("cannot {s} {s}: {s}", .{ if (d.grab.resize) "resize" else "move", pathLabel(e.src.items[d.src].path), d.why });
                return;
            }
        }
        if (d.blocked) return;
        // Editor pixels to document pixels (the zoom), then to canvas pixels (the document's scale), whole pixels.
        const k = 1 / (e.zoom * e.doc.runtime.scale);
        const dx = @round(ex * k);
        const dy = @round(ey * k);
        var cur = d.orig;
        if (!d.grab.resize) {
            cur[0] += dx;
            cur[1] += dy;
        } else {
            const dir = d.grab.dir;
            if (dir[0] > 0) {
                cur[2] = @max(1, d.orig[2] + dx);
                cur[0] = d.orig[0] + d.pivot[0] * (cur[2] - d.orig[2]);
            } else if (dir[0] < 0) {
                cur[2] = @max(1, d.orig[2] - dx);
                cur[0] = d.orig[0] + (1 - d.pivot[0]) * (d.orig[2] - cur[2]);
            }
            if (dir[1] > 0) {
                cur[3] = @max(1, d.orig[3] + dy);
                cur[1] = d.orig[1] + d.pivot[1] * (cur[3] - d.orig[3]);
            } else if (dir[1] < 0) {
                cur[3] = @max(1, d.orig[3] - dy);
                cur[1] = d.orig[1] + (1 - d.pivot[1]) * (d.orig[3] - cur[3]);
            }
            // Only the axes being resized are rounded: the other keeps its authored value.
            if (dir[0] != 0) cur[0] = @round(cur[0]);
            if (dir[1] != 0) cur[1] = @round(cur[1]);
            // A node a row or column places keeps its offsets.
            if (!e.caps.move) {
                cur[0] = d.orig[0];
                cur[1] = d.orig[1];
            }
        }
        d.cur = cur;
        if (!d.grab.resize or e.caps.move) {
            try e.previewSet(d.rt, .x, .{ .number = cur[0] });
            try e.previewSet(d.rt, .y, .{ .number = cur[1] });
        }
        if (d.grab.dir[0] != 0) try e.previewSet(d.rt, .w, .{ .size = .{ .px = cur[2] } });
        if (d.grab.dir[1] != 0) try e.previewSet(d.rt, .h, .{ .size = .{ .px = cur[3] } });
        try e.syncOverlay(false);
    }

    fn dragUp(e: *Editor, x: f32, y: f32) !void {
        const d = e.drag.?;
        e.drag = null;
        e.cursor_kind = .arrow;
        if (!d.moved or d.blocked) {
            e.endPreview(true);
            try e.syncOverlay(true);
            // A press that did not drag is a click: it selects what is under it.
            if (!d.moved) if (try e.docPoint(x, y)) |p| try e.select(try e.pickAt(p), false);
            return;
        }
        var ops: [4]Op = undefined;
        var n: usize = 0;
        if (d.cur[0] != d.orig[0]) {
            ops[n] = .{ .prop = .x, .value = .{ .number = d.cur[0] } };
            n += 1;
        }
        if (d.cur[1] != d.orig[1]) {
            ops[n] = .{ .prop = .y, .value = .{ .number = d.cur[1] } };
            n += 1;
        }
        if (d.cur[2] != d.orig[2]) {
            ops[n] = .{ .prop = .w, .value = .{ .size = .{ .px = d.cur[2] } } };
            n += 1;
        }
        if (d.cur[3] != d.orig[3]) {
            ops[n] = .{ .prop = .h, .value = .{ .size = .{ .px = d.cur[3] } } };
            n += 1;
        }
        if (n == 0) {
            e.endPreview(true);
            return e.syncOverlay(true);
        }
        var buf: [200]u8 = undefined;
        var sb: [512]u8 = undefined;
        const label = fitLabel(&buf, "{s} {s}{s}", .{ if (d.grab.resize) "Resize" else "Move", pathLabel(e.src.items[d.src].path), e.recSuffix(&sb) });
        _ = e.commit(d.src, ops[0..n], label) catch |err| return e.refuse(label, err);
    }

    /// Escape (or a cancelled pointer) ends a drag with the node as it was.
    fn dragCancel(e: *Editor) !void {
        if (e.drag == null) return;
        e.drag = null;
        e.cursor_kind = .arrow;
        e.endPreview(true);
        try e.syncOverlay(true);
        e.say("drag cancelled", .{});
    }

    /// The handles of the selection box: where they are, and which the node's axes allow.
    fn placeHandles(e: *Editor, force: bool) !void {
        const c: Caps = if (e.sel_box.shown and e.sel != null) e.capsOf(e.sel.?) else .{};
        e.caps = c;
        const r = e.sel_box.rect;
        var want: [8]bool = undefined;
        for (handle_dirs, 0..) |d, i| want[i] = e.sel_box.shown and handleEnabled(c, d);
        if (!force and std.mem.eql(f32, &r, &e.handle_rect) and std.mem.eql(bool, &want, &e.handle_on)) return;
        e.handle_rect = r;
        e.handle_on = want;
        for (handle_dirs, 0..) |d, i| {
            const node = e.screen.node(e.handles[i]);
            if (want[i]) {
                try node.set(.x, @round(r[0] + @as(f32, @floatFromInt(d[0] + 1)) * r[2] / 2) - 4);
                try node.set(.y, @round(r[1] + @as(f32, @floatFromInt(d[1] + 1)) * r[3] / 2) - 4);
            }
            try node.set(.visible, want[i]);
        }
    }

    // ── agent commands: the document's file as text ──

    fn takeSnapshot(e: *Editor) !void {
        const path = try e.a.dupe(u8, try e.docFile());
        defer e.a.free(path);
        const text = try edit.readFile(e.a, e.io, path);
        if (e.snapshot) |old| e.a.free(old);
        e.snapshot = text;
    }

    fn expectSnapshot(e: *Editor) !void {
        const want = e.snapshot orelse return error.NoSnapshot;
        const path = try e.a.dupe(u8, try e.docFile());
        defer e.a.free(path);
        const text = try edit.readFile(e.a, e.io, path);
        defer e.a.free(text);
        if (!std.mem.eql(u8, text, want)) return error.FileDiffers;
    }

    // ── assets: textures, palette, styles, loc, language preview (U6c) ───────────────────────

    /// Loads the project's assets (after a project opened) and the language preview with them. A failure is logged and leaves the
    /// pickers without that asset.
    fn loadAssets(e: *Editor) void {
        e.dropAssets();
        e.loadAssetsInner() catch |err| e.logf("assets: {s}", .{@errorName(err)});
        e.syncLangMenu();
    }

    fn loadAssetsInner(e: *Editor) !void {
        var tmp = std.heap.ArenaAllocator.init(e.a);
        defer tmp.deinit();
        const t = tmp.allocator();
        const model = e.reload.?.project().model;
        var used_tex: std.ArrayList([]const u8) = .empty;
        for (model.textures) |tex| try used_tex.append(t, tex.path);
        var names = try ui.fonts.collectStyleNames(e.a, model);
        defer names.deinit(e.a);
        var loaded = try ea.load(e.a, e.io, .{
            .project = e.dir,
            .palette = e.palette,
            .font_map = e.font_opt,
            .loc = e.loc_opt,
            .used_textures = used_tex.items,
            .used_styles = names.keys(),
        });
        errdefer loaded.deinit();
        for (loaded.notes) |n| e.logf("{s}", .{n});
        // A style of the font map is pickable: the engine must know it, or the bake rejects the pick.
        for (loaded.styles) |name| _ = try e.addStyleNamed(name);
        // Everything that can fail comes before `e.assets` takes the value: the errdefer above is then the only owner. The
        // catalog's slice lives in the assets' arena, so the pointer the bridge keeps survives the move.
        var bridge: ?Bridge = null;
        if (loaded.loc) |*l| bridge = try Bridge.init(e.a, &l.locales[0].catalog, l.locales[0].code, false, .{});
        e.assets = loaded;
        e.bridge = bridge;
        e.lang = 0;
        const a = &e.assets.?;
        e.logf("assets: {d} textures, {d} palette colors, {d} text styles{s}", .{ a.textures.len, a.palette.len, a.styles.len, if (a.loc != null) ", a loc catalog" else "" });
    }

    /// Frees the assets and the bridge; the open document is detached first (a bridge outlives no screen it localizes).
    fn dropAssets(e: *Editor) void {
        e.detachDoc();
        if (e.bridge) |*b| b.deinit();
        e.bridge = null;
        if (e.assets) |*a| a.deinit();
        e.assets = null;
        e.lang = 0;
        e.missing_len = 0;
        e.syncLangMenu();
    }

    fn detachDoc(e: *Editor) void {
        if (e.bridge) |*b| if (e.doc_live) b.detach(&e.doc);
    }

    /// Localizes the open document with the previewed language (not in "keys" mode).
    fn attachDoc(e: *Editor) !void {
        const b = &(e.bridge orelse return);
        const loc = e.locOf() orelse return;
        if (e.doc_live and e.lang < loc.locales.len) try b.attach(&e.doc);
    }

    /// View > Language: one item per locale of the catalog, then "Keys (no catalog)". The menu holds `max_langs` items: when a
    /// catalog has more, the translations past the room are left out (the console says so) and the preview locales stay listed.
    fn syncLangMenu(e: *Editor) void {
        const m = &e.menu;
        const sub = &m.view[m.view.len - 1];
        const l = e.locOf() orelse {
            sub.sub = m.lang[0..0];
            sub.disabled = true;
            return;
        };
        const ar = e.assets.?.arena.allocator();
        var previews: usize = 0;
        for (l.locales) |x| previews += @intFromBool(x.kind == .pseudo or x.kind == .length);
        const room = max_langs - 1 - previews;
        var n: usize = 0;
        var left_out: usize = 0;
        for (l.locales, 0..) |x, i| {
            const preview = x.kind == .pseudo or x.kind == .length;
            if (!preview and n >= room) {
                left_out += 1;
                continue;
            }
            const label = switch (x.kind) {
                .source => std.fmt.allocPrint(ar, "Source: {s}", .{x.code}) catch x.code,
                .translation => std.fmt.allocPrint(ar, "{s} ({s})", .{ x.name, x.code }) catch x.code,
                .pseudo => "Pseudo-localization",
                .length => "+35% length",
            };
            m.lang[n] = .{ .kind = .radio, .id = lang_base + @as(u32, @intCast(i)), .label = label };
            n += 1;
        }
        m.lang[n] = .{ .kind = .radio, .id = lang_keys, .label = "Keys (no catalog)" };
        n += 1;
        sub.sub = m.lang[0..n];
        sub.disabled = false;
        if (left_out != 0) e.logf("loc: the Language menu lists {d} of {d} locales ({d} translations left out; --shot-lang still reaches them)", .{ l.locales.len - left_out, l.locales.len, left_out });
        e.markLang();
    }

    fn markLang(e: *Editor) void {
        const sub = e.menu.view[e.menu.view.len - 1].sub;
        const keys = if (e.locOf()) |l| e.lang == l.locales.len else false;
        for (sub) |*it| it.checked = if (it.id == lang_keys) keys else (it.id - lang_base == e.lang and !keys);
    }

    /// A Language menu item: a locale, or the keys.
    fn onLangItem(e: *Editor, id: u32) !void {
        const loc = e.locOf() orelse return;
        if (id == lang_keys) return e.setLanguage(@intCast(loc.locales.len));
        if (id >= lang_base and id - lang_base < loc.locales.len) try e.setLanguage(id - lang_base);
    }

    /// Switches the language the canvas shows. Editor-only: nothing is written to a file.
    fn setLanguage(e: *Editor, i: u32) !void {
        const loc = e.locOf() orelse return e.say("no loc catalog: pass --loc DIR or add loc/ to the project", .{});
        const b = &(e.bridge orelse return);
        if (i > loc.locales.len) return;
        if (i == loc.locales.len) {
            e.detachDoc();
        } else {
            const l = &loc.locales[i];
            try b.switchTo(&l.catalog, l.code, false);
            if (e.doc_live) try b.attach(&e.doc);
        }
        e.lang = i;
        e.markLang();
        if (i == loc.locales.len) return e.say("language: keys (no catalog)", .{});
        e.say("language: {s}", .{loc.locales[i].code});
    }

    /// `--shot-lang`: a locale code, or pseudo, length or keys.
    fn shotLanguage(e: *Editor, name: []const u8) !void {
        const loc = e.locOf() orelse return std.debug.print("ui-editor: --shot-lang: no loc catalog\n", .{});
        if (std.mem.eql(u8, name, "keys")) return e.setLanguage(@intCast(loc.locales.len));
        for (loc.locales, 0..) |l, i| {
            const kind_name = @tagName(l.kind);
            if (std.mem.eql(u8, l.code, name) or (l.kind != .translation and l.kind != .source and std.mem.eql(u8, kind_name, name))) return e.setLanguage(@intCast(i));
        }
        std.debug.print("ui-editor: --shot-lang {s}: no such language\n", .{name});
    }

    /// The loc catalog of the project, if it has one.
    fn locOf(e: *Editor) ?*ea.Loc {
        const a = &(e.assets orelse return null);
        return if (a.loc) |*l| l else null;
    }

    fn hasPalette(e: *Editor) bool {
        return if (e.assets) |a| a.palette.len != 0 else false;
    }

    fn hasLoc(e: *Editor) bool {
        return if (e.assets) |a| a.loc != null else false;
    }

    /// The text keys of the open document that the catalog lacks, said once per change.
    fn scanKeys(e: *Editor) void {
        const loc = e.locOf() orelse return;
        const model = e.doc.runtime.model;
        var buf: [240]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var count: u32 = 0;
        for (e.src.items) |it| {
            const t = model.nodes[it.rec].local.text orelse continue;
            const name = switch (t.str) {
                .key => |k| k,
                .rich_key => |r| r.key,
                else => continue,
            };
            if (loc.has(name)) continue;
            count += 1;
            if (count <= 4) w.print("{s}{s}", .{ if (count == 1) "" else ", ", name }) catch {};
        }
        const line = w.buffered();
        if (count == 0) {
            e.missing_len = 0;
            return;
        }
        var out: [260]u8 = undefined;
        const text = std.fmt.bufPrint(&out, "{d} text key(s) not in the loc catalog: {s}{s}", .{ count, line, if (count > 4) ", ..." else "" }) catch return;
        if (std.mem.eql(u8, text, e.missing_note[0..e.missing_len])) return;
        const n = @min(text.len, e.missing_note.len);
        @memcpy(e.missing_note[0..n], text[0..n]);
        e.missing_len = n;
        e.logf("{s}", .{text});
    }

    // ── the asset picker ──

    fn setPreviewPath(e: *Editor, path: ?[]const u8) !void {
        if (e.prev_path) |old| {
            if (path) |p| if (std.mem.eql(u8, old, p)) return;
            e.a.free(old);
            e.prev_path = null;
        } else if (path == null) return;
        if (path) |p| e.prev_path = try e.a.dupe(u8, p);
        e.prev_gen +%= 1;
    }

    fn onPickRequest(e: *Editor, index: u32) !void {
        const s = e.sel orelse return;
        if (index >= e.binds.items.len) return;
        const bind = e.binds.items[index] orelse return;
        const kind: PickKind = switch (bind) {
            .tex => .texture,
            .tint => .palette,
            .text => .key,
            else => return,
        };
        try e.openAssetPop(kind, s);
    }

    fn openAssetPop(e: *Editor, kind: PickKind, s: u32) !void {
        if (try e.scrubLocked(true)) return;
        if (!e.doc_live or s >= e.src.items.len) return;
        if (e.src.items[s].generated) return e.refuse("Pick", error.Generated);
        const assets = &(e.assets orelse return e.say("no assets loaded", .{}));
        switch (kind) {
            .texture => if (assets.textures.len == 0) return e.say("the project has no textures (.png files)", .{}),
            .palette => if (assets.palette.len == 0) return e.say("no palette: pass --palette FILE.json or add palette.json to the project", .{}),
            .key => if (assets.loc == null) return e.say("no loc catalog: pass --loc DIR or add loc/ to the project", .{}),
        }
        const rt_i = e.src.items[s].rt;
        const np: schema.Node = if (rt_i != none) e.doc.runtime.nodes[rt_i].p else e.doc.runtime.model.nodes[e.src.items[s].rec].local;
        const tinted = np.sprite != null or np.nine != null or np.text != null;
        switch (kind) {
            .texture => if (np.sprite == null and np.nine == null) return e.say("{s} has no sprite or nine-slice to pick a texture for", .{pathLabel(e.src.items[s].path)}),
            .palette => if (!tinted) return e.say("{s} has nothing to tint", .{pathLabel(e.src.items[s].path)}),
            .key => if (np.text == null) return e.say("{s} has no text to pick a key for", .{pathLabel(e.src.items[s].path)}),
        }
        const ap = &e.ap;
        ap.kind = kind;
        ap.node = s;
        ap.nine = kind == .texture and np.nine != null;
        const title: []const u8 = switch (kind) {
            .texture => "Pick a texture",
            .palette => "Pick a palette color",
            .key => "Pick a loc key",
        };
        try e.ap_title.put(e, title);
        e.ap_input.setValue("");
        try e.screen.node(e.pn.border_label).set(.visible, ap.nine);
        try e.screen.node(e.pn.border).set(.visible, ap.nine);
        if (ap.nine) {
            var b: [32]u8 = undefined;
            e.border_input.setValue(std.fmt.bufPrint(&b, "{d}", .{np.nine.?.border}) catch "");
        }
        // The value the row holds now is highlighted.
        var current: ?[]const u8 = null;
        var scratch = std.heap.ArenaAllocator.init(e.a);
        defer scratch.deinit();
        switch (kind) {
            .texture => current = if (np.sprite) |sp| sp.tex else if (np.nine) |nn| nn.tex else null,
            .palette => current = e.authoredOf(scratch.allocator(), s, .tint),
            .key => if (np.text) |t| switch (t.str) {
                .key => |k| current = k,
                else => {},
            },
        }
        try e.filterAssets(current);
        const w = e.screen.view.reference[0];
        try e.controls.openPopup(e.pn.pop, .{ .at = .{ @max(8, (w - 460) / 2), 60 }, .focus = e.pn.search });
    }

    /// Fills the list with the assets that match the search field; `current` (an asset's name or path) is highlighted, else the first.
    fn filterAssets(e: *Editor, current: ?[]const u8) !void {
        const assets = &(e.assets orelse return);
        const ap = &e.ap;
        _ = e.ap_arena.reset(.retain_capacity);
        const ar = e.ap_arena.allocator();
        ap.labels.clearRetainingCapacity();
        ap.rows.clearRetainingCapacity();
        const q = e.ap_input.value();
        var want: ?u32 = null;
        switch (ap.kind) {
            .texture => for (assets.textures, 0..) |t, i| if (ea.matches(t.path, q)) {
                if (current) |c| if (std.mem.eql(u8, c, t.path)) {
                    want = @intCast(ap.rows.items.len);
                };
                try ap.labels.append(e.a, t.path);
                try ap.rows.append(e.a, @intCast(i));
            },
            .palette => for (assets.palette, 0..) |p, i| {
                const label = try std.fmt.allocPrint(ar, "{s}  #{X:0>2}{X:0>2}{X:0>2}", .{ p.name, p.rgba[0], p.rgba[1], p.rgba[2] });
                if (!ea.matches(label, q)) continue;
                if (current) |c| if (std.mem.eql(u8, c, p.name)) {
                    want = @intCast(ap.rows.items.len);
                };
                try ap.labels.append(e.a, label);
                try ap.rows.append(e.a, @intCast(i));
            },
            .key => {
                const loc = assets.loc orelse return;
                for (loc.rows, 0..) |row, i| if (ea.matches(row, q)) {
                    if (current) |c| if (std.mem.eql(u8, c, loc.locales[0].catalog.name(@intCast(i)))) {
                        want = @intCast(ap.rows.items.len);
                    };
                    try ap.labels.append(e.a, row);
                    try ap.rows.append(e.a, @intCast(i));
                };
            },
        }
        try e.controls.setItems(e.pn.list, ap.labels.items);
        if (ap.labels.items.len == 0) return e.refreshPreview(null);
        const pick = want orelse 0;
        try e.controls.select(e.pn.list, pick);
        try e.controls.scrollToIndex(e.pn.list, pick);
        try e.refreshPreview(pick);
    }

    const prev_box: [2]f32 = .{ 186, 150 };

    /// What the preview shows for the highlighted row. Only the picker's own nodes change: nothing reaches the document.
    fn refreshPreview(e: *Editor, row: ?u32) !void {
        const ap = &e.ap;
        const pn = e.pn;
        try e.screen.node(pn.thumb).set(.visible, false);
        try e.screen.node(pn.chip).set(.visible, false);
        for (pn.lines) |l| try e.screen.node(l).set(.visible, false);
        const assets = &(e.assets orelse return);
        const i = row orelse {
            try e.setPreviewPath(null);
            return e.ap_info.put(e, "no match");
        };
        if (i >= ap.rows.items.len) return;
        const which = ap.rows.items[i];
        var buf: [320]u8 = undefined;
        switch (ap.kind) {
            .texture => {
                const t = assets.textures[which];
                try e.setPreviewPath(t.path);
                ap.tex_wh = .{ t.w, t.h };
                const fw: f32 = @floatFromInt(t.w);
                const fh: f32 = @floatFromInt(t.h);
                const k = @min(4, @min((prev_box[0] - 16) / fw, (prev_box[1] - 16) / fh));
                const tw = @max(1, @round(fw * k));
                const th = @max(1, @round(fh * k));
                ap.thumb = .{ @round((prev_box[0] - tw) / 2), @round((prev_box[1] - th) / 2), tw, th };
                const node = e.screen.node(pn.thumb);
                try node.set(.x, ap.thumb[0]);
                try node.set(.y, ap.thumb[1]);
                try node.set(.w, .{ .px = tw });
                try node.set(.h, .{ .px = th });
                try node.set(.visible, true);
                try e.placeLines();
                try e.ap_info.put(e, std.fmt.bufPrint(&buf, "{s}\n{d} x {d} px", .{ t.path, t.w, t.h }) catch t.path);
            },
            .palette => {
                const p = assets.palette[which];
                try e.setPreviewPath(null);
                const hex = edit.formatColor(&e.chip_hex, p.rgba);
                try e.screen.node(pn.chip).set(.tint, hex);
                try e.screen.node(pn.chip).set(.visible, true);
                try e.ap_info.put(e, std.fmt.bufPrint(&buf, "{s}\n{s}", .{ p.name, hex }) catch p.name);
            },
            .key => {
                try e.setPreviewPath(null);
                const loc = assets.loc.?;
                const cat = &loc.locales[0].catalog;
                const id: u32 = @intCast(which);
                try e.ap_info.put(e, std.fmt.bufPrint(&buf, "{s}\n{s}", .{ cat.name(id), cat.plain(id) }) catch cat.name(id));
            },
        }
    }

    /// The nine-slice lines over the thumb: the border (the Border field's value, live) from each edge.
    fn placeLines(e: *Editor) !void {
        const ap = &e.ap;
        const lines = e.pn.lines;
        const show = ap.kind == .texture and ap.nine and ap.tex_wh[0] != 0;
        for (lines) |l| try e.screen.node(l).set(.visible, show);
        if (!show) return;
        const raw = std.fmt.parseFloat(f32, std.mem.trim(u8, e.border_input.value(), " ")) catch 0;
        const fw: f32 = @floatFromInt(ap.tex_wh[0]);
        const fh: f32 = @floatFromInt(ap.tex_wh[1]);
        const b = if (std.math.isFinite(raw)) std.math.clamp(raw, 0, @min(fw, fh) / 2) else 0;
        const k = ap.thumb[2] / fw;
        const d = @round(b * k);
        const x0 = ap.thumb[0];
        const y0 = ap.thumb[1];
        const w = ap.thumb[2];
        const h = ap.thumb[3];
        const rects = [4][4]f32{
            .{ x0 + d, y0, 1, h },
            .{ x0 + w - d - 1, y0, 1, h },
            .{ x0, y0 + d, w, 1 },
            .{ x0, y0 + h - d - 1, w, 1 },
        };
        for (lines, rects) |l, r| {
            const node = e.screen.node(l);
            try node.set(.x, r[0]);
            try node.set(.y, r[1]);
            try node.set(.w, .{ .px = r[2] });
            try node.set(.h, .{ .px = r[3] });
        }
    }

    fn closeAssetPop(e: *Editor) !void {
        if (e.controls.isPopupOpen(e.pn.pop)) try e.controls.closePopup(e.pn.pop);
    }

    /// Moves the highlighted row from the search field (the list does not have the focus there).
    fn apMove(e: *Editor, k: kit.Key) !void {
        const n: u32 = @intCast(e.ap.rows.items.len);
        if (n == 0) return;
        const cur = e.controls.selectedIndex(e.pn.list) orelse 0;
        const next: u32 = switch (k) {
            .up => cur -| 1,
            .down => @min(n - 1, cur + 1),
            .page_up => cur -| 8,
            .page_down => @min(n - 1, cur + 8),
            else => return,
        };
        if (next == cur) return;
        try e.controls.select(e.pn.list, next);
        try e.controls.scrollToIndex(e.pn.list, next);
    }

    /// The open document's file, read and parsed (one read for everything an action needs from the authored text).
    const DocSrc = struct {
        a: Allocator,
        text: []u8,
        src: zon_edit.Source,

        fn deinit(d: *DocSrc) void {
            d.src.deinit();
            d.a.free(d.text);
        }
    };

    fn readDocSrc(e: *Editor) ?DocSrc {
        const path = e.a.dupe(u8, e.docFile() catch return null) catch return null;
        defer e.a.free(path);
        const text = edit.readFile(e.a, e.io, path) catch return null;
        const src = zon_edit.Source.init(e.a, text) catch {
            e.a.free(text);
            return null;
        };
        return .{ .a = e.a, .text = text, .src = src };
    }

    /// The text a string property of source node `s` is authored as (a palette name, not its colour), from `d`. Null when not found.
    fn authoredIn(e: *Editor, d: *DocSrc, a: Allocator, s: u32, prop: schema.Property) ?[]const u8 {
        const segs = e.segments(a, s) catch return null;
        const ref = d.src.findNode(segs) orelse return null;
        const owned = (d.src.authoredString(ref, prop) catch return null) orelse return null;
        defer e.a.free(owned);
        return a.dupe(u8, owned) catch null;
    }

    fn authoredOf(e: *Editor, a: Allocator, s: u32, prop: schema.Property) ?[]const u8 {
        var d = e.readDocSrc() orelse return null;
        defer d.deinit();
        return e.authoredIn(&d, a, s, prop);
    }

    /// The row `row` of the picker was chosen (a click, or Enter): the one write of the picker.
    fn chooseAsset(e: *Editor, row: u32) !void {
        if (row >= e.ap.rows.items.len) return;
        const s = e.ap.node;
        const which = e.ap.rows.items[row];
        const kind = e.ap.kind;
        const assets = &(e.assets orelse return);
        try e.closeAssetPop();
        if (!e.doc_live or s >= e.src.items.len) return;
        var scratch = std.heap.ArenaAllocator.init(e.a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var buf: [200]u8 = undefined;
        var sb: [512]u8 = undefined;
        const what: []const u8 = switch (kind) {
            .texture => "Texture",
            .palette => "Tint",
            .key => "Text key",
        };
        const label = fitLabel(&buf, "Set {s} on {s}{s}", .{ what, pathLabel(e.src.items[s].path), e.recSuffix(&sb) });
        const value: schema.Value = switch (kind) {
            .texture => blk: {
                const root = e.docAssetRoot(sa);
                const rel = (try ea.relativeTo(sa, root, assets.textures[which].path)) orelse
                    return e.say("cannot write {s} from the asset root {s}", .{ assets.textures[which].path, root });
                break :blk .{ .string = rel };
            },
            .palette => .{ .string = assets.palette[which].name },
            .key => .{ .text = .{ .key = assets.loc.?.locales[0].catalog.name(@intCast(which)) } },
        };
        const prop: schema.Property = switch (kind) {
            .texture => .tex,
            .palette => .tint,
            .key => .text,
        };
        const ops = [_]Op{.{ .prop = prop, .value = value }};
        _ = e.commit(s, &ops, label) catch |err| return e.refuse(label, err);
    }

    /// The document's `.asset_root` (the directory its texture paths are written from), project-relative; `.` when it has none.
    fn docAssetRoot(e: *Editor, a: Allocator) []const u8 {
        var d = e.readDocSrc() orelse return ".";
        defer d.deinit();
        const owned = (d.src.assetRoot() catch return ".") orelse return ".";
        defer e.a.free(owned);
        return a.dupe(u8, owned) catch ".";
    }

    /// Enter in the picker's Border field: the nine-slice border is written.
    fn commitBorder(e: *Editor) !void {
        const s = e.ap.node;
        if (!e.ap.nine or s >= e.src.items.len) return;
        const text = std.mem.trim(u8, e.border_input.value(), " ");
        const v = std.fmt.parseFloat(f32, text) catch return e.say("not a valid border: {s}", .{text});
        if (!std.math.isFinite(v) or v < 0 or v > 1000) return e.say("not a valid border: {s}", .{text});
        var buf: [200]u8 = undefined;
        var sb: [512]u8 = undefined;
        const label = fitLabel(&buf, "Set Border on {s}{s}", .{ pathLabel(e.src.items[s].path), e.recSuffix(&sb) });
        const ops = [_]Op{.{ .prop = .border, .value = .{ .number = v } }};
        _ = e.commit(s, &ops, label) catch |err| return e.refuse(label, err);
    }

    // ── events ───────────────────────────────────────────────────────────────────────────────

    fn runCmd(e: *Editor, c: Cmd) !void {
        switch (c) {
            .open => try e.openPopup(),
            .reload => {
                const dir = try e.a.dupe(u8, e.dir);
                defer e.a.free(dir);
                e.openProject(dir, null, e.paletteArg()) catch |err| e.logf("reload failed: {s}", .{@errorName(err)});
            },
            .quit => e.quit = true,
            .zoom_in => try e.zoomStep(1),
            .zoom_out => try e.zoomStep(-1),
            .zoom_100 => try e.setZoom(1),
            .zoom_fit => try e.zoomFit(),
            .preset_doc => try e.setPreset(.document),
            .preset_720 => try e.setPreset(.p1280x720),
            .preset_1080 => try e.setPreset(.p1920x1080),
            .preset_portrait => try e.setPreset(.phone_portrait),
            .preset_landscape => try e.setPreset(.phone_landscape),
            .undo => try e.stepHistory(true),
            .redo => try e.stepHistory(false),
            .new_doc => try e.newDocument(),
            .add_container => try e.addChild(.container),
            .add_sprite => try e.addChild(.sprite),
            .add_nine => try e.addChild(.nine),
            .add_text => try e.addChild(.text),
            .add_instance => try e.openPicker(),
            .duplicate => try e.duplicateSelected(),
            .rename => if (e.sel) |s| try e.beginRename(s),
            .delete => try e.deleteSelected(),
            .move_up => try e.moveSelected(-1),
            .move_down => try e.moveSelected(1),
        }
    }

    fn openPopup(e: *Editor) !void {
        e.open_field.setValue(e.dir);
        const w = e.screen.view.reference[0];
        try e.controls.openPopup(e.ids.open_pop, .{ .at = .{ @max(8, (w - 460) / 2), 60 }, .focus = e.ids.open_path });
    }

    /// Drains `Controls` and the path field. Run it after every input.
    fn handleEvents(e: *Editor) !void {
        // An error in onEvent must not leave the next tree selection silent.
        defer e.st_quiet = false;
        while (true) {
            if (e.controls.poll()) |ev| {
                e.events += 1;
                try e.onEvent(ev);
                continue;
            }
            if (try e.pollInput()) continue;
            break;
        }
        try e.fillRows();
    }

    fn inputFor(e: *Editor, node: Id) ?*kit.TextInput {
        if (node == e.ids.open_path) return &e.open_field;
        if (node == e.ids.prop_edit) return &e.prop_input;
        if (node == e.pn.search) return &e.ap_input;
        if (node == e.pn.border) return &e.border_input;
        return null;
    }

    fn focusedInput(e: *Editor) ?*kit.TextInput {
        if (e.open_field.isFocused()) return &e.open_field;
        if (e.prop_input.isFocused()) return &e.prop_input;
        if (e.ap_input.isFocused()) return &e.ap_input;
        if (e.border_input.isFocused()) return &e.border_input;
        return null;
    }

    fn onEvent(e: *Editor, ev: kit.controls.Event) !void {
        if (try e.tlEvent(ev)) return;
        switch (ev.kind) {
            .focus_changed => if (e.inputFor(ev.node)) |input| {
                input.setFocus(ev.focused);
                // Leaving the value editor without Enter cancels it.
                if (!ev.focused and ev.node == e.ids.prop_edit) {
                    if (e.renaming != null) try e.endRename(false) else if (e.st_renaming != null) try e.endStateRename(false) else if (e.editing != null) try e.endPropEdit(false);
                }
            },
            .pressed => if (e.inputFor(ev.node)) |input| {
                _ = try input.tap(ev.x, ev.y);
            },
            .prop_changed => if (ev.node == e.ids.grid) try e.onPropValue(ev, false),
            .prop_committed => if (ev.node == e.ids.grid) try e.onPropValue(ev, true) else if (ev.node == e.ids.tgrid) try e.commitTransition(ev.index, ev.prop),
            .reset => if (ev.node == e.ids.grid) try e.onReset(ev.index) else if (ev.node == e.ids.tgrid) try e.resetTransition(),
            .edit_request => if (ev.node == e.ids.grid or ev.node == e.ids.tgrid) try e.beginPropEdit(ev.node, ev.index, ev.aux),
            .color_request => if (ev.node == e.ids.grid) try e.beginPropEdit(ev.node, ev.index, 0),
            .pick_request => if (ev.node == e.ids.grid) try e.onPickRequest(ev.index),
            .value_changed => if (ev.node == e.ids.st_slider) try e.onSlider(ev.value),
            .value_committed => if (ev.node == e.ids.st_slider and e.scrub.active) try e.rebuildProps(),
            .toggled => if (ev.node == e.ids.st_rec) {
                const on = ev.checked orelse false;
                if (on != e.recording) {
                    e.recording = on;
                    try e.afterPreviewChange();
                }
            },
            .clicked => if (ev.node == e.pn.list) try e.chooseAsset(ev.index) else if (ev.node == e.ids.st_add_cat) try e.stateAddCategory() else if (ev.node == e.ids.st_add) try e.stateAdd() else if (ev.node == e.ids.st_rename) {
                if (e.st_sel) |i| try e.beginStateRename(i) else e.say("select a category or a state to rename", .{});
            } else if (ev.node == e.ids.st_dup) try e.stateDuplicate() else if (ev.node == e.ids.st_del) try e.stateDelete() else if (ev.node == e.ids.st_play) try e.scrubPlay() else if (ev.node == e.ids.st_stop) try e.scrubEnd() else if (ev.node == e.ids.hit and e.doc_live) {
                if (try e.docPoint(ev.x, ev.y)) |p| try e.select(try e.pickAt(p), false);
            },
            .menu_activated => if (ev.index >= lang_base and ev.index <= lang_keys) try e.onLangItem(ev.index) else if (std.enums.fromInt(Cmd, ev.index)) |c| try e.runCmd(c),
            .selected => if (ev.node == e.ids.st_tree) {
                if (ev.checked != false) {
                    // The editor's own selection (after a rename or an add) only moves the highlight: it previews nothing.
                    if (e.st_quiet) {
                        e.st_quiet = false;
                        e.st_sel = ev.index;
                        try e.rebuildTGrid();
                    } else try e.onStateRow(ev.index);
                }
            } else if (ev.node == e.ids.tree) {
                // A Ctrl click that deselects leaves the first selected node as the selection.
                const next: ?u32 = if (ev.checked != false) ev.index else e.controls.activeNode(e.ids.tree);
                if (next == null or next.? < e.src.items.len) try e.select(next, true);
            } else if (ev.node == e.pn.list) {
                if (ev.checked != false) try e.refreshPreview(ev.index);
            } else if (ev.node == e.ids.pick_list) {
                try e.controls.closePopup(e.ids.pick_pop);
                if (ev.index < e.pick_names.items.len) {
                    const name = try e.a.dupe(u8, e.pick_names.items[ev.index]);
                    defer e.a.free(name);
                    try e.addInstance(name);
                }
            } else if (ev.node == e.ids.docs) {
                if (e.pending_doc == ev.index) {
                    e.pending_doc = null;
                } else if (e.controls.selectedIndex(e.ids.docs) != ev.index) {
                    // Stale: the selection moved on since the event was raised (several of ours can be queued).
                } else if (ev.index < e.docs.items.len and !std.mem.eql(u8, e.docs.items[ev.index].name, e.doc_name)) {
                    const name = try e.a.dupe(u8, e.docs.items[ev.index].name);
                    defer e.a.free(name);
                    try e.openDoc(name);
                }
            },
            .popup_closed => if (ev.node == e.ids.open_pop) try e.controls.blur() else if (ev.node == e.pn.pop) {
                try e.controls.blur();
                try e.setPreviewPath(null);
            },
            .rename_request => if (ev.node == e.ids.tree) try e.beginRename(ev.index) else if (ev.node == e.ids.st_tree) try e.beginStateRename(ev.index),
            .drop => if (ev.node == e.ids.tree) try e.onDrop(ev.index, ev.aux),
            else => {},
        }
    }

    fn pollInput(e: *Editor) !bool {
        if (e.open_field.poll()) |ev| {
            switch (ev) {
                .submitted => {
                    const path = try e.a.dupe(u8, e.open_field.value());
                    defer e.a.free(path);
                    try e.controls.closePopup(e.ids.open_pop);
                    try e.controls.blur();
                    e.openProject(path, null, null) catch |err| e.logf("open failed: {s}", .{@errorName(err)});
                },
                .canceled => {
                    try e.controls.closePopup(e.ids.open_pop);
                    try e.controls.blur();
                },
                .changed => {},
            }
            return true;
        }
        if (e.ap_input.poll()) |ev| {
            switch (ev) {
                .submitted => try e.chooseAsset(e.controls.selectedIndex(e.pn.list) orelse 0),
                .canceled => try e.closeAssetPop(),
                .changed => try e.filterAssets(null),
            }
            return true;
        }
        if (e.border_input.poll()) |ev| {
            switch (ev) {
                .submitted => try e.commitBorder(),
                .canceled => try e.closeAssetPop(),
                .changed => try e.placeLines(),
            }
            return true;
        }
        if (e.prop_input.poll()) |ev| {
            switch (ev) {
                .submitted => if (e.renaming != null) try e.endRename(true) else if (e.st_renaming != null) try e.endStateRename(true) else try e.endPropEdit(true),
                .canceled => if (e.renaming != null) try e.endRename(false) else if (e.st_renaming != null) try e.endStateRename(false) else try e.endPropEdit(false),
                .changed => if (e.renaming == null and e.st_renaming == null) try e.previewEdit(),
            }
            return true;
        }
        return false;
    }

    /// Fills the recycled rows the lists ask for.
    fn fillRows(e: *Editor) !void {
        const rt = &e.screen.runtime;
        while (try e.controls.pollRow(e.ids.docs)) |row| {
            if (row.index >= e.docs.items.len) continue;
            const d = e.docs.items[row.index];
            try e.screen.node(rt.findFrom(row.node, "Label").?).set(.text, .{ .literal = d.name });
            try e.screen.node(rt.findFrom(row.node, "Icon").?).set(.region, .{ if (d.screen) 0 else 16, 0, 16, 16 });
        }
        try e.tlFillRows();
    }

    // ── timeline dock (M7) ───────────────────────────────────────────────────────────────────
    // The bottom panel's Timeline tab: the open document's clips as bars on a ruler (`ui-editor-timeline.zig` reads the
    // source and plans the writes; this section routes the input and plays the clip on the document's screen). The clip is
    // never stepped: the dock seeks it, events off, so the canvas shows the pose at the playhead.

    const p_tl = p_mid ++ "/Second/Bottom";
    const fade_names = [_][]const u8{ "none", "in", "out" };

    fn tlBind(e: *Editor) !void {
        const d = &e.tl;
        const r = p_tl ++ "/Timeline/";
        d.ids = .{
            .root = e.find(p_tl ++ "/Timeline"),
            .tabs = e.find(p_tl),
            .clip_dd = e.find(r ++ "Bar/Clip"),
            .clip_pop = e.find("TlClipPop"),
            .speed_dd = e.find(r ++ "Bar/Speed"),
            .speed_pop = e.find("TlSpeedPop"),
            .play = e.find(r ++ "Bar/Play"),
            .start = e.find(r ++ "Bar/Start"),
            .loop = e.find(r ++ "Bar/Loop"),
            .rec = e.find(r ++ "Bar/Rec"),
            .split = e.find(r ++ "Bar/Split"),
            .copy = e.find(r ++ "Bar/Copy"),
            .paste = e.find(r ++ "Bar/Paste"),
            .del = e.find(r ++ "Bar/Del"),
            .time = e.find(r ++ "Bar/Time"),
            .ruler = e.find(r ++ "Ruler"),
            .lanes = e.find(r ++ "Lanes"),
            .names = e.find(r ++ "Names"),
            .grid = e.find(r ++ "Block"),
            .curve = e.find(r ++ "Curve"),
            .ease_pop = e.find("TlEasePop"),
            .ease_list = e.find("TlEasePop/List"),
        };
        var nb: [128]u8 = undefined;
        var labels: [24]Id = undefined;
        for (&labels, 0..) |*id, i| id.* = e.find(std.fmt.bufPrint(&nb, r ++ "Ruler/L{d}", .{i}) catch unreachable);
        var flags: [12]Id = undefined;
        for (&flags, 0..) |*id, i| id.* = e.find(std.fmt.bufPrint(&nb, r ++ "Ruler/F{d}", .{i}) catch unreachable);
        var names: [16]Id = undefined;
        for (&names, 0..) |*id, i| id.* = e.find(std.fmt.bufPrint(&nb, r ++ "Names/N{d}", .{i}) catch unreachable);
        d.ruler = try kit.timeline.TimeRuler.init(&e.screen, d.ids.ruler, &labels, &flags, e.find(r ++ "Ruler/Head"));
        d.names = try kit.timeline.TrackList.init(&e.screen, d.ids.names, &names, tlm.row_h);
        d.rows = kit.timeline.KeyRows.init(&e.screen, d.ids.lanes, e.find(r ++ "Lanes/Line"), tlm.row_h);
        const c = &e.controls;
        try c.setRows(e.find("TlClipPop/List"), "EkListRowPlain", .{ .viewport = 168, .label_bytes = 64 });
        try c.setRows(e.find("TlSpeedPop/List"), "EkListRowPlain", .{ .viewport = 168 });
        try c.setDropdown(d.ids.clip_dd, d.ids.clip_pop, &.{});
        try c.setDropdown(d.ids.speed_dd, d.ids.speed_pop, &tlm.speed_names);
        try c.setDropdownSelected(d.ids.speed_dd, d.speed);
        try c.setChecked(d.ids.loop, d.loop);
        try c.setChecked(d.ids.rec, false);
        try c.setRows(d.ids.grid, "EdPropRow", .{ .viewport = 600, .label_bytes = 64 });
        try c.setNameWidth(d.ids.grid, 64);
        try c.setRows(d.ids.ease_list, "EdEaseRow", .{ .viewport = 300 });
        try c.setCount(d.ids.ease_list, tlm.eases.len);
        d.drawEases(.{ .x = 3, .y = 3, .w = 38, .h = 20 });
        e.tl_time = .{ .id = d.ids.time };
        try e.screen.node(d.ids.time).reserveText(48, null);
        e.tl_play = .{ .id = e.find(r ++ "Bar/Play/Label") };
        try e.screen.node(e.tl_play.id).reserveText(8, null);
    }

    fn tlActive(e: *Editor) bool {
        return e.controls.selectedTab(e.tl.ids.tabs) == 1;
    }

    /// Whether an inspector or canvas edit becomes a key of the shown clip.
    fn tlRecording(e: *Editor) bool {
        return e.tl.rec and e.doc_live and e.tlActive() and e.tl.model.clip != null;
    }

    /// Reads the clip again from the source (after a write, a reload, another document or clip) and shows it.
    fn tlRebuild(e: *Editor) !void {
        const d = &e.tl;
        d.drag = null;
        if (d.handle) |h| _ = e.doc.stop(h, true);
        d.handle = null;
        if (e.doc_live) {
            var ds = e.readDocSrc() orelse return error.NoDocumentFile;
            defer ds.deinit();
            try d.model.load(ds.text, d.clip_name.items);
        } else d.model.reset();
        if (d.model.currentClip()) |cl| if (!std.mem.eql(u8, cl.name, d.clip_name.items)) {
            d.clip_name.clearRetainingCapacity();
            try d.clip_name.appendSlice(e.a, cl.name);
            d.fit = true;
            d.sel.clearRetainingCapacity();
        };
        if (d.model.problem.len != 0) e.logf("timeline: {s}", .{d.model.problem});
        d.markSelection();
        d.playhead = tlm.clampTo(d.playhead, 0, d.model.length);
        d.rows.first = @min(d.rows.first, d.model.rows.items.len -| 1);
        try e.controls.setDropdown(d.ids.clip_dd, d.ids.clip_pop, d.model.clip_names.items);
        try e.controls.setDropdownSelected(d.ids.clip_dd, if (d.model.clip) |i| @intCast(i) else null);
        const has = d.model.clip != null;
        for ([_]Id{ d.ids.play, d.ids.start, d.ids.split, d.ids.copy, d.ids.paste, d.ids.del }) |id| try e.controls.setEnabled(id, has);
        if (!has) d.playing = false;
        try e.tlPlayLabel();
        if (e.tlActive()) try e.tlEngage();
        try e.tlDraw();
        try e.tlGrid();
    }

    /// Plays the shown clip on the document's screen, paused at the playhead.
    fn tlEngage(e: *Editor) !void {
        const d = &e.tl;
        if (!e.doc_live) return;
        const cl = d.model.currentClip() orelse return;
        if (d.handle) |h| if (e.doc.clipStatus(h) != null) return e.tlSeek(d.playhead);
        d.handle = null;
        const h = e.doc.playNamed(cl.name, .{}) catch |err| {
            e.say("cannot preview clip {s}: {s}", .{ cl.name, @errorName(err) });
            return;
        };
        try e.doc.pause(h);
        d.handle = h;
        try e.tlSeek(d.playhead);
    }

    /// Stops the preview: the document shows its authored values again.
    fn tlDisengage(e: *Editor) !void {
        const d = &e.tl;
        d.playing = false;
        d.drag = null;
        if (d.handle) |h| if (e.doc_live) {
            _ = e.doc.stop(h, true);
        };
        d.handle = null;
        try e.tlPlayLabel();
    }

    /// Moves the playhead and shows the clip's pose there (events off). Allocation-free: the per-frame path of Play.
    fn tlSeek(e: *Editor, t: f32) !void {
        const d = &e.tl;
        d.playhead = tlm.clampTo(t, 0, d.model.length);
        if (d.handle) |h| e.doc.seek(h, d.playhead, .{}) catch {
            d.handle = null;
        };
        try d.ruler.setPlayhead(d.playhead);
        try d.rows.setPlayhead(d.playhead);
        var buf: [48]u8 = undefined;
        try e.tl_time.put(e, std.fmt.bufPrint(&buf, "{d:.3} / {d:.3} s", .{ d.playhead, d.model.length }) catch "");
    }

    fn tlPlayLabel(e: *Editor) !void {
        try e.tl_play.put(e, if (e.tl.playing) "Pause" else "Play");
    }

    fn tlTogglePlay(e: *Editor) !void {
        const d = &e.tl;
        if (d.model.clip == null) return;
        if (d.playing) {
            d.playing = false;
        } else {
            try e.tlEngage();
            if (d.playhead >= d.model.length) try e.tlSeek(0);
            d.playing = true;
        }
        try e.tlPlayLabel();
    }

    /// One frame: the tab shown or hidden, a resized dock, Play.
    fn tlStep(e: *Editor, dt: f32) !void {
        const d = &e.tl;
        const active = e.tlActive();
        if (active != e.tl_shown) {
            e.tl_shown = active;
            if (active) try e.tlShow() else {
                try e.tlDisengage();
                d.focused = false;
                if (e.doc_live) try e.rebuildProps();
            }
        }
        if (!active) return;
        const w = (try e.screen.read(d.ids.lanes)).rect.w;
        if (w != e.tl_lanes_w) {
            e.tl_lanes_w = w;
            try e.tlDraw();
        }
        if (!d.playing) return;
        const len = d.model.length;
        var t = d.playhead + dt * d.speedValue();
        if (t >= len) {
            if (d.loop and len > 0) t = @mod(t, len) else {
                t = len;
                d.playing = false;
                try e.tlPlayLabel();
            }
        }
        try e.tlSeek(t);
    }

    /// The Timeline tab was selected: room for the rows, the clip shown at the playhead, the inspector marks what it drives.
    fn tlShow(e: *Editor) !void {
        if ((try e.screen.read(e.tl.ids.tabs)).rect.h < 220) {
            try e.controls.setSplitter(e.ids.mid, .{ .mode = .fixed_second, .value = 240, .min_first = 120, .min_second = 50 });
        }
        e.tl.fit = true;
        try e.tlRebuild();
        if (e.doc_live) try e.rebuildProps();
    }

    fn tlDraw(e: *Editor) !void {
        const d = &e.tl;
        if (!e.tlActive()) return;
        const lanes = (try e.screen.read(d.ids.lanes)).rect;
        if (d.fit and lanes.w > 1 and d.model.length > 0) {
            d.rows.ruler.fit(d.model.length, lanes.w);
            d.fit = false;
        }
        d.ruler.ruler = d.rows.ruler;
        var hot: ?usize = null;
        var snap: ?f32 = null;
        var box: ?ui.draw.Rect = null;
        if (d.drag) |g| switch (g.kind) {
            .mark => {
                hot = g.mark;
                snap = g.snap;
            },
            .bars => snap = g.snap,
            .box => box = .{ .x = @min(g.x0, g.x), .y = @min(g.y0, g.y), .w = @abs(g.x - g.x0), .h = @abs(g.y - g.y0) },
            .scrub => {},
        };
        try d.ruler.draw(d.model.length, d.model.marks.items, hot);
        try d.names.draw(d.model.labels.items, d.rows.first, d.model.row_sel.items);
        try d.rows.draw(d.model.views.items, .{ .marks = d.model.mark_times.items, .length = d.model.length, .snap = snap, .box = box });
        try e.tlSeek(d.playhead);
    }

    fn tlLocal(e: *Editor, id: Id, x: f32, y: f32) !?[2]f32 {
        const r = (try e.screen.read(id)).rect;
        if (x < r.x or y < r.y or x >= r.x + r.w or y >= r.y + r.h) return null;
        return .{ x - r.x, y - r.y };
    }

    /// A press on the ruler (scrub, or drag a mark), the track names (select a row) or the lanes (select, move, trim, or a
    /// box selection). True when the dock took it.
    fn tlDown(e: *Editor, x: f32, y: f32) !bool {
        const d = &e.tl;
        if (!e.tlActive() or e.modalOpen() or !e.doc_live) {
            d.focused = false;
            return false;
        }
        d.focused = (try e.tlLocal(d.ids.root, x, y)) != null;
        if (d.model.clip == null) return false;
        // A press the dock takes never reaches the controls, so the value editor would keep its focus and its row, and
        // Enter would then write into whatever block the grid shows by then. Leaving it cancels it, as a press elsewhere does.
        if ((try e.tlLocal(d.ids.ruler, x, y)) != null or (try e.tlLocal(d.ids.names, x, y)) != null or (try e.tlLocal(d.ids.lanes, x, y)) != null) {
            if (e.renaming != null) try e.endRename(false) else if (e.st_renaming != null) try e.endStateRename(false) else if (e.editing != null) try e.endPropEdit(false);
        }
        const shift = e.controls.mods.shift;
        if (try e.tlLocal(d.ids.ruler, x, y)) |p| {
            if (d.ruler.markAt(p[0])) |mi| {
                var g: tlm.Drag = .{ .kind = .mark, .x0 = p[0], .y0 = p[1], .mark = mi, .mark_t0 = d.model.marks.items[mi].t };
                var wanted: usize = 0;
                for (d.model.srcs.items, d.model.bars.items, 0..) |s, b, i| {
                    if (!std.mem.eql(u8, s.mark, d.model.marks.items[mi].name)) continue;
                    wanted += 1;
                    if (g.len == tlm.max_drag) continue;
                    g.origs[g.len] = .{ .item = s.item, .bar = @intCast(i), .start = b.start, .dur = b.dur };
                    g.len += 1;
                }
                if (wanted > g.len) e.say("only {d} of the {d} items on mark {s} follow it on screen", .{ g.len, wanted, d.model.marks.items[mi].name });
                d.drag = g;
                try e.tlDraw();
            } else {
                d.playing = false;
                try e.tlPlayLabel();
                d.drag = .{ .kind = .scrub, .x0 = p[0], .y0 = p[1] };
                try e.tlEngage();
                try e.tlSeek(d.rows.ruler.time(p[0]));
            }
            return true;
        }
        if (try e.tlLocal(d.ids.names, x, y)) |p| {
            if (!shift) d.sel.clearRetainingCapacity();
            if (d.names.rowAt(p[1], d.rows.first, d.model.rows.items.len)) |row| {
                const r = d.model.rows.items[row];
                for (d.model.srcs.items[r.first..][0..r.count]) |s| try d.select(s.item, true);
            }
            try e.tlSelChanged();
            return true;
        }
        const p = (try e.tlLocal(d.ids.lanes, x, y)) orelse return false;
        var g: tlm.Drag = .{ .kind = .box, .x0 = p[0], .y0 = p[1], .x = p[0], .y = p[1], .shift = shift };
        if (d.rows.hit(d.model.views.items, p[0], p[1])) |h| {
            const bar = d.model.rows.items[h.row].first + h.bar;
            const hit_item = d.model.srcs.items[bar].item;
            g.kind = .bars;
            g.part = h.part;
            g.hit = bar;
            if (shift) {
                if (d.isSelected(hit_item)) g.toggle_off = true else try d.select(hit_item, true);
            } else if (!d.isSelected(hit_item)) {
                d.sel.clearRetainingCapacity();
                try d.select(hit_item, true);
            }
            d.markSelection();
            // A trim changes only the bar it grabbed; a move takes the whole selection.
            var wanted: usize = 0;
            for (d.model.bars.items, d.model.srcs.items, 0..) |b, s, i| {
                const take = if (h.part == .body) b.selected else i == bar;
                if (!take) continue;
                wanted += 1;
                if (g.len == tlm.max_drag) continue;
                g.origs[g.len] = .{ .item = s.item, .bar = @intCast(i), .start = b.start, .dur = b.dur };
                g.len += 1;
            }
            if (wanted > g.len) e.say("a drag moves at most {d} items: {d} of the {d} selected stay", .{ tlm.max_drag, wanted - g.len, wanted });
        }
        d.drag = g;
        try e.tlSelChanged();
        return true;
    }

    fn tlMove(e: *Editor, x: f32, y: f32) !bool {
        const d = &e.tl;
        const g = if (d.drag) |*g| g else return false;
        switch (g.kind) {
            .scrub => {
                const r = (try e.screen.read(d.ids.ruler)).rect;
                try e.tlSeek(d.rows.ruler.time(x - r.x));
                return true;
            },
            .box => {
                const r = (try e.screen.read(d.ids.lanes)).rect;
                g.x = x - r.x;
                g.y = y - r.y;
            },
            .mark => {
                const r = (try e.screen.read(d.ids.ruler)).rect;
                const lx = x - r.x;
                if (!g.moved and @abs(lx - g.x0) < 3) return true;
                g.moved = true;
                const raw = tlm.clampTo(d.rows.ruler.time(lx), 0, d.model.length) - g.mark_t0;
                // Snaps to the playhead, the ends, the other marks and the bars that do not ride on this mark.
                var buf: [256]f32 = undefined;
                var n: usize = 0;
                for ([_]f32{ 0, d.model.length, d.playhead }) |t| {
                    buf[n] = t;
                    n += 1;
                }
                for (d.model.mark_times.items, 0..) |t, i| if (i != g.mark and n < buf.len) {
                    buf[n] = t;
                    n += 1;
                };
                bars: for (d.model.bars.items, 0..) |b, i| {
                    for (g.origs[0..g.len]) |o| if (o.bar == i) continue :bars;
                    if (n + 2 > buf.len) break;
                    buf[n] = b.start;
                    buf[n + 1] = b.end();
                    n += 2;
                }
                const s = if (e.controls.mods.alt) kit.timeline.Snapped{ .delta = raw, .at = null } else kit.timeline.snapDelta(raw, &.{g.mark_t0}, buf[0..n], tlm.snap_px / d.rows.ruler.scale);
                g.delta = tlm.clampTo(s.delta, -g.mark_t0, d.model.length - g.mark_t0);
                g.snap = s.at;
                d.model.marks.items[g.mark].t = g.mark_t0 + g.delta;
                d.model.mark_times.items[g.mark] = g.mark_t0 + g.delta;
                for (g.origs[0..g.len]) |o| d.model.bars.items[o.bar].start = o.start + g.delta;
            },
            .bars => {
                if (g.len == 0) return true;
                const r = (try e.screen.read(d.ids.lanes)).rect;
                const lx = x - r.x;
                if (!g.moved and @abs(lx - g.x0) < 3) return true;
                g.moved = true;
                const raw = (lx - g.x0) / d.rows.ruler.scale;
                var edges: [2 * tlm.max_drag]f32 = undefined;
                var ne: usize = 0;
                var lo: f32 = std.math.inf(f32);
                var hi: f32 = -std.math.inf(f32);
                for (g.origs[0..g.len]) |o| {
                    lo = @min(lo, o.start);
                    hi = @max(hi, o.start + o.dur);
                    if (g.part != .end) {
                        edges[ne] = o.start;
                        ne += 1;
                    }
                    if (g.part != .start and o.dur > 0) {
                        edges[ne] = o.start + o.dur;
                        ne += 1;
                    }
                }
                var buf: [256]f32 = undefined;
                const s = if (e.controls.mods.alt) kit.timeline.Snapped{ .delta = raw, .at = null } else kit.timeline.snapDelta(raw, edges[0..ne], d.candidates(&buf), tlm.snap_px / d.rows.ruler.scale);
                g.delta = if (g.part == .body) tlm.clampTo(s.delta, -lo, d.model.length - hi) else s.delta;
                g.snap = s.at;
                for (g.origs[0..g.len]) |o| {
                    const m = kit.timeline.dragBar(g.part, o.start, o.dur, g.delta, d.model.length, tlm.min_dur);
                    d.model.bars.items[o.bar].start = m.start;
                    if (g.part != .body) d.model.bars.items[o.bar].dur = m.dur;
                }
            },
        }
        try e.tlDraw();
        return true;
    }

    fn tlUp(e: *Editor) !bool {
        const d = &e.tl;
        const g = d.drag orelse return false;
        d.drag = null;
        switch (g.kind) {
            .scrub => {},
            .box => {
                if (!g.shift) d.sel.clearRetainingCapacity();
                const box: ui.draw.Rect = .{ .x = @min(g.x0, g.x), .y = @min(g.y0, g.y), .w = @abs(g.x - g.x0), .h = @abs(g.y - g.y0) };
                for (d.model.bars.items, d.model.srcs.items) |b, s| {
                    if (s.row < d.rows.first) continue;
                    const r = d.rows.barRect(b, @as(f32, @floatFromInt(s.row - d.rows.first)) * tlm.row_h);
                    if (r.x <= box.x + box.w and r.x + r.w >= box.x and r.y <= box.y + box.h and r.y + r.h >= box.y) try d.select(s.item, true);
                }
                try e.tlSelChanged();
            },
            .mark => {
                if (!g.moved) {
                    try e.tlDraw();
                    return true;
                }
                const cl = d.model.currentClip().?;
                const mk = cl.marks[g.mark];
                const t = tlm.round(g.mark_t0 + g.delta);
                const a = d.begin();
                const at: schema.ClipTime = if (mk.at.mark.len != 0)
                    .{ .mark = try a.dupe(u8, mk.at.mark), .offset = tlm.round(t - tlm.Model.resolve(cl, .{ .mark = mk.at.mark })) }
                else
                    .{ .offset = t };
                d.pending = .{ .mark = .{ .name = try a.dupe(u8, mk.name), .at = at } };
                var lb: [160]u8 = undefined;
                try e.tlCommit(fitLabel(&lb, "Move mark {s} in {s}", .{ mk.name, cl.name }));
            },
            .bars => {
                if (!g.moved) {
                    const bar = g.hit orelse return true;
                    const src = d.model.srcs.items[bar];
                    if (g.toggle_off) {
                        try d.select(src.item, false);
                    } else if (src.item == .use and !g.shift) {
                        // A click on a use opens the clip it plays.
                        if (d.model.clipNamed(src.use_clip) != null) {
                            try e.tlOpenClip(src.use_clip);
                            return true;
                        }
                    }
                    try e.tlSelChanged();
                    return true;
                }
                const a = d.begin();
                const list = try a.alloc(tlm.TimeEdit, g.len);
                for (g.origs[0..g.len], list) |o, *te| {
                    const b = d.model.bars.items[o.bar];
                    const src = d.model.srcs.items[o.bar];
                    // A move keeps `.dur` as written; a trim writes it.
                    const has_dur = if (src.block) |bl| bl.dur != null else false;
                    te.* = .{ .item = o.item, .at = try timeAt(a, src, b.start), .dur = if (g.part != .body and has_dur) .{ .seconds = tlm.round(b.dur) } else .keep };
                }
                d.pending = .{ .times = list };
                var lb: [160]u8 = undefined;
                const verb = if (g.part == .body) "Move" else "Trim";
                try e.tlCommit(if (g.len == 1) fitLabel(&lb, "{s} a block of {s}", .{ verb, d.clip_name.items }) else fitLabel(&lb, "{s} {d} blocks of {s}", .{ verb, g.len, d.clip_name.items }));
            },
        }
        return true;
    }

    /// Where a bar that now starts at `start` is written: on the mark it names (only the offset changes), else in seconds.
    fn timeAt(a: Allocator, src: tlm.BarSrc, start: f32) !schema.ClipTime {
        if (src.mark.len == 0) return .{ .offset = tlm.round(@max(0, start)) };
        return .{ .mark = try a.dupe(u8, src.mark), .offset = tlm.round(start - src.mark_t) };
    }

    fn tlCancel(e: *Editor) !bool {
        if (e.tl.drag == null) return false;
        try e.tlRebuild();
        return true;
    }

    fn tlSelChanged(e: *Editor) !void {
        e.tl.markSelection();
        try e.tlDraw();
        try e.tlGrid();
    }

    fn tlOpenClip(e: *Editor, name: []const u8) !void {
        const d = &e.tl;
        if (std.mem.eql(u8, name, d.clip_name.items)) return;
        const owned = try e.a.dupe(u8, name);
        defer e.a.free(owned);
        try e.tlDisengage();
        d.clip_name.clearRetainingCapacity();
        try d.clip_name.appendSlice(e.a, owned);
        d.sel.clearRetainingCapacity();
        d.playhead = 0;
        d.fit = true;
        try e.tlRebuild();
        try e.rebuildProps();
    }

    /// Writes `e.tl.pending` to the document's file as one undo step.
    fn tlCommit(e: *Editor, label: []const u8) !void {
        const d = &e.tl;
        defer d.pending = .none;
        const s = e.sel orelse 0;
        const changed = e.commitChange(s, .{ .custom = .{ .ctx = d, .apply = tlm.Dock.applyPending } }, label) catch |err| {
            e.refuse(label, err);
            return e.tlRebuild();
        };
        // An unchanged file reloads nothing: show the source again (a drag's preview goes).
        if (!changed) try e.tlRebuild();
    }

    // ── timeline commands ──

    fn tlKey(e: *Editor, k: kit.Key) !bool {
        const d = &e.tl;
        if (!d.focused or !e.tlActive() or e.focusedInput() != null or e.modalOpen()) return false;
        switch (k) {
            .space => try e.tlTogglePlay(),
            .delete, .backspace => try e.tlDelete(),
            .home => try e.tlSeek(0),
            .end => try e.tlSeek(d.model.length),
            .escape => if (!try e.tlCancel()) return false,
            else => return false,
        }
        return true;
    }

    fn tlShortcut(e: *Editor, press: kit.menus.Press, mods: kit.Mods) !bool {
        const d = &e.tl;
        if (!mods.ctrl or mods.shift or !d.focused or !e.tlActive() or e.focusedInput() != null or e.modalOpen()) return false;
        switch (press.char) {
            'k' => try e.tlSplit(),
            'c' => try e.tlCopy(),
            'v' => try e.tlPaste(),
            else => return false,
        }
        return true;
    }

    fn tlDelete(e: *Editor) !void {
        const d = &e.tl;
        if (d.sel.items.len == 0) return e.say("select blocks, uses or keys to delete", .{});
        const a = d.begin();
        const items = try a.dupe(tlm.Item, d.sel.items);
        tlm.deleteOrder(items);
        d.pending = .{ .delete = items };
        d.sel.clearRetainingCapacity();
        var lb: [160]u8 = undefined;
        try e.tlCommit(fitLabel(&lb, "Delete {d} from {s}", .{ items.len, d.clip_name.items }));
    }

    /// Cuts the selected tweens (or every tween, with nothing selected) at the playhead.
    fn tlSplit(e: *Editor) !void {
        const d = &e.tl;
        const a = d.begin();
        var reps: std.ArrayList(tlm.Replace) = .empty;
        var ins: std.ArrayList(tlm.Insert) = .empty;
        const any = d.sel.items.len != 0;
        for (d.model.srcs.items, d.model.bars.items, 0..) |s, b, i| {
            if (s.item != .block or (any and !b.selected)) continue;
            const buf = try a.create(tlm.ValueBuf);
            const halves = tlm.split(&d.model, @intCast(i), d.playhead, buf) orelse continue;
            const blk = s.item.block;
            try reps.append(a, .{ .track = blk.track, .block = blk.block, .with = halves[0] });
            try ins.append(a, .{ .track = blk.track, .block = halves[1] });
        }
        if (reps.items.len == 0) return e.say("nothing to split: put the playhead inside a tween (oscillations and blocks on a named curve are not cut)", .{});
        d.pending = .{ .edits = .{ .replaces = reps.items, .inserts = ins.items } };
        var lb: [160]u8 = undefined;
        try e.tlCommit(fitLabel(&lb, "Split {d} at {d:.3}s in {s}", .{ reps.items.len, d.playhead, d.clip_name.items }));
    }

    fn tlCopy(e: *Editor) !void {
        const d = &e.tl;
        _ = d.clip_arena.reset(.retain_capacity);
        d.clipboard.clearRetainingCapacity();
        const a = d.clip_arena.allocator();
        var first: f32 = std.math.inf(f32);
        for (d.model.bars.items, d.model.srcs.items) |b, s| if (b.selected and s.block != null) {
            first = @min(first, b.start);
        };
        for (d.model.bars.items, d.model.srcs.items) |b, s| {
            if (!b.selected) continue;
            var blk = s.block orelse continue;
            const row = d.model.rows.items[s.row];
            blk.at = .{ .offset = b.start - first };
            blk.shape = try dupeShape(a, blk.shape);
            try d.clipboard.append(e.a, .{ .node = try a.dupe(u8, row.node), .target = try a.dupe(u8, row.target), .block = blk });
        }
        if (d.clipboard.items.len == 0) return e.say("select blocks to copy", .{});
        e.say("copied {d} blocks", .{d.clipboard.items.len});
    }

    fn dupeShape(a: Allocator, shape: @FieldType(schema.ClipBlock, "shape")) !@FieldType(schema.ClipBlock, "shape") {
        const dupeV = struct {
            fn f(al: Allocator, v: schema.ClipValue) !schema.ClipValue {
                return switch (v) {
                    .color => |c| .{ .color = try al.dupe(u8, c) },
                    .numbers => |n| .{ .numbers = try al.dupe(f32, n) },
                    else => v,
                };
            }
        }.f;
        var out = shape;
        switch (out) {
            .tween => |*t| {
                if (t.from) |f| t.from = try dupeV(a, f);
                t.to = try dupeV(a, t.to);
                t.curve = try a.dupe(u8, t.curve);
            },
            .ring => |*r| r.amount = try dupeV(a, r.amount),
            .shake => |*s| s.amount = try dupeV(a, s.amount),
            .wobble => |*w| w.amount = try dupeV(a, w.amount),
        }
        return out;
    }

    /// Pastes the copied blocks at the playhead, each on its node and target's track (made when the clip has none).
    fn tlPaste(e: *Editor) !void {
        const d = &e.tl;
        if (d.clipboard.items.len == 0) return e.say("nothing copied", .{});
        if (d.model.clip == null) return;
        const a = d.begin();
        var ins: std.ArrayList(tlm.Insert) = .empty;
        var fresh: std.ArrayList(tlm.Copied) = .empty;
        for (d.clipboard.items) |c| {
            var blk = c.block;
            blk.at = .{ .offset = tlm.round(d.playhead + c.block.at.offset) };
            if (d.model.trackRow(c.node, c.target)) |row| {
                try ins.append(a, .{ .track = row.track, .block = blk });
            } else try fresh.append(a, .{ .node = c.node, .target = c.target, .block = blk });
        }
        d.pending = .{ .edits = .{ .inserts = ins.items, .fresh = fresh.items } };
        var lb: [160]u8 = undefined;
        try e.tlCommit(fitLabel(&lb, "Paste {d} at {d:.3}s in {s}", .{ d.clipboard.items.len, d.playhead, d.clip_name.items }));
    }

    /// Record: the edit `ops` of source node `s` becomes keys of the shown clip at the playhead (see `tlm.planKey`). A
    /// position or a turn is keyed as the change from the authored value, added to what the clip shows there. The edit's
    /// preview ends whatever happens: written as keys, refused or failed, the node shows its authored values again.
    fn tlRecord(e: *Editor, s: u32, ops: []const Op, label: []const u8) !bool {
        const planned = e.tlPlanRecord(s, ops) catch |err| {
            e.endPreview(true);
            return err;
        };
        e.endPreview(true);
        if (!planned) return false;
        const d = &e.tl;
        defer d.pending = .none;
        var lb: [200]u8 = undefined;
        const key_label = fitLabel(&lb, "{s} (key at {d:.3}s in {s})", .{ label, d.playhead, d.clip_name.items });
        return e.commitChange(s, .{ .custom = .{ .ctx = d, .apply = tlm.Dock.applyPending } }, key_label);
    }

    /// Plans the keys of `tlRecord` into `e.tl.pending`; false (and a console line) when the edit cannot be keyed. Reads
    /// the preview, so it runs before the preview ends.
    fn tlPlanRecord(e: *Editor, s: u32, ops: []const Op) !bool {
        const d = &e.tl;
        const rt_i = e.src.items[s].rt;
        if (rt_i == none) return error.NodeNotFound;
        var kb: [512]u8 = undefined;
        const rel: []const u8 = if (s == 0) "" else e.relPath(&kb, 0, s, true) orelse return error.InvalidName;
        const a = d.begin();
        const node = try a.dupe(u8, rel);
        const paint = e.doc.runtime.nodes[rt_i].paint;
        const pair = d.model.trackRow(node, "offset") != null;
        var keys: std.ArrayList(struct { target: []const u8, value: schema.ClipValue }) = .empty;
        var moved: [2]?f32 = .{ null, null };
        for (ops) |op| {
            const target = tlm.keyTarget(op.prop) orelse {
                e.say("cannot record {s}: no clip track animates it (turn Rec off to edit the node)", .{@tagName(op.prop)});
                return false;
            };
            const v = op.value orelse {
                e.say("cannot record a reset: delete the key in the timeline instead", .{});
                return false;
            };
            const value: schema.ClipValue = switch (op.prop) {
                .x, .y, .rotation => blk: {
                    const now = numberOf(v) orelse return error.InvalidValue;
                    const base = numberOf(e.baseValue(rt_i, op.prop) orelse return error.InvalidValue) orelse return error.InvalidValue;
                    const shown = switch (op.prop) {
                        .x => paint.dx,
                        .y => paint.dy,
                        else => paint.rotation,
                    };
                    const k = tlm.round(shown + now - base);
                    if (pair and op.prop != .rotation) {
                        moved[@intFromBool(op.prop == .y)] = k;
                        continue;
                    }
                    break :blk .{ .number = k };
                },
                .visible => .{ .boolean = v == .boolean and v.boolean },
                .tile_offset => switch (v) {
                    .pair => |p| .{ .pair = .{ tlm.round(p[0]), tlm.round(p[1]) } },
                    else => return error.InvalidValue,
                },
                else => .{ .number = numberOf(v) orelse return error.InvalidValue },
            };
            try keys.append(a, .{ .target = target, .value = value });
        }
        if (moved[0] != null or moved[1] != null) {
            // The node has an `.offset` track (a pair): x and y go there, the axis not edited keeps what the clip shows.
            try keys.append(a, .{ .target = "offset", .value = .{ .pair = .{ moved[0] orelse tlm.round(paint.dx), moved[1] orelse tlm.round(paint.dy) } } });
        }
        var reps: std.ArrayList(tlm.Replace) = .empty;
        var ins: std.ArrayList(tlm.Insert) = .empty;
        var fresh: std.ArrayList(tlm.Copied) = .empty;
        for (keys.items) |k| {
            const plan = tlm.planKey(&d.model, node, k.target, d.playhead, k.value);
            const track = plan.track orelse {
                try fresh.append(a, .{ .node = node, .target = k.target, .block = plan.insert.? });
                continue;
            };
            if (plan.replace) |r| try reps.append(a, .{ .track = track, .block = r.block, .with = r.with });
            if (plan.insert) |b| try ins.append(a, .{ .track = track, .block = b });
        }
        d.pending = .{ .edits = .{ .replaces = reps.items, .inserts = ins.items, .fresh = fresh.items } };
        return true;
    }

    /// The value of `prop` on runtime node `rt_i` before the edit being previewed.
    fn baseValue(e: *Editor, rt_i: u32, prop: schema.Property) ?schema.Value {
        if (e.preview.rt == rt_i) for (e.preview.origs.items) |o| if (o.prop == prop) return o.value;
        return schema.property(e.doc.runtime.nodes[rt_i].p, prop);
    }

    fn numberOf(v: schema.Value) ?f32 {
        return switch (v) {
            .number => |n| n,
            .byte => |b| @floatFromInt(b),
            .size => |sz| if (sz == .px) sz.px else null,
            else => null,
        };
    }

    /// Whether the shown clip drives `prop` of the selected node (the inspector marks the row).
    fn tlDrives(e: *Editor, prop: schema.Property) ?[]const u8 {
        const d = &e.tl;
        if (!e.tl_shown or d.model.clip == null) return null;
        const s = e.sel orelse return null;
        var kb: [512]u8 = undefined;
        const rel: []const u8 = if (s == 0) "" else e.relPath(&kb, 0, s, true) orelse return null;
        const targets: []const []const u8 = switch (prop) {
            .x => &.{ "offset_x", "offset" },
            .y => &.{ "offset_y", "offset" },
            .rotation => &.{"rotation"},
            .alpha => &.{"alpha"},
            .visible => &.{"visible"},
            .fill_amount => &.{"fill_amount"},
            .tile_offset => &.{"tile_offset"},
            .w => &.{"w"},
            .h => &.{"h"},
            .tint => &.{"tint"},
            else => return null,
        };
        for (targets) |t| if (d.model.trackRow(rel, t) != null) return t;
        return null;
    }

    // ── the block grid ──

    fn tlRow(e: *Editor, f: tlm.Field, p: kit.props.Prop) !void {
        try e.tl.props.append(e.a, p);
        try e.tl.fields.append(e.a, f);
    }

    fn tlNum(e: *Editor, f: tlm.Field, name: []const u8, v: f32, desc: []const u8) !void {
        try e.tlRow(f, .{ .name = name, .kind = .float, .value = .{ .float = v }, .min = 0, .max = 3600, .step = 0.01, .decimals = 3, .desc = desc });
    }

    fn tlValueRow(e: *Editor, f: tlm.Field, name: []const u8, v: ?schema.ClipValue, desc: []const u8) !void {
        const a = e.tl.prop_arena.allocator();
        const val = v orelse return e.tlRow(.none, .{ .name = name, .kind = .string, .value = .{ .string = "the value before" }, .read_only = true, .desc = desc });
        switch (val) {
            .number => |n| try e.tlRow(f, .{ .name = name, .kind = .float, .value = .{ .float = n }, .step = 0.1, .decimals = 3, .desc = desc }),
            .pair => |p| try e.tlRow(f, .{ .name = name, .kind = .vec2, .value = .{ .vec2 = p }, .step = 0.1, .decimals = 2, .desc = desc }),
            .boolean => |b| try e.tlRow(f, .{ .name = name, .kind = .bool, .value = .{ .bool = b }, .desc = desc }),
            .color => |c| try e.tlRow(.none, .{ .name = name, .kind = .string, .value = .{ .string = try a.dupe(u8, c) }, .read_only = true, .desc = "a colour: record it from the inspector, or edit the .ui.zon" }),
            .numbers => |n| try e.tlRow(.none, .{ .name = name, .kind = .string, .value = .{ .string = try std.fmt.allocPrint(a, "{any}", .{n}) }, .read_only = true, .desc = "a material vector: edit the .ui.zon" }),
        }
    }

    /// The rows of the selected block (or use, or key), or of the clip when nothing is selected.
    fn tlGrid(e: *Editor) !void {
        const d = &e.tl;
        _ = d.prop_arena.reset(.retain_capacity);
        d.props.clearRetainingCapacity();
        d.fields.clearRetainingCapacity();
        const a = d.prop_arena.allocator();
        var curve: ?tlm.Ease = null;
        if (d.model.currentClip()) |cl| {
            if (d.sel.items.len == 1) {
                const bar = d.model.barOf(d.sel.items[0]).?;
                const s = d.model.srcs.items[bar];
                const b = d.model.bars.items[bar];
                const at_desc = if (s.mark.len != 0) try std.fmt.allocPrint(a, "seconds from the clip's start; written as an offset from mark {s}", .{s.mark}) else "seconds from the clip's start";
                switch (s.item) {
                    .block => {
                        const blk = s.block.?;
                        try e.tlRow(.none, .{ .name = d.model.rows.items[s.row].label, .kind = .section });
                        try e.tlNum(.at, "At", b.start, at_desc);
                        if (blk.dur) |du| try e.tlNum(.dur, "Dur", du, "seconds");
                        switch (blk.shape) {
                            .tween => |tw| {
                                try e.tlValueRow(.from, "From", tw.from, "left out: from the tween before, or the node's value");
                                try e.tlValueRow(.to, "To", tw.to, "");
                                if (tw.curve.len != 0) {
                                    try e.tlRow(.none, .{ .name = "Curve", .kind = .string, .value = .{ .string = tw.curve }, .read_only = true });
                                } else if (blk.dur != null) {
                                    try e.tlRow(.ease, .{ .name = "Ease", .kind = .string, .value = .{ .string = @tagName(tw.ease) }, .pick = true, .desc = "pick from the curves" });
                                    curve = tw.ease;
                                }
                            },
                            .ring => |r| {
                                try e.tlValueRow(.amount, "Amount", r.amount, "a ring");
                                try e.tlRow(.hz, .{ .name = "Hz", .kind = .float, .value = .{ .float = r.hz }, .min = 0, .max = 100, .step = 0.1, .decimals = 2 });
                                try e.tlRow(.decay, .{ .name = "Decay", .kind = .float, .value = .{ .float = r.decay }, .min = 0, .max = 100, .step = 0.01, .decimals = 3 });
                            },
                            .shake => |sh| {
                                try e.tlValueRow(.amount, "Amount", sh.amount, "a shake");
                                try e.tlRow(.hz, .{ .name = "Hz", .kind = .float, .value = .{ .float = sh.hz }, .min = 0, .max = 100, .step = 0.1, .decimals = 2 });
                            },
                            .wobble => |w| {
                                try e.tlValueRow(.amount, "Amount", w.amount, "a wobble");
                                try e.tlRow(.hz, .{ .name = "Hz", .kind = .float, .value = .{ .float = w.hz }, .min = 0, .max = 100, .step = 0.1, .decimals = 2 });
                                try e.tlRow(.fade, .{ .name = "Fade", .kind = .choice, .value = .{ .choice = @intFromEnum(w.fade) }, .items = &fade_names, .desc = "the wobble fades in or out over its block" });
                            },
                        }
                    },
                    .use => {
                        try e.tlRow(.none, .{ .name = d.model.rows.items[s.row].label, .kind = .section });
                        try e.tlNum(.at, "At", b.start, at_desc);
                        try e.tlRow(.open, .{ .name = try std.fmt.allocPrint(a, "Open {s}", .{s.use_clip}), .kind = .string, .button = true });
                    },
                    .key => {
                        try e.tlRow(.none, .{ .name = "Key", .kind = .section });
                        try e.tlNum(.at, "At", b.start, at_desc);
                        try e.tlRow(.none, .{ .name = "Event", .kind = .string, .value = .{ .string = s.event }, .read_only = true });
                    },
                }
            } else if (d.sel.items.len > 1) {
                try e.tlRow(.none, .{ .name = "Selection", .kind = .section });
                try e.tlRow(.none, .{ .name = "Items", .kind = .string, .value = .{ .string = try std.fmt.allocPrint(a, "{d} selected", .{d.sel.items.len}) }, .read_only = true });
            }
            if (d.sel.items.len == 0) {
                try e.tlRow(.none, .{ .name = try std.fmt.allocPrint(a, "Clip {s}", .{cl.name}), .kind = .section });
                try e.tlNum(.length, "Length", cl.length, "seconds");
                try e.tlRow(.loop, .{ .name = "Loop", .kind = .bool, .value = .{ .bool = cl.loop } });
                try e.tlRow(.none, .{ .name = "Tracks", .kind = .string, .value = .{ .string = try std.fmt.allocPrint(a, "{d}, {d} uses, {d} keys", .{ cl.tracks.len, cl.uses.len, cl.keys.len }) }, .read_only = true });
            }
        } else {
            try e.tlRow(.none, .{ .name = "No clip", .kind = .section });
            try e.tlRow(.none, .{ .name = "Clips", .kind = .string, .value = .{ .string = "this document has no .clips" }, .read_only = true, .wide = true });
        }
        try e.controls.setProps(d.ids.grid, d.props.items, null);
        const cn = e.screen.node(d.ids.curve);
        if (curve) |ease| {
            const n = kit.timeline.easeCurve(ease, .{ .x = 4, .y = 4, .w = 52, .h = 26 }, .{ .r = 230, .g = 238, .b = 255, .a = 230 }, &d.curve_rects);
            try cn.setRects(d.curve_rects[0..n]);
            try cn.set(.visible, true);
        } else try cn.set(.visible, false);
    }

    fn fmtNum(a: Allocator, v: f64) ![]const u8 {
        return std.fmt.allocPrint(a, "{d}", .{tlm.round(@floatCast(v))});
    }

    /// Row `index` of the block grid was edited to `v`.
    fn tlGridCommit(e: *Editor, index: u32, v: kit.props.Value) !void {
        const d = &e.tl;
        if (index >= d.fields.items.len) return;
        const f = d.fields.items[index];
        const name = d.props.items[index].name;
        const a = d.begin();
        if (d.sel.items.len == 0) {
            d.pending = switch (f) {
                .length => .{ .clip_field = .{ .name = "length", .value = try fmtNum(a, v.float) } },
                .loop => .{ .clip_field = .{ .name = "loop", .value = if (v.bool) "true" else null } },
                else => return,
            };
        } else {
            const bar = d.model.barOf(d.sel.items[0]) orelse return;
            const s = d.model.srcs.items[bar];
            const b = d.model.bars.items[bar];
            switch (f) {
                .at, .dur => {
                    const start: f32 = if (f == .at) @floatCast(v.float) else b.start;
                    const dur: zon_edit.Source.ClipDur = if (f == .dur) .{ .seconds = tlm.round(@floatCast(v.float)) } else .keep;
                    const one = try a.alloc(tlm.TimeEdit, 1);
                    one[0] = .{ .item = s.item, .at = try timeAt(a, s, start), .dur = dur };
                    d.pending = .{ .times = one };
                },
                .from, .to, .amount, .hz, .decay, .fade => {
                    const blk = s.item.block;
                    const shape = s.block.?.shape;
                    const kind: []const u8 = @tagName(shape);
                    const field: []const u8 = @tagName(f);
                    const path: []const []const u8 = if (shape == .tween) try a.dupe([]const u8, &.{field}) else try a.dupe([]const u8, &.{ kind, field });
                    const text: []const u8 = switch (v) {
                        .float => |x| try fmtNum(a, x),
                        .vec2 => |p| try std.fmt.allocPrint(a, ".{{ {d}, {d} }}", .{ tlm.round(p[0]), tlm.round(p[1]) }),
                        .bool => |x| if (x) "true" else "false",
                        .choice => |i| try std.fmt.allocPrint(a, ".{s}", .{fade_names[@min(i, fade_names.len - 1)]}),
                        else => return,
                    };
                    d.pending = .{ .field = .{ .track = blk.track, .block = blk.block, .path = path, .value = text } };
                },
                else => return,
            }
        }
        var lb: [160]u8 = undefined;
        try e.tlCommit(fitLabel(&lb, "Set {s} in {s}", .{ name, d.clip_name.items }));
    }

    /// The pick button of row `index`: the ease picker, or a use's clip.
    fn tlPick(e: *Editor, index: u32) !void {
        const d = &e.tl;
        if (index >= d.fields.items.len) return;
        switch (d.fields.items[index]) {
            .ease => {
                const row = e.controls.propRowNode(d.ids.grid, index) orelse return;
                const r = (try e.screen.read(row)).rect;
                const bar = d.model.barOf(d.sel.items[0]) orelse return;
                const cur = d.model.bars.items[bar].ease;
                try e.controls.openPopup(d.ids.ease_pop, .{ .at = .{ @max(8, r.x + r.w - 190), @max(8, r.y - 300) }, .focus = d.ids.ease_list });
                try e.controls.select(d.ids.ease_list, tlm.Dock.easeIndex(cur));
                try e.controls.scrollToIndex(d.ids.ease_list, tlm.Dock.easeIndex(cur));
            },
            .open => {
                const bar = d.model.barOf(d.sel.items[0]) orelse return;
                const name = d.model.srcs.items[bar].use_clip;
                if (d.model.clipNamed(name) == null) return e.say("{s} is not a clip of this document: a library or another document's clip does not open here", .{name});
                try e.tlOpenClip(name);
            },
            else => {},
        }
    }

    fn tlPickEase(e: *Editor, index: u32) !void {
        const d = &e.tl;
        try e.controls.closePopup(d.ids.ease_pop);
        if (index >= tlm.eases.len or d.sel.items.len != 1) return;
        const bar = d.model.barOf(d.sel.items[0]) orelse return;
        const s = d.model.srcs.items[bar];
        if (s.item != .block) return;
        const a = d.begin();
        const ease = tlm.eases[index];
        d.pending = .{ .field = .{
            .track = s.item.block.track,
            .block = s.item.block.block,
            .path = try a.dupe([]const u8, &.{"ease"}),
            .value = if (ease == .linear) null else try std.fmt.allocPrint(a, ".{s}", .{@tagName(ease)}),
        } };
        var lb: [160]u8 = undefined;
        try e.tlCommit(fitLabel(&lb, "Set ease {s} in {s}", .{ @tagName(ease), d.clip_name.items }));
    }

    /// Fills the ease picker's rows: the name and the curve.
    fn tlFillRows(e: *Editor) !void {
        const d = &e.tl;
        const rt = &e.screen.runtime;
        while (try e.controls.pollRow(d.ids.ease_list)) |row| {
            if (row.index >= tlm.eases.len) continue;
            try e.screen.node(rt.findFrom(row.node, "Label").?).set(.text, .{ .literal = tlm.ease_names[row.index] });
            try e.screen.node(rt.findFrom(row.node, "Curve").?).setRects(d.ease_rects[row.index][0..d.ease_len[row.index]]);
        }
    }

    /// The dock's own events; true when it took `ev`.
    fn tlEvent(e: *Editor, ev: kit.controls.Event) !bool {
        const d = &e.tl;
        switch (ev.kind) {
            // Keyboard focus that moves out of the dock (Tab, a field) takes the dock's keys with it.
            .focus_changed => {
                if (ev.focused and d.focused) {
                    const r = (try e.screen.read(ev.node)).rect;
                    if ((try e.tlLocal(d.ids.root, r.x + r.w / 2, r.y + r.h / 2)) == null) d.focused = false;
                }
                return false;
            },
            .clicked => {
                if (ev.node == d.ids.play) try e.tlTogglePlay() else if (ev.node == d.ids.start) {
                    d.playing = false;
                    try e.tlPlayLabel();
                    try e.tlEngage();
                    try e.tlSeek(0);
                } else if (ev.node == d.ids.split) try e.tlSplit() else if (ev.node == d.ids.copy) try e.tlCopy() else if (ev.node == d.ids.paste) try e.tlPaste() else if (ev.node == d.ids.del) try e.tlDelete() else if (ev.node == d.ids.ease_list) try e.tlPickEase(ev.index) else return false;
            },
            .toggled => {
                if (ev.node == d.ids.loop) d.loop = ev.checked orelse false else if (ev.node == d.ids.rec) {
                    d.rec = ev.checked orelse false;
                    if (d.rec) e.say("recording keys into {s}: inspector and canvas edits key the playhead", .{d.clip_name.items});
                    // The rows switch between the authored values (Rec off) and the pose at the playhead (Rec on).
                    if (e.doc_live) try e.rebuildProps();
                } else return false;
            },
            .selected => {
                if (ev.node == d.ids.speed_dd) d.speed = ev.index else if (ev.node == d.ids.clip_dd) {
                    if (ev.index < d.model.clip_names.items.len) try e.tlOpenClip(d.model.clip_names.items[ev.index]);
                } else return false;
            },
            .prop_committed => if (ev.node == d.ids.grid) try e.tlGridCommit(ev.index, ev.prop) else return false,
            .pick_request => if (ev.node == d.ids.grid) try e.tlPick(ev.index) else return false,
            .edit_request => if (ev.node == d.ids.grid) try e.beginPropEdit(ev.node, ev.index, ev.aux) else return false,
            else => return false,
        }
        return true;
    }

    /// The pointer wheel over the lanes or ruler: Ctrl zooms about the pointer, Shift pans, else the rows scroll.
    fn tlWheel(e: *Editor, x: f32, y: f32, dx: f32, dy: f32, ctrl: bool) !bool {
        const d = &e.tl;
        if (!e.tlActive() or e.modalOpen() or d.model.clip == null) return false;
        const p = (try e.tlLocal(d.ids.lanes, x, y)) orelse (try e.tlLocal(d.ids.ruler, x, y)) orelse return false;
        if (ctrl) {
            d.rows.ruler.zoom(if (dy > 0) 1.25 else 0.8, p[0]);
        } else if (e.controls.mods.shift or dx != 0) {
            d.rows.ruler.pan((if (dx != 0) dx else dy) * -wheel_step);
        } else {
            const rows = d.model.rows.items.len;
            if (dy < 0 and d.rows.first + 1 < rows) d.rows.first += 1 else if (dy > 0 and d.rows.first > 0) d.rows.first -= 1;
        }
        try e.tlDraw();
        return true;
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────

    fn down(e: *Editor, x: f32, y: f32) !void {
        if (try e.tlDown(x, y)) return e.handleEvents();
        if (try e.dragStart(x, y)) return;
        try e.controls.pointerDown(1, x, y);
        try e.handleEvents();
    }

    fn move(e: *Editor, x: f32, y: f32) !void {
        if (try e.tlMove(x, y)) return;
        if (e.drag != null) return e.dragMove(x, y);
        try e.controls.pointerMove(1, x, y);
        try e.handleEvents();
    }

    fn up(e: *Editor, x: f32, y: f32) !void {
        if (try e.tlUp()) return e.handleEvents();
        if (e.drag != null) {
            try e.dragUp(x, y);
            return e.handleEvents();
        }
        try e.controls.pointerUp(1, x, y);
        try e.handleEvents();
    }

    fn cancel(e: *Editor) !void {
        if (try e.tlCancel()) return;
        if (e.drag != null) return e.dragCancel();
        try e.controls.pointerCancel(1);
        try e.handleEvents();
    }

    fn click(e: *Editor, x: f32, y: f32) !void {
        try e.down(x, y);
        try e.up(x, y);
    }

    /// Mouse at (x, y) with no button: highlights, and the hovered document node and cursor position.
    fn hoverAt(e: *Editor, x: f32, y: f32) !void {
        try e.controls.hover(x, y);
        const over = try e.screen.hitTest(x, y, null);
        var next: ?u32 = null;
        var at: ?[2]f32 = null;
        if (over != null and over.? == e.ids.hit) if (try e.docPoint(x, y)) |p| {
            next = try e.pickAt(p);
            at = ui.layout.deviceToCanvas(&e.doc.runtime, p);
        };
        e.hover = next;
        e.cursor = at;
        e.cursor_kind = .arrow;
        if (over != null and over.? == e.ids.hit and e.sel != null and e.drag == null) {
            if (try e.grabAt(x, y)) |g| e.cursor_kind = e.cursorFor(g);
        }
        try e.syncOverlay(false);
        try e.handleEvents();
    }

    fn hoverLeave(e: *Editor) !void {
        try e.controls.hoverLeave();
        e.hover = null;
        e.cursor = null;
        try e.syncOverlay(false);
    }

    fn overCanvas(e: *Editor, x: f32, y: f32) !bool {
        const over = (try e.screen.hitTest(x, y, null)) orelse return false;
        return kit.Controls.isWithin(&e.screen.runtime, over, e.ids.view);
    }

    /// The wheel scrolls; with Ctrl over the canvas it zooms.
    fn wheel(e: *Editor, x: f32, y: f32, dx: f32, dy: f32, ctrl: bool) !void {
        if (try e.tlWheel(x, y, dx, dy, ctrl)) return e.handleEvents();
        if (ctrl and try e.overCanvas(x, y)) {
            if (dy != 0) try e.zoomStep(if (dy > 0) 1 else -1);
        } else try e.controls.wheel(x, y, -dx * wheel_step, -dy * wheel_step);
        try e.handleEvents();
    }

    /// A key goes to the shortcut table first, then to the path field when it is focused; Controls gets what it leaves.
    fn key(e: *Editor, k: kit.Key, mods: kit.Mods) !void {
        if (k == .escape and e.drag != null) {
            try e.dragCancel();
            return e.handleEvents();
        }
        if (try e.tlKey(k)) return e.handleEvents();
        if (e.focusedInput() == null and !e.modalOpen()) switch (k) {
            // Rename and delete act on the selection wherever the focus is; the tree's own F2 would ask for the same rename.
            // With the States tab showing they act on its tree's selection.
            .f2 => {
                if (e.statesTabActive()) {
                    if (e.st_sel) |i| try e.beginStateRename(i);
                } else if (e.sel) |s| try e.beginRename(s);
                return e.handleEvents();
            },
            .delete => {
                if (e.statesTabActive()) {
                    if (e.st_sel != null) try e.stateDelete();
                } else if (e.sel != null) try e.runCmd(.delete);
                return e.handleEvents();
            },
            else => {},
        };
        // In the picker's search field the arrows move the highlighted row.
        if (e.ap_input.isFocused() and e.controls.isPopupOpen(e.pn.pop)) switch (k) {
            .up, .down, .page_up, .page_down => {
                try e.apMove(k);
                return e.handleEvents();
            },
            else => {},
        };
        const used = if (e.focusedInput()) |input| input.key(k, mods) else false;
        if (!used) _ = try e.controls.key(k, mods);
        try e.handleEvents();
    }

    fn shortcut(e: *Editor, press: kit.menus.Press, mods: kit.Mods) !bool {
        // Undo, redo and duplicate belong to the text being typed while a value editor is open.
        if (e.focusedInput() != null and (press.char == 'z' or press.char == 'y' or press.char == 'd')) return false;
        if (try e.tlShortcut(press, mods)) {
            try e.handleEvents();
            return true;
        }
        const hit = try e.controls.shortcut(press, mods);
        try e.handleEvents();
        return hit;
    }

    fn typed(e: *Editor, bytes: []const u8) !void {
        if (bytes.len == 1 and std.ascii.isAscii(bytes[0]) and try e.controls.menuChar(bytes[0])) return e.handleEvents();
        if (e.focusedInput()) |input| input.insertText(bytes);
        try e.handleEvents();
    }

    /// Advances time; looks at the project's files about once a second.
    fn step(e: *Editor, dt: f32) !void {
        try e.controls.step(dt);
        try e.open_field.step(dt);
        try e.prop_input.step(dt);
        try e.ap_input.step(dt);
        try e.border_input.step(dt);
        if (e.flash_ttl > 0) e.flash_ttl -= dt;
        if (e.doc_live) try e.scrubStep(dt);
        try e.tlStep(dt);
        // The tree carries every property written through its public path across a reload: an uncommitted preview must not.
        e.releaseWritten();
        if (e.reload) |*r| _ = try e.afterReload(r.update(dt));
        if (e.stage_shown != e.doc_live) {
            e.stage_shown = e.doc_live;
            try e.screen.node(e.ids.stage).set(.visible, e.doc_live);
        }
        if (e.doc_live) {
            try e.layoutStage(false);
            try e.syncOverlay(false);
        }
        try e.syncStatus();
        try e.fillRows();
    }

    /// Looks at the project's files now.
    fn checkReload(e: *Editor) !void {
        e.releaseWritten();
        if (e.reload) |*r| _ = try e.afterReload(r.check());
    }

    const missing_style = "is not in the text engine";

    /// Takes the outcome of a look at the project's files; returns what it came to (a new text style re-opens the project and
    /// counts as reloaded).
    fn afterReload(e: *Editor, outcome: ui.reload.Outcome) !ui.reload.Outcome {
        const r = &e.reload.?;
        switch (outcome) {
            .idle, .unchanged => {},
            .assets_changed => {
                e.tex_gen +%= 1;
                e.logf("assets changed", .{});
            },
            .failed => {
                const diag = r.diagnostic() orelse "";
                // The engine's styles are fixed for a running reload: a new style means opening the project again, which adds it.
                if (std.mem.indexOf(u8, diag, missing_style) != null) return if (e.reopenForStyles()) .reloaded else .failed;
                e.logf("reload failed, the last good version stays:", .{});
                e.logText(diag);
            },
            .reloaded => {
                e.last_report = r.report;
                e.tex_gen +%= 1;
                e.clearDocFiles();
                const rep = r.report;
                // The project was swapped: everything that borrows its model is rebuilt before anything reads it.
                e.rebuildDocs() catch |err| e.report("document list", err);
                if (e.doc_live) {
                    e.afterDocChange() catch |err| {
                        // Nothing may index the model that was replaced; the selection path stays for the next try.
                        e.clearOutline();
                        e.report("document", err);
                    };
                } else if (e.doc_name.len != 0) {
                    // The document failed to open earlier: the sources changed, so try again.
                    const name = try e.a.dupe(u8, e.doc_name);
                    defer e.a.free(name);
                    e.openDoc(name) catch |err| e.report("open document", err);
                }
                if (!e.quiet_reload) e.logf("reloaded (#{d}): bake {d:.1} ms, swap {d:.2} ms, carried {d}, dropped {d}{s}", .{
                    rep.generation,
                    @as(f64, @floatFromInt(rep.bake_ns)) / 1e6,
                    @as(f64, @floatFromInt(rep.swap_ns)) / 1e6,
                    rep.carried,
                    rep.dropped,
                    if (rep.structure_changed) ", structure changed" else "",
                });
            },
        }
        return outcome;
    }

    fn reopenForStyles(e: *Editor) bool {
        const dir = e.a.dupe(u8, e.dir) catch return false;
        defer e.a.free(dir);
        const doc = e.a.dupe(u8, e.doc_name) catch return false;
        defer e.a.free(doc);
        e.logf("the sources use a new text style: opening the project again", .{});
        e.openProject(dir, if (doc.len != 0) doc else null, e.paletteArg()) catch |err| {
            e.logf("reopen failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }
};

// ── formatting ───────────────────────────────────────────────────────────────────────────────

fn fmtAxis(buf: []u8, s: schema.AxisSize) []const u8 {
    const out = switch (s) {
        .px => |v| std.fmt.bufPrint(buf, "{d} px", .{v}),
        .percent => |v| std.fmt.bufPrint(buf, "{d}%", .{v}),
        .fill => std.fmt.bufPrint(buf, "fill", .{}),
        .fill_weight => |v| std.fmt.bufPrint(buf, "fill x{d}", .{v}),
        .parent => |v| std.fmt.bufPrint(buf, "parent {d}", .{v}),
        .fit => |v| std.fmt.bufPrint(buf, "fit {d}", .{v}),
        .texture => |v| std.fmt.bufPrint(buf, "texture {d}%", .{v}),
        .aspect => |v| std.fmt.bufPrint(buf, "aspect {d}", .{v}),
        .texture_aspect => |v| std.fmt.bufPrint(buf, "texture aspect {d}", .{v}),
    };
    return out catch "?";
}

fn fmtValue(buf: []u8, v: schema.Value) []const u8 {
    const out = switch (v) {
        .size => |s| return fmtAxis(buf, s),
        .number => |x| std.fmt.bufPrint(buf, "{d}", .{x}),
        .limit => |x| std.fmt.bufPrint(buf, "{d}", .{x orelse 0}),
        .boolean => |b| std.fmt.bufPrint(buf, "{}", .{b}),
        .byte => |b| std.fmt.bufPrint(buf, "{d}", .{b}),
        .string => |s| return s,
        .text => |t| switch (t) {
            .literal, .key, .rich => |s| return s,
            else => return "(rich)",
        },
        .anchor => |x| return @tagName(x),
        .pair => |p| std.fmt.bufPrint(buf, "{d}, {d}", .{ p[0], p[1] }),
        .layout => |l| return @tagName(l),
        .region => |r| if (r) |q| std.fmt.bufPrint(buf, "{d}, {d}, {d}, {d}", .{ q[0], q[1], q[2], q[3] }) else return "none",
        .font_file => |f| return f orelse "none",
        .state => |sel| if (sel.len != 0) std.fmt.bufPrint(buf, "{s} = {s}", .{ sel[0].category, sel[0].name }) else return "",
        .halign => |x| return @tagName(x),
        .valign => |x| return @tagName(x),
        .wrap => |x| return @tagName(x),
        .count => |x| std.fmt.bufPrint(buf, "{d}", .{x}),
        .outline => return "outline",
        .shrink => return "shrink",
    };
    return out catch "?";
}

/// "#RRGGBB" or "#RRGGBBAA".
fn parseColor(s: []const u8) ?[4]u8 {
    if ((s.len != 7 and s.len != 9) or s[0] != '#') return null;
    var c: [4]u8 = .{ 0, 0, 0, 255 };
    var i: usize = 0;
    while (i * 2 + 1 < s.len) : (i += 1) c[i] = std.fmt.parseInt(u8, s[i * 2 + 1 ..][0..2], 16) catch return null;
    return c;
}

// ── drawing ──────────────────────────────────────────────────────────────────────────────────

/// The drawer's texture tables and the offscreen target of the viewed document. Each frame: the document into the target,
/// then the editor, whose canvas image is that target.
const Gfx = struct {
    a: Allocator,
    io: std.Io,
    device: gpu.Device,
    ui_tex: []?gpu.Texture = &.{},
    /// A transparent texel the canvas image shows while no document draws (its slot is the target's otherwise).
    blank: ?gpu.Texture = null,
    canvas_slot: usize = 0,
    /// The asset picker's preview: its slot in `ui_tex`, the texture loaded for it (null: the blank texel) and the editor's `prev_gen` it was loaded for.
    prev_slot: usize = 0,
    prev: ?gpu.Texture = null,
    prev_gen: u32 = 0,
    doc_tex: []?gpu.Texture = &.{},
    doc_gen: u32 = 0,
    /// The generation `loadDoc` last tried: a failure is not retried every frame, only after the next reload.
    doc_tried: u32 = 0,
    target: ?gpu.Offscreen = null,
    layers: [4]gpu.Layer = undefined,
    /// The viewed document's materials on the editor's drawer, resolved for the document tree `doc_identity`.
    doc_materials: ?gpu.UiMaterials = null,
    doc_identity: u32 = 0,

    fn init(a: Allocator, io: std.Io, device: gpu.Device, drawer: *gpu.Drawer, ed: *Editor) !Gfx {
        var g: Gfx = .{ .a = a, .io = io, .device = device, .canvas_slot = ed.canvas_tex, .prev_slot = ed.prev_tex };
        errdefer g.deinit(drawer);
        g.ui_tex = try a.alloc(?gpu.Texture, ed.screen.runtime.textureTableLen());
        @memset(g.ui_tex, null);
        const clear: [4]u8 = .{ 0, 0, 0, 0 };
        g.blank = try drawer.loadRgba(&clear, 1, 1, 4);
        g.ui_tex[g.canvas_slot] = g.blank;
        g.ui_tex[g.prev_slot] = g.blank;
        for (ed.screen.runtime.model.textures, 0..) |t, i| {
            g.ui_tex[i] = try drawer.loadImage(if (std.mem.eql(u8, t.path, "icons.png")) icons_png else white_png, .{});
        }
        return g;
    }

    fn deinit(g: *Gfx, drawer: *gpu.Drawer) void {
        // The canvas image's slot borrows the target or the blank texel: only the others are ours.
        for (g.ui_tex, 0..) |maybe, i| if (maybe) |texture| {
            if (i != g.canvas_slot and i != g.prev_slot) drawer.releaseTexture(texture);
        };
        if (g.prev) |texture| drawer.releaseTexture(texture);
        if (g.blank) |texture| drawer.releaseTexture(texture);
        g.a.free(g.ui_tex);
        g.releaseDoc(drawer);
        if (g.doc_materials) |*m| m.deinit(g.a);
        g.doc_materials = null;
        if (g.target) |t| t.deinit();
        g.target = null;
    }

    /// Turns the built-in materials on once a viewed document uses any. Building pipelines must not happen while a frame is
    /// composed, so the window calls this from `tick`.
    fn syncMaterials(g: *Gfx, drawer: *gpu.Drawer, ed: *Editor) void {
        _ = g;
        if (!ed.doc_live or drawer.materials.builtin or ed.doc.runtime.model.materials.len == 0) return;
        if (gpu.Guard.composing()) return;
        drawer.enableMaterials() catch |err| ed.report("frame: enabling the built-in materials", err);
    }

    /// The document's draw materials. The editor has the built-ins only: a material whose shader is the game's draws as the
    /// plain sprite (logged once per document).
    fn docMaterials(g: *Gfx, drawer: *gpu.Drawer, ed: *Editor, list: ui.draw.CommandList) ![]const gpu.Material {
        if (list.material_table.len == 0) return &.{};
        const rt = &ed.doc.runtime;
        if (g.doc_materials) |*m| if (g.doc_identity != rt.identity) {
            m.deinit(g.a);
            g.doc_materials = null;
        };
        if (g.doc_materials == null) {
            g.doc_materials = try gpu.UiMaterials.initPlain(g.a, &drawer.materials, rt.model.materials);
            g.doc_identity = rt.identity;
        }
        return g.doc_materials.?.fill(g.a, list, g.doc_tex, @floatCast(rt.fx_clock));
    }

    fn releaseDoc(g: *Gfx, drawer: *gpu.Drawer) void {
        for (g.doc_tex) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        g.a.free(g.doc_tex);
        g.doc_tex = &.{};
    }

    /// The viewed project's textures, read from its directory; a missing or bad file shows as the white square.
    fn loadDoc(g: *Gfx, drawer: *gpu.Drawer, ed: *Editor) !void {
        g.releaseDoc(drawer);
        g.doc_tex = try g.a.alloc(?gpu.Texture, ed.doc.runtime.textureTableLen());
        @memset(g.doc_tex, null);
        for (ed.doc.runtime.model.textures, 0..) |t, i| {
            const path = try std.fs.path.join(g.a, &.{ ed.dir, t.path });
            defer g.a.free(path);
            const bytes = std.Io.Dir.cwd().readFileAlloc(g.io, path, g.a, .limited(64 << 20)) catch null;
            defer if (bytes) |b| g.a.free(b);
            g.doc_tex[i] = (if (bytes) |b| drawer.loadImage(b, .{}) catch null else null) orelse try drawer.loadImage(white_png, .{});
        }
    }

    /// The picker's preview image, read from the project directory; a missing or bad file shows nothing.
    fn loadPreview(g: *Gfx, drawer: *gpu.Drawer, ed: *Editor) void {
        if (g.prev) |texture| drawer.releaseTexture(texture);
        g.prev = null;
        const rel = ed.prev_path orelse return;
        const path = std.fs.path.join(g.a, &.{ ed.dir, rel }) catch return;
        defer g.a.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(g.io, path, g.a, .limited(64 << 20)) catch return;
        defer g.a.free(bytes);
        g.prev = drawer.loadImage(bytes, .{}) catch null;
    }

    /// Makes the canvas target match `ed.canvas`. Creating a target is GPU work that must not happen while a frame is
    /// composed, so the window calls this from `tick`; `frame` only finds it done. False when there is no target to draw
    /// into (not yet created, or creation failed).
    fn syncTarget(g: *Gfx, drawer: *gpu.Drawer, ed: *Editor) bool {
        const w: u32 = @intFromFloat(ed.canvas[0]);
        const h: u32 = @intFromFloat(ed.canvas[1]);
        if (g.target) |t| if (t.width == w and t.height == h) return true;
        if (gpu.Guard.composing()) return false;
        if (g.target) |old| {
            drawer.wait() catch |err| {
                ed.report("frame: waiting before resizing the canvas target", err);
                return false;
            };
            old.deinit();
            g.target = null;
        }
        g.target = gpu.Offscreen.init(g.device, w, h) catch |err| {
            ed.report("frame: creating the canvas target", err);
            return false;
        };
        return true;
    }

    /// A failure of the document's textures or target (a GPU out of memory) drops the document's layer for the frame and is
    /// logged once; the editor still draws.
    fn frame(g: *Gfx, drawer: *gpu.Drawer, ed: *Editor) !gpu.Frame {
        var n: usize = 0;
        var doc_frame: ?ui.Frame = null;
        g.ui_tex[g.canvas_slot] = g.blank.?;
        if (g.prev_gen != ed.prev_gen) {
            g.loadPreview(drawer, ed);
            g.prev_gen = ed.prev_gen;
        }
        g.ui_tex[g.prev_slot] = g.prev orelse g.blank.?;
        if (ed.doc_live) blk: {
            if (g.doc_gen != ed.tex_gen) {
                if (g.doc_tried == ed.tex_gen) break :blk;
                g.doc_tried = ed.tex_gen;
                g.loadDoc(drawer, ed) catch |err| {
                    ed.report("frame: loading the document's textures", err);
                    break :blk;
                };
                g.doc_gen = ed.tex_gen;
            }
            if (!g.syncTarget(drawer, ed)) break :blk;
            // The document's layer only: a failure here leaves the editor drawing.
            doc_frame = ed.doc.collect() catch |err| {
                ed.report("frame: drawing the document", err);
                break :blk;
            };
            g.ui_tex[g.canvas_slot] = g.target.?.asTexture();
        }
        const editor_frame = try ed.screen.collect();
        if (doc_frame) |f| {
            g.layers[0] = .{ .offscreen = .{ .target = g.target.?, .clear = doc_clear } };
            const doc_materials = try g.docMaterials(drawer, ed, f.list);
            g.layers[1] = .{ .ui = .{ .commands = f.list.commands, .mask_table = f.list.mask_table, .materials = doc_materials, .textures = g.doc_tex, .canvas_scale = f.canvas_scale } };
            g.layers[2] = .main;
            n = 3;
        }
        g.layers[n] = .{ .ui = .{ .commands = editor_frame.list.commands, .mask_table = editor_frame.list.mask_table, .textures = g.ui_tex, .canvas_scale = editor_frame.canvas_scale } };
        n += 1;
        if (!ed.doc_live or doc_frame != null) ed.ok("frame");
        return .{ .layers = g.layers[0..n], .text = .capture(ed.engine.apiEngine()), .clear = bg };
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn stagePath(arena: Allocator, path: []const u8, suffix: []const u8) ![]const u8 {
    if (suffix.len == 0) return path;
    const stem = if (std.mem.endsWith(u8, path, ".png")) path[0 .. path.len - 4] else path;
    return std.fmt.allocPrint(arena, "{s}-{s}.png", .{ stem, suffix });
}

fn runShot(init: std.process.Init, o: Options, path: []const u8) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    for ([_]struct { f32, []const u8 }{ .{ 1, "" }, .{ 2, "2x" } }) |scale| {
        const pixels: [2]f32 = .{ 1280 * scale[0], 720 * scale[0] };
        var target = try gpu.Offscreen.init(device, @intFromFloat(pixels[0]), @intFromFloat(pixels[1]));
        defer target.deinit();
        // The shot edits a copy of the project: it shows a value just saved.
        const copy = try std.fs.path.join(init.gpa, &.{ o.scratch, "ui-editor-shot" });
        defer init.gpa.free(copy);
        const project = try copyProject(init.gpa, init.io, o.startProject(), copy);
        defer init.gpa.free(project);
        var so = o;
        so.project = project;
        const ed = try Editor.create(init.gpa, init.io, .mouse, so);
        defer ed.destroy();
        ed.setView(pixels, scale[0]);
        var gfx = try Gfx.init(init.gpa, init.io, device, &drawer, ed);
        defer gfx.deinit(&drawer);
        try ed.step(0.1);
        try ed.zoomFit();
        // The shot shows a selected node and one under the pointer.
        for ([_][]const u8{ "Main/Rest/Mid/Canvas", "Tree" }) |path_try| {
            if (try ed.selectPath(path_try)) break;
        } else if (ed.src.items.len > 1) try ed.select(1, false);
        if (o.shot_node) |p| if (!try ed.selectPath(p)) std.debug.print("ui-editor: --shot-node {s}: no such node\n", .{p});
        // An edit shows in the inspector and the status bar; a px-sized selection shows its handles. A previewed state records it.
        try ed.step(0.1);
        // An asset shot (--shot-node) shows the inspector as it is: no state, no edit.
        const plain = o.shot_node != null or o.shot_timeline;
        if (!plain) try ed.stateAdd();
        if (!plain) try ed.controls.selectTab(ed.ids.tabs, 1);
        if (!plain) if (ed.sel) |sel| if (ed.src.items[sel].rt != none) {
            const x = ed.doc.runtime.nodes[ed.src.items[sel].rt].p.offset[0];
            const ops = [_]Op{.{ .prop = .x, .value = .{ .number = x + 6 } }};
            _ = ed.commit(sel, &ops, "Set X") catch |err| ed.refuse("Set X", err);
        };
        if (ed.doc_live) {
            const p = try ed.docToEditor(ed.canvas[0] * 0.2, ed.canvas[1] * 0.4);
            try ed.hoverAt(p[0], p[1]);
        }
        try ed.step(0.1);
        try ed.step(0.1);
        if (o.shot_lang) |name| try ed.shotLanguage(name);
        if (o.shot_pick) |kind| if (ed.sel) |sel| try ed.openAssetPop(kind, sel);
        if (o.shot_timeline) {
            try ed.controls.selectTab(ed.tl.ids.tabs, 1);
            try ed.step(0.1);
            const first: tlm.Item = .{ .block = .{ .track = 0, .block = 0 } };
            if (ed.tl.model.barOf(first) != null) {
                try ed.tl.select(first, true);
                try ed.tlSelChanged();
            }
            try ed.tlSeek(ed.tl.model.length * 0.3);
            ed.tl.rec = true;
            try ed.controls.setChecked(ed.tl.ids.rec, true);
            try ed.rebuildProps();
        }
        try ed.step(0.1);
        try ed.step(0.1);
        gfx.syncMaterials(&drawer, ed);
        const display = try gfx.frame(&drawer, ed);
        const stats = try drawer.render(target, display);
        try drawer.wait();
        const out = try stagePath(init.arena.allocator(), path, scale[1]);
        if (std.fs.path.dirname(out)) |dir| if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(init.io, dir);
        const path_z = try init.arena.allocator().allocSentinel(u8, out.len, 0);
        @memcpy(path_z, out);
        try target.writePng(init.gpa, path_z);
        std.debug.print("ui-editor: {d} layers, {d} draws on {s}, wrote {s}\n", .{ display.layers.len, stats.draws, device.name(), out });
    }
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

const editkit_source = "tools/editkit";

/// Whether `inner` is `outer` or lies below it (canonical absolute paths).
fn withinPath(outer: []const u8, inner: []const u8) bool {
    if (std.mem.eql(u8, outer, inner)) return true;
    if (!std.mem.startsWith(u8, inner, outer)) return false;
    return std.mem.endsWith(u8, outer, "/") or inner[outer.len] == '/';
}

/// `realPathFileAlloc` as a plain slice (its result carries a sentinel, which a later free of a plain slice would not match).
fn realDupe(a: Allocator, io: std.Io, path: []const u8) ![]u8 {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, path, a);
    defer a.free(real);
    return a.dupe(u8, real);
}

/// The canonical absolute path `path` names, also when it does not exist yet: it is walked component by component, the
/// existing part resolved (symlinks, `..`) and the missing part kept as text. A `..` after a missing component is an error
/// (`PathThroughMissingDir`), as it is for the kernel. Nothing is created.
fn canonicalPath(a: Allocator, io: std.Io, path: []const u8) ![]u8 {
    var real: []u8 = if (std.fs.path.isAbsolute(path)) try a.dupe(u8, "/") else try realDupe(a, io, ".");
    errdefer a.free(real);
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(a);
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            // The kernel cannot walk back out of a directory that does not exist (ENOENT), but a later `createDirPath` would
            // make it first and then walk: the two would name different places. Refuse the path instead.
            if (missing.items.len != 0) return error.PathThroughMissingDir;
            const kept = try a.dupe(u8, std.fs.path.dirname(real) orelse "/");
            a.free(real);
            real = kept;
            continue;
        }
        if (missing.items.len == 0) {
            const next = try std.fs.path.join(a, &.{ real, part });
            defer a.free(next);
            if (realDupe(a, io, next)) |found| {
                a.free(real);
                real = found;
                continue;
            } else |err| switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => |e| return e,
            }
        }
        try missing.append(a, part);
    }
    const tail = try std.mem.join(a, "/", missing.items);
    defer a.free(tail);
    const out = try std.fs.path.join(a, &.{ real, tail });
    a.free(real);
    return out;
}

/// The user's home directory (set by `main`): a copy is never made over it or over a directory that holds it.
var protected_home: ?[]const u8 = null;
/// Marks a directory the editor made as a copy: only such a directory is ever deleted to be replaced. Not a `.ui.zon`, not an
/// asset: the scan and the bake never see it.
const copy_marker = ".ui-editor-copy";

fn copyExplain(err: anyerror) []const u8 {
    return switch (err) {
        error.CopyOverlapsSource => "the destination is the project, lies inside it or contains it",
        error.CopyDestinationNotEmpty => "the destination exists, is not empty and is not a copy made by the editor (nothing was deleted)",
        error.CopyDestinationNotDirectory => "the destination is an existing file",
        error.CopyDestinationIsLink => "the destination is a symlink",
        error.PathThroughMissingDir => "the destination goes back out (..) of a directory that does not exist",
        error.CopyDestinationProtected => "the destination is, or contains, the working directory or the home directory",
        else => @errorName(err),
    };
}

/// Copies the files of directory `from` into `to`, which then holds a marker file. A destination that does not exist is
/// made, an empty one is reused, one holding the marker (a copy of an earlier run) is deleted and made again; anything else
/// is refused untouched (`CopyDestinationNotEmpty`), as is the source itself, a directory inside or around it, a regular
/// file, a symlink, a path through a missing directory, and the working or home directory or any directory containing them.
/// Every file-system operation after the checks goes through the destination's canonical path and, for the delete, through
/// a handle on its parent, so what was checked is what is changed.
fn copyTree(a: Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const src_real = try cwd.realPathFileAlloc(io, from, a);
    defer a.free(src_real);
    const dst_real = try canonicalPath(a, io, to);
    defer a.free(dst_real);
    if (withinPath(src_real, dst_real) or withinPath(dst_real, src_real)) return error.CopyOverlapsSource;
    const here = try cwd.realPathFileAlloc(io, ".", a);
    defer a.free(here);
    if (withinPath(dst_real, here)) return error.CopyDestinationProtected;
    if (protected_home) |home| {
        const home_real = cwd.realPathFileAlloc(io, home, a) catch null;
        defer if (home_real) |h| a.free(h);
        if (home_real) |h| if (withinPath(dst_real, h)) return error.CopyDestinationProtected;
    }
    // `dst_real` is not the filesystem root here (that contains the working directory), so it has a parent and a name.
    const parent_path = std.fs.path.dirname(dst_real) orelse return error.CopyDestinationProtected;
    const base = std.fs.path.basename(dst_real);
    try cwd.createDirPath(io, parent_path);
    var parent = try cwd.openDir(io, parent_path, .{});
    defer parent.close(io);
    // Whether the destination is made (again): not for an empty directory, which is reused.
    var make = false;
    if (parent.statFile(io, base, .{ .follow_symlinks = false })) |st| switch (st.kind) {
        .sym_link => return error.CopyDestinationIsLink,
        .directory => {
            var dir = try parent.openDir(io, base, .{ .iterate = true, .follow_symlinks = false });
            defer dir.close(io);
            if (dir.access(io, copy_marker, .{})) |_| {
                make = true;
            } else |_| {
                var it = dir.iterate();
                if (try it.next(io) != null) return error.CopyDestinationNotEmpty;
            }
        },
        else => return error.CopyDestinationNotDirectory,
    } else |err| switch (err) {
        error.FileNotFound => make = true,
        else => |e| return e,
    }
    // A copy of an earlier run goes (the handle on its parent names it).
    if (make) {
        try parent.deleteTree(io, base);
        try parent.createDir(io, base, .default_dir);
    }
    var dst = try parent.openDir(io, base, .{ .follow_symlinks = false });
    defer dst.close(io);
    try dst.writeFile(io, .{ .sub_path = copy_marker, .data = "A copy made by the UI editor: the next copy to this directory replaces it.\n" });
    var src = try cwd.openDir(io, from, .{ .iterate = true });
    defer src.close(io);
    var walk = try src.walk(a);
    defer walk.deinit();
    while (try walk.next(io)) |entry| {
        if (entry.kind != .file or std.mem.eql(u8, entry.path, copy_marker)) continue;
        const bytes = try src.readFileAlloc(io, entry.path, a, .limited(16 << 20));
        defer a.free(bytes);
        if (std.fs.path.dirname(entry.path)) |dir| try dst.createDirPath(io, dir);
        try dst.writeFile(io, .{ .sub_path = entry.path, .data = bytes });
    }
}

/// The copy a run edits. With `keep` (the implied copy of the default project) a copy that is already there (it holds the
/// marker) is reused, so the last session's edits survive a restart, and one is made only when missing; without it (an
/// explicit `--copy-to`) the copy is made again. `reused` tells which.
fn prepareCopy(a: Allocator, io: std.Io, from: []const u8, dst: []const u8, keep: bool) !struct { project: []u8, reused: bool } {
    if (keep) {
        const marker = try std.fs.path.join(a, &.{ dst, copy_marker });
        defer a.free(marker);
        if (std.Io.Dir.cwd().access(io, marker, .{})) |_| {
            return .{ .project = try a.dupe(u8, dst), .reused = true };
        } else |_| {}
    }
    return .{ .project = try copyProject(a, io, from, dst), .reused = false };
}

/// Copies the project `from` (a directory, or a `.ui.zon` file: its directory) to `to`, and returns what to open there: `to`,
/// or the same-named document inside it for a file. The caller frees it.
fn copyProject(a: Allocator, io: std.Io, from: []const u8, to: []const u8) ![]u8 {
    if (!std.mem.endsWith(u8, from, ".ui.zon")) {
        try copyTree(a, io, from, to);
        return a.dupe(u8, to);
    }
    try copyTree(a, io, std.fs.path.dirname(from) orelse ".", to);
    return std.fs.path.join(a, &.{ to, std.fs.path.basename(from) });
}

const Check = struct {
    a: Allocator,
    io: std.Io,
    ed: *Editor,
    /// The scratch directory of the run.
    root: []const u8 = "",
    /// The counting allocator behind `ed`, to measure previews with.
    counter: ?*std.testing.FailingAllocator = null,
    mark: [2]usize = .{ 0, 0 },
    phase: []const u8 = "",
    measured_bytes: usize = 0,
    measured_calls: usize = 0,
    passed: usize = 0,
    failed: usize = 0,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("ui-editor check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn near(c: *Check, want: f32, got: f32, what: []const u8) void {
        c.expect(@abs(want - got) < 1.01, "{s} is {d}, wanted {d}", .{ what, got, want });
    }

    fn nearf(c: *Check, want: f32, got: f32, what: []const u8) void {
        c.expect(@abs(want - got) < 0.001, "{s} is {d}, wanted {d}", .{ what, got, want });
    }

    fn sel(c: *Check) []const u8 {
        return c.ed.selectedPath() orelse "<none>";
    }

    fn expectSel(c: *Check, want: []const u8, what: []const u8) void {
        c.expect(std.mem.eql(u8, c.sel(), want), "{s}: selected \"{s}\", wanted \"{s}\"", .{ what, c.sel(), want });
    }

    fn docText(c: *Check, path: []const u8) []const u8 {
        const rt = &c.ed.doc.runtime;
        const n = rt.readNode(rt.find(path) orelse return "<missing>") orelse return "<missing>";
        return if (n.p.text) |t| switch (t.str) {
            .literal => |s| s,
            else => "<non-literal>",
        } else "<no text>";
    }

    fn rect(c: *Check, id: Id) !ui.draw.Rect {
        return (try c.ed.screen.read(id)).rect;
    }

    /// The editor pixel at the middle of X's number field in the inspector grid, scrolled into view.
    fn xFieldAt(c: *Check) ![2]f32 {
        const r = try c.rect(try c.rowPart(try c.propRow("X"), "Num1"));
        return ui.layout.canvasToDevice(&c.ed.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
    }

    fn logHas(c: *Check, needle: []const u8) bool {
        for (c.ed.log.items) |l| if (std.mem.indexOf(u8, l, needle) != null) return true;
        return false;
    }

    /// One frame of everything but the GPU: step, collect both screens, take the text uploads.
    fn frame(c: *Check, dt: f32) !void {
        const ed = c.ed;
        try ed.step(dt);
        if (ed.doc_live) _ = try ed.doc.collect();
        _ = try ed.screen.collect();
        _ = ed.engine.apiEngine().takeUploads();
    }

    fn copyDir(c: *Check, from: []const u8, to: []const u8) !void {
        try copyTree(c.a, c.io, from, to);
    }

    fn rewrite(c: *Check, path: []const u8, from: []const u8, to: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        const src = try cwd.readFileAlloc(c.io, path, c.a, .limited(16 << 20));
        defer c.a.free(src);
        const at = std.mem.indexOf(u8, src, from) orelse return error.PatternMissing;
        const out = try std.mem.concat(c.a, u8, &.{ src[0..at], to, src[at + from.len ..] });
        defer c.a.free(out);
        try cwd.writeFile(c.io, .{ .sub_path = path, .data = out });
    }

    fn clickDoc(c: *Check, x: f32, y: f32) !void {
        const p = try c.ed.docToEditor(x, y);
        try c.ed.click(p[0], p[1]);
    }

    fn clickRow(c: *Check, list: Id, index: u32) !void {
        const row = c.ed.controls.rowNode(list, index) orelse return error.NoRow;
        const r = try c.rect(row);
        const p = ui.layout.canvasToDevice(&c.ed.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
        try c.ed.click(p[0], p[1]);
    }

    fn clickNode(c: *Check, path: []const u8) !void {
        const r = try c.rect(c.ed.find(path));
        const p = ui.layout.canvasToDevice(&c.ed.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
        try c.ed.click(p[0], p[1]);
    }

    /// The centre of source node `path` in document pixels.
    fn centreOf(c: *Check, path: []const u8) ![2]f32 {
        const ed = c.ed;
        const s = ed.findPath(path) orelse return error.NoSuchPath;
        const info = try ed.doc.read(ed.doc.runtime.publicId(ed.src.items[s].rt));
        const d = ui.layout.canvasToDevice(&ed.doc.runtime, .{ info.rect.x + info.rect.w / 2, info.rect.y + info.rect.h / 2 });
        return d;
    }

    // ── the timeline dock (M7) ──

    /// The editor pixel at `frac` (0 to 1) along bar `bar` of the dock, `dx` pixels further.
    fn barPoint(c: *Check, bar: u32, frac: f32, dx: f32) ![2]f32 {
        const d = &c.ed.tl;
        const lanes = try c.rect(d.ids.lanes);
        const row = d.model.srcs.items[bar].row;
        const r = d.rows.barRect(d.model.bars.items[bar], @as(f32, @floatFromInt(row - d.rows.first)) * tlm.row_h);
        return ui.layout.canvasToDevice(&c.ed.screen.runtime, .{ lanes.x + r.x + r.w * frac + dx, lanes.y + r.y + r.h / 2 });
    }

    /// The bar of block `block` of track `track`.
    fn blockBar(c: *Check, track: u32, block: u32) !u32 {
        return c.ed.tl.model.barOf(.{ .block = .{ .track = track, .block = block } }) orelse error.NoSuchBar;
    }

    /// A press at `from`, moves to `dx` pixels right of it in steps, and a release: one drag in the dock.
    fn tlDrag(c: *Check, from: [2]f32, dx: f32, alt: bool) !void {
        const ed = c.ed;
        ed.controls.setPointerMods(.{ .alt = alt });
        defer ed.controls.setPointerMods(.{});
        try ed.down(from[0], from[1]);
        for (1..5) |k| {
            try ed.move(from[0] + dx * @as(f32, @floatFromInt(k)) / 4, from[1]);
            try c.frame(0.016);
        }
        try ed.up(from[0] + dx, from[1]);
        try c.frame(0.016);
    }

    /// The clip `open` as the file holds it now.
    fn openClip(c: *Check, file: []const u8, model: *tlm.Model) ![]u8 {
        const text = try c.fileNow(file);
        try model.load(text, "open");
        return text;
    }

    fn timeline(c: *Check, file: []const u8) !void {
        const ed = c.ed;
        const d = &ed.tl;
        var m = tlm.Model.init(c.a);
        defer m.deinit();
        try ed.controls.selectTab(d.ids.tabs, 1);
        try c.frame(0.1);
        try c.frame(0.1);
        c.expect(ed.tlActive() and d.handle != null, "the Timeline tab shows and plays the clip paused", .{});
        c.expect(std.mem.eql(u8, d.clip_name.items, "open") and d.model.rows.items.len == 6, "clip open: 4 tracks, a use and the events ({d} rows)", .{d.model.rows.items.len});
        c.expect(d.model.bars.items.len == 10, "10 bars ({d})", .{d.model.bars.items.len});
        c.expect(d.model.rows.items[4].kind == .use and std.mem.eql(u8, d.model.labels.items[4], "use pop on Item"), "the use is one grouped row ({s})", .{d.model.labels.items[4]});
        c.nearf(0.9, d.model.bars.items[c.blockBar(1, 0) catch 0].start, "the lid's wobble starts on mark burst (land + 0.5)");
        const scale = d.rows.ruler.scale;
        c.expect(scale > 50, "the ruler fits the clip ({d} px/s)", .{scale});

        // Scrub on the ruler: the canvas shows the pose there.
        {
            const ruler = try c.rect(d.ids.ruler);
            const at = ui.layout.canvasToDevice(&ed.screen.runtime, .{ ruler.x + d.rows.ruler.x(0.2), ruler.y + 10 });
            try ed.down(at[0], at[1]);
            try ed.up(at[0], at[1]);
            try c.frame(0.016);
            c.nearf(0.2, d.playhead, "a press on the ruler moves the playhead");
            const chest = ed.doc.runtime.nodes[ed.doc.runtime.slot(ed.doc.runtime.find("Chest").?).?].paint.dy;
            c.nearf(-105, chest, "the chest is part way down at 0.2 s (in_quad from -140)");
        }

        // Move: Glow's second block (at 1.5) 0.2 s left, snapping off (Alt).
        const glow2 = try c.blockBar(2, 1);
        try c.tlDrag(try c.barPoint(glow2, 0.5, 0), -0.2 * scale, true);
        var text = try c.openClip(file, &m);
        c.expect(std.mem.indexOf(u8, text, ".{ .at = 1.3, .dur = 0.5, .to = 120 }") != null, "a dragged block is written at its new time", .{});
        c.a.free(text);
        // Snap: dragged to 3 px past the end of the block before it, it lands on that end.
        try c.tlDrag(try c.barPoint(try c.blockBar(2, 1), 0.5, 0), -0.1 * scale + 3, false);
        text = try c.openClip(file, &m);
        c.expect(std.mem.indexOf(u8, text, ".{ .at = 1.2, .dur = 0.5, .to = 120 }") != null, "a drag near an edge snaps to it", .{});
        c.a.free(text);
        // Trim the end: the start stays.
        const before_trim = try c.fileNow(file);
        defer c.a.free(before_trim);
        try c.tlDrag(try c.barPoint(try c.blockBar(2, 1), 1, -2), 0.1 * scale, true);
        text = try c.openClip(file, &m);
        c.expect(std.mem.indexOf(u8, text, ".{ .at = 1.2, .dur = 0.6, .to = 120 }") != null, "trimming the end changes only the duration", .{});
        c.a.free(text);
        // Undo and redo the trim.
        try ed.stepHistory(true);
        text = try c.fileNow(file);
        c.expect(std.mem.eql(u8, text, before_trim), "undo takes the trim back", .{});
        c.a.free(text);
        try ed.stepHistory(false);
        text = try c.openClip(file, &m);
        c.expect(std.mem.indexOf(u8, text, ".dur = 0.6, .to = 120") != null, "redo trims again", .{});
        c.a.free(text);
        // A block on a mark keeps it: only the offset changes.
        try c.tlDrag(try c.barPoint(try c.blockBar(0, 2), 0.5, 0), 0.05 * scale, true);
        text = try c.openClip(file, &m);
        c.expect(std.mem.indexOf(u8, text, ".{ .at = .{ \"land\", 0.25 }, .dur = 0.3, .to = 0, .ease = .out_back }") != null, "a block on a mark moves its offset", .{});
        c.a.free(text);
        // Dragging a mark moves what is on it; a mark set from another keeps that one.
        {
            const ruler = try c.rect(d.ids.ruler);
            const at = ui.layout.canvasToDevice(&ed.screen.runtime, .{ ruler.x + d.rows.ruler.x(0.9), ruler.y + 10 });
            ed.controls.setPointerMods(.{ .alt = true });
            try ed.down(at[0], at[1]);
            try ed.move(at[0] - 0.1 * scale, at[1]);
            try ed.up(at[0] - 0.1 * scale, at[1]);
            ed.controls.setPointerMods(.{});
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            c.expect(std.mem.indexOf(u8, text, ".burst = .{ \"land\", 0.4 }") != null, "a dragged mark is written", .{});
            c.a.free(text);
            c.nearf(0.8, d.model.bars.items[try c.blockBar(1, 0)].start, "what sits on a mark after it moves with it");
            try ed.stepHistory(true);
            try c.frame(0.016);
            c.nearf(0.9, d.model.bars.items[try c.blockBar(1, 0)].start, "undo puts the mark back");
        }

        // Split the drop at 0.2 s: both halves keep the ease, the cut is on the value there.
        {
            const drop = try c.blockBar(0, 0);
            try ed.click((try c.barPoint(drop, 0.5, 0))[0], (try c.barPoint(drop, 0.5, 0))[1]);
            try c.frame(0.016);
            try ed.tlSeek(0.2);
            c.expect(try ed.shortcut(.{ .char = 'k' }, .{ .ctrl = true }), "Ctrl+K splits in the dock", .{});
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            c.expect(std.mem.indexOf(u8, text, ".{ .dur = 0.2, .from = -140, .to = -105, .ease = .in_quad }") != null and
                std.mem.indexOf(u8, text, ".{ .at = 0.2, .dur = 0.2, .from = -105, .to = 0, .ease = .in_quad }") != null, "a split writes two halves", .{});
            c.expect(m.rows.items[0].count == 4, "the track has one more block ({d})", .{m.rows.items[0].count});
            c.a.free(text);
        }

        // Copy Glow's first block, paste it at 0 on the same track, delete it.
        {
            const g1 = try c.blockBar(2, 0);
            const p = try c.barPoint(g1, 0.5, 0);
            try ed.click(p[0], p[1]);
            try c.frame(0.016);
            c.expect(try ed.shortcut(.{ .char = 'c' }, .{ .ctrl = true }), "Ctrl+C copies in the dock", .{});
            try ed.tlSeek(0);
            c.expect(try ed.shortcut(.{ .char = 'v' }, .{ .ctrl = true }), "Ctrl+V pastes in the dock", .{});
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            const glow = m.trackRow("Glow", "alpha").?;
            c.expect(glow.count == 3 and m.bars.items[glow.first + 2].start == 0 and m.bars.items[glow.first + 2].dur == 0.3, "the paste lands at the playhead on its track", .{});
            c.expect(std.mem.indexOf(u8, text, ".{ .dur = 0.3, .to = 200, .ease = .out_quad }") != null, "the pasted block is written with its fields", .{});
            c.a.free(text);
            const pasted = try c.blockBar(2, 2);
            const q = try c.barPoint(pasted, 0.5, 0);
            try ed.click(q[0], q[1]);
            try ed.key(.delete, .{});
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            c.expect(m.trackRow("Glow", "alpha").?.count == 2, "Delete removes the selected block", .{});
            c.a.free(text);
        }

        // Shift-click and box selection.
        {
            d.sel.clearRetainingCapacity();
            const a1 = try c.barPoint(try c.blockBar(2, 0), 0.5, 0);
            const a2 = try c.barPoint(try c.blockBar(2, 1), 0.5, 0);
            try ed.click(a1[0], a1[1]);
            ed.controls.setPointerMods(.{ .shift = true });
            try ed.click(a2[0], a2[1]);
            ed.controls.setPointerMods(.{});
            c.expect(d.sel.items.len == 2, "Shift-click adds to the selection ({d})", .{d.sel.items.len});
            const lanes = try c.rect(d.ids.lanes);
            // From empty time on the first row, back across two rows.
            const from = ui.layout.canvasToDevice(&ed.screen.runtime, .{ lanes.x + d.rows.ruler.x(1.9), lanes.y + 1 });
            const to = ui.layout.canvasToDevice(&ed.screen.runtime, .{ lanes.x + d.rows.ruler.x(0.45), lanes.y + 2 * tlm.row_h - 4 });
            try ed.down(from[0], from[1]);
            try ed.move(to[0], to[1]);
            try ed.up(to[0], to[1]);
            c.expect(d.sel.items.len == 3 and d.isSelected(.{ .block = .{ .track = 0, .block = 1 } }) and d.isSelected(.{ .block = .{ .track = 1, .block = 0 } }), "a box selects the bars it touches ({d})", .{d.sel.items.len});
            d.sel.clearRetainingCapacity();
            try ed.tlSelChanged();
        }

        // Record: inspector edits of Item key the clip at the playhead.
        {
            const before = try c.fileNow(file);
            defer c.a.free(before);
            d.rec = true;
            _ = try ed.selectPath("Item");
            const s = ed.sel.?;
            const x0 = ed.doc.runtime.nodes[ed.src.items[s].rt].p.offset[0];
            try ed.tlSeek(1);
            const ops1 = [_]Op{.{ .prop = .x, .value = .{ .number = x0 + 15 } }};
            _ = try ed.commit(s, &ops1, "Set X");
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            const ix = m.trackRow("Item", "offset_x");
            c.expect(ix != null and ix.?.count == 1 and m.bars.items[ix.?.first].start == 0 and m.bars.items[ix.?.first].dur == 1 and
                m.srcs.items[ix.?.first].block.?.shape.tween.to.number == 15, "a key on a new track tweens from the start to the playhead", .{});
            c.a.free(text);
            c.nearf(x0, ed.doc.runtime.nodes[ed.src.items[ed.sel.?].rt].p.offset[0], "the authored X does not change while recording");
            try ed.tlSeek(1.5);
            const x1 = ed.doc.runtime.nodes[ed.src.items[ed.sel.?].rt].p.offset[0];
            const ops2 = [_]Op{.{ .prop = .x, .value = .{ .number = x1 + 15 } }};
            _ = try ed.commit(ed.sel.?, &ops2, "Set X");
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            c.expect(std.mem.indexOf(u8, text, ".{ .at = 1, .dur = 0.5, .to = 30 }") != null, "a later key adds a tween from the last one", .{});
            c.a.free(text);
            // Inside a tween: it is cut at the playhead, on the shown value plus the change.
            try ed.tlSeek(1.2);
            const shown = ed.doc.runtime.nodes[ed.src.items[ed.sel.?].rt].paint.dx;
            c.nearf(21, shown, "the clip shows 21 px at 1.2 s");
            const ops3 = [_]Op{.{ .prop = .x, .value = .{ .number = x1 + 5 } }};
            _ = try ed.commit(ed.sel.?, &ops3, "Set X");
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            c.expect(std.mem.indexOf(u8, text, ".{ .at = 1, .dur = 0.2, .to = 26 }") != null and std.mem.indexOf(u8, text, ".{ .at = 1.2, .dur = 0.3, .to = 30 }") != null, "a key inside a tween cuts it", .{});
            c.a.free(text);
            // A key at the end of a block sets its `to`.
            _ = try ed.selectPath("Glow");
            try ed.tlSeek(1.2);
            const ops4 = [_]Op{.{ .prop = .alpha, .value = .{ .byte = 150 } }};
            _ = try ed.commit(ed.sel.?, &ops4, "Set Alpha");
            try c.frame(0.016);
            text = try c.openClip(file, &m);
            c.expect(std.mem.indexOf(u8, text, ".{ .at = \"burst\", .dur = 0.3, .to = 150, .ease = .out_quad }") != null, "a key at a block's end sets its to", .{});
            c.a.free(text);
            for (0..4) |_| try ed.stepHistory(true);
            text = try c.fileNow(file);
            c.expect(std.mem.eql(u8, text, before), "undo takes every recorded key back", .{});
            c.a.free(text);
            d.rec = false;
            try c.frame(0.016);
        }

        // Play: no allocation per frame once warm.
        {
            try ed.tlSeek(0);
            try ed.tlTogglePlay();
            for (0..90) |_| try c.frame(0.016);
            c.phase = "timeline play";
            c.measure(.begin);
            for (0..120) |_| try c.frame(0.016);
            c.measure(.end);
            c.expect(d.playing and d.loop, "the clip plays in a loop", .{});
            c.expect(c.measured_bytes == 0 and c.measured_calls == 0, "playing allocates nothing per frame ({d} bytes in {d} calls)", .{ c.measured_bytes, c.measured_calls });
            try ed.tlTogglePlay();
        }

        // The States tab: a transition that names a clip plays it when scrubbed.
        {
            try ed.controls.selectTab(d.ids.tabs, 0);
            try c.frame(0.016);
            c.expect(d.handle == null, "leaving the Timeline tab stops the preview", .{});
            try ed.pickState("look", "opened");
            try c.frame(0.016);
            c.nearf(2, ed.scrubSpan(), "the scrub spans the clip");
            const chest = ed.doc.runtime.slot(ed.doc.runtime.find("Chest").?).?;
            c.nearf(0, ed.doc.runtime.nodes[chest].paint.dy, "the previewed state shows the clip's end");
            try ed.onSlider(0.1);
            c.expect(ed.doc.runtime.nodes[chest].paint.dy < -50, "scrubbing a state plays its clip ({d})", .{ed.doc.runtime.nodes[chest].paint.dy});
            try ed.scrubEnd();
            c.nearf(0, ed.doc.runtime.nodes[chest].paint.dy, "the end of the scrub shows the clip's end");
        }

        // A row the clip drives is marked, not overridden, and shows the authored value while Rec is off.
        {
            try ed.controls.selectTab(d.ids.tabs, 1);
            try c.frame(0.016);
            _ = try ed.selectPath("Glow");
            try ed.tlSeek(1.2);
            try ed.rebuildProps();
            const glow = ed.doc.runtime.slot(ed.doc.runtime.find("Glow").?).?;
            c.expect(ed.doc.runtime.nodes[glow].p.alpha > 100, "the canvas shows the clip's alpha ({d})", .{ed.doc.runtime.nodes[glow].p.alpha});
            const row = for (ed.props.items) |p| {
                if (std.mem.eql(u8, p.name, "Alpha")) break p;
            } else null;
            c.expect(row != null and row.?.driven and !row.?.overridden and row.?.value.int == 0, "the Alpha row is driven, not overridden, and shows the authored 0", .{});
        }

        // Clip glint: material parameters, a sub-millisecond split, a named curve, a press while a grid field is open.
        {
            try ed.tlOpenClip("glint");
            try c.frame(0.016);
            c.expect(d.model.rows.items.len == 3 and std.mem.eql(u8, d.model.labels.items[0], "Glow material.amount") and
                d.model.trackRow("Glow", "material.core") != null, "each material parameter is a row of its own, spelled material.NAME ({d} rows)", .{d.model.rows.items.len});
            const sc = d.rows.ruler.scale;
            // A move keeps `.dur` as written.
            try c.tlDrag(try c.barPoint(try c.blockBar(0, 0), 0.5, 0), 0.1 * sc, true);
            text = try c.fileNow(file);
            c.expect(std.mem.indexOf(u8, text, ".{ .dur = 0.50, .from = 0, .to = 1, .at = 0.1 }") != null, "a move leaves .dur as written", .{});
            c.a.free(text);
            try ed.stepHistory(true);
            try c.frame(0.016);
            // Copy and paste stay on the parameter's own track.
            const amount = try c.barPoint(try c.blockBar(0, 0), 0.5, 0);
            try ed.click(amount[0], amount[1]);
            try c.frame(0.016);
            c.expect(try ed.shortcut(.{ .char = 'c' }, .{ .ctrl = true }), "Ctrl+C copies a material block", .{});
            try ed.tlSeek(0.5);
            c.expect(try ed.shortcut(.{ .char = 'v' }, .{ .ctrl = true }), "Ctrl+V pastes it", .{});
            try c.frame(0.016);
            c.expect(d.model.trackRow("Glow", "material.amount").?.count == 2 and d.model.trackRow("Glow", "material.core").?.count == 1, "the paste lands on material.amount only", .{});
            text = try c.fileNow(file);
            c.expect(std.mem.indexOf(u8, text, ".{ .at = 0.5, .dur = 0.5, .from = 0, .to = 1 }") != null, "the pasted material block is written", .{});
            c.a.free(text);
            try ed.stepHistory(true);
            try c.frame(0.016);
            // A block at a sub-millisecond time splits into halves that meet, which the bake takes.
            const core = try c.barPoint(try c.blockBar(1, 0), 0.5, 0);
            try ed.click(core[0], core[1]);
            try ed.tlSeek(0.25);
            c.expect(try ed.shortcut(.{ .char = 'k' }, .{ .ctrl = true }), "Ctrl+K splits the sub-millisecond block", .{});
            try c.frame(0.016);
            const core_row = d.model.trackRow("Glow", "material.core").?;
            c.expect(core_row.count == 2, "the split is written and bakes ({d} blocks)", .{core_row.count});
            if (core_row.count == 2) {
                const b0 = d.model.bars.items[core_row.first];
                const b1 = d.model.bars.items[core_row.first + 1];
                c.expect(b0.end() <= b1.start and b1.start == 0.25, "the halves meet at the rounded cut ({d} to {d})", .{ b0.end(), b1.start });
            }
            try ed.stepHistory(true);
            try c.frame(0.016);
            // A block on a named curve is not cut.
            const before = try c.fileNow(file);
            defer c.a.free(before);
            const soft = try c.barPoint(try c.blockBar(2, 0), 0.5, 0);
            try ed.click(soft[0], soft[1]);
            try ed.tlSeek(0.5);
            _ = try ed.shortcut(.{ .char = 'k' }, .{ .ctrl = true });
            text = try c.fileNow(file);
            c.expect(std.mem.eql(u8, text, before) and c.logHas("nothing to split"), "a block on a named curve is not split", .{});
            c.a.free(text);
            // A press in the lanes cancels an open value editor of the block grid: Enter then writes nothing.
            const amount2 = try c.barPoint(try c.blockBar(0, 0), 0.5, 0);
            try ed.click(amount2[0], amount2[1]);
            try c.frame(0.016);
            const to_row: ?u32 = for (d.props.items, 0..) |p, i| {
                if (std.mem.eql(u8, p.name, "To")) break @intCast(i);
            } else null;
            c.expect(to_row != null, "the grid has a To row", .{});
            if (to_row) |ti| {
                try ed.beginPropEdit(d.ids.grid, ti, 0);
                c.expect(ed.editing != null, "the To field opens its editor", .{});
                ed.prop_input.setValue("7");
                const other = try c.barPoint(try c.blockBar(1, 0), 0.5, 0);
                try ed.click(other[0], other[1]);
                try c.frame(0.016);
                c.expect(ed.editing == null, "a press in the lanes closes the editor", .{});
                try ed.key(.enter, .{});
                try c.frame(0.016);
                text = try c.fileNow(file);
                c.expect(std.mem.eql(u8, text, before), "Enter after the press writes nothing", .{});
                c.a.free(text);
            }
        }

        // Record a flag and a tile offset: a flag is always a step, a tile offset a pair.
        {
            const before = try c.fileNow(file);
            defer c.a.free(before);
            d.rec = true;
            _ = try ed.selectPath("Floor");
            try ed.tlSeek(0.5);
            const tile = [_]Op{.{ .prop = .tile_offset, .value = .{ .pair = .{ 0.25, 0 } } }};
            _ = try ed.commit(ed.sel.?, &tile, "Set Offset");
            try c.frame(0.016);
            var row = d.model.trackRow("Floor", "tile_offset");
            c.expect(row != null and row.?.count == 1 and d.model.srcs.items[row.?.first].block.?.shape.tween.to.pair[0] == 0.25, "a tile offset is keyed as a pair", .{});
            _ = try ed.selectPath("Item");
            try ed.tlSeek(0.25);
            const hide = [_]Op{.{ .prop = .visible, .value = .{ .boolean = false } }};
            _ = try ed.commit(ed.sel.?, &hide, "Set Visible");
            try c.frame(0.016);
            const show = [_]Op{.{ .prop = .visible, .value = .{ .boolean = true } }};
            _ = try ed.commit(ed.sel.?, &show, "Set Visible");
            try c.frame(0.016);
            row = d.model.trackRow("Item", "visible");
            c.expect(row != null and row.?.count == 1 and d.model.bars.items[row.?.first].kind == .step and d.model.srcs.items[row.?.first].block.?.shape.tween.to.boolean, "a flag keyed twice at one time is one step with the last value", .{});
            try ed.tlSeek(0.75);
            _ = try ed.commit(ed.sel.?, &hide, "Set Visible");
            try c.frame(0.016);
            row = d.model.trackRow("Item", "visible");
            c.expect(row != null and row.?.count == 2 and d.model.bars.items[row.?.first + 1].kind == .step and d.model.bars.items[row.?.first + 1].start == 0.75, "a later flag key is a step at the playhead", .{});
            for (0..4) |_| try ed.stepHistory(true);
            text = try c.fileNow(file);
            c.expect(std.mem.eql(u8, text, before), "undo takes the flag and tile keys back", .{});
            c.a.free(text);
            d.rec = false;
            try c.frame(0.016);
        }

        // Rec off, a canvas resize of a width the clip drives starts from the authored width, not the posed one.
        {
            // The States tab's pick above left state recording on: this edit is the node's own value.
            ed.recording = false;
            try ed.tlOpenClip("grow");
            try c.frame(0.016);
            _ = try ed.selectPath("Item");
            try ed.tlSeek(1);
            try c.frame(0.016);
            const posed = try c.nodeRect("Item");
            c.near(100, posed.w, "the clip poses Item's width");
            const east = try ed.docToEditor(posed.x + posed.w, posed.y + posed.h / 2);
            try c.dragBy(east, 30 * ed.zoom * ed.doc.runtime.scale, 0, false);
            const written = try c.fileNow(file);
            defer c.a.free(written);
            c.expect(std.mem.indexOf(u8, written, "\"Item\", .size = .{ .w = 70, .h = 40 }") != null, "the resize writes the authored 40 plus the 30 dragged", .{});
            try ed.stepHistory(true);
            try c.frame(0.016);
        }
    }

    fn script(c: *Check, project: []const u8, other: []const u8) !void {
        const ed = c.ed;

        // The project and its documents.
        c.expect(ed.doc_live and std.mem.eql(u8, ed.doc_name, "EditKit"), "opens the first screen, got \"{s}\"", .{ed.doc_name});
        c.expect(ed.docs.items.len > 20 and ed.docIndex("EkListRow") != null, "the project lists its documents ({d})", .{ed.docs.items.len});
        c.near(1280, ed.canvas[0], "document canvas width");
        c.near(720, ed.canvas[1], "document canvas height");
        c.expect(ed.nodes.items.len == ed.src.items.len and ed.src.items.len > 15, "outline has {d} source nodes", .{ed.src.items.len});
        c.expect(std.mem.eql(u8, ed.nodes.items[0].label, "Root") and ed.nodes.items[0].depth == 0, "the outline starts at the root", .{});

        // The runtime-to-source mapping: mounted children are the document's nodes, instance internals belong to the instance.
        const canvas_path = "Main/Rest/Mid/Canvas";
        const cs = ed.findPath(canvas_path) orelse return error.NoCanvasNode;
        const runtime_canvas = ed.doc.runtime.find("Main/Second/Rest/First/Mid/First/Canvas").?;
        c.expect(ed.src.items[cs].rt != none and ed.doc.runtime.publicId(ed.src.items[cs].rt) == runtime_canvas, "Main/Rest/Mid/Canvas maps to the mounted runtime node", .{});
        c.expect(ed.srcOf(ed.doc.runtime.find("Main/Second/Rest/First/Mid/First/Canvas/Hero").?) == cs, "an instance internal maps to its instance", .{});
        c.expect(std.mem.indexOf(u8, ed.nodes.items[cs].label, "[EkCanvas]") != null, "an instance is labelled with its component ({s})", .{ed.nodes.items[cs].label});

        // View: zoom and presets.
        try ed.zoomFit();
        c.expect(ed.zoom > 0.25 and ed.zoom < 1, "fit zoom {d}", .{ed.zoom});
        const stage = try c.rect(ed.ids.stage);
        c.near(@round(1280 * ed.zoom), stage.w, "stage width at the fit zoom");
        const clip = try c.rect(ed.ids.clip);
        c.expect(stage.x >= clip.x and stage.x + stage.w <= clip.x + clip.w and stage.y + stage.h <= clip.y + clip.h, "the fitted stage is inside the viewport", .{});
        try ed.runCmd(.zoom_100);
        const big = try c.rect(ed.ids.stage);
        c.near(1280, big.w, "stage width at 100%");
        const inner = try c.rect(ed.ids.inner);
        c.expect(inner.w >= big.w + 2 * margin - 1, "the scroll content holds the stage and its margin", .{});
        try c.frame(0.1);
        c.expect(ed.controls.scrollOffset(ed.ids.view) != null, "the canvas view scrolls", .{});
        try ed.zoomStep(1);
        c.nearf(1.25, ed.zoom, "zoom in from 100%");
        try ed.zoomStep(-1);
        try ed.zoomStep(-1);
        c.nearf(0.75, ed.zoom, "zoom out twice");
        try ed.setZoom(100);
        c.nearf(zoom_max, ed.zoom, "zoom is capped");
        try ed.setZoom(0);
        c.nearf(zoom_min, ed.zoom, "zoom has a floor");
        try ed.runCmd(.preset_1080);
        c.near(1920, ed.canvas[0], "preset 1080 width");
        c.expect(ed.tex_size[0] == 1920 and ed.tex_size[1] == 1080, "the canvas texture follows the preset", .{});
        try ed.runCmd(.preset_portrait);
        c.near(750, ed.canvas[0], "phone portrait width");
        c.near(1334, ed.canvas[1], "phone portrait height");
        try ed.runCmd(.preset_landscape);
        c.near(2340, ed.canvas[0], "phone landscape width");
        try ed.runCmd(.preset_doc);
        c.near(1280, ed.canvas[0], "back to the document canvas");
        try ed.zoomFit();

        // Click on the canvas selects the deepest source node there.
        const hero = try c.centreOf(canvas_path);
        try c.clickDoc(hero[0], hero[1]);
        c.expectSel(canvas_path, "click in the canvas panel");
        try c.clickDoc(1280 * 0.1, 720 * 0.4);
        c.expectSel("Main/Left", "click in the left panel");
        try c.clickDoc(40, 8);
        c.expectSel("MenuBar", "click in the menu bar");
        try c.clickDoc(10, 10);
        c.expect(ed.sel != null, "a click on the background selects a node", .{});

        // Hover shows the node under the pointer.
        const over = try ed.docToEditor(hero[0], hero[1]);
        try ed.hoverAt(over[0], over[1]);
        c.expect(ed.hover != null and std.mem.eql(u8, ed.src.items[ed.hover.?].path, canvas_path), "hover maps to the source node", .{});
        c.expect(ed.hover_box.shown, "the hover box shows", .{});
        try ed.step(0.01);

        // Selecting in the tree selects on the canvas: the overlay box is the node's box times the zoom.
        try ed.zoomFit();
        try ed.select(null, false);
        const left = ed.findPath("Main/Left").?;
        try ed.controls.revealNode(ed.ids.tree, left);
        try ed.step(0.01);
        try c.clickRow(ed.ids.tree, left);
        c.expectSel("Main/Left", "click in the tree");
        try c.frame(0.01);
        const want = try ed.doc.read(ed.doc.runtime.publicId(ed.src.items[left].rt));
        const stage_now = try c.rect(ed.ids.stage);
        const box = try c.rect(ed.sel_box.id);
        c.expect(ed.sel_box.shown, "the selection box shows", .{});
        c.near(stage_now.x + want.rect.x * ed.zoom, box.x, "selection box x");
        c.near(stage_now.y + want.rect.y * ed.zoom, box.y, "selection box y");
        c.near(want.rect.w * ed.zoom, box.w, "selection box width");
        c.near(want.rect.h * ed.zoom, box.h, "selection box height");
        c.expect(ed.props.items.len > 8 and std.mem.eql(u8, ed.props.items[1].name, "Name"), "the inspector lists the node's properties ({d} rows)", .{ed.props.items.len});
        var found_box = false;
        for (ed.props.items) |p| {
            if (std.mem.eql(u8, p.name, "Size")) found_box = p.value == .vec2 and @abs(p.value.vec2[0] - want.rect.w) < 0.51;
        }
        c.expect(found_box, "the inspector shows the resolved size", .{});

        // Documents: a component previews at its canvas or the default one.
        const row = ed.docIndex("EkListRow").?;
        try ed.controls.scrollToIndex(ed.ids.docs, row);
        try c.frame(0.1);
        try c.clickRow(ed.ids.docs, row);
        c.expect(std.mem.eql(u8, ed.doc_name, "EkListRow"), "a click in the document list opens it (\"{s}\")", .{ed.doc_name});
        c.near(default_canvas[0], ed.canvas[0], "component canvas width");
        c.expect(ed.sel == null and ed.src.items.len == 4, "a component's outline: {d} nodes", .{ed.src.items.len});
        try ed.openDoc("EditKit");
        c.expect(std.mem.eql(u8, ed.doc_name, "EditKit"), "back to EditKit", .{});

        // Reload: an edit shows, the selection stays by path.
        try ed.zoomFit();
        try ed.select(ed.findPath(canvas_path), false);
        const kit_file = try std.fs.path.join(c.a, &.{ project, "EditKit.ui.zon" });
        defer c.a.free(kit_file);
        c.expect(std.mem.eql(u8, c.docText("Status"), "Ready"), "the status text is the source's", .{});
        try c.rewrite(kit_file, "\"Ready\"", "\"Edited by the check\"");
        try c.checkReloadNow();
        c.expect(std.mem.eql(u8, c.docText("Status"), "Edited by the check"), "a source edit reloads the view (\"{s}\")", .{c.docText("Status")});
        c.expectSel(canvas_path, "the selection survives a reload");
        c.expect(ed.sel_box.shown, "the selection box shows after the reload", .{});
        c.expect(c.logHas("reloaded"), "the console reports the reload", .{});
        c.expect(!ed.last_report.structure_changed, "a text edit does not change the structure", .{});
        // Folding carries over a reload, and the selection comes back without the tree scrolling to it.
        try ed.select(ed.findPath("Bg"), false);
        const mid = ed.findPath("Main/Rest/Mid").?;
        try ed.controls.expandNode(ed.ids.tree, mid, false);
        try c.frame(0.1);
        try c.rewrite(kit_file, "\"GabKit editor skin  -  13 px\"", "\"Hint edited\"");
        try c.checkReloadNow();
        c.expect(!ed.nodes.items[ed.findPath("Main/Rest/Mid").?].expanded, "a folded node stays folded after a reload", .{});
        c.expectSel("Bg", "the selection stays after folding");
        // A selection under a folded ancestor that is not at the top: the folding stays across a reload.
        const rest = ed.findPath("Main/Rest").?;
        try ed.controls.expandNode(ed.ids.tree, rest, false);
        try ed.handleEvents();
        try ed.selectEx(ed.findPath(canvas_path), false, false);
        c.expectSel(canvas_path, "a selection under a folded node");
        try c.rewrite(kit_file, "\"Hint edited\"", "\"Hint edited again\"");
        try c.checkReloadNow();
        c.expect(!ed.nodes.items[ed.findPath("Main/Rest").?].expanded, "a folded ancestor of the selection stays folded", .{});
        c.expectSel(canvas_path, "the selection under a folded node survives a reload");
        try ed.select(ed.findPath(canvas_path), false);
        // A structural edit: a new node.
        const before = ed.src.items.len;
        try c.rewrite(kit_file, ".{ .name = \"StatusBg\"", ".{ .name = \"Extra\", .size = .{ .w = 10, .h = 10 }, .offset = .{ 4, 4 } },\n            .{ .name = \"StatusBg\"");
        try c.checkReloadNow();
        c.expect(ed.src.items.len == before + 1, "a new node shows in the outline ({d} -> {d})", .{ before, ed.src.items.len });
        c.expect(ed.last_report.structure_changed, "the report says the structure changed", .{});
        c.expectSel(canvas_path, "the selection survives a structural reload");
        // A node that is renamed leaves the selection empty.
        try c.rewrite(kit_file, ".{ .name = \"Canvas\", .instance", ".{ .name = \"Canvas2\", .instance");
        try c.checkReloadNow();
        c.expect(ed.sel == null and ed.findPath("Main/Rest/Mid/Canvas2") != null, "a renamed node drops the selection", .{});
        try c.rewrite(kit_file, "\"Canvas2\"", "\"Canvas\"");
        try c.checkReloadNow();
        // A broken file keeps the last good view and prints the error.
        const logs = ed.log.items.len;
        try c.rewrite(kit_file, ".kind = .screen,", ".kind = .screen, .bogus_field = 1,");
        try c.checkReloadNow();
        c.expect(ed.log.items.len > logs + 1 and c.logHas("reload failed"), "a failed bake is reported in the console", .{});
        c.expect(std.mem.eql(u8, c.docText("Status"), "Edited by the check") and ed.doc_live, "a failed bake keeps the last good view", .{});
        try c.rewrite(kit_file, ".kind = .screen, .bogus_field = 1,", ".kind = .screen,");
        try c.checkReloadNow();
        c.expect(ed.reload.?.diagnostic() == null, "the next good bake clears the error", .{});

        // File > Open...: the menu, the path field, another project.
        try c.clickNode("MenuBar/item1");
        c.expect(ed.controls.isMenuOpen(), "File opens its menu", .{});
        try c.clickNode("Menu0/r1");
        c.expect(ed.controls.isPopupOpen(ed.ids.open_pop), "Open... shows the path field", .{});
        ed.open_field.setValue("");
        try ed.typed(other);
        try ed.key(.enter, .{});
        c.expect(!ed.controls.isPopupOpen(ed.ids.open_pop), "Enter closes the popup", .{});
        c.expect(std.mem.eql(u8, ed.dir, other) and ed.docIndex("Editor") != null, "another project opens (\"{s}\")", .{ed.dir});
        c.expect(ed.doc_live and ed.sel == null, "its first screen shows", .{});
        // A path that does not exist leaves the project as it is and says why.
        const missing = try std.fs.path.join(c.a, &.{ c.root, "does-not-exist" });
        defer c.a.free(missing);
        ed.openProject(missing, null, null) catch {};
        c.expect(std.mem.eql(u8, ed.dir, other) and c.logHas("failed"), "a bad path keeps the open project", .{});
        try ed.runCmd(.reload);
        c.expect(ed.doc_live and std.mem.eql(u8, ed.dir, other), "Reload re-bakes the project", .{});
        // The hierarchy of the dataviews screen, a tree click on a nested node.
        const tree_nodes = ed.src.items.len;
        c.expect(tree_nodes > 5, "dataviews outline: {d} nodes", .{tree_nodes});
        try ed.openProject(project, "EditKit", null);
        c.expect(std.mem.eql(u8, ed.doc_name, "EditKit"), "back to the first project", .{});

        // Reload with nothing selected keeps the document; a selection comes back.
        try ed.openProject(project, "EkListRow", null);
        try ed.select(null, false);
        try ed.runCmd(.reload);
        c.expect(ed.doc_live and std.mem.eql(u8, ed.doc_name, "EkListRow"), "Reload keeps the document with no selection (\"{s}\")", .{ed.doc_name});
        try ed.select(ed.findPath("Label"), false);
        try ed.runCmd(.reload);
        c.expectSel("Label", "Reload keeps the selection");
        try ed.openProject(project, "EditKit", null);

        // A document that fails to open leaves the editor running with nothing shown; a source change that fixes it recovers it.
        try ed.select(ed.findPath(canvas_path), false);
        const added = try std.fs.path.join(c.a, &.{ project, "NoSuchDoc.ui.zon" });
        defer c.a.free(added);
        // A leftover of an earlier run would make the document exist.
        std.Io.Dir.cwd().deleteFile(c.io, added) catch {};
        try c.checkReloadNow();
        _ = ed.openDoc("NoSuchDoc") catch {};
        c.expect(!ed.doc_live and ed.src.items.len == 0 and ed.nodes.items.len == 0 and ed.sel == null and ed.props.items.len == 0, "a failed open leaves no document", .{});
        c.expect(c.logHas("cannot create NoSuchDoc"), "the console says why", .{});
        try c.frame(0.1);
        defer std.Io.Dir.cwd().deleteFile(c.io, added) catch {};
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = added, .data = ".{ .kind = .component, .name = \"NoSuchDoc\", .root = .{ .name = \"NoSuchDoc\", .size = .{ .w = 10, .h = 10 } } }\n" });
        try c.checkReloadNow();
        c.expect(ed.doc_live and std.mem.eql(u8, ed.doc_name, "NoSuchDoc"), "a reload recreates the document that failed", .{});
        try ed.openDoc("EditKit");
        std.Io.Dir.cwd().deleteFile(c.io, added) catch {};
        try c.checkReloadNow();
        c.expect(ed.docIndex("NoSuchDoc") == null, "the document list follows a removed file", .{});

        // A reload that adds a text style opens the project again and keeps the document and the selection.
        try ed.select(ed.findPath(canvas_path), false);
        try c.rewrite(kit_file, ".{ .name = \"StatusBg\"", ".{ .name = \"Styled\", .size = .{ .w = 10, .h = 10 }, .text = .{ .style = \"check-big\", .str = \"x\", .halign = .start, .valign = .center, .wrap = .none, .tint = \"#FFFFFF\" } },\n            .{ .name = \"StatusBg\"");
        try c.checkReloadNow();
        c.expect(ed.doc_live and ed.findPath("Styled") != null, "a new text style does not stop the reload", .{});
        c.expect(if (ed.engine.apiEngine().style("check-big")) |_| true else |_| false, "the engine has the new style", .{});
        c.expect(std.mem.eql(u8, ed.doc_name, "EditKit") and ed.reload != null, "the document stays", .{});
        c.expectSel(canvas_path, "the selection survives a new style");
        c.expect(!c.logHas("rebuild the game"), "the editor never tells to rebuild the game", .{});
    }

    fn checkReloadNow(c: *Check) !void {
        try c.ed.checkReload();
        try c.frame(0.1);
    }

    // ── the inspector's editing, on a sample project ──

    fn propRow(c: *Check, name: []const u8) !u32 {
        for (c.ed.props.items, 0..) |p, i| {
            if (p.kind != .section and std.mem.eql(u8, p.name, name)) return @intCast(i);
        }
        std.debug.print("ui-editor check: no row \"{s}\"\n", .{name});
        return error.NoRow;
    }

    /// A node of grid row `index` (`Num1`, `Check`, `Text`, `Drop`, `Swatch`, `Reset`), scrolled into view.
    fn rowPart(c: *Check, index: u32, part: []const u8) !Id {
        const ed = c.ed;
        try ed.controls.scrollToIndex(ed.ids.grid, index);
        try c.frame(0.05);
        const row = ed.controls.propRowNode(ed.ids.grid, index) orelse return error.NoRow;
        return ed.screen.runtime.findFrom(row, part) orelse error.NoRowPart;
    }

    fn clickId(c: *Check, id: Id) !void {
        const r = try c.rect(id);
        const p = ui.layout.canvasToDevice(&c.ed.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
        try c.ed.click(p[0], p[1]);
    }

    /// Clicks field `part` of row `name`, types `text` into the editor that opens and presses Enter.
    fn gridType(c: *Check, name: []const u8, part: []const u8, text: []const u8) !void {
        const ed = c.ed;
        const i = try c.propRow(name);
        try c.clickId(try c.rowPart(i, part));
        c.expect(ed.editing != null, "a click on {s} opens the value editor", .{name});
        try ed.typed(text);
        try ed.key(.enter, .{});
        try c.frame(0.05);
    }

    fn nodeRect(c: *Check, path: []const u8) !ui.draw.Rect {
        const rt = &c.ed.doc.runtime;
        return (try c.ed.doc.read(rt.find(path) orelse return error.NoSuchNode)).rect;
    }

    fn nodeShown(c: *Check, path: []const u8) !bool {
        const rt = &c.ed.doc.runtime;
        return (try c.ed.doc.read(rt.find(path) orelse return error.NoSuchNode)).visible;
    }

    fn fileNow(c: *Check, path: []const u8) ![]u8 {
        return edit.readFile(c.a, c.io, path);
    }

    /// Everything outside the span of node `segs` is the same in both texts, and the texts differ.
    fn expectLocal(c: *Check, before: []const u8, after: []const u8, segs: []const []const u8, what: []const u8) void {
        var b = zon_edit.Source.init(c.a, before) catch return c.expect(false, "{s}: the old text does not parse", .{what});
        defer b.deinit();
        var a = zon_edit.Source.init(c.a, after) catch return c.expect(false, "{s}: the new text does not parse", .{what});
        defer a.deinit();
        const sb = b.nodeSpan(b.findNode(segs) orelse return c.expect(false, "{s}: node not in the old text", .{what})) orelse return;
        const sa = a.nodeSpan(a.findNode(segs) orelse return c.expect(false, "{s}: node not in the new text", .{what})) orelse return;
        const same_outside = std.mem.eql(u8, before[0..sb[0]], after[0..sa[0]]) and std.mem.eql(u8, before[sb[1]..], after[sa[1]..]);
        c.expect(same_outside and !std.mem.eql(u8, before, after), "{s}: only the node's own text changes", .{what});
    }

    /// Presses at editor pixel `from`, moves by (dx, dy) in four steps, and releases (or presses Escape first).
    fn dragBy(c: *Check, from: [2]f32, dx: f32, dy: f32, escape: bool) !void {
        const ed = c.ed;
        try ed.hoverAt(from[0], from[1]);
        try ed.down(from[0], from[1]);
        for (1..5) |k| {
            const f: f32 = @as(f32, @floatFromInt(k)) / 4;
            try ed.move(from[0] + dx * f, from[1] + dy * f);
            try c.frame(0.016);
        }
        if (escape) try ed.key(.escape, .{});
        try ed.up(from[0] + dx, from[1] + dy);
        try c.frame(0.05);
    }

    fn centreEditor(c: *Check, path: []const u8) ![2]f32 {
        const r = try c.nodeRect(path);
        return c.ed.docToEditor(r.x + r.w / 2, r.y + r.h / 2);
    }

    fn historyCount(c: *Check) usize {
        return c.ed.history.applied;
    }

    fn inspect(c: *Check, project: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        const file = try std.fs.path.join(a, &.{ project, "Panel.ui.zon" });
        defer a.free(file);
        try ed.setZoom(1);
        // The texts after each step, to undo and redo through.
        var texts: std.ArrayList([]u8) = .empty;
        defer {
            for (texts.items) |t| a.free(t);
            texts.deinit(a);
        }
        try texts.append(a, try c.fileNow(file));
        const box = [_][]const u8{ "Root", "Box" };
        const label = [_][]const u8{ "Root", "Label" };

        // x by typing.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        c.expect(ed.binds.items.len == ed.props.items.len and ed.props.items.len > 10, "the inspector rows are bound ({d})", .{ed.props.items.len});
        try c.gridType("X", "Num1", "55");
        try texts.append(a, try c.fileNow(file));
        c.expectLocal(texts.items[0], texts.items[1], &box, "x typed in the grid");
        c.near(55, (try c.nodeRect("Box")).x, "Box x after the edit");
        c.expectSel("Box", "the selection survives an inspector edit");
        c.expect(c.historyCount() == 1 and std.mem.indexOf(u8, ed.history.list.items[0].label, "Set X on Box") != null, "one undo step is recorded", .{});
        c.expect(c.logHas("saved Panel.ui.zon"), "the console says saved", .{});

        // text.
        _ = try ed.selectPath("Label");
        try c.frame(0.1);
        try c.gridType("Text", "Text", "Hi there");
        try texts.append(a, try c.fileNow(file));
        c.expectLocal(texts.items[1], texts.items[2], &label, "text typed in the grid");
        c.expect(std.mem.eql(u8, c.docText("Label"), "Hi there"), "the label shows the new text (\"{s}\")", .{c.docText("Label")});

        // tint by hex.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        try c.gridType("Tint", "Swatch", "#FF0000");
        try texts.append(a, try c.fileNow(file));
        c.expectLocal(texts.items[2], texts.items[3], &box, "tint typed as hex");
        const rt = &ed.doc.runtime;
        const tint = rt.nodes[rt.slot(rt.find("Box").?).?].p.sprite.?.tint;
        c.expect(std.ascii.eqlIgnoreCase(tint, "#FF0000"), "the sprite is tinted ({s})", .{tint});

        // visible by the check box, then reset.
        const vis = try c.propRow("Visible");
        try c.clickId(try c.rowPart(vis, "Check"));
        try c.frame(0.05);
        try texts.append(a, try c.fileNow(file));
        c.expectLocal(texts.items[3], texts.items[4], &box, "visible unchecked");
        c.expect(!try c.nodeShown("Box"), "the box is hidden", .{});
        c.expectSel("Box", "the selection survives hiding");
        const vis2 = try c.propRow("Visible");
        try c.clickId(try c.rowPart(vis2, "Reset"));
        try c.frame(0.05);
        try texts.append(a, try c.fileNow(file));
        c.expect(std.mem.eql(u8, texts.items[5], texts.items[3]), "reset takes the field back out: the text is as before", .{});
        c.expect(try c.nodeShown("Box"), "the box shows again", .{});

        // a choice.
        _ = try ed.selectPath("Label");
        try c.frame(0.1);
        const al = try c.propRow("Align");
        try c.clickId(try c.rowPart(al, "Drop"));
        c.expect(ed.controls.isPopupOpen(ed.ids.drop_pop), "the dropdown opens its list", .{});
        const pick = ed.controls.rowNode(ed.ids.drop_list, 1) orelse return error.NoRow;
        try c.clickId(pick);
        try c.frame(0.05);
        try texts.append(a, try c.fileNow(file));
        c.expectLocal(texts.items[5], texts.items[6], &label, "align chosen");
        c.expect(rt.nodes[rt.slot(rt.find("Label").?).?].p.text.?.halign == .center, "the label is centred", .{});

        // a canvas drag moves the node.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        const r0 = try c.nodeRect("Box");
        try c.dragBy(try c.centreEditor("Box"), 30, 20, false);
        try texts.append(a, try c.fileNow(file));
        c.expectLocal(texts.items[6], texts.items[7], &box, "drag move");
        const r1 = try c.nodeRect("Box");
        c.near(r0.x + 30, r1.x, "Box x after the drag");
        c.near(r0.y + 20, r1.y, "Box y after the drag");
        c.expectSel("Box", "the selection survives a drag");
        c.expect(c.historyCount() == 7, "a drag is one undo step ({d})", .{c.historyCount()});

        // the left handle resizes: the width grows, x follows.
        try c.frame(0.1);
        const left = try ed.docToEditor(r1.x, r1.y + r1.h / 2);
        c.expect(ed.handle_on[3] and ed.handle_on[4], "the east and west handles show on a px-sized node", .{});
        try c.dragBy(left, -20, 0, false);
        try texts.append(a, try c.fileNow(file));
        c.expectLocal(texts.items[7], texts.items[8], &box, "resize from the left handle");
        const r2 = try c.nodeRect("Box");
        c.near(r1.w + 20, r2.w, "Box width after the resize");
        c.near(r1.x - 20, r2.x, "Box x after the resize");
        c.near(r1.h, r2.h, "Box height is untouched");

        // undo all the way, then redo, byte for byte.
        var k: usize = texts.items.len - 1;
        while (k > 0) : (k -= 1) {
            c.expect(try ed.shortcut(.{ .char = 'z' }, .{ .ctrl = true }), "Ctrl+Z is bound", .{});
            try c.frame(0.05);
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, texts.items[k - 1]), "undo step {d} restores the text", .{k});
        }
        c.expect(c.historyCount() == 0 and ed.history.redoEntry() != null, "everything is undone", .{});
        c.expect(std.mem.indexOf(u8, ed.menu.edit[1].label, "Redo") != null and !ed.menu.edit[1].disabled and ed.menu.edit[0].disabled, "the Edit menu follows the history", .{});
        c.near(40, (try c.nodeRect("Box")).x, "Box is back where it was");
        c.expectSel("Box", "undo selects the edited node");
        for (1..texts.items.len) |j| {
            const as_redo = if (j % 2 == 0) try ed.shortcut(.{ .char = 'z' }, .{ .ctrl = true, .shift = true }) else try ed.shortcut(.{ .char = 'y' }, .{ .ctrl = true });
            c.expect(as_redo, "Ctrl+Shift+Z and Ctrl+Y are bound", .{});
            try c.frame(0.05);
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, texts.items[j]), "redo step {d} restores the text", .{j});
        }
        // A new edit after an undo drops the redo branch.
        try ed.runCmd(.undo);
        try ed.runCmd(.undo);
        c.expect(ed.history.redoEntry() != null, "two steps can be redone", .{});
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        try c.gridType("Y", "Num1", "99");
        c.expect(ed.history.redoEntry() == null and ed.history.list.items.len == texts.items.len - 2, "a new edit cuts the redo branch ({d} steps)", .{ed.history.list.items.len});

        // Soft mask: the flag row edits the file, and the two rows that depend on it appear once it is on.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        const mask_row = try c.propRow("Soft mask");
        try c.clickId(try c.rowPart(mask_row, "Check"));
        try c.frame(0.1);
        c.expect(rt.nodes[rt.slot(rt.find("Box").?).?].p.mask, "the soft mask flag is set on the node", .{});
        const invert_row = try c.propRow("Mask invert");
        try c.clickId(try c.rowPart(invert_row, "Check"));
        try c.frame(0.1);
        c.expect(rt.nodes[rt.slot(rt.find("Box").?).?].p.mask_invert, "the mask invert flag is set on the node", .{});
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.indexOf(u8, now, ".mask = true") != null and std.mem.indexOf(u8, now, ".mask_invert = true") != null, "both mask flags are written to the source", .{});
        }

        // Refusals leave the file alone and the row showing the data.
        const settled = try c.fileNow(file);
        defer a.free(settled);
        const steps = ed.history.list.items.len;
        _ = try ed.selectPath("Group");
        try c.frame(0.1);
        const ops = [_]Op{.{ .prop = .tint, .value = .{ .string = "#FF0000" } }};
        if (ed.commit(ed.sel.?, &ops, "tint a container")) |_| {
            c.expect(false, "a tint on a node with no renderable is refused", .{});
        } else |err| c.expect(err == error.Unmappable, "tint on a container is Unmappable (got {s})", .{@errorName(err)});
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, settled) and ed.history.list.items.len == steps, "a refused edit writes nothing", .{});
        }
        try ed.openDoc("Mover");
        _ = try ed.selectPath("");
        try c.frame(0.1);
        const mover_file = try std.fs.path.join(a, &.{ project, "Mover.ui.zon" });
        defer a.free(mover_file);
        const mover_text = try c.fileNow(mover_file);
        defer a.free(mover_text);
        const sx = (try c.nodeRect("")).x;
        try c.gridType("X", "Num1", "77");
        {
            const now = try c.fileNow(mover_file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, mover_text), "a stateful offset edit is refused: the file is as it was", .{});
        }
        c.expect(c.logHas("patches the other offset axis"), "the console explains the refusal", .{});
        c.near(sx, (try c.nodeRect("")).x, "the refused edit is undone on the canvas");
        c.expect(ed.flash_ttl > 0 and std.mem.indexOf(u8, ed.flash[0..ed.flash_len], "refused") != null, "the status bar says refused", .{});
        try ed.openDoc("Panel");
        // The bake refuses a texture that does not exist: the write is taken back.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        try c.gridType("Texture", "Text", "nope.png");
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, settled) and ed.history.list.items.len == steps and ed.doc_live, "an edit the bake rejects is taken back", .{});
        }
        c.expect(c.logHas("the bake rejects"), "the console says the bake rejects it", .{});

        // A node a row places cannot be moved: the editor says why.
        _ = try ed.selectPath("Group/Item");
        try c.frame(0.1);
        c.expect(!ed.caps.move and ed.caps.w, "a row child cannot move but can resize ({s})", .{ed.caps.why});
        try c.dragBy(try c.centreEditor("Group/Item"), 20, 0, false);
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, settled), "a blocked drag writes nothing", .{});
        }
        c.expect(c.logHas("cannot move Group/Item"), "the console says why it cannot move", .{});

        // Escape cancels a drag.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        const before_esc = try c.nodeRect("Box");
        try c.dragBy(try c.centreEditor("Box"), 25, 25, true);
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, settled) and ed.history.list.items.len == steps, "Escape cancels the drag: the file is untouched", .{});
        }
        const after_esc = try c.nodeRect("Box");
        c.near(before_esc.x, after_esc.x, "the box is back after Escape (x)");
        c.near(before_esc.y, after_esc.y, "the box is back after Escape (y)");
        c.expect(ed.drag == null, "no drag is left", .{});

        // A change from outside drops the undo steps of that file.
        const external = try std.mem.concat(a, u8, &.{ settled, "// edited elsewhere\n" });
        defer a.free(external);
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = file, .data = external });
        try c.checkReloadNow();
        try c.gridType("X", "Num1", "61");
        c.expect(ed.history.list.items.len == 1, "an outside change drops the undo history ({d} steps)", .{ed.history.list.items.len});
        c.expect(c.logHas("changed on disk"), "the console says so", .{});
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.indexOf(u8, now, "// edited elsewhere") != null, "the outside change is kept by the next edit", .{});
        }
    }

    /// Review fixes on the inspector: a preview is never carried across a reload, state-patched values are refused, a
    /// non-finite number is not a value, one-axis resizes leave the other axis alone, stretched nodes have no handles, and a
    /// file replaced during a rejected write is left alone.
    fn inspectMore(c: *Check, project: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        const file = try std.fs.path.join(a, &.{ project, "Panel.ui.zon" });
        defer a.free(file);
        try ed.openDoc("Panel");
        try ed.setZoom(1);

        // A preview that is live when the file changes from outside is not carried into the new tree, nor written later.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        const x0 = (try c.nodeRect("Box")).x;
        try ed.previewSet(ed.src.items[ed.sel.?].rt, .x, .{ .number = 4321 });
        // (A change the bake sees: a comment alone leaves the tree, and the preview, in place.)
        try c.rewrite(file, ".w = 200, .h = 24", ".w = 201, .h = 24");
        try c.checkReloadNow();
        c.near(x0, (try c.nodeRect("Box")).x, "an uncommitted preview is not carried across a reload");
        try c.gridType("Y", "Num1", "77");
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.indexOf(u8, now, "4321") == null, "the previewed value is not written by the next commit", .{});
            c.near(x0, (try c.nodeRect("Box")).x, "Box x is what the file says after the next commit");
        }

        // A non-finite number is not a value: nothing is written.
        const before_nan = try c.fileNow(file);
        defer a.free(before_nan);
        for ([_][]const u8{ "nan", "inf", "-inf" }) |bad| {
            try c.gridType("X", "Num1", bad);
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, before_nan) and ed.editing == null, "\"{s}\" is not written", .{bad});
        }
        c.expect(ed.flash_ttl > 0 and std.mem.indexOf(u8, ed.flash[0..ed.flash_len], "not a valid value") != null, "the status bar says the value is not valid", .{});

        // A value the active state patches is refused (the grid and the canvas), the rest of the node is not.
        const stated_file = try std.fs.path.join(a, &.{ project, "Stated.ui.zon" });
        defer a.free(stated_file);
        try ed.openDoc("Stated");
        _ = try ed.selectPath("Pad");
        try c.frame(0.1);
        const stated_text = try c.fileNow(stated_file);
        defer a.free(stated_text);
        const steps = ed.history.list.items.len;
        c.near(150, (try c.nodeRect("Pad")).x, "the state patches Pad x");
        try c.gridType("X", "Num1", "55");
        {
            const now = try c.fileNow(stated_file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, stated_text) and ed.history.list.items.len == steps, "an edit of a state-patched value writes nothing", .{});
        }
        c.expect(c.logHas("active state patches it"), "the console explains the refusal", .{});
        c.near(150, (try c.nodeRect("Pad")).x, "the refused edit is undone on the canvas");
        try c.dragBy(try c.centreEditor("Pad"), 20, 10, false);
        {
            const now = try c.fileNow(stated_file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, stated_text) and ed.history.list.items.len == steps, "a drag of a state-patched node writes nothing", .{});
        }
        c.expect(c.logHas("cannot move Pad: its active state patches it"), "the console says why the drag is refused", .{});
        c.near(150, (try c.nodeRect("Pad")).x, "the node stays where the state puts it");
        try c.gridType("Y", "Num1", "12");
        c.expect(ed.history.list.items.len == steps + 1, "a value the state does not patch is still edited", .{});

        // A patched pivot (or anchor) changes what the drag measures from: the drag is refused too.
        _ = try ed.selectPath("Anch");
        try c.frame(0.1);
        {
            const before = try c.fileNow(stated_file);
            defer a.free(before);
            try c.dragBy(try c.centreEditor("Anch"), 10, 10, false);
            const now = try c.fileNow(stated_file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, before), "a drag of a node whose state patches its pivot writes nothing", .{});
            c.expect(c.logHas("cannot move Anch: its active state patches it"), "the console says why", .{});
        }

        // One axis of a resize leaves the other alone: Frac's y keeps its fraction.
        _ = try ed.selectPath("Frac");
        try c.frame(0.1);
        const fr = try c.nodeRect("Frac");
        c.expect(ed.handle_on[3] and ed.handle_on[4], "a px-sized node has side handles", .{});
        try c.dragBy(try ed.docToEditor(fr.x + fr.w, fr.y + fr.h / 2), 20, 0, false);
        {
            const rt = &ed.doc.runtime;
            const p = rt.nodes[rt.slot(rt.find("Frac").?).?].p;
            c.nearf(60, p.size.w.px, "Frac width after the east resize");
            c.nearf(20.25, p.offset[1], "Frac y keeps its fraction");
        }
        // A stretched node is sized by its parent: no handles.
        _ = try ed.selectPath("Wide");
        try c.frame(0.1);
        c.expect(!ed.caps.w and !ed.caps.h, "a stretched node has no resize handles", .{});
        for (ed.handle_on) |on| c.expect(!on, "no handle shows on a stretched node", .{});
        try ed.openDoc("Panel");

        // A file somebody else replaced while the bake rejected a write is not overwritten by the write-back.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        const settled = try c.fileNow(file);
        defer a.free(settled);
        const raced = try std.mem.concat(a, u8, &.{ settled, "// raced\n" });
        defer a.free(raced);
        race_payload = raced;
        ed.race_hook = raceWrite;
        defer ed.race_hook = null;
        const steps_now = ed.history.list.items.len;
        try c.gridType("Texture", "Text", "nope.png");
        {
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(std.mem.eql(u8, now, raced) and ed.history.list.items.len == steps_now, "the outside text stays in the file", .{});
        }
        c.expect(c.logHas("changed on disk meanwhile"), "the console reports the outside change", .{});
        ed.race_hook = null;
        try c.checkReloadNow();
        c.expect(ed.doc_live, "the editor takes the outside text up", .{});
    }

    /// `writeAtomic`: a random temporary name (a file with the old fixed name is never touched), the mode stays, a symlinked
    /// document is written through, nothing is left behind.
    fn atomicChecks(c: *Check) !void {
        const cwd = std.Io.Dir.cwd();
        const a = c.a;
        const dir = try std.fs.path.join(a, &.{ c.root, "atomic" });
        defer a.free(dir);
        try cwd.deleteTree(c.io, dir);
        try cwd.createDirPath(c.io, dir);
        const doc = try std.fs.path.join(a, &.{ dir, "X.ui.zon" });
        defer a.free(doc);
        const tmp = try std.fs.path.join(a, &.{ dir, "X.ui.zon.tmp" });
        defer a.free(tmp);
        const target = try std.fs.path.join(a, &.{ dir, "T.ui.zon" });
        defer a.free(target);
        const link = try std.fs.path.join(a, &.{ dir, "L.ui.zon" });
        defer a.free(link);
        const fresh = try std.fs.path.join(a, &.{ dir, "N.ui.zon" });
        defer a.free(fresh);
        try cwd.writeFile(c.io, .{ .sub_path = doc, .data = "old" });
        try cwd.setFilePermissions(c.io, doc, std.Io.File.Permissions.fromMode(0o640), .{});
        try cwd.writeFile(c.io, .{ .sub_path = tmp, .data = "keep" });
        try cwd.writeFile(c.io, .{ .sub_path = target, .data = "t-old" });
        try cwd.symLink(c.io, "T.ui.zon", link, .{});
        var floor: i96 = 0;
        try edit.writeAtomic(a, c.io, doc, "new", &floor);
        try edit.writeAtomic(a, c.io, link, "linked", &floor);
        try edit.writeAtomic(a, c.io, fresh, "made", &floor);
        const doc_text = try c.fileNow(doc);
        defer a.free(doc_text);
        const tmp_text = try c.fileNow(tmp);
        defer a.free(tmp_text);
        const target_text = try c.fileNow(target);
        defer a.free(target_text);
        c.expect(std.mem.eql(u8, doc_text, "new"), "the atomic write lands (\"{s}\")", .{doc_text});
        c.expect(std.mem.eql(u8, tmp_text, "keep"), "a file named X.ui.zon.tmp is never touched", .{});
        const st = try cwd.statFile(c.io, doc, .{});
        c.expect(st.permissions.toMode() & 0o777 == 0o640, "the mode stays ({o})", .{st.permissions.toMode() & 0o777});
        const lst = try cwd.statFile(c.io, link, .{ .follow_symlinks = false });
        c.expect(lst.kind == .sym_link and std.mem.eql(u8, target_text, "linked"), "a symlinked document is written through and stays a link", .{});
        var names: usize = 0;
        var d = try cwd.openDir(c.io, dir, .{ .iterate = true });
        defer d.close(c.io);
        var it = d.iterate();
        while (try it.next(c.io)) |_| names += 1;
        c.expect(names == 5, "no temporary file is left behind ({d} entries)", .{names});
        const gone = try std.fs.path.join(a, &.{ dir, "none", "Z.ui.zon" });
        defer a.free(gone);
        c.expect(if (edit.writeAtomic(a, c.io, gone, "x", &floor)) |_| false else |_| true, "a write that cannot land fails", .{});
    }

    /// `copyTree` and `copyProject`: a directory the editor made is replaced, an empty one reused, anything else refused with
    /// its contents intact; a `.ui.zon` file means its directory; overlaps, the working and home directories are refused.
    fn copyChecks(c: *Check) !void {
        const cwd = std.Io.Dir.cwd();
        const a = c.a;
        const base = try std.fs.path.join(a, &.{ c.root, "copy" });
        defer a.free(base);
        try cwd.deleteTree(c.io, base);
        const src = try std.fs.path.join(a, &.{ base, "src" });
        defer a.free(src);
        const sub = try std.fs.path.join(a, &.{ src, "sub" });
        defer a.free(sub);
        try cwd.createDirPath(c.io, sub);
        const doc = try std.fs.path.join(a, &.{ src, "A.ui.zon" });
        defer a.free(doc);
        const deep = try std.fs.path.join(a, &.{ sub, "B.ui.zon" });
        defer a.free(deep);
        try cwd.writeFile(c.io, .{ .sub_path = doc, .data = "a" });
        try cwd.writeFile(c.io, .{ .sub_path = deep, .data = "b" });

        // A new destination gets the copy and the marker; copying again over that replaces it (stale files go).
        const dst = try std.fs.path.join(a, &.{ base, "dst" });
        defer a.free(dst);
        const opened = try copyProject(a, c.io, src, dst);
        defer a.free(opened);
        c.expect(std.mem.eql(u8, opened, dst) and try c.existsIn(dst, "sub/B.ui.zon") and try c.existsIn(dst, copy_marker), "a directory project is copied whole, with the marker", .{});
        const stale = try std.fs.path.join(a, &.{ dst, "stale.txt" });
        defer a.free(stale);
        try cwd.writeFile(c.io, .{ .sub_path = stale, .data = "old" });
        try copyTree(a, c.io, src, dst);
        c.expect(!(try c.exists(stale)) and try c.existsIn(dst, "A.ui.zon") and try c.existsIn(dst, copy_marker), "a copy of an earlier run is replaced: its stale files are deleted", .{});
        // An empty directory is reused.
        const empty = try std.fs.path.join(a, &.{ base, "empty" });
        defer a.free(empty);
        try cwd.createDirPath(c.io, empty);
        try copyTree(a, c.io, src, empty);
        c.expect(try c.existsIn(empty, "sub/B.ui.zon"), "an empty directory is reused", .{});
        // A file project copies its directory and opens that document.
        const dst2 = try std.fs.path.join(a, &.{ base, "dst2" });
        defer a.free(dst2);
        const opened2 = try copyProject(a, c.io, doc, dst2);
        defer a.free(opened2);
        const want2 = try std.fs.path.join(a, &.{ dst2, "A.ui.zon" });
        defer a.free(want2);
        c.expect(std.mem.eql(u8, opened2, want2) and try c.exists(opened2) and try c.existsIn(dst2, "sub/B.ui.zon"), "a .ui.zon project copies its directory and picks the document ({s})", .{opened2});

        // Refused, and nothing is deleted: the victims are byte-intact.
        const victim = try std.fs.path.join(a, &.{ base, "victim" });
        defer a.free(victim);
        const victim_file = try std.fs.path.join(a, &.{ victim, "keep", "precious.txt" });
        defer a.free(victim_file);
        try cwd.createDirPath(c.io, std.fs.path.dirname(victim_file).?);
        try cwd.writeFile(c.io, .{ .sub_path = victim_file, .data = "precious" });
        const regular = try std.fs.path.join(a, &.{ base, "regular.txt" });
        defer a.free(regular);
        try cwd.writeFile(c.io, .{ .sub_path = regular, .data = "plain file" });
        const inner = try std.fs.path.join(a, &.{ src, "inner" });
        defer a.free(inner);
        const refused = [_]struct { []const u8, []const u8, anyerror, []const u8 }{
            .{ src, src, error.CopyOverlapsSource, "onto itself" },
            .{ src, inner, error.CopyOverlapsSource, "into itself" },
            .{ src, base, error.CopyOverlapsSource, "over a directory that holds it" },
            .{ src, victim, error.CopyDestinationNotEmpty, "into an unrelated non-empty directory" },
            .{ src, regular, error.CopyDestinationNotDirectory, "over a regular file" },
        };
        for (refused) |r| {
            const got: ?anyerror = if (copyTree(a, c.io, r[0], r[1])) |_| null else |err| err;
            c.expect(got != null and got.? == r[2], "a copy {s} is refused with {s} (got {s})", .{ r[3], @errorName(r[2]), if (got) |g| @errorName(g) else "no error" });
        }
        const victim_text = try c.fileNow(victim_file);
        defer a.free(victim_text);
        const regular_text = try c.fileNow(regular);
        defer a.free(regular_text);
        c.expect(std.mem.eql(u8, victim_text, "precious") and std.mem.eql(u8, regular_text, "plain file"), "the victims are intact", .{});
        c.expect((try c.exists(doc)) and (try c.exists(deep)) and !(try c.exists(inner)), "a refused copy leaves the source as it was", .{});
        c.expect(try c.existsIn(".", "build.zig"), "the working directory is intact", .{});

        // From a working directory next to the project: `.`, `..` and a `..` after a missing component.
        const proj = try std.fs.path.join(a, &.{ base, "proj" });
        defer a.free(proj);
        const work_inner = try std.fs.path.join(a, &.{ base, "work", "inner" });
        defer a.free(work_inner);
        try cwd.createDirPath(c.io, proj);
        try cwd.createDirPath(c.io, work_inner);
        const proj_doc = try std.fs.path.join(a, &.{ proj, "P.ui.zon" });
        defer a.free(proj_doc);
        const keep = try std.fs.path.join(a, &.{ work_inner, "keep.txt" });
        defer a.free(keep);
        try cwd.writeFile(c.io, .{ .sub_path = proj_doc, .data = "p" });
        try cwd.writeFile(c.io, .{ .sub_path = keep, .data = "mine" });
        const proj_abs = try cwd.realPathFileAlloc(c.io, proj, a);
        defer a.free(proj_abs);
        const inner_abs = try cwd.realPathFileAlloc(c.io, work_inner, a);
        defer a.free(inner_abs);
        const keep_abs = try std.fs.path.join(a, &.{ inner_abs, "keep.txt" });
        defer a.free(keep_abs);
        const home = try std.fs.path.join(a, &.{ base, "home" });
        defer a.free(home);
        try cwd.createDirPath(c.io, home);
        const home_abs = try cwd.realPathFileAlloc(c.io, home, a);
        defer a.free(home_abs);
        // A victim next to the working directory, reached through `..` after a missing component.
        const work_victim = try std.fs.path.join(a, &.{ base, "work", "victim", "data" });
        defer a.free(work_victim);
        try cwd.createDirPath(c.io, work_victim);
        const work_victim_file = try std.fs.path.join(a, &.{ work_victim, "p.txt" });
        defer a.free(work_victim_file);
        try cwd.writeFile(c.io, .{ .sub_path = work_victim_file, .data = "precious" });
        const victim_abs = try cwd.realPathFileAlloc(c.io, work_victim_file, a);
        defer a.free(victim_abs);
        // The default copy is kept between sessions; an explicit copy is made again.
        const dcopy = try std.fs.path.join(a, &.{ base, "dcopy" });
        defer a.free(dcopy);
        {
            const first = try prepareCopy(a, c.io, proj, dcopy, true);
            defer a.free(first.project);
            const edited = try std.fs.path.join(a, &.{ dcopy, "P.ui.zon" });
            defer a.free(edited);
            try cwd.writeFile(c.io, .{ .sub_path = edited, .data = "edited" });
            const second = try prepareCopy(a, c.io, proj, dcopy, true);
            defer a.free(second.project);
            const kept = try c.fileNow(edited);
            defer a.free(kept);
            c.expect(!first.reused and second.reused and std.mem.eql(u8, kept, "edited"), "the default copy is made once and reused: the edit survives the next open", .{});
            const third = try prepareCopy(a, c.io, proj, dcopy, false);
            defer a.free(third.project);
            const fresh = try c.fileNow(edited);
            defer a.free(fresh);
            c.expect(!third.reused and std.mem.eql(u8, fresh, "p"), "an explicit copy replaces the marked copy", .{});
        }
        const back = try cwd.openDir(c.io, ".", .{});
        defer back.close(c.io);
        try std.process.setCurrentPath(c.io, inner_abs);
        defer std.process.setCurrentDir(c.io, back) catch {};
        const from_inner = [_]struct { []const u8, anyerror, []const u8 }{
            .{ ".", error.CopyDestinationProtected, "the working directory" },
            .{ "..", error.CopyDestinationProtected, "its parent" },
            .{ "nonexist/../..", error.PathThroughMissingDir, "a parent reached after a missing component" },
            .{ "nonexist/../../..", error.PathThroughMissingDir, "a grandparent, after a missing component" },
            .{ "nonexist/../../victim", error.PathThroughMissingDir, "a victim reached after a missing component" },
            .{ "a/b/../../../victim", error.PathThroughMissingDir, "a victim reached after two missing components" },
            .{ "nonexist/../../victim/data", error.PathThroughMissingDir, "a directory inside a victim, after a missing component" },
            .{ "../victim", error.CopyDestinationNotEmpty, "the victim by its plain path" },
            .{ "../../proj", error.CopyOverlapsSource, "the project itself" },
        };
        for (from_inner) |r| {
            const got: ?anyerror = if (copyTree(a, c.io, proj_abs, r[0])) |_| null else |err| err;
            c.expect(got != null and got.? == r[1], "a copy to {s} ({s}) is refused with {s} (got {s})", .{ r[0], r[2], @errorName(r[1]), if (got) |g| @errorName(g) else "no error" });
        }
        c.expect(if (canonicalPath(a, c.io, "nonexist/../..")) |p| blk: {
            a.free(p);
            break :blk false;
        } else |err| err == error.PathThroughMissingDir, "a .. after a missing component is an error, not a resolved path", .{});
        const plain = try canonicalPath(a, c.io, "../victim/./data/../data");
        defer a.free(plain);
        c.expect(std.mem.eql(u8, plain, std.fs.path.dirname(victim_abs).?), "an existing path with .. resolves ({s})", .{plain});
        c.expect(!(try c.existsIn(".", "nonexist")) and !(try c.existsIn(".", "a")), "no directory was made on the way", .{});
        const wv_text = try c.fileNow(victim_abs);
        defer a.free(wv_text);
        c.expect(std.mem.eql(u8, wv_text, "precious") and !(try c.existsIn(std.fs.path.dirname(victim_abs).?, copy_marker)), "the victim is intact and carries no marker", .{});
        const keep_text = try c.fileNow(keep_abs);
        defer a.free(keep_text);
        c.expect(std.mem.eql(u8, keep_text, "mine") and try c.existsIn(".", "keep.txt"), "the working directory's files are intact", .{});
        // The home directory, and a directory that holds it, are never a destination.
        protected_home = home_abs;
        defer protected_home = null;
        const home_refused = if (copyTree(a, c.io, proj_abs, home_abs)) |_| false else |err| err == error.CopyDestinationProtected;
        c.expect(home_refused, "the home directory is refused (even when it is empty)", .{});
    }

    fn exists(c: *Check, path: []const u8) !bool {
        std.Io.Dir.cwd().access(c.io, path, .{}) catch return false;
        return true;
    }

    fn existsIn(c: *Check, dir: []const u8, rel: []const u8) !bool {
        const path = try std.fs.path.join(c.a, &.{ dir, rel });
        defer c.a.free(path);
        return c.exists(path);
    }

    /// `History.push` frees what it duplicated when a later allocation fails.
    fn historyOomCheck(c: *Check) void {
        var leaks: usize = 0;
        for (0..12) |fail| {
            var dbg: std.heap.DebugAllocator(.{}) = .init;
            var failing = std.testing.FailingAllocator.init(dbg.allocator(), .{ .fail_index = fail });
            var h: edit.History = .{ .a = failing.allocator() };
            h.push("path", "doc", "node", "undo", "label", "before", "after") catch {};
            h.deinit();
            if (dbg.deinit() != .ok) leaks += 1;
        }
        c.expect(leaks == 0, "History.push leaks on {d} of 12 allocation failures", .{leaks});
    }

    /// Drag-move previews and scrub previews: counted in `measured_*`, the commits around them are not.
    fn measure(c: *Check, part: enum { begin, end }) void {
        const counter = c.counter orelse return;
        switch (part) {
            .begin => {
                c.mark = .{ counter.allocated_bytes, counter.alloc_index };
            },
            .end => {
                if (counter.alloc_index != c.mark[1]) std.debug.print("  preview allocation in {s}: {d} bytes\n", .{ c.phase, counter.allocated_bytes - c.mark[0] });
                c.measured_bytes += counter.allocated_bytes - c.mark[0];
                c.measured_calls += counter.alloc_index - c.mark[1];
            },
        }
    }

    fn dragScrub(c: *Check) !void {
        const ed = c.ed;
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        // A canvas drag, cancelled: once to warm this document tree (every reload makes a new one), once counted.
        const from = try c.centreEditor("Box");
        for (0..2) |round| {
            try ed.hoverAt(from[0], from[1]);
            try ed.down(from[0], from[1]);
            c.phase = "drag";
            if (round == 1) c.measure(.begin);
            for (1..9) |k| {
                const f: f32 = @floatFromInt(k);
                try ed.move(from[0] + 4 * f, from[1] + 3 * f);
                try c.frame(0.016);
            }
            if (round == 1) c.measure(.end);
            try ed.key(.escape, .{});
            try ed.up(from[0], from[1]);
            try c.frame(0.016);
        }
        // A scrub of the X field.
        const i = try c.propRow("X");
        const num = try c.rowPart(i, "Num1");
        const r = try c.rect(num);
        const at = ui.layout.canvasToDevice(&ed.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
        try ed.down(at[0], at[1]);
        c.phase = "scrub";
        c.measure(.begin);
        for (1..7) |k| {
            const f: f32 = @floatFromInt(k);
            try ed.move(at[0] + 6 * f, at[1]);
            try c.frame(0.016);
        }
        c.measure(.end);
        try ed.up(at[0] + 36, at[1]);
        try c.frame(0.05);
        try ed.runCmd(.undo);
        try c.frame(0.05);
    }

    // ── structure editing, on a sample project ──

    /// The source paths of the open document below its root, comma-joined: the shape of the tree.
    fn paths(c: *Check) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(c.a);
        for (c.ed.src.items[1..], 1..) |s, i| {
            if (i != 1) try out.append(c.a, ',');
            try out.appendSlice(c.a, s.path);
        }
        return out.toOwnedSlice(c.a);
    }

    fn expectPaths(c: *Check, want: []const u8, what: []const u8) void {
        const got = c.paths() catch return c.expect(false, "{s}: out of memory", .{what});
        defer c.a.free(got);
        c.expect(std.mem.eql(u8, got, want), "{s}: the tree is \"{s}\", wanted \"{s}\"", .{ what, got, want });
    }

    fn expectFile(c: *Check, file: []const u8, want: []const u8, what: []const u8) void {
        const now = c.fileNow(file) catch return c.expect(false, "{s}: cannot read the file", .{what});
        defer c.a.free(now);
        c.expect(std.mem.eql(u8, now, want), "{s}: the file is not as expected", .{what});
    }

    /// The editor pixel at the centre of the tree row of source node `path`.
    fn treeRowCentre(c: *Check, path: []const u8) ![2]f32 {
        const ed = c.ed;
        const s = ed.findPath(path) orelse return error.NoSuchPath;
        try ed.controls.revealNode(ed.ids.tree, s);
        try c.frame(0.05);
        const row = ed.controls.treeRowNode(ed.ids.tree, s) orelse return error.NoRow;
        const r = try c.rect(row);
        return ui.layout.canvasToDevice(&ed.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
    }

    /// Ctrl+Z then Ctrl+Y: the file is `before` and then `after` again, and the selection follows.
    fn undoRedo(c: *Check, file: []const u8, before: []const u8, after: []const u8, undo_sel: []const u8, redo_sel: []const u8, what: []const u8) !void {
        const ed = c.ed;
        c.expect(try ed.shortcut(.{ .char = 'z' }, .{ .ctrl = true }), "Ctrl+Z is bound", .{});
        try c.frame(0.05);
        c.expectFile(file, before, what);
        c.expectSel(undo_sel, what);
        c.expect(try ed.shortcut(.{ .char = 'y' }, .{ .ctrl = true }), "Ctrl+Y is bound", .{});
        try c.frame(0.05);
        c.expectFile(file, after, what);
        c.expectSel(redo_sel, what);
    }

    /// Opens a menu item by its path from the menu bar: `bar` is the bar item, `rows` the row of each popup level.
    fn menuPick(c: *Check, bar: []const u8, rows: []const []const u8) !void {
        try c.clickNode(bar);
        for (rows) |row| try c.clickNode(row);
        try c.frame(0.05);
    }

    fn structure(c: *Check, project: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        const file = try std.fs.path.join(a, &.{ project, "Main.ui.zon" });
        defer a.free(file);
        try ed.setZoom(1);
        const t0 = try c.fileNow(file);
        defer a.free(t0);
        c.expect(std.mem.eql(u8, ed.doc_name, "Main"), "the sample opens (\"{s}\")", .{ed.doc_name});
        c.expectPaths("A,B,B/Kid,Gen,Gen/Inner", "the sample tree");
        c.expect(ed.src.items[4].generated and ed.src.items[5].generated and !ed.src.items[1].generated, "Gen and its child are marked generated", .{});

        // Edit > Add Child > Container, on B: one step, the file keeps its comments, the new node is selected.
        _ = try ed.selectPath("B");
        try c.frame(0.1);
        c.expect(!ed.menu.edit[3].disabled and ed.menu.edit[10].disabled == false and ed.menu.edit[11].disabled == false, "the Edit menu offers the structure items for B", .{});
        try c.menuPick("MenuBar/item2", &.{ "Menu0/r4", "Menu1/r1" });
        c.expectPaths("A,B,B/Kid,B/Container,Gen,Gen/Inner", "Add Container");
        c.expectSel("B/Container", "the new node is selected");
        const t1 = try c.fileNow(file);
        defer a.free(t1);
        c.expectLocal(t0, t1, &.{ "Root", "B" }, "Add Container");
        c.expect(std.mem.indexOf(u8, t1, "// The kid.\n") != null and std.mem.indexOf(u8, t1, "}, // trailing\n") != null, "the comments are kept", .{});
        c.expect(c.historyCount() == 1 and std.mem.eql(u8, ed.history.list.items[0].label, "Add Container to B"), "one undo step labelled \"Add Container to B\"", .{});
        try c.undoRedo(file, t0, t1, "B", "B/Container", "undo and redo of Add Container");

        // Context menu over the tree row of A: Add Child > Sprite.
        const a_row = try c.treeRowCentre("A");
        try ed.secondaryDown(a_row[0], a_row[1]);
        c.expect(ed.controls.isMenuOpen(), "the right button opens the context menu", .{});
        c.expectSel("A", "the context menu selects the row under it");
        try c.clickNode("Menu0/r1");
        try c.clickNode("Menu1/r2");
        try c.frame(0.05);
        c.expectPaths("A,A/Sprite,B,B/Kid,B/Container,Gen,Gen/Inner", "context menu Add Sprite");
        c.expectSel("A/Sprite", "the sprite is selected");
        const t2 = try c.fileNow(file);
        defer a.free(t2);
        c.expectLocal(t1, t2, &.{ "Root", "A" }, "Add Sprite");
        try c.undoRedo(file, t1, t2, "A", "A/Sprite", "undo and redo of Add Sprite");

        // Ctrl+D duplicates B with its children.
        _ = try ed.selectPath("B");
        try c.frame(0.1);
        c.expect(try ed.shortcut(.{ .char = 'd' }, .{ .ctrl = true }), "Ctrl+D is bound", .{});
        try c.frame(0.05);
        c.expectPaths("A,A/Sprite,B,B/Kid,B/Container,B2,B2/Kid,B2/Container,Gen,Gen/Inner", "Duplicate");
        c.expectSel("B2", "the copy is selected");
        const t3 = try c.fileNow(file);
        defer a.free(t3);
        try c.undoRedo(file, t2, t3, "B", "B2", "undo and redo of Duplicate");

        // The Delete key removes the copy's child; the parent is selected, undo brings it back.
        _ = try ed.selectPath("B2/Container");
        try c.frame(0.1);
        try ed.key(.delete, .{});
        try c.frame(0.05);
        c.expectPaths("A,A/Sprite,B,B/Kid,B/Container,B2,B2/Kid,Gen,Gen/Inner", "Delete");
        c.expectSel("B2", "the parent is selected after a delete");
        const t4 = try c.fileNow(file);
        defer a.free(t4);
        try c.undoRedo(file, t3, t4, "B2/Container", "B2", "undo and redo of Delete");

        // F2 renames over the tree row.
        _ = try ed.selectPath("B2/Kid");
        try c.frame(0.1);
        try ed.key(.f2, .{});
        c.expect(ed.renaming != null, "F2 opens the name editor", .{});
        try ed.typed("Child");
        try ed.key(.enter, .{});
        try c.frame(0.05);
        c.expect(ed.renaming == null, "Enter closes the name editor", .{});
        c.expectPaths("A,A/Sprite,B,B/Kid,B/Container,B2,B2/Child,Gen,Gen/Inner", "Rename");
        c.expectSel("B2/Child", "the renamed node is selected");
        const t5 = try c.fileNow(file);
        defer a.free(t5);
        try c.undoRedo(file, t4, t5, "B2/Kid", "B2/Child", "undo and redo of Rename");
        // Escape cancels a rename.
        try ed.key(.f2, .{});
        try ed.typed("Nope");
        try ed.key(.escape, .{});
        try c.frame(0.05);
        c.expectFile(file, t5, "an Escaped rename writes nothing");

        // Move Down and Move Up reorder siblings, through the context menu and the Edit menu.
        _ = try ed.selectPath("B");
        try c.frame(0.1);
        try c.menuPick("MenuBar/item2", &.{"Menu0/r12"});
        c.expectPaths("A,A/Sprite,B2,B2/Child,B,B/Kid,B/Container,Gen,Gen/Inner", "Move Down");
        c.expectSel("B", "the moved node stays selected");
        const t6 = try c.fileNow(file);
        defer a.free(t6);
        try c.undoRedo(file, t5, t6, "B", "B", "undo and redo of Move Down");
        try c.menuPick("MenuBar/item2", &.{"Menu0/r11"});
        c.expectPaths("A,A/Sprite,B,B/Kid,B/Container,B2,B2/Child,Gen,Gen/Inner", "Move Up");
        c.expectFile(file, t5, "Move Down then Move Up gives the same file");
        c.expect(ed.history.applied == 7, "the steps are recorded ({d})", .{ed.history.applied});

        // A drag in the tree: Kid onto A (into), with the pointer.
        _ = try ed.selectPath("B/Kid");
        try c.frame(0.1);
        const from = try c.treeRowCentre("B/Kid");
        const to = try c.treeRowCentre("A");
        try ed.hoverAt(from[0], from[1]);
        try ed.down(from[0], from[1]);
        for (1..9) |k| {
            const f: f32 = @as(f32, @floatFromInt(k)) / 8;
            try ed.move(from[0] + (to[0] - from[0]) * f, from[1] + (to[1] - from[1]) * f);
            try c.frame(0.016);
        }
        try ed.up(to[0], to[1]);
        try c.frame(0.05);
        c.expectPaths("A,A/Kid,A/Sprite,B,B/Container,B2,B2/Child,Gen,Gen/Inner", "a tree drag into a node (the first child)");
        c.expectSel("A/Kid", "the dragged node stays selected");
        const t7 = try c.fileNow(file);
        defer a.free(t7);
        c.expectLocal(t5, t7, &.{"Root"}, "a tree drag moves the node");
        try c.undoRedo(file, t5, t7, "B/Kid", "A/Kid", "undo and redo of the tree drag");
        // Reorder by the drop position: Kid before B, then after B2.
        _ = try ed.selectPath("A/Kid");
        try ed.onDrop(ed.findPath("B").?, @intFromEnum(kit.tree.DropPos.before));
        try c.frame(0.05);
        c.expectPaths("A,A/Sprite,Kid,B,B/Container,B2,B2/Child,Gen,Gen/Inner", "drop before");
        try ed.onDrop(ed.findPath("B2").?, @intFromEnum(kit.tree.DropPos.after));
        try c.frame(0.05);
        c.expectPaths("A,A/Sprite,B,B/Container,B2,B2/Child,Kid,Gen,Gen/Inner", "drop after");
        c.expect(ed.history.applied == 10, "each drop is one step ({d})", .{ed.history.applied});
        for (0..3) |_| try ed.runCmd(.undo);
        c.expectFile(file, t5, "undoing the drops");
        c.expect(ed.history.applied == 7, "three undos ({d})", .{ed.history.applied});

        // Refusals leave the file as it is and say why.
        _ = try ed.selectPath("B");
        try c.frame(0.1);
        const steps = ed.history.applied;
        try ed.onDrop(ed.findPath("B/Container").?, @intFromEnum(kit.tree.DropPos.into));
        c.expect(c.logHas("own subtree"), "a move into the node's own subtree is refused", .{});
        c.expectFile(file, t5, "a refused move");
        _ = try ed.selectPath("A/Sprite");
        try ed.onDrop(ed.findPath("Gen").?, @intFromEnum(kit.tree.DropPos.into));
        c.expect(c.logHas("a spec generated"), "a drop into a generated node is refused", .{});
        _ = try ed.selectPath("B");
        try ed.key(.f2, .{});
        try ed.typed("A");
        try ed.key(.enter, .{});
        c.expect(c.logHas("sibling already has that name"), "a duplicate sibling name is refused", .{});
        _ = try ed.selectPath("");
        try ed.key(.delete, .{});
        c.expect(c.logHas("root cannot be deleted"), "the root cannot be deleted", .{});
        _ = try ed.selectPath("A");
        try ed.key(.delete, .{});
        c.expect(c.logHas("addresses the node by path"), "a node a state patches cannot be deleted", .{});
        c.expectFile(file, t5, "refusals write nothing");
        c.expect(ed.history.applied == steps, "refusals record no step", .{});
        // Generated nodes: no structure item, no inspector edit, no canvas drag, and every edit is refused.
        _ = try ed.selectPath("Gen/Inner");
        try c.frame(0.1);
        c.expect(ed.menu.edit[3].disabled and ed.menu.edit[6].disabled and ed.menu.edit[8].disabled and ed.menu.edit[7].disabled, "the menu disables structure edits on a generated node", .{});
        var all_ro = true;
        for (ed.binds.items) |b| if (b != null) {
            all_ro = false;
        };
        c.expect(all_ro and ed.props.items.len > 5, "the inspector rows of a generated node are read-only", .{});
        c.expect(!ed.caps.move and !ed.caps.w and !ed.caps.h and std.mem.indexOf(u8, ed.caps.why, "spec") != null, "the canvas does not drag it", .{});
        try ed.key(.delete, .{});
        try ed.runCmd(.duplicate);
        try ed.runCmd(.move_up);
        try ed.key(.f2, .{});
        c.expect(ed.renaming == null, "a generated node does not rename", .{});
        const gi = ed.findPath("Gen/Inner").?;
        const ops = [_]Op{.{ .prop = .alpha, .value = .{ .byte = 3 } }};
        c.expect(if (ed.commit(gi, &ops, "x")) |_| false else |err| err == error.Generated, "a property edit of a generated node is refused", .{});
        c.expect(if (ed.commitChange(ed.findPath("Gen").?, .{ .add = .{ .new = .{ .plain = .{ .name = "N" } }, .index = 0 } }, "x")) |_| false else |err| err == error.Generated, "adding to a generated node is refused", .{});
        c.expectFile(file, t5, "generated nodes stay as the spec wrote them");

        // A node that holds generated content below it.
        try c.wrapped(project);

        // An outside writer during a structural edit: Add instance of Part to Loop makes a cycle the bake rejects.
        try c.structureRace(project);

        // Instances: the picker, overrides in the inspector.
        try c.instances(file, t5);
    }

    fn structureRace(c: *Check, project: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        const file = try std.fs.path.join(a, &.{ project, "Loop.ui.zon" });
        defer a.free(file);
        try ed.openDoc("Loop");
        try c.frame(0.1);
        _ = try ed.selectPath("");
        const before = try c.fileNow(file);
        defer a.free(before);
        const steps = ed.history.applied;
        // The bake rejects it (a component containing itself): the old text comes back.
        ed.pick_parent = 0;
        try ed.addInstance("Part");
        try c.frame(0.1);
        c.expectFile(file, before, "a rejected structural edit is taken back");
        c.expect(c.logHas("bake rejects") and ed.history.applied == steps, "the refusal is reported and no step recorded", .{});
        c.expect(ed.doc_live and ed.reload.?.diagnostic() == null, "the project is as it was", .{});
        // Somebody else wrote the file meanwhile: it is left as it is.
        const raced = try std.mem.concat(a, u8, &.{ before, "// raced\n" });
        defer a.free(raced);
        race_payload = raced;
        ed.race_hook = raceWrite;
        defer ed.race_hook = null;
        try ed.addInstance("Part");
        try c.frame(0.1);
        c.expectFile(file, raced, "an outside change during a structural edit stays");
        c.expect(c.logHas("changed on disk meanwhile") and ed.history.applied == steps, "the outside change is reported, no step recorded", .{});
        ed.race_hook = null;
        try c.rewrite(file, "// raced\n", "");
        try c.checkReloadNow();
        c.expect(ed.doc_live, "the editor takes the file up again", .{});
        try ed.openDoc("Main");
        try c.frame(0.1);
    }

    fn instances(c: *Check, file: []const u8, t0: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        _ = try ed.selectPath("");
        try c.frame(0.1);
        // Edit > Add Component Instance...: the picker lists the other components.
        try c.menuPick("MenuBar/item2", &.{"Menu0/r5"});
        c.expect(ed.controls.isPopupOpen(ed.ids.pick_pop), "the picker opens", .{});
        c.expect(ed.pick_names.items.len == 3, "it lists the components, not screens or this document ({d})", .{ed.pick_names.items.len});
        var kit_row: u32 = 0;
        for (ed.pick_names.items, 0..) |n, i| if (std.mem.eql(u8, n, "Kit/Cell.Big")) {
            kit_row = @intCast(i);
        };
        c.expect(std.mem.eql(u8, ed.pick_names.items[kit_row], "Kit/Cell.Big"), "the component with a slash and a dot is listed", .{});
        try c.clickId(ed.controls.rowNode(ed.ids.pick_list, kit_row) orelse return error.NoRow);
        try c.frame(0.05);
        c.expect(!ed.controls.isPopupOpen(ed.ids.pick_pop), "a pick closes it", .{});
        c.expectPaths("A,A/Sprite,B,B/Kid,B/Container,B2,B2/Child,Gen,Gen/Inner,Cell_Big", "the instance of Kit/Cell.Big is named Cell_Big");
        c.expect(ed.history.list.items[ed.history.applied - 1].label.len != 0 and std.mem.indexOf(u8, ed.history.list.items[ed.history.applied - 1].label, "Add Cell_Big to") != null, "the step is labelled", .{});
        c.expectSel("Cell_Big", "the instance is selected");
        const t1 = try c.fileNow(file);
        defer a.free(t1);
        c.expect(std.mem.indexOf(u8, t1, ".{ .name = \"Cell_Big\", .instance = \"Kit/Cell.Big\" }") != null, "the source holds the instance", .{});
        c.expectLocal(t0, t1, &.{"Root"}, "Add instance");
        // An override: set from the grid, marked, reset.
        const xi = try c.propRow("X");
        c.expect(!ed.props.items[xi].overridden, "an unset property is not marked overridden", .{});
        try c.gridType("X", "Num1", "33");
        const t2 = try c.fileNow(file);
        defer a.free(t2);
        c.expect(std.mem.indexOf(u8, t2, ".overrides = .{ .x = 33 }") != null, "the edit is written as an override", .{});
        const xi2 = try c.propRow("X");
        c.expect(ed.props.items[xi2].overridden and ed.props.items[xi2].value.float == 33, "the row is marked overridden and shows the value", .{});
        c.expect(c.hasSection("Overrides"), "the overrides are listed", .{});
        try c.clickId(try c.rowPart(xi2, "Reset"));
        try c.frame(0.05);
        c.expectFile(file, t1, "reset removes the override");
        const xi3 = try c.propRow("X");
        c.expect(!ed.props.items[xi3].overridden, "the mark goes with the override", .{});
        // A second instance of it gets a unique name.
        _ = try ed.selectPath("");
        ed.pick_parent = 0;
        try ed.addInstance("Kit/Cell.Big");
        c.expectPaths("A,A/Sprite,B,B/Kid,B/Container,B2,B2/Child,Gen,Gen/Inner,Cell_Big,Cell_Big2", "a second instance is Cell_Big2");
        for (0..4) |_| try ed.runCmd(.undo);
        c.expectFile(file, t0, "undo takes the instances out again");
        // The picker's target is a node of the tree that is rebuilt on a document change: the picker closes then.
        _ = try ed.selectPath("B");
        try ed.openPicker();
        try c.frame(0.05);
        c.expect(ed.controls.isPopupOpen(ed.ids.pick_pop), "the picker opens again", .{});
        try ed.openDoc("Wrapped");
        try c.frame(0.05);
        c.expect(!ed.controls.isPopupOpen(ed.ids.pick_pop), "a document change closes the picker", .{});
        try ed.openDoc("Main");
        try c.frame(0.05);
    }

    /// A node that is not generated itself, with a generated node below it: delete, duplicate, rename and moving it to
    /// another parent are refused (through the menu, the keys and the tree), reordering it among its siblings is not.
    fn wrapped(c: *Check, project: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        const file = try std.fs.path.join(a, &.{ project, "Wrapped.ui.zon" });
        defer a.free(file);
        try ed.openDoc("Wrapped");
        try c.frame(0.1);
        const t0 = try c.fileNow(file);
        defer a.free(t0);
        c.expectPaths("Wrap,Wrap/G,H", "the wrapped sample");
        const steps = ed.history.applied;
        _ = try ed.selectPath("Wrap");
        try c.frame(0.1);
        c.expect(!ed.src.items[1].generated and ed.src.items[2].generated, "only G is generated", .{});
        c.expect(ed.menu.edit[6].disabled and ed.menu.edit[7].disabled and ed.menu.edit[8].disabled, "duplicate, rename and delete are disabled for it", .{});
        c.expect(!ed.menu.edit[3].disabled and !ed.menu.edit[11].disabled, "adding a child and moving it among its siblings are not", .{});
        try ed.key(.delete, .{});
        c.expect(c.logHas("a spec generated this node"), "the Delete key says why it refuses", .{});
        c.expect(try ed.shortcut(.{ .char = 'd' }, .{ .ctrl = true }), "Ctrl+D is bound", .{});
        try ed.key(.f2, .{});
        c.expect(ed.renaming == null, "F2 does not open the name editor", .{});
        try ed.onDrop(ed.findPath("H").?, @intFromEnum(kit.tree.DropPos.into));
        c.expectFile(file, t0, "nothing was written");
        c.expect(ed.history.applied == steps, "no step was recorded", .{});
        c.expectPaths("Wrap,Wrap/G,H", "the tree is as it was");
        // Reordering is allowed; undo puts it back.
        try ed.runCmd(.move_down);
        c.expectPaths("H,Wrap,Wrap/G", "Wrap moves below H");
        try ed.runCmd(.undo);
        c.expectFile(file, t0, "undo of the reorder");
        _ = try ed.selectPath("Wrap/G");
        try c.frame(0.1);
        c.expect(ed.menu.edit[3].disabled and ed.menu.edit[6].disabled and ed.menu.edit[8].disabled, "the generated node itself stays read-only", .{});
        try ed.openDoc("Main");
        try c.frame(0.1);
    }

    fn hasSection(c: *Check, name: []const u8) bool {
        for (c.ed.props.items) |p| if (p.kind == .section and std.mem.eql(u8, p.name, name)) return true;
        return false;
    }

    /// File > New document, then a small tree from the structure operations only, which bakes.
    fn fromScratch(c: *Check, project: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        try c.menuPick("MenuBar/item1", &.{"Menu0/r2"});
        c.expect(std.mem.eql(u8, ed.doc_name, "NewScreen") and ed.doc_live, "New document creates and opens NewScreen (\"{s}\")", .{ed.doc_name});
        const file = try std.fs.path.join(a, &.{ project, "NewScreen.ui.zon" });
        defer a.free(file);
        c.expect(try c.exists(file), "its file is in the project directory", .{});
        c.expectPaths("", "a new document has only its root");
        try ed.runCmd(.new_doc);
        c.expect(std.mem.eql(u8, ed.doc_name, "NewScreen2"), "a second one does not overwrite (\"{s}\")", .{ed.doc_name});
        try ed.openDoc("NewScreen");
        try c.frame(0.1);
        _ = try ed.selectPath("");
        try c.frame(0.1);
        const steps = ed.history.applied;
        try ed.runCmd(.add_container);
        try ed.runCmd(.add_sprite);
        c.expectSel("Container/Sprite", "a sprite under the container");
        _ = try ed.selectPath("Container");
        try ed.runCmd(.add_text);
        _ = try ed.selectPath("");
        ed.pick_parent = 0;
        try ed.addInstance("Loop");
        _ = try ed.selectPath("Container");
        try ed.runCmd(.duplicate);
        c.expectSel("Container2", "the copy");
        try ed.runCmd(.move_up);
        try c.frame(0.05);
        c.expectPaths("Container2,Container2/Sprite,Container2/Text,Container,Container/Sprite,Container/Text,Loop", "built from the operations");
        _ = try ed.selectPath("Container2/Text");
        try ed.runCmd(.delete);
        c.expectSel("Container2", "the parent after a delete");
        _ = try ed.selectPath("Container2");
        try ed.key(.f2, .{});
        try ed.typed("Panel");
        try ed.key(.enter, .{});
        try c.frame(0.05);
        c.expectPaths("Panel,Panel/Sprite,Container,Container/Sprite,Container/Text,Loop", "renamed and trimmed");
        c.expect(ed.history.applied == steps + 8, "every operation is one step ({d})", .{ed.history.applied - steps});
        try c.checkReloadNow();
        c.expect(ed.doc_live and ed.reload.?.diagnostic() == null, "the document bakes", .{});
        // The tree it made, as the runtime has it.
        c.expect(ed.doc.runtime.find("Panel/Sprite") != null and ed.doc.runtime.find("Container/Text") != null and ed.doc.runtime.find("Loop") != null, "the runtime has the nodes", .{});
        // Everything undone gives the new document back as it was written.
        while (ed.history.applied > steps) try ed.runCmd(.undo);
        c.expectPaths("", "all undone");
        while (ed.history.applied < steps + 8) try ed.runCmd(.redo);
        c.expectPaths("Panel,Panel/Sprite,Container,Container/Sprite,Container/Text,Loop", "all redone");
    }


    // ── assets (U6c): pickers, language preview, a screen built from nothing ──

    /// The glyphs a text node draws: a plain localized key is shaped, not stored, so its length is what shows.
    fn glyphs(c: *Check, path: []const u8) !usize {
        const ed = c.ed;
        const f = try ed.doc.collect();
        const span = ed.doc.commands(ed.doc.runtime.find(path) orelse return error.NoSuchNode) orelse return 0;
        var n: usize = 0;
        for (f.list.commands[span.begin..span.end]) |command| {
            if (command == .glyph) n += 1;
        }
        return n;
    }

    fn replaceOnce(c: *Check, text: []const u8, from: []const u8, to: []const u8) ![]u8 {
        const at = std.mem.indexOf(u8, text, from) orelse {
            std.debug.print("ui-editor check: pattern missing: {s}\n", .{from});
            return error.PatternMissing;
        };
        return std.mem.concat(c.a, u8, &.{ text[0..at], to, text[at + from.len ..] });
    }

    /// Writes check output when a byte-exact comparison fails, so the expected text can be read.
    fn expectText(c: *Check, file: []const u8, want: []const u8, what: []const u8) void {
        const now = c.fileNow(file) catch return c.expect(false, "{s}: cannot read the file", .{what});
        defer c.a.free(now);
        const ok = std.mem.eql(u8, now, want);
        if (!ok) std.debug.print("---- {s}: wanted\n{s}\n---- got\n{s}\n----\n", .{ what, want, now });
        c.expect(ok, "{s}: the file is not as expected", .{what});
    }

    /// Opens the picker of row `row` of the selected node (a click on its Pick button).
    fn openPick(c: *Check, row: []const u8) !void {
        try c.clickId(try c.rowPart(try c.propRow(row), "Pick"));
        try c.frame(0.05);
        const open = c.ed.controls.isPopupOpen(c.ed.pn.pop);
        if (!open) for (c.ed.log.items[c.ed.log.items.len -| 3 ..]) |l| std.debug.print("  console: {s}\n", .{l});
        c.expect(open, "the Pick button of {s} opens the picker", .{row});
    }

    /// Types `q` into the search field of the open picker and presses Enter: the highlighted row is chosen.
    fn searchChoose(c: *Check, q: []const u8) !void {
        try c.ed.typed(q);
        try c.frame(0.05);
        try c.ed.key(.enter, .{});
        try c.frame(0.1);
        c.expect(!c.ed.controls.isPopupOpen(c.ed.pn.pop), "choosing closes the picker", .{});
    }

    /// Warm frames, then counted ones: none allocates.
    fn idleFrames(c: *Check, what: []const u8) !void {
        const counter = c.counter orelse return error.NoCounter;
        // The poll of the sources runs once a second: warm past it.
        for (0..24) |_| try c.frame(0.1);
        const b0 = counter.allocated_bytes;
        const n0 = counter.alloc_index;
        for (0..14) |i| {
            const before = counter.alloc_index;
            try c.frame(0.1);
            if (counter.alloc_index != before) std.debug.print("  idle frame {d} allocated\n", .{i});
        }
        c.expect(counter.allocated_bytes == b0 and counter.alloc_index == n0, "idle frames with {s} allocate {d} bytes in {d} calls", .{ what, counter.allocated_bytes - b0, counter.alloc_index - n0 });
        c.measured_bytes += counter.allocated_bytes - b0;
        c.measured_calls += counter.alloc_index - n0;
    }

    fn assets(c: *Check, dir: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        const file = try std.fs.path.join(a, &.{ dir, "Start.ui.zon" });
        defer a.free(file);
        const t0 = try c.fileNow(file);
        defer a.free(t0);
        try c.frame(0.1);

        // What loaded.
        const as = &(ed.assets orelse return error.NoAssets);
        c.expect(as.textures.len == 3 and as.palette.len == 3, "assets: {d} textures, {d} palette colors", .{ as.textures.len, as.palette.len });
        c.expect(as.hasStyle("title") and as.hasStyle("body") and as.hasStyle("small"), "the font map's styles are known", .{});
        const loc = ed.locOf() orelse return error.NoLoc;
        c.expect(loc.locales.len == 4 and loc.locales[0].kind == .source and loc.locales[1].kind == .translation and loc.locales[2].kind == .pseudo and loc.locales[3].kind == .length, "the catalog has source, fr, pseudo and +35%", .{});
        c.expect(loc.has("UI.play") and loc.has("UI.shop") and !loc.has("UI.nope"), "keys are found by name", .{});
        c.expect(ed.menu.view[ed.menu.view.len - 1].sub.len == 5 and !ed.menu.view[ed.menu.view.len - 1].disabled, "the Language menu lists the locales and keys mode", .{});
        c.expect(!c.logHas("not in the loc catalog"), "no key is missing", .{});

        // Language preview: editor-only, never written.
        const hist = c.historyCount();
        const en = try c.glyphs("Title");
        c.expect(en == "Play now".len - 1 or en == "Play now".len, "the source language shows ({d} glyphs)", .{en});
        try ed.setLanguage(1);
        try c.frame(0.1);
        const fr = try c.glyphs("Title");
        c.expect(fr == "Jouer maintenant".len - 1 or fr == "Jouer maintenant".len, "French shows ({d} glyphs)", .{fr});
        try ed.setLanguage(2);
        try c.frame(0.1);
        const pseudo = try c.glyphs("Title");
        c.expect(pseudo > en, "pseudo-localization shows ({d} glyphs)", .{pseudo});
        try ed.setLanguage(3);
        try c.frame(0.1);
        const longer = try c.glyphs("Title");
        c.expect(longer * 100 >= en * 135, "+35% length shows ({d} glyphs)", .{longer});
        try ed.setLanguage(4);
        try c.frame(0.1);
        const keys = try c.glyphs("Title");
        c.expect(keys == "UI.play".len, "keys mode shows the key ({d} glyphs)", .{keys});
        try ed.onEvent(.{ .kind = .menu_activated, .node = ed.ids.stage, .index = lang_base + 1 });
        try c.frame(0.1);
        c.expect(ed.lang == 1 and (try c.glyphs("Title")) == fr, "the View menu switches the language", .{});
        c.expect(ed.menu.view[ed.menu.view.len - 1].sub[1].checked and !ed.menu.view[ed.menu.view.len - 1].sub[0].checked, "the menu marks it", .{});
        c.expectFile(file, t0, "a language switch writes nothing");
        c.expect(c.historyCount() == hist, "and records nothing", .{});
        try ed.setLanguage(2);
        try c.frame(0.1);

        // A write while a language shows: the text is the key, in the file.
        try ed.setLanguage(0);
        try c.frame(0.1);

        // Texture: a hover (arrow keys) writes nothing, Enter writes.
        _ = try ed.selectPath("Box");
        try c.frame(0.1);
        try c.openPick("Texture");
        c.expect(ed.controls.selectedIndex(ed.pn.list) == 1, "the picker highlights the current texture", .{});
        try ed.key(.down, .{});
        try ed.key(.up, .{});
        try ed.key(.down, .{});
        try c.frame(0.05);
        c.expectFile(file, t0, "a highlighted row is not written");
        c.expect(c.historyCount() == hist, "and is no history step", .{});
        try ed.key(.escape, .{});
        try c.frame(0.05);
        c.expect(!ed.controls.isPopupOpen(ed.pn.pop), "Escape closes the picker", .{});
        c.expectFile(file, t0, "Escape writes nothing");
        try c.openPick("Texture");
        try ed.typed("gem");
        try c.frame(0.05);
        c.expect(ed.ap.rows.items.len == 1, "the search narrows the list ({d})", .{ed.ap.rows.items.len});
        try ed.key(.enter, .{});
        try c.frame(0.1);
        const t1 = try c.replaceOnce(t0, ".sprite = .{ .tex = \"tex/frame.png\" }", ".sprite = .{ .tex = \"tex/gem.png\" }");
        defer a.free(t1);
        c.expectText(file, t1, "the texture pick");
        try c.undoRedo(file, t0, t1, "Box", "Box", "texture pick");

        // Nine-slice: a click on a row, then the border.
        _ = try ed.selectPath("Panel");
        try c.frame(0.1);
        try c.openPick("Texture");
        c.expect((try ed.screen.read(ed.pn.border)).visible and (try ed.screen.read(ed.pn.lines[0])).visible, "a nine-slice shows the border field and the slice lines", .{});
        try c.clickRow(ed.pn.list, 2);
        try c.frame(0.1);
        const t2 = try c.replaceOnce(t1, ".nine = .{ .tex = \"tex/frame.png\", .border = 6 }", ".nine = .{ .tex = \"tex/gem.png\", .border = 6 }");
        defer a.free(t2);
        c.expectText(file, t2, "the nine-slice texture pick");
        try c.undoRedo(file, t1, t2, "Panel", "Panel", "nine texture pick");
        try c.openPick("Texture");
        const line_before = (try c.rect(ed.pn.lines[0])).x;
        try c.clickId(ed.pn.border);
        ed.border_input.setValue("");
        try ed.typed("12");
        try c.frame(0.05);
        c.expect((try c.rect(ed.pn.lines[0])).x > line_before, "the slice line follows the Border field", .{});
        c.expectFile(file, t2, "typing a border writes nothing");
        try ed.key(.enter, .{});
        try c.frame(0.1);
        const t3 = try c.replaceOnce(t2, ".border = 6", ".border = 12");
        defer a.free(t3);
        c.expectText(file, t3, "the border edit");
        try c.undoRedo(file, t2, t3, "Panel", "Panel", "border edit");
        try ed.key(.escape, .{});
        try c.frame(0.05);

        // Palette: a name is written, not hex; hex stays possible.
        _ = try ed.selectPath("Title");
        try c.frame(0.1);
        try c.openPick("Tint");
        c.expect(ed.ap.rows.items.len == 3, "the palette lists its colors", .{});
        try c.searchChoose("sky");
        const t4 = try c.replaceOnce(t3, ".str = .{ .key = \"UI.play\" } }", ".str = .{ .key = \"UI.play\" }, .tint = \"sky\" }");
        defer a.free(t4);
        c.expectText(file, t4, "the palette pick");
        try c.undoRedo(file, t3, t4, "Title", "Title", "palette pick");
        const tint_row = try c.propRow("Tint");
        c.expect(std.mem.eql(u8, ed.props.items[tint_row].label, "sky"), "the row names the palette color (\"{s}\")", .{ed.props.items[tint_row].label});
        try c.gridType("Tint", "Swatch", "#FF0000");
        const t5 = try c.replaceOnce(t4, ".tint = \"sky\"", ".tint = \"#FF0000\"");
        defer a.free(t5);
        c.expectText(file, t5, "a hex tint stays possible");
        try c.undoRedo(file, t4, t5, "Title", "Title", "hex tint");

        // Text style: the dropdown lists the font map.
        const st = try c.propRow("Style");
        try c.clickId(try c.rowPart(st, "Drop"));
        c.expect(ed.controls.isPopupOpen(ed.ids.drop_pop), "the style dropdown opens", .{});
        try c.clickId(ed.controls.rowNode(ed.ids.drop_list, 0) orelse return error.NoRow);
        try c.frame(0.1);
        const t6 = try c.replaceOnce(t5, ".style = \"title\"", ".style = \"body\"");
        defer a.free(t6);
        c.expectText(file, t6, "the style pick");
        try c.undoRedo(file, t5, t6, "Title", "Title", "style pick");

        // Loc key.
        try c.openPick("Key");
        c.expect(ed.ap.rows.items.len == 3 and std.mem.indexOf(u8, ed.ap.labels.items[0], "Play now") != null, "the key list shows keys with their source text (\"{s}\")", .{ed.ap.labels.items[0]});
        try c.searchChoose("shop");
        const t7 = try c.replaceOnce(t6, "\"UI.play\"", "\"UI.shop\"");
        defer a.free(t7);
        c.expectText(file, t7, "the key pick");
        try c.undoRedo(file, t6, t7, "Title", "Title", "key pick");
        while (ed.history.undoEntry() != null) try ed.stepHistory(true);
        try c.frame(0.1);
        c.expectFile(file, t0, "everything undone");
        c.expect(!c.logHas("failed"), "no write was rejected", .{});

        // A refusal: a generated node.
        const lines_before = ed.log.items.len;
        const gen = ed.findPath("Gen") orelse return error.NoSuchPath;
        try ed.openAssetPop(.texture, gen);
        c.expect(!ed.controls.isPopupOpen(ed.pn.pop) and ed.log.items.len > lines_before and c.logHas("a spec generated"), "the picker does not open on a generated node", .{});
        c.expectFile(file, t0, "and nothing is written");

        // Recording into a state: the pick becomes a patch of the state, the base is untouched.
        _ = try ed.selectPath("Box");
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "alt" });
        c.expect(ed.recTarget() != null, "a state is the recording target", .{});
        _ = try ed.selectPath("Box");
        try c.tab(0);
        try c.frame(0.1);
        try c.openPick("Tint");
        try c.searchChoose("gold");
        const t8 = try c.replaceOnce(t0, ".alt = .{.{ \"Box\", .alpha, 100 }}", ".alt = .{.{ \"Box\", .alpha, 100 }, .{ \"Box\", .tint, \"gold\" }}");
        defer a.free(t8);
        c.expectText(file, t8, "a palette pick while recording writes a patch");
        try c.undoRedo(file, t0, t8, "Box", "Box", "recorded tint");
        while (ed.history.undoEntry() != null) try ed.stepHistory(true);
        try c.frame(0.1);
        c.expectFile(file, t0, "undone again");
        try c.tab(0);
        try c.frame(0.1);

        // The palette came from the project's palette.json, not from --palette: a reload looks again.
        c.expect(ed.palette != null and !ed.palette_given and ed.paletteArg() == null, "a palette found by convention is not passed again", .{});

        // A previewed state that is not recorded into patches the tint: the row must not name the base's palette color.
        const t_sky = try c.replaceOnce(t0, ".sprite = .{ .tex = \"tex/frame.png\" } },", ".sprite = .{ .tex = \"tex/frame.png\", .tint = \"sky\" } },");
        defer a.free(t_sky);
        const t_pv = try c.replaceOnce(t_sky, ".alt = .{.{ \"Box\", .alpha, 100 }}", ".alt = .{.{ \"Box\", .alpha, 100 }, .{ \"Box\", .tint, \"gold\" }}");
        defer a.free(t_pv);
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = file, .data = t_pv });
        try ed.checkReload();
        try c.frame(0.2);
        try c.frame(1.1);
        _ = try ed.selectPath("Box");
        ed.pvClear();
        try ed.rebuildProps();
        try c.frame(0.1);
        const base_tint = ed.props.items[try c.propRow("Tint")].label;
        c.expect(ed.pv.items.len == 0 and std.mem.eql(u8, base_tint, "sky"), "no state: the tint row names its palette color (\"{s}\")", .{base_tint});
        try ed.pvSet("mode", "alt", null);
        ed.recording = false;
        try ed.rebuildProps();
        c.expect(ed.props.items[try c.propRow("Tint")].label.len == 0, "a previewed state that patches the tint hides the base's palette name", .{});
        ed.pvClear();
        ed.recording = true;
        try ed.rebuildProps();
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = file, .data = t0 });
        try ed.checkReload();
        try c.frame(0.2);
        try c.frame(1.1);

        // A texture is picked for a sprite or a nine-slice only.
        const title = ed.findPath("Title") orelse return error.NoSuchPath;
        const lines_pick = ed.log.items.len;
        try ed.openAssetPop(.texture, title);
        c.expect(!ed.controls.isPopupOpen(ed.pn.pop) and ed.log.items.len > lines_pick and c.logHas("no sprite or nine-slice"), "the texture picker does not open on a text node", .{});

        // A scrub locks the inspector: the agent's pick_texture (openAssetPop) is refused as the Pick button is.
        const box = ed.findPath("Box") orelse return error.NoSuchPath;
        ed.scrub.active = true;
        const lines_scrub = ed.log.items.len;
        try ed.openAssetPop(.texture, box);
        c.expect(!ed.controls.isPopupOpen(ed.pn.pop) and ed.log.items.len > lines_scrub, "a picker does not open during a scrub", .{});
        ed.scrub.active = false;
        try ed.rebuildProps();
        c.expectFile(file, t0, "the refusals write nothing");

        // Loading the assets with an allocation failing at every point: no crash, and a clean load works after.
        {
            const counter = c.counter orelse return error.NoCounter;
            var k: usize = 0;
            var survived: usize = 0;
            var quiet: usize = 0;
            // Until the load makes fewer allocations than the failing index, a few indices running (allocations
            // that are not made on every load, such as the text engine's, move the count).
            while (k < 4000 and quiet < 16) : (k += 1) {
                counter.fail_index = counter.alloc_index + k;
                ed.loadAssets();
                const failed = counter.has_induced_failure;
                counter.has_induced_failure = false;
                counter.fail_index = std.math.maxInt(usize);
                if (failed) {
                    survived += 1;
                    quiet = 0;
                } else quiet += 1;
            }
            c.expect(survived > 10 and k < 4000, "asset loading survived {d} allocation failures", .{survived});
            ed.loadAssets();
            try c.frame(0.1);
            c.expect(ed.assets != null and ed.bridge != null and ed.lang == 0 and ed.locOf() != null, "and loads cleanly after them", .{});
            c.expect(ed.menu.view[ed.menu.view.len - 1].sub.len == 5, "with the Language menu back", .{});
        }

        // A key the catalog lacks, and a style nobody knows, are flagged.
        const odd = try c.replaceOnce(t0, "\"UI.play\"", "\"UI.nope\"");
        defer a.free(odd);
        const odd2 = try c.replaceOnce(odd, ".style = \"title\"", ".style = \"weird\"");
        defer a.free(odd2);
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = file, .data = odd2 });
        try ed.checkReload();
        try c.frame(0.2);
        try c.frame(1.1);
        _ = try ed.selectPath("Title");
        try c.frame(0.1);
        c.expect(c.logHas("not in the loc catalog: UI.nope"), "a missing key is said in the console", .{});
        _ = try c.propRow("Key (missing)");
        _ = try c.propRow("Style (unknown)");
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = file, .data = t0 });
        try ed.checkReload();
        try c.frame(0.2);
        try c.frame(1.1);

        // Idle frames allocate nothing: with a language on the canvas, and with a picker open on top of it.
        try ed.setLanguage(2);
        _ = try ed.selectPath("Panel");
        try c.frame(0.1);
        try c.idleFrames("pseudo-localization");
        try c.openPick("Texture");
        try c.idleFrames("the picker and pseudo-localization");
        try ed.key(.escape, .{});
        try c.frame(0.1);
        try ed.setLanguage(0);
        c.expectFile(file, t0, "the whole script leaves the file as it was");
    }


    /// A screen built from nothing: File > New, a nine-slice panel, a tinted sprite and a styled, localized, tinted text, every value
    /// from a picker; it bakes, and the file is exactly `scratch_expected`.
    fn assetsScratch(c: *Check, dir: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        try c.menuPick("MenuBar/item1", &.{"Menu0/r2"});
        c.expect(std.mem.eql(u8, ed.doc_name, "NewScreen") and ed.doc_live, "File > New opens NewScreen (\"{s}\")", .{ed.doc_name});
        const file = try std.fs.path.join(a, &.{ dir, "NewScreen.ui.zon" });
        defer a.free(file);
        // The panel.
        _ = try ed.selectPath("");
        try ed.runCmd(.add_nine);
        c.expectSel("Nine", "a nine-slice");
        try c.frame(0.1);
        try c.openPick("Texture");
        try c.searchChoose("frame");
        try c.openPick("Texture");
        try c.clickId(ed.pn.border);
        ed.border_input.setValue("");
        try ed.typed("6");
        try ed.key(.enter, .{});
        try c.frame(0.1);
        try ed.key(.escape, .{});
        try c.frame(0.1);
        // The sprite.
        _ = try ed.selectPath("");
        try ed.runCmd(.add_sprite);
        c.expectSel("Sprite", "a sprite");
        try c.frame(0.1);
        try c.openPick("Texture");
        try c.searchChoose("gem");
        try c.openPick("Tint");
        try c.searchChoose("gold");
        // The text.
        _ = try ed.selectPath("");
        try ed.runCmd(.add_text);
        c.expectSel("Text", "a text");
        try c.frame(0.1);
        try c.openPick("Text");
        try c.searchChoose("quests");
        const st = try c.propRow("Style");
        try c.clickId(try c.rowPart(st, "Drop"));
        try c.clickId(ed.controls.rowNode(ed.ids.drop_list, 2) orelse return error.NoRow);
        try c.frame(0.1);
        try c.openPick("Tint");
        try c.searchChoose("ink");
        try c.checkReloadNow();
        c.expect(ed.doc_live and ed.reload.?.diagnostic() == null, "the screen bakes", .{});
        c.expectText(file, scratch_expected, "the screen built from pickers");
        c.expect(ed.doc.runtime.find("Nine") != null and ed.doc.runtime.find("Sprite") != null and ed.doc.runtime.find("Text") != null, "the runtime has its nodes", .{});
        try ed.setLanguage(1);
        try c.frame(0.1);
        const fr = try c.glyphs("Text");
        try ed.setLanguage(0);
        try c.frame(0.1);
        const en = try c.glyphs("Text");
        c.expect(en > 0 and fr > en, "the localized text draws ({d} glyphs, {d} in French)", .{ en, fr });
        c.expectText(file, scratch_expected, "and the previewed language wrote nothing");
    }

    /// Menus, pickers and the name editor, opened and closed: counted by the caller.
    fn structureFrames(c: *Check) !void {
        const ed = c.ed;
        _ = try ed.selectPath("Container");
        try c.frame(0.05);
        c.phase = "bar menu";
        c.measure(.begin);
        try c.clickNode("MenuBar/item2");
        try c.clickNode("Menu0/r4");
        try ed.key(.escape, .{});
        try ed.key(.escape, .{});
        c.measure(.end);
        const row = try c.treeRowCentre("Container");
        c.phase = "context menu";
        c.measure(.begin);
        try ed.secondaryDown(row[0], row[1]);
        try c.frame(0.05);
        try ed.key(.escape, .{});
        c.measure(.end);
        c.phase = "picker";
        c.measure(.begin);
        try ed.openPicker();
        try c.frame(0.05);
        try ed.key(.escape, .{});
        c.measure(.end);
        c.phase = "rename";
        c.measure(.begin);
        try ed.key(.f2, .{});
        try c.frame(0.05);
        try ed.key(.escape, .{});
        c.measure(.end);
        c.phase = "idle";
        c.measure(.begin);
        for (0..3) |_| try c.frame(0.5);
        try c.frame(1.1);
        c.measure(.end);
    }

    /// Input that exercises every steady-state path, for the allocation count.
    // ── states (U6b), on a sample project ──

    fn boxNode(rt: *@FieldType(ui.Screen, "runtime"), path: []const u8) ?*const schema.Node {
        const n = rt.readNode(rt.find(path) orelse return null) orelse return null;
        return &n.p;
    }

    fn widthOf(rt: *@FieldType(ui.Screen, "runtime"), path: []const u8) f32 {
        const n = boxNode(rt, path) orelse return -1;
        return switch (n.size.w) {
            .px => |v| v,
            else => -1,
        };
    }

    fn boxW(c: *Check, path: []const u8) f32 {
        return widthOf(&c.ed.doc.runtime, path);
    }

    fn boxX(c: *Check, path: []const u8) f32 {
        const n = boxNode(&c.ed.doc.runtime, path) orelse return -1;
        return n.offset[0];
    }

    fn has(text: []const u8, needle: []const u8) bool {
        return std.mem.indexOf(u8, text, needle) != null;
    }

    fn tab(c: *Check, index: u32) !void {
        try c.ed.controls.selectTab(c.ed.ids.tabs, index);
        try c.frame(0.1);
    }

    /// A node of row `index` of the transition grid, scrolled into view.
    fn tPart(c: *Check, index: u32, part: []const u8) !Id {
        const ed = c.ed;
        try c.frame(0.05);
        const row = ed.controls.propRowNode(ed.ids.tgrid, index) orelse return error.NoRow;
        return ed.screen.runtime.findFrom(row, part) orelse error.NoRowPart;
    }

    fn rowIndex(c: *Check, want: StRow) ?u32 {
        for (c.ed.stRows(), 0..) |r, i| if (Editor.sameRow(r, want)) return @intCast(i);
        return null;
    }

    /// A click on a States tree row (revealed first): the editor acts on it.
    fn pickRow(c: *Check, want: StRow) !void {
        const i = c.rowIndex(want) orelse return error.NoRow;
        if (!c.ed.statesTabActive()) try c.tab(1);
        try c.ed.controls.revealNode(c.ed.ids.st_tree, i);
        try c.frame(0.05);
        try c.clickId(c.ed.controls.treeRowNode(c.ed.ids.st_tree, i) orelse return error.NoRow);
        try c.frame(0.05);
    }

    /// The runtime's own blend: a second document, put in state `from`, then `to`, stepped `seconds`; its Box width and x.
    fn reference(c: *Check, from: []const u8, to: []const u8, seconds: f32) ![2]f32 {
        const ed = c.ed;
        var ref: ui.Screen = undefined;
        try ed.reload.?.create(c.a, &ref, "Main", .{ .pixels = default_canvas, .engine = ed.engine.apiEngine() }, null, null);
        defer {
            ed.reload.?.remove(&ref);
            ref.deinit();
        }
        const rt = &ref.runtime;
        try rt.setState(rt.publicId(0), "mode", from);
        ref.finishTransitions(null);
        try rt.setState(rt.publicId(0), "mode", to);
        if (seconds > 0) _ = ref.step(seconds);
        const n = boxNode(rt, "Box") orelse return error.NoSuchNode;
        return .{ widthOf(rt, "Box"), n.offset[0] };
    }

    fn scrubRound(c: *Check) !void {
        const ed = c.ed;
        c.measure(.begin);
        for ([_]f32{ 0.2, 0.5, 0.9, 0.4, 1, 0 }) |t| {
            try ed.controls.setValue(ed.ids.st_slider, t);
            try ed.handleEvents();
            try c.frame(0.016);
        }
        ed.scrub.playing = true;
        ed.scrub.t = 0.5;
        for (0..4) |_| try c.frame(0.1);
        ed.scrub.playing = false;
        c.measure(.end);
    }

    fn states(c: *Check, project: []const u8) !void {
        const ed = c.ed;
        const a = c.a;
        const file = try std.fs.path.join(a, &.{ project, "Main.ui.zon" });
        defer a.free(file);
        try ed.setZoom(1);
        const t0 = try c.fileNow(file);
        defer a.free(t0);
        c.expect(std.mem.eql(u8, ed.doc_name, "Main"), "the sample opens (\"{s}\")", .{ed.doc_name});

        // The tab and the tree.
        try ed.controls.selectTab(ed.ids.tabs, 1);
        try c.frame(0.1);
        c.expect(ed.statesTabActive() and (try c.rect(ed.find(p_states))).w > 0, "the States tab shows its pane", .{});
        c.expect(!(try ed.screen.read(ed.ids.grid)).visible, "and hides the inspector's grid", .{});
        const rows = ed.stRows();
        c.expect(rows.len == 13, "the tree lists {d} rows, wanted 13", .{rows.len});
        c.expect(rows.len == 13 and rows[0].kind == .category and std.mem.eql(u8, rows[0].cat, "mode") and rows[1].kind == .default and rows[2].kind == .state and std.mem.eql(u8, rows[2].name, "big") and rows[3].kind == .patch and rows[3].prop == .w and rows[6].kind == .patch, "category, default, state and patch rows in order", .{});
        c.expect(rows.len == 13 and rows[7].kind == .category and rows[7].cat.len != 0 and rows[11].kind == .state, "both categories are listed", .{});
        _ = try ed.selectPath("Box");
        try c.frame(0.05);

        // Preview: a click on a state row. Nothing is written.
        try c.clickId(ed.controls.treeRowNode(ed.ids.st_tree, 2) orelse return error.NoRow);
        try c.frame(0.05);
        c.expect(ed.pv.items.len == 1 and std.mem.eql(u8, ed.pv.items[0].name, "big"), "a click on a state previews it", .{});
        c.expect(c.boxW("Box") == 80 and c.boxX("Box") == 50, "the canvas shows the state (w {d}, x {d})", .{ c.boxW("Box"), c.boxX("Box") });
        c.expectFile(file, t0, "previewing writes nothing");
        c.expect(c.historyCount() == 0, "and records no undo step", .{});
        c.expect(has(ed.st_ind.buf[0..ed.st_ind.len], "recording into mode.big"), "the indicator names the state being recorded", .{});
        c.expect(std.mem.eql(u8, ed.st[ed.st_cur].nodes.items[2].label, "big  \u{b7} previewed"), "the previewed row is marked", .{});
        const w_row = try c.propRow("Width");
        c.expect(ed.props.items[w_row].value.float == 80, "the inspector shows the state's value", .{});

        // Default clears it (a new runtime tree).
        try c.clickId(ed.controls.treeRowNode(ed.ids.st_tree, 1) orelse return error.NoRow);
        try c.frame(0.05);
        c.expect(ed.pv.items.len == 0 and c.boxW("Box") == 40, "Default clears the preview (w {d})", .{c.boxW("Box")});
        c.expect(has(ed.st_ind.buf[0..ed.st_ind.len], "no state previewed"), "the indicator says edits go to the base", .{});
        c.expectSel("Box", "the selection survives the preview");
        try c.clickId(ed.controls.treeRowNode(ed.ids.st_tree, 2) orelse return error.NoRow);
        try c.frame(0.05);

        // Recording: an inspector edit becomes the state's patch.
        try c.tab(0);
        try c.gridType("Width", "Num1", "60");
        const t1 = try c.fileNow(file);
        defer a.free(t1);
        c.expect(has(t1, ".{ \"Box\", .w, 60 }") and !has(t1, ".{ \"Box\", .w, 80 }") and has(t1, ".size = .{ .w = 40, .h = 40 }, .offset = .{ 10, 10 }"), "a recorded edit rewrites the patch and leaves the base", .{});
        c.expect(c.historyCount() == 1 and std.mem.eql(u8, ed.history.list.items[0].label, "Set Width on Box in mode.big"), "one undo step, labelled with the state", .{});
        c.expect(ed.pv.items.len == 1 and c.boxW("Box") == 60, "the preview stays on the state after the write (w {d})", .{c.boxW("Box")});
        try c.undoRedo(file, t0, t1, "Box", "Box", "undo and redo of a recorded edit");
        c.expect(c.boxW("Box") == 60 and ed.pv.items.len == 1, "the redo shows the patch", .{});
        // The inspector marks the patched properties and offers reset.
        const wr = try c.propRow("Width");
        const hr = try c.propRow("Height");
        c.expect(ed.props.items[wr].overridden and !ed.props.items[hr].overridden, "the patched property is marked, the others are not", .{});

        // A drag records x into the state; the base offset is untouched.
        const t_pre_drag = try c.fileNow(file);
        defer a.free(t_pre_drag);
        try c.dragBy(try c.centreEditor("Box"), 12, 0, false);
        const t2 = try c.fileNow(file);
        defer a.free(t2);
        c.expect(!std.mem.eql(u8, t2, t_pre_drag) and !has(t2, ".{ \"Box\", .x, 50 }") and has(t2, ".offset = .{ 10, 10 }"), "a drag records x in the state's patch, not in the base", .{});
        c.expect(std.mem.eql(u8, ed.history.list.items[ed.history.applied - 1].label, "Move Box in mode.big"), "labelled Move Box in mode.big", .{});
        try c.undoRedo(file, t_pre_drag, t2, "Box", "Box", "undo and redo of a recorded drag");

        // Reset removes the patch.
        const reset_btn = try c.rowPart(wr, "Reset");
        try c.clickId(reset_btn);
        try c.frame(0.05);
        const t3 = try c.fileNow(file);
        defer a.free(t3);
        c.expect(!has(t3, ".{ \"Box\", .w, 60 }") and c.boxW("Box") == 40, "reset removes the patch (w {d})", .{c.boxW("Box")});
        c.expect(std.mem.eql(u8, ed.history.list.items[ed.history.applied - 1].label, "Reset Width on Box in mode.big"), "labelled Reset Width on Box in mode.big", .{});
        try c.undoRedo(file, t2, t3, "Box", "Box", "undo and redo of a reset");
        try ed.stepHistory(true);
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t_pre_drag, "undo of the reset and the drag");

        // The switch edits the base instead; a property the state patches stays refused, with the state named.
        try c.tab(1);
        try c.clickId(ed.ids.st_rec);
        try c.frame(0.05);
        c.expect(!ed.recording and has(ed.st_ind.buf[0..ed.st_ind.len], "edits go to the base"), "the toolbar switch turns recording off", .{});
        try c.tab(0);
        try c.gridType("Width", "Num1", "70");
        c.expectFile(file, t_pre_drag, "a base edit of a property the state patches writes nothing");
        c.expect(c.logHas("active state patches it"), "and the console points at the state", .{});
        try c.dragBy(try c.centreEditor("Box"), 12, 0, false);
        c.expectFile(file, t_pre_drag, "a drag of a patched property writes nothing");
        c.expect(c.logHas("cannot move Box: its active state patches it"), "the drag says why", .{});
        try c.gridType("Height", "Num1", "50");
        const t4 = try c.fileNow(file);
        defer a.free(t4);
        c.expect(!std.mem.eql(u8, t4, t_pre_drag) and has(t4, ".h = 50"), "a property it does not patch is edited in the base", .{});
        try c.undoRedo(file, t_pre_drag, t4, "Box", "Box", "undo and redo of a base edit under a preview");
        try ed.stepHistory(true);
        try c.frame(0.05);
        try c.tab(1);
        try c.clickId(ed.ids.st_rec);
        try c.frame(0.05);
        c.expect(ed.recording, "the switch turns recording on again", .{});

        // The transition fields.
        try c.pickRow(.{ .kind = .category, .cat = "mode" });
        c.expect(ed.t_props.items.len == 5 and ed.t_props.items[1].value.float == 1000 and ed.t_props.items[3].value.choice == easeIndex(.out_quad), "the category's default transition is in the grid", .{});
        const before_dur = try c.fileNow(file);
        defer a.free(before_dur);
        try c.clickId(try c.tPart(1, "Num1"));
        c.expect(ed.editing != null, "a click on Duration opens the value editor", .{});
        try ed.typed("400");
        try ed.key(.enter, .{});
        try c.frame(0.05);
        const t5 = try c.fileNow(file);
        defer a.free(t5);
        c.expect(has(t5, ".default = .{ .duration_ms = 400"), "the duration is written to the category default", .{});
        c.expect(std.mem.eql(u8, ed.history.list.items[ed.history.applied - 1].label, "Set transition of category mode"), "one labelled step", .{});
        try c.undoRedo(file, before_dur, t5, "Box", "Box", "undo and redo of a transition edit");
        try ed.commitTransition(3, .{ .choice = easeIndex(.in_cubic) });
        try c.frame(0.05);
        const t6 = try c.fileNow(file);
        defer a.free(t6);
        c.expect(has(t6, ".ease = .in_cubic"), "the ease is written", .{});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t5, "undo of the ease");
        // Reset removes the default.
        try c.clickId(try c.tPart(1, "Reset"));
        try c.frame(0.05);
        const t7 = try c.fileNow(file);
        defer a.free(t7);
        c.expect(!has(t7, ".default = ") and has(t7, ".states = .{ .big"), "reset removes the category default", .{});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t5, "undo of the reset");
        // A state's own transition (delay 200 ms in the sample).
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big" });
        c.expect(ed.t_props.items.len == 5 and ed.t_props.items[4].value.choice == 0 and ed.t_props.items[2].value.float == 200 and ed.t_props.items[2].overridden, "a state's own transition is in the grid", .{});
        try c.clickId(try c.tPart(2, "Num1"));
        try ed.typed("100");
        try ed.key(.enter, .{});
        try c.frame(0.05);
        const t8 = try c.fileNow(file);
        defer a.free(t8);
        c.expect(has(t8, ".delay_ms = 100"), "the state's delay is written", .{});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t5, "undo of the delay");
        // A clip in place of the time, delay and ease (the sample's `pop`), and back to a timed blend.
        try ed.commitTransition(4, .{ .choice = 1 });
        try c.frame(0.05);
        const tc1 = try c.fileNow(file);
        defer a.free(tc1);
        c.expect(has(tc1, ".big = .{ .clip = \"pop\" }") and ed.t_props.items[4].value.choice == 1, "the clip replaces the state's timing", .{});
        try ed.commitTransition(1, .{ .float = 300 });
        try c.frame(0.05);
        const tc2 = try c.fileNow(file);
        defer a.free(tc2);
        c.expect(has(tc2, ".big = .{ .duration_ms = 300 }") and ed.t_props.items[4].value.choice == 0, "a duration takes the clip's place", .{});
        try ed.stepHistory(true);
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t5, "undo of the clip");
        // Undo all the way: the file is the sample again.
        while (ed.history.applied > 0) try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t0, "every step undone");
        c.expect(ed.pv.items.len == 1 and std.mem.eql(u8, ed.pv.items[0].name, "big"), "the preview survives all of it", .{});

        // The operations, each one step with undo and redo byte for byte.
        _ = try ed.selectPath("Box");
        try c.frame(0.05);
        const Step = struct { label: []const u8, needle: []const u8 };
        // Add category, add state, rename state, duplicate, delete patch, delete state, delete category.
        var before = try a.dupe(u8, t0);
        defer a.free(before);
        const buttons = [_]Id{ ed.ids.st_add_cat, ed.ids.st_add };
        const steps = [_]Step{ .{ .label = "Add category category", .needle = ".category = .{}" }, .{ .label = "Add state category.state", .needle = ".state = .{}" } };
        for (buttons, steps) |btn, st| {
            // An undone category leaves no selection: pick it again for the state.
            if (btn == ed.ids.st_add) try c.pickRow(.{ .kind = .category, .cat = "category" });
            try c.clickId(btn);
            try c.frame(0.05);
            const now = try c.fileNow(file);
            defer a.free(now);
            c.expect(has(now, st.needle) and std.mem.eql(u8, ed.history.list.items[ed.history.applied - 1].label, st.label), "{s}: written, labelled", .{st.label});
            try c.undoRedo(file, before, now, "Box", "Box", st.label);
            a.free(before);
            before = try a.dupe(u8, now);
        }
        // Undone and redone, the new state is no longer previewed: a click on its row previews it again.
        try c.pickRow(.{ .kind = .state, .cat = "category", .name = "state" });
        c.expect(ed.pv.items.len == 2, "a state row previews ({d})", .{ed.pv.items.len});
        // Rename it (F2 with the tab showing), then the sample's small.
        c.expect(ed.st_sel != null and ed.stRow(ed.st_sel.?).?.kind == .state, "the new state is selected", .{});
        try ed.key(.f2, .{});
        c.expect(ed.st_renaming != null, "F2 renames the selected state", .{});
        try ed.typed("wide");
        try ed.key(.enter, .{});
        try c.frame(0.05);
        const t9 = try c.fileNow(file);
        defer a.free(t9);
        c.expect(has(t9, ".wide = .{}") and !has(t9, ".state = .{}"), "the state is renamed", .{});
        c.expect(ed.pvFind("category") != null and std.mem.eql(u8, ed.pv.items[ed.pvFind("category").?].name, "wide"), "its preview follows the rename", .{});
        try c.undoRedo(file, before, t9, "Box", "Box", "rename state");
        a.free(before);
        before = try a.dupe(u8, t9);
        // Duplicate big: patches and transition copy.
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big" });
        try c.clickId(ed.ids.st_dup);
        try c.frame(0.05);
        const t10 = try c.fileNow(file);
        defer a.free(t10);
        c.expect(has(t10, ".big2 = .{ .{ \"Box\", .w, 80 }, .{ \"Box\", .x, 50 } }") and has(t10, ".big2 = .{ .duration_ms = 800"), "Dup copies the patches and the transition", .{});
        try c.undoRedo(file, t9, t10, "Box", "Box", "duplicate state");
        // Delete one patch (its row), then the state, then the category.
        try c.pickRow(.{ .kind = .patch, .cat = "mode", .name = "big2", .node = "Box", .prop = .x });
        try c.clickId(ed.ids.st_del);
        try c.frame(0.05);
        const t11 = try c.fileNow(file);
        defer a.free(t11);
        c.expect(has(t11, ".big2 = .{.{ \"Box\", .w, 80 }}") or has(t11, ".big2 = .{ .{ \"Box\", .w, 80 } }"), "Del removes the selected patch", .{});
        try c.undoRedo(file, t10, t11, "Box", "Box", "delete patch");
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big2" });
        try ed.key(.delete, .{});
        try c.frame(0.05);
        const t12 = try c.fileNow(file);
        defer a.free(t12);
        c.expect(!has(t12, "big2"), "Delete removes the state with its transition", .{});
        try c.undoRedo(file, t11, t12, "Box", "Box", "delete state");
        try c.pickRow(.{ .kind = .category, .cat = "category" });
        try c.clickId(ed.ids.st_del);
        try c.frame(0.05);
        const t13 = try c.fileNow(file);
        defer a.free(t13);
        c.expect(!has(t13, ".category = "), "Del removes a category", .{});
        try c.undoRedo(file, t12, t13, "Box", "Box", "delete category");
        // Back to the sample.
        while (ed.history.undoEntry() != null) try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t0, "every operation undone");

        // Refusals: a state a selection names, a generated node.
        try c.pickRow(.{ .kind = .state, .cat = "other", .name = "x" });
        const hist = c.historyCount();
        try c.clickId(ed.ids.st_del);
        try c.frame(0.05);
        c.expectFile(file, t0, "deleting a state a selection names writes nothing");
        c.expect(c.logHas("names it") and c.historyCount() == hist, "the console says why", .{});
        try c.pickRow(.{ .kind = .category, .cat = "other" });
        try ed.beginStateRename(ed.st_sel.?);
        try ed.typed("renamed");
        try ed.key(.enter, .{});
        try c.frame(0.05);
        c.expectFile(file, t0, "renaming a category a selection names writes nothing");
        const gen = ed.findPath("Gen") orelse return error.NoSuchPath;
        const ops = [_]Op{.{ .prop = .x, .value = .{ .number = 5 } }};
        const refused = if (ed.commit(gen, &ops, "Set X on Gen")) |_| false else |err| err == error.Generated;
        c.expect(refused, "a recorded edit of a generated node is refused", .{});
        c.expectFile(file, t0, "and writes nothing");
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big" });

        // Scrub: the runtime's own blend at t = 0, 0.5 and 1, back and forth.
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "small" });
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big" });
        c.expect(ed.scrubSpan() == 1.0, "the span is delay plus duration ({d} s)", .{ed.scrubSpan()});
        c.expect(ed.controls.isEnabled(ed.ids.st_slider), "the slider is enabled", .{});
        for ([_]f32{ 0.5, 0, 1, 0.25, 0 }) |t| {
            try ed.controls.setValue(ed.ids.st_slider, t);
            try ed.handleEvents();
            try c.frame(0.016);
            const want = try c.reference("small", "big", t * 1.0);
            c.expect(ed.scrub.active, "the slider starts a session", .{});
            c.expect(@abs(c.boxW("Box") - want[0]) < 0.001 and @abs(c.boxX("Box") - want[1]) < 0.001, "scrub at {d}: w {d}, x {d}; the runtime's own blend: w {d}, x {d}", .{ t, c.boxW("Box"), c.boxX("Box"), want[0], want[1] });
        }
        c.expect(c.boxW("Box") == 20, "t = 0 is the previous state (w {d})", .{c.boxW("Box")});
        try ed.controls.setValue(ed.ids.st_slider, 1);
        try ed.handleEvents();
        c.expect(c.boxW("Box") == 80, "t = 1 is the end (w {d})", .{c.boxW("Box")});
        c.expectFile(file, t0, "scrubbing writes nothing");
        // Warm-up, then one counted round: scrubbing and playing allocate nothing.
        for (0..3) |_| try c.scrubRound();
        c.measured_bytes = 0;
        c.measured_calls = 0;
        try c.scrubRound();
        c.expect(c.measured_bytes == 0 and c.measured_calls == 0, "scrub and play allocated {d} bytes in {d} calls", .{ c.measured_bytes, c.measured_calls });
        // Stop ends the session at the end; Play runs it.
        try c.clickId(ed.ids.st_stop);
        try c.frame(0.05);
        c.expect(!ed.scrub.active and c.boxW("Box") == 80, "Stop ends the session in the previewed state", .{});
        try c.clickId(ed.ids.st_play);
        try c.frame(0.016);
        c.expect(ed.scrub.playing and ed.scrub.active, "Play starts the transition", .{});
        for (0..14) |_| try c.frame(0.1);
        c.expect(!ed.scrub.playing and ed.scrub.t == 1 and c.boxW("Box") == 80, "Play runs to the end", .{});
        c.expectFile(file, t0, "playing writes nothing");
        // A reload ends the session and keeps the preview.
        try c.clickId(ed.ids.st_stop);
        c.expect(ed.pv.items.len >= 1, "the preview is kept", .{});

        try c.pickRow(.{ .kind = .default, .cat = "other" });
        // A drag in a parked scrub starts from the end pose, not from the in-between one. big -> small tweens x from 50 back
        // to the base 10, so a stale pose would show up in the written value.
        try c.pickRow(.{ .kind = .default, .cat = "mode" });
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big" });
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "small" });
        _ = try ed.selectPath("Box");
        try c.frame(0.05);
        for ([_]bool{ true, false }) |recording| {
            if (ed.recording != recording) {
                try c.tab(1);
                try c.clickId(ed.ids.st_rec);
                try c.frame(0.05);
            }
            // A press is judged on the final rectangle (the press ends the scrub first): the centre of Box as it ends up.
            const press = try c.centreEditor("Box");
            try ed.controls.setValue(ed.ids.st_slider, 0.5);
            try ed.handleEvents();
            try c.frame(0.016);
            const parked = c.boxX("Box");
            c.expect(ed.scrub.active and parked > 10.5 and parked < 49.5, "the scrub is parked between the poses (x {d})", .{parked});
            try c.dragBy(press, 12, 0, false);
            const written = try c.fileNow(file);
            defer a.free(written);
            if (recording) {
                c.expect(has(written, ".{ \"Box\", .x, 22 }") and has(written, ".offset = .{ 10, 10 }"), "recording: the patch is the end pose plus the drag (x 22)", .{});
            } else {
                c.expect(has(written, ".offset = .{ 22, 10 }") and !has(written, ".{ \"Box\", .x, 22 }"), "base: the offset is the end pose plus the drag (22)", .{});
            }
            try ed.stepHistory(true);
            try c.frame(0.05);
            c.expectFile(file, t0, "undo of the drag in a parked scrub");
        }
        // The inspector is read-only while a scrub is active: a number field scrubs from the value its row held at the press,
        // which would be the parked pose. A drag of X on the grid writes nothing; Stop makes the rows editable, and the same
        // drag then lands where one on a scrub-free grid does.
        try c.tab(0);
        // Without a scrub: the reference value of the same drag.
        try c.dragBy(try c.xFieldAt(), 40, 0, false);
        const t_ref = try c.fileNow(file);
        defer a.free(t_ref);
        const ref_x = offsetX(t_ref) orelse return c.expect(false, "the grid drag of X wrote an offset", .{});
        c.expect(ref_x > 10, "a drag of X on the grid moves it (x {d})", .{ref_x});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t0, "undo of the grid drag");
        // The same drag in a parked scrub (the slider moved, as the repro does): refused, nothing written.
        try ed.controls.setValue(ed.ids.st_slider, 0.5);
        try ed.handleEvents();
        try c.frame(0.016);
        // The slider's release, as a real one raises it: the inspector is rebuilt from the parked pose.
        try ed.onEvent(.{ .kind = .value_committed, .node = ed.ids.st_slider, .value = 0.5 });
        try c.frame(0.016);
        c.expect(ed.scrub.active and c.boxX("Box") > 10.5 and c.boxX("Box") < 49.5, "the scrub is parked (x {d})", .{c.boxX("Box")});
        const xi2 = try c.propRow("X");
        c.expect(ed.props.items[xi2].read_only and ed.binds.items[xi2] == null, "the X row is read-only in a scrub", .{});
        c.expect(c.hasSection("Scrubbing") and (try c.propRow("Read-only")) < ed.props.items.len, "the grid says to stop the scrub", .{});
        const hist_s = c.historyCount();
        try c.dragBy(try c.xFieldAt(), 40, 0, false);
        c.expectFile(file, t0, "a grid drag in a parked scrub writes nothing");
        try c.clickId(try c.rowPart(try c.propRow("Y"), "Num1"));
        c.expect(ed.editing == null, "a click on a number field opens no editor in a scrub", .{});
        // A write that still arrives (a stale row) is refused, and the scrub stays.
        const ghost: kit.controls.Event = .{ .kind = .prop_committed, .node = ed.ids.grid, .index = xi2, .prop = .{ .float = 99 } };
        try ed.onEvent(ghost);
        try ed.onEvent(.{ .kind = .reset, .node = ed.ids.grid, .index = xi2 });
        c.expectFile(file, t0, "a committed value in a scrub writes nothing");
        c.expect(ed.scrub.active and c.historyCount() == hist_s and c.logHas("Press Stop to edit"), "and says to press Stop", .{});
        // Stop: editable again, and the drag lands exactly where the scrub-free one did.
        try c.tab(1);
        try c.clickId(ed.ids.st_stop);
        try c.tab(0);
        try c.frame(0.05);
        c.expect(!ed.scrub.active and !ed.props.items[try c.propRow("X")].read_only and !c.hasSection("Scrubbing"), "Stop makes the rows editable", .{});
        try c.dragBy(try c.xFieldAt(), 40, 0, false);
        const t_stop = try c.fileNow(file);
        defer a.free(t_stop);
        c.expect(offsetX(t_stop) == ref_x, "after Stop the drag writes {d} like the scrub-free one (got {?d})", .{ ref_x, offsetX(t_stop) });
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t0, "undo of the drag after Stop");
        // A typed value after a scrub, through Stop, is written whole.
        try ed.controls.setValue(ed.ids.st_slider, 0.5);
        try ed.handleEvents();
        try c.frame(0.016);
        try c.tab(1);
        try c.clickId(ed.ids.st_stop);
        try c.tab(0);
        try c.frame(0.05);
        try c.gridType("Y", "Num1", "40");
        const t_y = try c.fileNow(file);
        defer a.free(t_y);
        c.expect(has(t_y, ".offset = .{ 10, 40 }"), "a typed Y after Stop writes only what was typed", .{});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t0, "undo of the inspector edit");
        try c.tab(1);
        try c.clickId(ed.ids.st_rec);
        try c.frame(0.05);
        c.expect(ed.recording, "recording is on again", .{});

        // Reset of a property the recorded state does not patch: refused with a message, nothing written.
        try c.tab(0);
        const hist_before = c.historyCount();
        try ed.onReset(try c.propRow("Height"));
        c.expect(c.logHas("nothing to reset") and c.historyCount() == hist_before, "Reset on an unpatched property says so", .{});
        c.expectFile(file, t0, "and writes nothing");

        // Another category's state that patches the grabbed axis still wins over a recorded drag.
        try c.pickRow(.{ .kind = .state, .cat = "other", .name = "y" });
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big" });
        try c.dragBy(try c.centreEditor("Box"), 12, 0, false);
        c.expectFile(file, t0, "a recorded drag of x is refused while other.y patches x");
        c.expect(c.logHas("cannot move Box: its active state patches it"), "and says why", .{});
        // Its own axis it may write: the height handle is free.
        try c.pickRow(.{ .kind = .default, .cat = "other" });
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "big" });

        // A renamed preview keeps its place among the previewed states (the newest is the recording target).
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "small" });
        try c.pickRow(.{ .kind = .state, .cat = "other", .name = "y" });
        c.expect(ed.pv.items.len == 2 and std.mem.eql(u8, ed.pv.items[1].cat, "other"), "other.y is the recording target", .{});
        try ed.beginStateRename(c.rowIndex(.{ .kind = .state, .cat = "mode", .name = "small" }).?);
        try ed.typed("tiny");
        try ed.key(.enter, .{});
        try c.frame(0.05);
        c.expect(ed.pv.items.len == 2 and std.mem.eql(u8, ed.pv.items[0].name, "tiny") and std.mem.eql(u8, ed.pv.items[1].cat, "other"), "the renamed preview keeps its place and other.y stays the target", .{});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t0, "undo of the rename");

        // A preview that an undo removes stays, marked gone: recorded edits are refused until a state is picked again.
        try c.pickRow(.{ .kind = .default, .cat = "other" });
        try c.pickRow(.{ .kind = .state, .cat = "mode", .name = "small" });
        try c.clickId(ed.ids.st_add);
        try c.frame(0.05);
        c.expect(ed.pv.items.len == 1 and !ed.pv.items[0].stale and std.mem.eql(u8, ed.pv.items[0].name, "state"), "+State previews the new state", .{});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expect(ed.pv.items.len == 1 and ed.pv.items[0].stale, "an undo that removes the state marks its preview gone", .{});
        c.expect(has(ed.st_ind.buf[0..ed.st_ind.len], "no longer exists"), "the indicator says so", .{});
        try c.tab(0);
        try c.gridType("Width", "Num1", "33");
        c.expectFile(file, t0, "a recorded edit into a vanished state writes nothing");
        c.expect(c.logHas("cannot record"), "and the console says why", .{});
        try c.dragBy(try c.centreEditor("Box"), 12, 0, false);
        c.expectFile(file, t0, "nor does a drag");
        try ed.stepHistory(false);
        try c.frame(0.05);
        c.expect(ed.pv.items.len == 1 and !ed.pv.items[0].stale, "a redo brings the preview back", .{});
        try ed.stepHistory(true);
        try c.frame(0.05);
        c.expectFile(file, t0, "undo again");
    }

    fn churn(c: *Check) !void {
        const ed = c.ed;
        const w = ed.canvas;
        for (0..6) |i| {
            const f: f32 = @floatFromInt(i);
            const p = try ed.docToEditor(w[0] * (0.1 + 0.15 * f), w[1] * (0.2 + 0.1 * f));
            try ed.hoverAt(p[0], p[1]);
            try c.frame(1.1);
        }
        try ed.controls.hover(2, 2);
        try ed.hoverLeave();
        const tree = try c.rect(ed.ids.tree);
        const pt = ui.layout.canvasToDevice(&ed.screen.runtime, .{ tree.x + 20, tree.y + 20 });
        try ed.wheel(pt[0], pt[1], 0, -2, false);
        try ed.wheel(pt[0], pt[1], 0, 2, false);
        const view = try c.rect(ed.ids.view);
        const vp = ui.layout.canvasToDevice(&ed.screen.runtime, .{ view.x + 30, view.y + 30 });
        try ed.wheel(vp[0], vp[1], 0, -2, false);
        try ed.wheel(vp[0], vp[1], 1, 2, false);
        try ed.hoverAt(vp[0], vp[1]);
        try ed.zoomStep(1);
        try c.frame(0.1);
        try ed.zoomStep(-1);
        try c.frame(0.1);
        // Selection on the canvas and in the tree, between two nodes.
        try ed.zoomFit();
        for (0..2) |_| {
            try c.clickDoc(w[0] * 0.1, w[1] * 0.4);
            try c.clickDoc(w[0] * 0.03, w[1] * 0.01);
            try c.frame(0.1);
            try c.clickRow(ed.ids.tree, ed.findPath("Main/Left").?);
            try c.clickRow(ed.ids.tree, ed.findPath("MenuBar").?);
            try c.frame(0.1);
        }
        for (0..3) |_| try c.frame(1.1);
    }
};

/// A sample document for the inspector's editing: a px-sized sprite, a text, a row with two children, and a node whose state
/// patches its y.
const sample_panel =
    \\// A sample for the inspector check.
    \\.{
    \\    .kind = .screen,
    \\    .name = "Panel",
    \\    .canvas = .{ 480, 270 },
    \\    .root = .{
    \\        .name = "Root",
    \\        .children = .{
    \\            .{ .name = "Box", .size = .{ .w = 120, .h = 60 }, .offset = .{ 40, 30 }, .sprite = .{ .tex = "white.png", .tint = "#3F88EA" } },
    \\            // The label.
    \\            .{ .name = "Label", .size = .{ .w = 200, .h = 24 }, .offset = .{ 40, 120 }, .text = .{ .style = "ui", .str = "Hello", .halign = .start, .valign = .center, .wrap = .none, .tint = "#FFFFFF" } },
    \\            .{ .name = "Group", .size = .{ .w = 200, .h = 80 }, .offset = .{ 240, 30 }, .layout = .{ .row = .{ .gap = 4 } }, .children = .{
    \\                .{ .name = "Item", .size = .{ .w = 40, .h = 40 }, .sprite = .{ .tex = "white.png", .tint = "#E8A33D" } },
    \\                .{ .name = "Other", .size = .{ .w = 40, .h = 40 }, .sprite = .{ .tex = "white.png", .tint = "#D9534F" } },
    \\            } },
    \\        },
    \\    },
    \\}
    ;

/// A component whose root has a state that patches its y: its x cannot be edited.
const sample_mover =
    \\.{ .kind = .component, .name = "Mover", .root = .{ .name = "Root", .size = .{ .w = 50, .h = 50 }, .state = .{ .none = "a" }, .offset = .{ 1, 2 }, .sprite = .{ .tex = "white.png", .tint = "#7CE0A3" } },
    \\  .states = .{ .none = .{ .a = .{ .{ "", .y, 5 } } } } }
    ;

/// A component with a stateful root: its active state patches the x of Pad, and a fractional offset and a stretched node
/// stand for the canvas drag's rounding and handles.
const sample_stated =
    \\.{ .kind = .component, .name = "Stated", .root = .{ .name = "Root", .state = .{ .none = "on" }, .children = .{
    \\    .{ .name = "Wide", .anchor = .stretch, .size = .{ .w = 20, .h = 20 } },
    \\    .{ .name = "Pad", .size = .{ .w = 40, .h = 40 }, .offset = .{ 10, 10 }, .sprite = .{ .tex = "white.png", .tint = "#7CE0A3" } },
    \\    .{ .name = "Frac", .size = .{ .w = 40, .h = 40 }, .offset = .{ 300, 20.25 }, .sprite = .{ .tex = "white.png", .tint = "#E8A33D" } },
    \\    .{ .name = "Anch", .size = .{ .w = 30, .h = 30 }, .offset = .{ 400, 200 }, .sprite = .{ .tex = "white.png", .tint = "#D9534F" } },
    \\} },
    \\  .states = .{ .none = .{ .on = .{ .{ "Pad", .x, 150 }, .{ "Anch", .pivot, .{ 0.5, 0.5 } } } } } }
    ;

/// The structure check's project: a screen with a state that patches A, a generated node, and two components (Part holds a Loop,
/// so adding a Part to Loop is a cycle the bake rejects).
const sample_struct_main =
    \\// A sample for the structure check.
    \\.{
    \\    .kind = .screen,
    \\    .name = "Main",
    \\    .canvas = .{ 480, 270 },
    \\    .root = .{
    \\        .name = "Root",
    \\        .state = .{ .none = "on" },
    \\        .children = .{
    \\            // The first box.
    \\            .{ .name = "A", .size = .{ .w = 100, .h = 40 }, .offset = .{ 10, 10 }, .sprite = .{ .tex = "white.png", .tint = "#3F88EA" } }, // trailing
    \\            .{
    \\                .name = "B",
    \\                .size = .{ .w = 100, .h = 60 },
    \\                .offset = .{ 10, 60 },
    \\                .children = .{
    \\                    // The kid.
    \\                    .{ .name = "Kid", .size = .{ .w = 20, .h = 20 }, .sprite = .{ .tex = "white.png" } },
    \\                },
    \\            },
    \\            .{ .name = "Gen", .generated = true, .size = .{ .w = 50, .h = 50 }, .offset = .{ 200, 10 }, .children = .{
    \\                .{ .name = "Inner", .size = .{ .w = 10, .h = 10 }, .sprite = .{ .tex = "white.png" } },
    \\            } },
    \\        },
    \\    },
    \\    .states = .{ .none = .{ .on = .{ .{ "A", .alpha, 128 } } } },
    \\}
    ;

const sample_struct_part =
    \\.{ .kind = .component, .name = "Part", .root = .{ .name = "Root", .size = .{ .w = 50, .h = 50 }, .sprite = .{ .tex = "white.png" }, .children = .{
    \\    .{ .name = "L", .instance = "Loop" },
    \\} } }
    ;

/// A component whose name has a `/` and a `.`, as the kit's do (`Kit/ItemCell`): its instance node is named without them.
const sample_struct_kit =
    \\.{ .kind = .component, .name = "Kit/Cell.Big", .root = .{ .name = "Root", .size = .{ .w = 30, .h = 30 }, .sprite = .{ .tex = "white.png" } } }
    ;

/// A node that is not generated itself holds a generated one.
const sample_struct_wrapped =
    \\.{ .kind = .screen, .name = "Wrapped", .canvas = .{ 480, 270 }, .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "Wrap", .size = .{ .w = 50, .h = 50 }, .children = .{
    \\        .{ .name = "G", .generated = true, .size = .{ .w = 10, .h = 10 }, .sprite = .{ .tex = "white.png" } },
    \\    } },
    \\    .{ .name = "H", .size = .{ .w = 20, .h = 20 }, .offset = .{ 100, 0 } },
    \\} } }
    ;

const sample_struct_loop =
    \\.{ .kind = .component, .name = "Loop", .root = .{ .name = "Root", .size = .{ .w = 20, .h = 20 }, .sprite = .{ .tex = "white.png", .tint = "#E8A33D" } } }
    ;

/// The states check's project: a screen with two categories, patches and transitions, a selection that names a state, and a
/// generated node.
/// The x of Box's `.offset` in the sample's text.
fn offsetX(text: []const u8) ?f32 {
    const at = std.mem.indexOf(u8, text, ".name = \"Box\"") orelse return null;
    const key = ".offset = .{ ";
    const from = std.mem.indexOfPos(u8, text, at, key) orelse return null;
    const rest = text[from + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    return std.fmt.parseFloat(f32, rest[0..end]) catch null;
}

const sample_states =
    \\// A sample for the states check.
    \\.{
    \\    .kind = .screen,
    \\    .name = "Main",
    \\    .canvas = .{ 400, 300 },
    \\    .root = .{
    \\        .name = "Root",
    \\        .state = .{ .other = "x" },
    \\        .children = .{
    \\            .{ .name = "Box", .size = .{ .w = 40, .h = 40 }, .offset = .{ 10, 10 }, .sprite = .{ .tex = "white.png", .tint = "#7CE0A3" } },
    \\            .{ .name = "Other", .size = .{ .w = 30, .h = 30 }, .offset = .{ 100, 10 }, .sprite = .{ .tex = "white.png" } },
    \\            .{ .name = "Gen", .generated = true, .size = .{ .w = 20, .h = 20 }, .offset = .{ 200, 10 }, .sprite = .{ .tex = "white.png" } },
    \\        },
    \\    },
    \\    .states = .{
    \\        .mode = .{
    \\            .big = .{ .{ "Box", .w, 80 }, .{ "Box", .x, 50 } },
    \\            .small = .{.{ "Box", .w, 20 }},
    \\        },
    \\        .other = .{ .x = .{.{ "Other", .alpha, 100 }}, .y = .{.{ "Box", .x, 77 }} },
    \\    },
    \\    .transitions = .{ .mode = .{ .default = .{ .duration_ms = 1000, .ease = .out_quad }, .states = .{ .big = .{ .duration_ms = 800, .delay_ms = 200, .ease = .out_quad } } } },
    \\    .clips = .{ .pop = .{ .length = 0.3, .tracks = .{.{ "Box", .scale, .{.{ .dur = 0.3, .from = 0.5, .to = 1 }} }} } },
    \\}
    ;

var race_payload: []const u8 = "";

/// Plays an outside writer: replaces the file with `race_payload`.
fn raceWrite(e: *Editor, path: []const u8) void {
    std.Io.Dir.cwd().writeFile(e.io, .{ .sub_path = path, .data = race_payload }) catch {};
}

/// The inspector's editing on the sample project: grid edits, drags, undo, refusals, and the allocation count of the previews.
fn inspectCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(init.gpa, &.{ root, "insp" });
    defer init.gpa.free(dir);
    try cwd.createDirPath(io, dir);
    const panel = try std.fs.path.join(init.gpa, &.{ dir, "Panel.ui.zon" });
    defer init.gpa.free(panel);
    try cwd.writeFile(io, .{ .sub_path = panel, .data = sample_panel });
    const mover = try std.fs.path.join(init.gpa, &.{ dir, "Mover.ui.zon" });
    defer init.gpa.free(mover);
    try cwd.writeFile(io, .{ .sub_path = mover, .data = sample_mover });
    const stated = try std.fs.path.join(init.gpa, &.{ dir, "Stated.ui.zon" });
    defer init.gpa.free(stated);
    try cwd.writeFile(io, .{ .sub_path = stated, .data = sample_stated });
    const white_to = try std.fs.path.join(init.gpa, &.{ dir, "white.png" });
    defer init.gpa.free(white_to);
    try cwd.writeFile(io, .{ .sub_path = white_to, .data = white_png });
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const ed = try Editor.create(counter.allocator(), io, .mouse, .{ .project = dir });
    defer ed.destroy();
    ed.setView(.{ 1280, 720 }, 1);
    var ic: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root, .counter = &counter };
    try ed.step(0.1);
    ic.inspect(dir) catch |err| {
        std.debug.print("ui-editor check: inspector script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    ic.inspectMore(dir) catch |err| {
        std.debug.print("ui-editor check: inspector script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    // Warm-up, then one counted round: drag-move and scrub previews allocate nothing.
    for (0..3) |_| try ic.dragScrub();
    ic.measured_bytes = 0;
    ic.measured_calls = 0;
    try ic.dragScrub();
    ic.expect(ic.measured_bytes == 0 and ic.measured_calls == 0, "drag and scrub previews allocated {d} bytes in {d} calls", .{ ic.measured_bytes, ic.measured_calls });
    std.debug.print("ui-editor inspector check: {d} checks passed, {d} failed, preview allocation {d} bytes in {d} calls\n", .{ ic.passed, ic.failed, ic.measured_bytes, ic.measured_calls });
    check.passed += ic.passed;
    check.failed += ic.failed;
}

/// Structure editing on a sample project: every operation with its undo and redo, refusals, an outside change, instances and
/// overrides, a document built from nothing, and the allocation count of the menus and popups.
fn structureCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(init.gpa, &.{ root, "struct" });
    defer init.gpa.free(dir);
    try cwd.deleteTree(io, dir);
    try cwd.createDirPath(io, dir);
    const files = [_]struct { name: []const u8, data: []const u8 }{
        .{ .name = "Main.ui.zon", .data = sample_struct_main },
        .{ .name = "Part.ui.zon", .data = sample_struct_part },
        .{ .name = "Loop.ui.zon", .data = sample_struct_loop },
        .{ .name = "KitCell.ui.zon", .data = sample_struct_kit },
        .{ .name = "Wrapped.ui.zon", .data = sample_struct_wrapped },
        .{ .name = "white.png", .data = white_png },
    };
    for (files) |f| {
        const to = try std.fs.path.join(init.gpa, &.{ dir, f.name });
        defer init.gpa.free(to);
        try cwd.writeFile(io, .{ .sub_path = to, .data = f.data });
    }
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const ed = try Editor.create(counter.allocator(), io, .mouse, .{ .project = dir });
    defer ed.destroy();
    ed.setView(.{ 1280, 720 }, 1);
    var sc: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root, .counter = &counter };
    try ed.step(0.1);
    sc.structure(dir) catch |err| {
        std.debug.print("ui-editor check: structure script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    sc.fromScratch(dir) catch |err| {
        std.debug.print("ui-editor check: new document script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    // Warm-up rounds, then one counted: menus, the picker, the name editor and idle frames allocate nothing.
    for (0..3) |_| try sc.structureFrames();
    sc.measured_bytes = 0;
    sc.measured_calls = 0;
    try sc.structureFrames();
    sc.expect(sc.measured_bytes == 0 and sc.measured_calls == 0, "structure menus and popups allocated {d} bytes in {d} calls", .{ sc.measured_bytes, sc.measured_calls });
    std.debug.print("ui-editor structure check: {d} checks passed, {d} failed, warm allocation {d} bytes in {d} calls\n", .{ sc.passed, sc.failed, sc.measured_bytes, sc.measured_calls });
    check.passed += sc.passed;
    check.failed += sc.failed;
}

/// State editing on a sample project: preview, recording, reset, the transition fields, every operation with its undo and redo,
/// the refusals, the scrub against the runtime's own blend, and the allocation count of scrubbing and playing.
fn statesCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(init.gpa, &.{ root, "states" });
    defer init.gpa.free(dir);
    try cwd.createDirPath(io, dir);
    const main_to = try std.fs.path.join(init.gpa, &.{ dir, "Main.ui.zon" });
    defer init.gpa.free(main_to);
    try cwd.writeFile(io, .{ .sub_path = main_to, .data = sample_states });
    const white_to = try std.fs.path.join(init.gpa, &.{ dir, "white.png" });
    defer init.gpa.free(white_to);
    try cwd.writeFile(io, .{ .sub_path = white_to, .data = white_png });
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const ed = try Editor.create(counter.allocator(), io, .mouse, .{ .project = dir });
    defer ed.destroy();
    ed.setView(.{ 1280, 720 }, 1);
    var sc: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root, .counter = &counter };
    try ed.step(0.1);
    sc.states(dir) catch |err| {
        std.debug.print("ui-editor check: states script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    std.debug.print("ui-editor states check: {d} checks passed, {d} failed, scrub allocation {d} bytes in {d} calls\n", .{ sc.passed, sc.failed, sc.measured_bytes, sc.measured_calls });
    check.passed += sc.passed;
    check.failed += sc.failed;
}

const timeline_testdata = "tools/ui-editor-testdata/timeline";

/// The timeline dock (M7) on the chest sample: moves, a snap, a trim, a move that keeps its mark, a split, copy and paste,
/// delete, undo, recorded keys landing in the source, the States scrub playing a clip, and no allocation while playing.
fn timelineCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    const dir = try std.fs.path.join(init.gpa, &.{ root, "timeline" });
    defer init.gpa.free(dir);
    try std.Io.Dir.cwd().deleteTree(io, dir);
    var probe = Check{ .a = init.gpa, .io = io, .ed = undefined, .root = root };
    try probe.copyDir(timeline_testdata, dir);
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const ed = try Editor.create(counter.allocator(), io, .mouse, .{ .project = dir });
    defer ed.destroy();
    ed.setView(.{ 1280, 720 }, 1);
    var sc: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root, .counter = &counter };
    try ed.step(0.1);
    tlm.selfCheck(init.gpa) catch |err| sc.expect(false, "the timeline model's own checks: {s}", .{@errorName(err)});
    const file = try std.fs.path.join(init.gpa, &.{ dir, "Main.ui.zon" });
    defer init.gpa.free(file);
    sc.timeline(file) catch |err| {
        std.debug.print("ui-editor check: timeline script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    std.debug.print("ui-editor timeline check: {d} checks passed, {d} failed, playing allocation {d} bytes in {d} calls\n", .{ sc.passed, sc.failed, sc.measured_bytes, sc.measured_calls });
    check.passed += sc.passed;
    check.failed += sc.failed;
}

fn assetsCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(init.gpa, &.{ root, "assets" });
    defer init.gpa.free(dir);
    try cwd.deleteTree(io, dir);
    var probe = Check{ .a = init.gpa, .io = io, .ed = undefined, .root = root };
    try probe.copyDir(assets_testdata, dir);
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const ed = try Editor.create(counter.allocator(), io, .mouse, .{ .project = dir });
    defer ed.destroy();
    ed.setView(.{ 1280, 720 }, 1);
    var sc: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root, .counter = &counter };
    try ed.step(0.1);
    sc.assets(dir) catch |err| {
        std.debug.print("ui-editor check: assets script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    std.debug.print("ui-editor assets check: {d} checks passed, {d} failed\n", .{ sc.passed, sc.failed });
    check.passed += sc.passed;
    check.failed += sc.failed;
}

const assets_testdata = "tools/ui-editor-testdata/assets";

/// A copy of the assets project whose catalog has the locales `codes` (the first is the source): every cell is the source text and the code.
fn writeLocProject(init: std.process.Init, root: []const u8, name: []const u8, codes: []const []const u8) ![]const u8 {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(init.gpa, &.{ root, name });
    errdefer init.gpa.free(dir);
    try cwd.deleteTree(io, dir);
    var probe = Check{ .a = init.gpa, .io = io, .ed = undefined, .root = root };
    try probe.copyDir(assets_testdata, dir);
    var langs: std.Io.Writer.Allocating = .init(init.gpa);
    defer langs.deinit();
    var csv: std.Io.Writer.Allocating = .init(init.gpa);
    defer csv.deinit();
    try langs.writer.print("{{ \"version\": 1, \"source\": \"{s}\", \"tables\": [\"UI\"], \"locales\": [", .{codes[0]});
    try csv.writer.writeAll("Key");
    for (codes, 0..) |code, i| {
        try langs.writer.print("{s}{{ \"code\": \"{s}\", \"name\": \"{s}\" }}", .{ if (i == 0) "" else ", ", code, code });
        try csv.writer.print(",{s}", .{code});
    }
    try langs.writer.writeAll("] }\n");
    for ([_][2][]const u8{ .{ "play", "Play now" }, .{ "quests", "Daily quests" }, .{ "shop", "Visit the shop" } }) |row| {
        try csv.writer.print("\n{s}", .{row[0]});
        for (codes, 0..) |code, i| {
            if (i == 0) try csv.writer.print(",{s}", .{row[1]}) else try csv.writer.print(",{s} {s}", .{ row[1], code });
        }
    }
    try csv.writer.writeAll("\n");
    const lj = try std.fs.path.join(init.gpa, &.{ dir, "loc", "languages.json" });
    defer init.gpa.free(lj);
    const uc = try std.fs.path.join(init.gpa, &.{ dir, "loc", "UI.csv" });
    defer init.gpa.free(uc);
    try cwd.writeFile(io, .{ .sub_path = lj, .data = langs.written() });
    try cwd.writeFile(io, .{ .sub_path = uc, .data = csv.written() });
    return dir;
}

/// A catalog with more locales than the Language menu holds, and one with real locales named like the preview ones.
fn assetsLocalesCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    var buf: [48][8]u8 = undefined;
    var codes: [41][]const u8 = undefined;
    codes[0] = "en";
    for (codes[1..], 0..) |*c, i| c.* = std.fmt.bufPrint(&buf[i], "l{d:0>2}", .{i + 1}) catch unreachable;
    {
        const dir = try writeLocProject(init, root, "assets-many", &codes);
        defer init.gpa.free(dir);
        const ed = try Editor.create(init.gpa, io, .mouse, .{ .project = dir });
        defer ed.destroy();
        ed.setView(.{ 1280, 720 }, 1);
        var sc: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root };
        try ed.step(0.1);
        try sc.frame(0.1);
        const loc = ed.locOf() orelse return error.NoLoc;
        sc.expect(loc.locales.len == 43, "41 locales and the two previews are loaded ({d})", .{loc.locales.len});
        const sub = ed.menu.view[ed.menu.view.len - 1].sub;
        sc.expect(sub.len == max_langs, "the Language menu holds {d} items", .{sub.len});
        sc.expect(std.mem.eql(u8, sub[sub.len - 3].label, "Pseudo-localization") and std.mem.eql(u8, sub[sub.len - 2].label, "+35% length") and sub[sub.len - 1].id == lang_keys, "pseudo, length and keys stay listed", .{});
        sc.expect(sc.logHas("the Language menu lists"), "the console says translations were left out", .{});
        // The pseudo item switches to the pseudo locale, and only it is marked.
        try ed.onEvent(.{ .kind = .menu_activated, .node = ed.ids.stage, .index = sub[sub.len - 3].id });
        try sc.frame(0.1);
        sc.expect(ed.lang < loc.locales.len and loc.locales[ed.lang].kind == .pseudo, "the pseudo item selects the pseudo locale", .{});
        var marked: usize = 0;
        for (ed.menu.view[ed.menu.view.len - 1].sub) |it| marked += @intFromBool(it.checked);
        sc.expect(marked == 1 and ed.menu.view[ed.menu.view.len - 1].sub[sub.len - 3].checked, "and only it is marked", .{});
        // Keys mode: marked on the Keys item, whatever the position.
        try ed.onEvent(.{ .kind = .menu_activated, .node = ed.ids.stage, .index = lang_keys });
        try sc.frame(0.1);
        const after = ed.menu.view[ed.menu.view.len - 1].sub;
        marked = 0;
        for (after) |it| marked += @intFromBool(it.checked);
        sc.expect(ed.lang == loc.locales.len and marked == 1 and after[after.len - 1].checked, "the Keys item switches to keys mode and is the one marked", .{});
        std.debug.print("ui-editor locales check (many): {d} checks passed, {d} failed\n", .{ sc.passed, sc.failed });
        check.passed += sc.passed;
        check.failed += sc.failed;
    }
    {
        const real = [_][]const u8{ "en", "pseudo", "length" };
        const dir = try writeLocProject(init, root, "assets-clash", &real);
        defer init.gpa.free(dir);
        const ed = try Editor.create(init.gpa, io, .mouse, .{ .project = dir });
        defer ed.destroy();
        ed.setView(.{ 1280, 720 }, 1);
        var sc: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root };
        try ed.step(0.1);
        try sc.frame(0.1);
        const loc = ed.locOf() orelse return error.NoLoc;
        sc.expect(loc.locales.len == 3 and loc.locales[1].kind == .translation and loc.locales[2].kind == .translation, "real locales named pseudo and length are kept, with no preview ({d})", .{loc.locales.len});
        sc.expect(sc.logHas("a locale named `pseudo`") and sc.logHas("a locale named `length`"), "the console says the previews are skipped", .{});
        std.debug.print("ui-editor locales check (clash): {d} checks passed, {d} failed\n", .{ sc.passed, sc.failed });
        check.passed += sc.passed;
        check.failed += sc.failed;
    }
}


/// The file the editor builds from nothing in `assetsScratch`.
const scratch_expected = @embedFile("ui-editor-testdata/assets-expected/NewScreen.ui.zon");

fn assetsScratchCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(init.gpa, &.{ root, "assets-new" });
    defer init.gpa.free(dir);
    try cwd.deleteTree(io, dir);
    var probe = Check{ .a = init.gpa, .io = io, .ed = undefined, .root = root };
    try probe.copyDir(assets_testdata, dir);
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const ed = try Editor.create(counter.allocator(), io, .mouse, .{ .project = dir });
    defer ed.destroy();
    ed.setView(.{ 1280, 720 }, 1);
    var sc: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root, .counter = &counter };
    try ed.step(0.1);
    sc.assetsScratch(dir) catch |err| {
        std.debug.print("ui-editor check: from-scratch script error {s}\n", .{@errorName(err)});
        for (ed.log.items) |l| std.debug.print("  console: {s}\n", .{l});
        return err;
    };
    std.debug.print("ui-editor from-scratch check: {d} checks passed, {d} failed\n", .{ sc.passed, sc.failed });
    check.passed += sc.passed;
    check.failed += sc.failed;
}

fn runCheck(init: std.process.Init, o: Options) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    // Work on copies: the check edits sources.
    var probe = Check{ .a = init.gpa, .io = io, .ed = undefined };
    const root = try std.fs.path.join(init.gpa, &.{ o.scratch, "ui-editor-check" });
    defer init.gpa.free(root);
    const project = try std.fs.path.join(init.gpa, &.{ root, "editkit" });
    defer init.gpa.free(project);
    const other = try std.fs.path.join(init.gpa, &.{ root, "dataviews" });
    defer init.gpa.free(other);
    try cwd.createDirPath(io, root);
    probe.root = root;
    try probe.copyDir(o.editkit orelse editkit_source, project);
    try probe.copyDir("tools/dataviews", other);
    // The copy gets a fresh mtime and size on every run.

    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const ed = try Editor.create(counter.allocator(), io, .mouse, .{ .project = project });
    defer ed.destroy();
    ed.setView(.{ 1280, 720 }, 1);
    var check: Check = .{ .a = init.gpa, .io = io, .ed = ed, .root = root };
    try ed.step(0.1);
    check.script(project, other) catch |err| {
        std.debug.print("ui-editor check: script error {s}\n", .{@errorName(err)});
        return err;
    };
    // A project that does not bake: the editor opens empty, says why, and keeps running.
    {
        const broken = try std.fs.path.join(init.gpa, &.{ root, "broken" });
        defer init.gpa.free(broken);
        try probe.copyDir(o.editkit orelse editkit_source, broken);
        const file = try std.fs.path.join(init.gpa, &.{ broken, "EditKit.ui.zon" });
        defer init.gpa.free(file);
        try probe.rewrite(file, ".kind = .screen,", ".kind = .screen, .bogus_field = 1,");
        const be = try Editor.create(init.gpa, io, .mouse, .{ .project = broken });
        defer be.destroy();
        var bc: Check = .{ .a = init.gpa, .io = io, .ed = be, .root = root };
        try bc.frame(0.1);
        try bc.frame(1.1);
        bc.expect(!be.doc_live and be.reload == null and be.src.items.len == 0, "a project that does not bake opens with no document", .{});
        bc.expect(bc.logHas("bogus_field") and bc.logHas("failed"), "its bake errors are in the console", .{});
        const p = try be.screen.read(be.ids.stage);
        bc.expect(p.rect.w > 0, "the empty editor still lays out", .{});
        // Opening a good project from there works.
        try be.openProject(project, null, null);
        bc.expect(be.doc_live, "a good project opens afterwards", .{});
        check.passed += bc.passed;
        check.failed += bc.failed;
    }
    try inspectCheck(init, root, &check);
    try structureCheck(init, root, &check);
    try statesCheck(init, root, &check);
    try timelineCheck(init, root, &check);
    try assetsCheck(init, root, &check);
    try assetsScratchCheck(init, root, &check);
    try assetsLocalesCheck(init, root, &check);
    try materialsCheck(init, root, &check);
    try check.atomicChecks();
    try check.copyChecks();
    check.historyOomCheck();
    // Warm-up rounds, then one counted: pointer moves, wheel, zoom, reload polls and frames allocate nothing.
    for (0..4) |_| try check.churn();
    ed.controls.clearEvents();
    ed.pending_doc = null;
    const bytes = counter.allocated_bytes;
    const calls = counter.alloc_index;
    try check.churn();
    const allocated = counter.allocated_bytes - bytes;
    const alloc_calls = counter.alloc_index - calls;
    check.expect(allocated == 0 and alloc_calls == 0, "steady state allocated {d} bytes in {d} calls", .{ allocated, alloc_calls });
    check.expect(ed.controls.dropped == 0, "{d} events dropped", .{ed.controls.dropped});
    std.debug.print("ui-editor check: {d} checks passed, {d} failed, {d} events, steady-state allocation {d} bytes in {d} calls\n", .{ check.passed, check.failed, ed.events, allocated, alloc_calls });
    if (check.failed != 0) return error.CheckFailed;
}

/// A document with materials draws in the editor: a built-in with its shader, a game shader the editor lacks as the plain
/// sprite, and the frame never fails for either.
fn materialsCheck(init: std.process.Init, root: []const u8, check: *Check) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(init.gpa, &.{ root, "materials" });
    defer init.gpa.free(dir);
    try cwd.createDirPath(io, dir);
    var d = try cwd.openDir(io, dir, .{});
    defer d.close(io);
    try d.writeFile(io, .{ .sub_path = "white.png", .data = white_png });
    try d.writeFile(io, .{ .sub_path = "sheen.layout.zon", .data = ".{ .version = 1, .name = \"sheen\", .size = 16, .members = .{.{ .name = \"tint\", .kind = .vec4, .offset = 0 }} }\n" });
    try d.writeFile(io, .{ .sub_path = "Lit.ui.zon", .data =
        \\.{
        \\    .name = "Lit",
        \\    .kind = .screen,
        \\    .canvas = .{ 64, 32 },
        \\    .root = .{ .name = "Root", .children = .{
        \\        .{ .name = "Glow", .offset = .{ 4, 4 }, .size = .{ .w = 16, .h = 16 }, .sprite = .{ .tex = "white.png" }, .material = "halo" },
        \\        .{ .name = "Sheen", .offset = .{ 36, 4 }, .size = .{ .w = 16, .h = 16 }, .sprite = .{ .tex = "white.png" }, .material = "shine" },
        \\    } },
        \\    .materials = .{
        \\        .halo = .{ .shader = "glow" },
        \\        .shine = .{ .shader = "sheen", .params = .{ .tint = "#ff0000" } },
        \\    },
        \\}
        \\
    });
    const layout = try std.fs.path.join(init.gpa, &.{ dir, "sheen.layout.zon" });
    defer init.gpa.free(layout);
    var o: Options = .{ .project = dir };
    o.layouts[0] = layout;
    o.layout_count = 1;

    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    const ed = try Editor.create(init.gpa, io, .mouse, o);
    defer ed.destroy();
    ed.setView(.{ 640, 360 }, 1);
    var gfx = try Gfx.init(init.gpa, io, device, &drawer, ed);
    defer gfx.deinit(&drawer);
    try ed.step(0.1);
    try ed.zoomFit();
    try ed.step(0.1);
    check.expect(ed.doc_live, "a document with materials bakes in the editor", .{});
    if (!ed.doc_live) return;
    var target = try gpu.Offscreen.init(device, 640, 360);
    defer target.deinit();
    for (0..2) |_| {
        gfx.syncMaterials(&drawer, ed);
        const display = try gfx.frame(&drawer, ed);
        _ = drawer.render(target, display) catch |err| {
            check.expect(false, "drawing a document with materials failed: {s}", .{@errorName(err)});
            return;
        };
        try drawer.wait();
    }
    const m = gfx.doc_materials orelse {
        check.expect(false, "the document's materials were never resolved", .{});
        return;
    };
    check.expect(m.shaders.len == 2 and m.shaders[0] != .default and m.shaders[1] == .default, "the built-in draws with its shader, the game's shader plain: {any}", .{m.shaders});
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;
var window_opts: Options = .{};

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit UI editor", .width = 1280, .height = 720, .hover_and_wheel = true, .secondary_button = true, .alt_tap = true };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    ed: *Editor,
    gfx: Gfx,
    text_target: bool = false,
    text_area: ?[4]f32 = null,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.ed = try Editor.create(a, window_io, .mouse, window_opts);
        errdefer w.ed.destroy();
        w.view(ctx);
        w.gfx = try Gfx.init(a, window_io, ctx.device, &w.drawer, w.ed);
        errdefer w.gfx.deinit(&w.drawer);
        try ctx.agent.addScreen(null, &w.ed.screen);
        try ctx.agent.register("snapshot", w, cmdSnapshot);
        try ctx.agent.register("expect_snapshot", w, cmdExpectSnapshot);
        try ctx.agent.register("pick_texture", w, cmdPickTexture);
    }

    /// Selects the source node at the path in `args` and opens its texture picker (what a click on its Pick button does).
    fn cmdPickTexture(ud: ?*anyopaque, args: []const u8) anyerror!void {
        const w: *Window = @ptrCast(@alignCast(ud.?));
        const s = w.ed.findPath(args) orelse return error.NoSuchPath;
        try w.ed.select(s, false);
        try w.ed.openAssetPop(.texture, s);
        try w.ed.handleEvents();
        if (!w.ed.controls.isPopupOpen(w.ed.pn.pop)) return error.PickerDidNotOpen;
    }

    fn cmdSnapshot(ud: ?*anyopaque, _: []const u8) anyerror!void {
        const w: *Window = @ptrCast(@alignCast(ud.?));
        try w.ed.takeSnapshot();
    }

    fn cmdExpectSnapshot(ud: ?*anyopaque, _: []const u8) anyerror!void {
        const w: *Window = @ptrCast(@alignCast(ud.?));
        try w.ed.expectSnapshot();
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.ed.setView(ctx.metrics.pixels, @max(1, ctx.metrics.pixels[0] / ctx.metrics.window[0]));
    }

    fn cursorAt(w: *Window, ctx: *host.app.Context) void {
        switch (w.ed.cursor_kind) {
            .move => return ctx.setCursor(.move),
            .resize_ew => return ctx.setCursor(.resize_ew),
            .resize_ns => return ctx.setCursor(.resize_ns),
            .arrow => {},
        }
        if (w.ed.controls.cursorHint()) |hint| return ctx.setCursor(switch (hint) {
            .resize_ew => .resize_ew,
            .resize_ns => .resize_ns,
        });
        ctx.setCursor(.arrow);
    }

    /// An error in the editor's own work is logged to its console and the window carries on.
    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        if (w.eventInner(ctx, e)) |_| w.ed.ok("input") else |err| w.ed.report("input", err);
    }

    fn eventInner(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        const ed = w.ed;
        w.view(ctx);
        const held = sdl.SDL_GetModState();
        const ctrl = held & sdl.SDL_KMOD_CTRL != 0;
        ed.controls.setPointerMods(.{ .shift = held & sdl.SDL_KMOD_SHIFT != 0, .ctrl = ctrl, .alt = held & sdl.SDL_KMOD_ALT != 0 });
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |p| try ed.down(p.x, p.y),
            .pointer_move => |s| {
                try ed.move(s.position.x, s.position.y);
                w.cursorAt(ctx);
            },
            .pointer_up => |s| {
                try ed.up(s.position.x, s.position.y);
                w.cursorAt(ctx);
            },
            .pointer_cancel => try ed.cancel(),
            .secondary_down => |p| try ed.secondaryDown(p.x, p.y),
            .alt_tap => try ed.key(.alt, .{}),
            .hover => |p| {
                try ed.hoverAt(p.x, p.y);
                w.cursorAt(ctx);
            },
            .hover_leave => {
                try ed.hoverLeave();
                ctx.setCursor(.arrow);
            },
            .wheel => |m| try ed.wheel(m.position.x, m.position.y, m.dx, m.dy, ctrl),
            .text => |bytes| try ed.typed(bytes),
            .editing => |ime| if (ed.focusedInput()) |input| input.editing(ime.text, ime.start),
            .key => |k| {
                const mapped: kit.Key = switch (k.key) {
                    .left => .left,
                    .right => .right,
                    .home => .home,
                    .end => .end,
                    .backspace => .backspace,
                    .delete => .delete,
                    .enter => .enter,
                    .escape => .escape,
                    .select_all => .select_all,
                    .copy, .paste, .cut => return,
                };
                try ed.key(mapped, .{ .shift = k.shift, .ctrl = k.ctrl });
            },
            .sdl => |raw| try w.rawKey(raw),
            else => {},
        }
        if (ed.quit) ctx.stop = true;
        try w.syncText(ctx);
    }

    /// Keys the host leaves raw: navigation, F10 for the menus, and Ctrl combinations for the shortcut table.
    fn rawKey(w: *Window, raw: *const sdl.SDL_Event) !void {
        const ed = w.ed;
        const is_alt = raw.key.key == sdl.SDLK_LALT or raw.key.key == sdl.SDLK_RALT;
        if (raw.type != sdl.SDL_EVENT_KEY_DOWN) return;
        const mods: kit.Mods = .{
            .shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0,
            .ctrl = raw.key.mod & sdl.SDL_KMOD_CTRL != 0,
            .alt = raw.key.mod & sdl.SDL_KMOD_ALT != 0 and !is_alt,
        };
        const sym = raw.key.key;
        if ((mods.ctrl or mods.alt) and sym < 128 and (std.ascii.isAlphanumeric(@intCast(sym)) or sym == '=' or sym == '-')) {
            if (try ed.shortcut(.{ .char = std.ascii.toLower(@intCast(sym)) }, mods)) return;
        }
        const mapped: ?kit.Key = switch (sym) {
            sdl.SDLK_TAB => .tab,
            sdl.SDLK_SPACE => .space,
            sdl.SDLK_UP => .up,
            sdl.SDLK_DOWN => .down,
            sdl.SDLK_PAGEUP => .page_up,
            sdl.SDLK_PAGEDOWN => .page_down,
            sdl.SDLK_LEFT => .left,
            sdl.SDLK_RIGHT => .right,
            sdl.SDLK_RETURN => .enter,
            sdl.SDLK_ESCAPE => .escape,
            sdl.SDLK_F10 => .f10,
            sdl.SDLK_F2 => .f2,
            sdl.SDLK_DELETE => .delete,
            else => null,
        };
        if (mapped) |k| try ed.key(k, mods);
    }

    /// The soft keyboard and IME follow the path field's focus.
    fn syncText(w: *Window, ctx: *host.app.Context) !void {
        const input = w.ed.focusedInput();
        const focused = input != null;
        if (focused != w.text_target) {
            w.text_target = focused;
            w.text_area = null;
            if (!focused) return ctx.stopText();
        }
        if (!focused) return;
        const caret = try input.?.caretRect();
        const now: [4]f32 = .{ caret.x, caret.y, caret.w, caret.h };
        const old = w.text_area;
        if (old) |last| if (std.mem.eql(f32, &last, &now)) return;
        w.text_area = now;
        const sx = ctx.metrics.window[0] / ctx.metrics.pixels[0];
        const sy = ctx.metrics.window[1] / ctx.metrics.pixels[1];
        const area: sdl.SDL_Rect = .{ .x = @intFromFloat(caret.x * sx), .y = @intFromFloat(caret.y * sy), .w = @intFromFloat(@max(1, caret.w * sx)), .h = @intFromFloat(@max(1, caret.h * sy)) };
        if (old == null) try ctx.startTextWith(.{ .area = area }) else try ctx.setTextArea(area, 0);
    }

    pub fn tick(w: *Window, ctx: *host.app.Context, dt: f32) !void {
        w.view(ctx);
        if (w.ed.step(dt)) |_| w.ed.ok("update") else |err| w.ed.report("update", err);
        w.syncText(ctx) catch |err| w.ed.report("text input", err);
        if (w.ed.doc_live) _ = w.gfx.syncTarget(&w.drawer, w.ed);
        w.gfx.syncMaterials(&w.drawer, w.ed);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.view(ctx);
        const display = w.gfx.frame(&w.drawer, w.ed) catch |err| return w.ed.report("frame: editor", err);
        _ = w.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &w.drawer, display);
    }

    pub fn quit(w: *Window, ctx: *host.app.Context) void {
        ctx.agent.removeScreen(&w.ed.screen);
        w.gfx.deinit(&w.drawer);
        w.ed.destroy();
        w.drawer.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    for (args[1..]) |arg| if (std.mem.eql(u8, arg, "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    };
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (opts.check) return runCheck(init, opts) catch |err| {
        std.debug.print("ui-editor check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, opts, path);
    window_io = init.io;
    window_opts = opts;
    protected_home = init.environ_map.get("HOME");
    // Without a project the tracked sample is edited through a copy, so a stray drag never rewrites repository files. Started
    // from another directory it is not there: nothing is opened (the editor logs it).
    const sample_missing = opts.project == null and (if (std.Io.Dir.cwd().access(init.io, default_project, .{})) |_| false else |err| err == error.FileNotFound);
    if (sample_missing) std.debug.print("ui-editor: no project given and {s} is not here (run from the host directory): opening nothing\n", .{default_project});
    const implied = if (opts.project == null and opts.copy_to == null and !sample_missing) try std.fs.path.join(arena, &.{ opts.scratch, default_copy }) else null;
    if (opts.copy_to orelse implied) |dst| {
        // An explicit `--copy-to` replaces a marked copy; the implied default copy is kept between sessions.
        const made = prepareCopy(arena, init.io, opts.startProject(), dst, implied != null) catch |err| {
            std.debug.print("ui-editor: cannot copy {s} to {s}: {s}\n", .{ opts.startProject(), dst, copyExplain(err) });
            return err;
        };
        window_opts.project = made.project;
        window_opts.is_copy = true;
        std.debug.print("ui-editor: editing {s} copy of {s} in {s}\n", .{ if (made.reused) "the earlier" else "a", opts.startProject(), dst });
    }
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
