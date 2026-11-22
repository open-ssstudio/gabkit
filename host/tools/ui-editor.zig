//! GabKit UI editor, viewer shell (U5b): the editor is itself a `.ui.zon` project (`tools/ui-editor/*.ui.zon`, the editkit skin)
//! on the U4e widgets. It opens a project directory, bakes it in-process with `ui.HotReload`, and shows any screen or component
//! through the real runtime: the document is drawn into an offscreen target, which the canvas panel shows as a texture
//! (zoomed, scrollable), with the selection and hover boxes over it. The outline lists the document's source nodes, the
//! inspector their authored values and resolved box (read-only), the console the bake diagnostics.
//!
//!   zig build ui-editor -- [PROJECT_DIR | FILE.ui.zon] [--doc NAME]   a window (default project: tools/dataviews, which bakes from its source dir)
//!   zig build ui-editor -- --shot FILE.png                            the whole editor offscreen at 1x and 2x (FILE-2x.png)
//!   zig build ui-editor -- --check                                    scripted input with asserts and a counted-allocation run
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const schema = ui.schema;

const Id = ui.host.Id;
const Allocator = std.mem.Allocator;
const blob = @embedFile("ui-editor.uib");
const white_png = @embedFile("white.png");
const icons_png = @embedFile("icons.png");
const usage = "usage: zig build ui-editor -- [PROJECT_DIR | FILE.ui.zon] [--doc NAME] [--palette FILE.json] [--shot FILE.png] [--check] [--editkit=DIR] [--scratch DIR]\n";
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
/// Largest canvas side, in pixels: the offscreen target must fit every GPU's texture limit.
const max_canvas: f32 = 4096;

// ── command line ─────────────────────────────────────────────────────────────────────────────

const Options = struct {
    project: ?[]const u8 = null,
    doc: ?[]const u8 = null,
    /// A palette JSON for projects whose tints are tokens (`ui-bake --palette`).
    palette: ?[]const u8 = null,
    shot: ?[]const u8 = null,
    check: bool = false,
    /// The editkit project with its generated icon atlas (the build passes its staged copy; `tools/editkit` alone does not
    /// bake): `--check` works on a copy of it.
    editkit: ?[]const u8 = null,
    scratch: []const u8 = "artifacts/scratch-editor",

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
            } else if (std.mem.eql(u8, arg, "--doc")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.doc = args[i];
            } else if (std.mem.eql(u8, arg, "--palette")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.palette = args[i];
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
    file: [4]kit.menus.Item = undefined,
    view: [10]kit.menus.Item = undefined,
    menus: [2]kit.menus.Menu = undefined,
    shortcuts: [6]kit.menus.Shortcut = undefined,

    fn init(m: *MenuData) void {
        const sep: kit.menus.Item = .{ .kind = .separator };
        m.file = .{ item(.open, "Open..."), item(.reload, "Reload"), sep, item(.quit, "Quit") };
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
        };
        m.menus = .{ .{ .label = "File", .items = &m.file }, .{ .label = "View", .items = &m.view } };
        const ctrl: kit.Mods = .{ .ctrl = true };
        m.shortcuts = .{
            .{ .press = .{ .char = 'o' }, .mods = ctrl, .id = @intFromEnum(Cmd.open) },
            .{ .press = .{ .char = 'r' }, .mods = ctrl, .id = @intFromEnum(Cmd.reload) },
            .{ .press = .{ .char = 'q' }, .mods = ctrl, .id = @intFromEnum(Cmd.quit) },
            .{ .press = .{ .char = '=' }, .mods = ctrl, .id = @intFromEnum(Cmd.zoom_in) },
            .{ .press = .{ .char = '-' }, .mods = ctrl, .id = @intFromEnum(Cmd.zoom_out) },
            .{ .press = .{ .char = '0' }, .mods = ctrl, .id = @intFromEnum(Cmd.zoom_100) },
        };
    }

    fn markPreset(m: *MenuData, p: Preset) void {
        for (m.view[5..], 0..) |*it, i| it.checked = i == @intFromEnum(p);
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
const p_grid = p_rest ++ "/Second/Right/Props";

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
    ids: struct { tree: Id, docs: Id, grid: Id, log: Id, view: Id, clip: Id, inner: Id, stage: Id, shot: Id, hit: Id, open_pop: Id, open_path: Id, main: Id, left: Id, rest: Id, mid: Id },
    labels: struct { doc: Label, size: Label, zoom: Label, sel: Label, hover: Label, cursor: Label } = undefined,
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

    events: usize = 0,
    quit: bool = false,
    /// The last error `report` logged, so a failure that repeats every frame prints once.
    last_err: ?anyerror = null,
    last_where: []const u8 = "",
    /// The row `selectDoc` just selected: the `selected` event it raises is ours, and `onEvent` skips that one.
    pending_doc: ?u32 = null,
    stage_shown: bool = true,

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
            .ids = undefined,
            .outline = .init(a),
            .prop_arena = .init(a),
            .docs_arena = .init(a),
        };
        e.menu.init();
        errdefer e.styles.deinit();
        errdefer e.docs_arena.deinit();
        errdefer e.outline.deinit();
        errdefer e.prop_arena.deinit();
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
        e.logf("GabKit UI editor", .{});
        e.openProject(o.startProject(), o.doc, o.palette) catch |err| {
            e.logf("cannot open {s}: {s}", .{ o.startProject(), @errorName(err) });
        };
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
        e.sel_path.deinit(a);
        e.nodes.deinit(a);
        e.outline.deinit();
        e.open_field.deinit();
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
        };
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
        try c.setTreeOptions(e.ids.tree, .{ .indent = 12, .reorder = false });
        try c.setRows(e.ids.grid, "EdPropRow", .{ .viewport = 1400, .label_bytes = 96 });
        try c.setNameWidth(e.ids.grid, 96);
        try c.setRows(e.ids.log, "EkListRowPlain", .{ .viewport = 1400, .label_bytes = 128 });
        e.open_field = try kit.TextInput.init(e.a, textConfig(&e.screen, e.ids.open_path, 512));
        // The canvas image: a runtime texture the drawer fills with the offscreen target.
        e.canvas_tex = try e.screen.registerTexture("doc-canvas", @intFromFloat(default_canvas[0]), @intFromFloat(default_canvas[1]), null);
        e.tex_size = .{ @intFromFloat(default_canvas[0]), @intFromFloat(default_canvas[1]) };
        try e.screen.node(e.ids.shot).setTexture(e.canvas_tex);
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
    }

    fn clearDocs(e: *Editor) void {
        e.docs.clearRetainingCapacity();
        _ = e.docs_arena.reset(.free_all);
        e.controls.setCount(e.ids.docs, 0) catch {};
    }

    fn closeProject(e: *Editor) void {
        e.clearOutline();
        e.clearDocs();
        if (e.reload) |*r| {
            if (e.doc_live) {
                r.remove(&e.doc);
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
    }

    /// Opens a project directory, or the directory of a `.ui.zon` file with that file's document. A failed bake leaves
    /// the open project as it was and fills the console. Reopening the same directory keeps the document and the selection
    /// unless `doc` names another. `palette` belongs to this project only.
    fn openProject(e: *Editor, path: []const u8, doc: ?[]const u8, palette: ?[]const u8) !void {
        var dir: []const u8 = path;
        var stem: ?[]const u8 = doc;
        if (std.mem.endsWith(u8, path, ".ui.zon")) {
            dir = std.fs.path.dirname(path) orelse ".";
            if (stem == null) stem = std.fs.path.basename(path)[0 .. std.fs.path.basename(path).len - ".ui.zon".len];
        }
        var diag: std.Io.Writer.Allocating = .init(e.a);
        defer diag.deinit();
        var next = ui.HotReload.init(e.a, e.io, .{ .dir = dir, .palette = palette }, &diag.writer) catch |err| {
            e.logf("open {s} failed: {s}", .{ dir, @errorName(err) });
            e.logText(diag.written());
            return err;
        };
        var adopted = false;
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
        e.reload = next;
        e.dir = owned_dir;
        e.palette = palette;
        e.last_err = null;
        adopted = true;
        e.logf("opened {s}", .{dir});
        try e.ensureStyles();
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
        for (names.keys()) |name| {
            if (e.engine.apiEngine().style(name)) |_| continue else |_| {}
            const owned = try e.styles.allocator().dupe(u8, name);
            _ = try e.engine.addStyle(.{ .name = owned, .fonts = host.text.bundled_fonts, .size = 16, .mode = .sdf });
            e.logf("text style \"{s}\" is not in the editor: shown at 16 px", .{name});
        }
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
            rl.remove(&e.doc);
            e.doc.deinit();
            e.doc_live = false;
        }
        // The old runtime tree is gone: the outline, mapping and hover that point into it go with it.
        e.clearOutline();
        const owned = try e.a.dupe(u8, name);
        e.a.free(e.doc_name);
        e.doc_name = owned;
        if (!same) e.sel_path.clearRetainingCapacity();
        rl.create(e.a, &e.doc, owned, .{ .pixels = default_canvas, .engine = e.engine.apiEngine() }, null, null) catch |err| {
            e.logf("cannot create {s}: {s}", .{ name, @errorName(err) });
            e.sel_path.clearRetainingCapacity();
            try e.afterDocChange();
            return err;
        };
        e.doc_live = true;
        e.tex_gen +%= 1;
        try e.afterDocChange();
        if (e.docIndex(name)) |i| try e.selectDoc(i);
        e.logf("document {s} ({d} nodes)", .{ name, e.src.items.len });
    }

    /// The canvas, the outline, the selection and the inspector follow the document that is now open. A selection that
    /// still exists (by path) comes back without scrolling the hierarchy.
    fn afterDocChange(e: *Editor) !void {
        try e.applyCanvas();
        try e.rebuildOutline();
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
        try l.sel.put(e, if (e.sel) |s| std.fmt.bufPrint(&buf, "selected: {s}", .{pathLabel(e.src.items[s].path)}) catch "" else "");
        try l.hover.put(e, if (e.hover) |s| std.fmt.bufPrint(&buf, "hover: {s}", .{pathLabel(e.src.items[s].path)}) catch "" else "");
        try l.cursor.put(e, if (e.cursor) |p| std.fmt.bufPrint(&buf, "{d:.0}, {d:.0}", .{ p[0], p[1] }) catch "" else "");
    }

    fn pathLabel(path: []const u8) []const u8 {
        return if (path.len == 0) "/" else path;
    }

    // ── inspector ────────────────────────────────────────────────────────────────────────────

    fn addProp(e: *Editor, p: kit.props.Prop) !void {
        var q = p;
        q.read_only = true;
        q.decimals = 1;
        try e.props.append(e.a, q);
    }

    fn section(e: *Editor, name: []const u8) !void {
        try e.addProp(.{ .name = name, .kind = .section });
    }

    fn rowStr(e: *Editor, name: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(e.prop_arena.allocator(), fmt, args);
        try e.addProp(.{ .name = name, .kind = .string, .value = .{ .string = text } });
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

    /// A failure while listing leaves the grid empty, never half a list.
    fn rebuildProps(e: *Editor) !void {
        _ = e.prop_arena.reset(.retain_capacity);
        e.props.clearRetainingCapacity();
        var failed: ?anyerror = null;
        if (e.doc_live) {
            const built = if (e.sel) |s| e.propsOfNode(s) else e.propsOfDocument();
            built catch |err| {
                e.props.clearRetainingCapacity();
                failed = err;
            };
        }
        try e.controls.setProps(e.ids.grid, e.props.items, null);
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

    fn propsOfNode(e: *Editor, s: u32) !void {
        const rt = &e.doc.runtime;
        const model = rt.model;
        const rec = e.src.items[s].rec;
        const n = model.nodes[rec].local;
        const a = e.prop_arena.allocator();
        try e.section("Node");
        try e.rowStr("Name", "{s}", .{n.name});
        try e.rowStr("Path", "{s}", .{pathLabel(e.src.items[s].path)});
        if (model.nodes[rec].component) |c| try e.rowStr("Instance of", "{s}", .{model.documents[c].name});
        if (n.mount.len != 0) try e.rowStr("Mount", "{s}", .{n.mount});
        const kind: []const u8 = if (n.text != null) "text" else if (n.sprite != null) "sprite" else if (n.nine != null) "nine-slice" else "container";
        try e.rowStr("Renderable", "{s}", .{kind});
        if (e.src.items[s].rt != none) {
            const info = try e.doc.read(rt.publicId(e.src.items[s].rt));
            try e.section("Box (resolved)");
            try e.rowVec2("Position", .{ info.rect.x, info.rect.y });
            try e.rowVec2("Size", .{ info.rect.w, info.rect.h });
            try e.rowBool("Visible", info.visible);
        }
        try e.section("Layout");
        var buf: [64]u8 = undefined;
        try e.rowStr("Width", "{s}", .{fmtAxis(&buf, n.size.w)});
        try e.rowStr("Height", "{s}", .{fmtAxis(&buf, n.size.h)});
        if (n.offset[0] != 0 or n.offset[1] != 0) try e.rowVec2("Offset", n.offset);
        if (n.anchor != .top_start) try e.rowStr("Anchor", "{s}", .{@tagName(n.anchor)});
        if (n.pivot[0] != 0 or n.pivot[1] != 0) try e.rowVec2("Pivot", n.pivot);
        if (n.padding[0] != 0 or n.padding[1] != 0) try e.rowVec2("Padding", n.padding);
        switch (n.layout) {
            .free => {},
            .row, .column => |st| try e.rowStr("Layout", "{s}, gap {d}", .{ @tagName(n.layout), st.gap }),
        }
        if (n.min.w != null or n.min.h != null) try e.rowStr("Min", "{d}, {d}", .{ n.min.w orelse 0, n.min.h orelse 0 });
        if (n.max.w != null or n.max.h != null) try e.rowStr("Max", "{d}, {d}", .{ n.max.w orelse 0, n.max.h orelse 0 });
        if (!n.visible) try e.rowBool("Visible (authored)", false);
        if (n.clip) try e.rowBool("Clip", true);
        if (n.ignore_layout) try e.rowBool("Ignore layout", true);
        if (n.alpha != 255) try e.rowStr("Alpha", "{d}", .{n.alpha});
        if (n.rotation != 0) try e.rowStr("Rotation", "{d}", .{n.rotation});
        if (n.sprite) |sp| {
            try e.section("Sprite");
            try e.rowStr("Texture", "{s}", .{sp.tex});
            if (sp.region) |r| try e.addProp(.{ .name = "Region", .kind = .rect, .value = .{ .rect = .{ @floatFromInt(r[0]), @floatFromInt(r[1]), @floatFromInt(r[2]), @floatFromInt(r[3]) } }, .decimals = 0 });
            try e.rowTint("Tint", sp.tint);
        }
        if (n.nine) |ns| {
            try e.section("Nine-slice");
            try e.rowStr("Texture", "{s}", .{ns.tex});
            try e.rowStr("Border", "{d}", .{ns.border});
            try e.rowTint("Tint", ns.tint);
        }
        if (n.text) |t| {
            try e.section("Text");
            switch (t.str) {
                .literal => |str| try e.rowStr("Text", "{s}", .{str}),
                .key => |k| try e.rowStr("Key", "{s}", .{k}),
                .rich => |str| try e.rowStr("Rich", "{s}", .{str}),
                .rich_key => |k| try e.rowStr("Rich key", "{s}", .{k.key}),
                .baked_rich => |b| try e.rowStr("Rich", "{s}", .{b.key orelse "(baked)"}),
            }
            try e.rowStr("Style", "{s}", .{t.style});
            try e.rowStr("Align", "{s}, {s}", .{ @tagName(t.halign), @tagName(t.valign) });
            try e.rowStr("Wrap", "{s}", .{@tagName(t.wrap)});
            try e.rowTint("Tint", t.tint);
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

    // ── events ───────────────────────────────────────────────────────────────────────────────

    fn runCmd(e: *Editor, c: Cmd) !void {
        switch (c) {
            .open => try e.openPopup(),
            .reload => {
                const dir = try e.a.dupe(u8, e.dir);
                defer e.a.free(dir);
                e.openProject(dir, null, e.palette) catch |err| e.logf("reload failed: {s}", .{@errorName(err)});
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
        }
    }

    fn openPopup(e: *Editor) !void {
        e.open_field.setValue(e.dir);
        const w = e.screen.view.reference[0];
        try e.controls.openPopup(e.ids.open_pop, .{ .at = .{ @max(8, (w - 460) / 2), 60 }, .focus = e.ids.open_path });
    }

    /// Drains `Controls` and the path field. Run it after every input.
    fn handleEvents(e: *Editor) !void {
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

    fn onEvent(e: *Editor, ev: kit.controls.Event) !void {
        switch (ev.kind) {
            .focus_changed => if (ev.node == e.ids.open_path) e.open_field.setFocus(ev.focused),
            .pressed => if (ev.node == e.ids.open_path) {
                _ = try e.open_field.tap(ev.x, ev.y);
            },
            .menu_activated => if (std.enums.fromInt(Cmd, ev.index)) |c| try e.runCmd(c),
            .selected => if (ev.node == e.ids.tree) {
                // A Ctrl click that deselects leaves the first selected node as the selection.
                const next: ?u32 = if (ev.checked != false) ev.index else e.controls.activeNode(e.ids.tree);
                if (next == null or next.? < e.src.items.len) try e.select(next, true);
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
            // A click from the keyboard (Enter on the focused target) has no position.
            .clicked => if (ev.node == e.ids.hit and e.doc_live) {
                if (try e.docPoint(ev.x, ev.y)) |p| try e.select(try e.pickAt(p), false);
            },
            .popup_closed => if (ev.node == e.ids.open_pop) try e.controls.blur(),
            else => {},
        }
    }

    fn pollInput(e: *Editor) !bool {
        const ev = e.open_field.poll() orelse return false;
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

    /// Fills the recycled rows the lists ask for.
    fn fillRows(e: *Editor) !void {
        const rt = &e.screen.runtime;
        while (try e.controls.pollRow(e.ids.docs)) |row| {
            if (row.index >= e.docs.items.len) continue;
            const d = e.docs.items[row.index];
            try e.screen.node(rt.findFrom(row.node, "Label").?).set(.text, .{ .literal = d.name });
            try e.screen.node(rt.findFrom(row.node, "Icon").?).set(.region, .{ if (d.screen) 0 else 16, 0, 16, 16 });
        }
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────

    fn down(e: *Editor, x: f32, y: f32) !void {
        try e.controls.pointerDown(1, x, y);
        try e.handleEvents();
    }

    fn move(e: *Editor, x: f32, y: f32) !void {
        try e.controls.pointerMove(1, x, y);
        try e.handleEvents();
    }

    fn up(e: *Editor, x: f32, y: f32) !void {
        try e.controls.pointerUp(1, x, y);
        try e.handleEvents();
    }

    fn cancel(e: *Editor) !void {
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
        if (ctrl and try e.overCanvas(x, y)) {
            if (dy != 0) try e.zoomStep(if (dy > 0) 1 else -1);
        } else try e.controls.wheel(x, y, -dx * wheel_step, -dy * wheel_step);
        try e.handleEvents();
    }

    /// A key goes to the shortcut table first, then to the path field when it is focused; Controls gets what it leaves.
    fn key(e: *Editor, k: kit.Key, mods: kit.Mods) !void {
        const used = if (e.open_field.isFocused()) e.open_field.key(k, mods) else false;
        if (!used) _ = try e.controls.key(k, mods);
        try e.handleEvents();
    }

    fn shortcut(e: *Editor, press: kit.menus.Press, mods: kit.Mods) !bool {
        const hit = try e.controls.shortcut(press, mods);
        try e.handleEvents();
        return hit;
    }

    fn typed(e: *Editor, bytes: []const u8) !void {
        if (bytes.len == 1 and std.ascii.isAscii(bytes[0]) and try e.controls.menuChar(bytes[0])) return e.handleEvents();
        if (e.open_field.isFocused()) e.open_field.insertText(bytes);
        try e.handleEvents();
    }

    /// Advances time; looks at the project's files about once a second.
    fn step(e: *Editor, dt: f32) !void {
        try e.controls.step(dt);
        try e.open_field.step(dt);
        if (e.reload) |*r| try e.afterReload(r.update(dt));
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
        if (e.reload) |*r| try e.afterReload(r.check());
    }

    const missing_style = "is not in the text engine";

    fn afterReload(e: *Editor, outcome: ui.reload.Outcome) !void {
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
                if (std.mem.indexOf(u8, diag, missing_style) != null) return e.reopenForStyles();
                e.logf("reload failed, the last good version stays:", .{});
                e.logText(diag);
            },
            .reloaded => {
                e.last_report = r.report;
                e.tex_gen +%= 1;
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
                e.logf("reloaded (#{d}): bake {d:.1} ms, swap {d:.2} ms, carried {d}, dropped {d}{s}", .{
                    rep.generation,
                    @as(f64, @floatFromInt(rep.bake_ns)) / 1e6,
                    @as(f64, @floatFromInt(rep.swap_ns)) / 1e6,
                    rep.carried,
                    rep.dropped,
                    if (rep.structure_changed) ", structure changed" else "",
                });
            },
        }
    }

    fn reopenForStyles(e: *Editor) !void {
        const dir = try e.a.dupe(u8, e.dir);
        defer e.a.free(dir);
        const doc = try e.a.dupe(u8, e.doc_name);
        defer e.a.free(doc);
        e.logf("the sources use a new text style: opening the project again", .{});
        e.openProject(dir, if (doc.len != 0) doc else null, e.palette) catch |err| e.logf("reopen failed: {s}", .{@errorName(err)});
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
    doc_tex: []?gpu.Texture = &.{},
    doc_gen: u32 = 0,
    /// The generation `loadDoc` last tried: a failure is not retried every frame, only after the next reload.
    doc_tried: u32 = 0,
    target: ?gpu.Offscreen = null,
    layers: [4]gpu.Layer = undefined,

    fn init(a: Allocator, io: std.Io, device: gpu.Device, drawer: *gpu.Drawer, ed: *Editor) !Gfx {
        var g: Gfx = .{ .a = a, .io = io, .device = device, .canvas_slot = ed.canvas_tex };
        errdefer g.deinit(drawer);
        g.ui_tex = try a.alloc(?gpu.Texture, ed.screen.runtime.textureTableLen());
        @memset(g.ui_tex, null);
        const clear: [4]u8 = .{ 0, 0, 0, 0 };
        g.blank = try drawer.loadRgba(&clear, 1, 1, 4);
        g.ui_tex[g.canvas_slot] = g.blank;
        for (ed.screen.runtime.model.textures, 0..) |t, i| {
            g.ui_tex[i] = try drawer.loadImage(if (std.mem.eql(u8, t.path, "icons.png")) icons_png else white_png, .{});
        }
        return g;
    }

    fn deinit(g: *Gfx, drawer: *gpu.Drawer) void {
        // The canvas image's slot borrows the target or the blank texel: only the others are ours.
        for (g.ui_tex, 0..) |maybe, i| if (maybe) |texture| {
            if (i != g.canvas_slot) drawer.releaseTexture(texture);
        };
        if (g.blank) |texture| drawer.releaseTexture(texture);
        g.a.free(g.ui_tex);
        g.releaseDoc(drawer);
        if (g.target) |t| t.deinit();
        g.target = null;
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

    /// A failure of the document's textures or target (a GPU out of memory) drops the document's layer for the frame and is
    /// logged once; the editor still draws.
    fn frame(g: *Gfx, drawer: *gpu.Drawer, ed: *Editor) !gpu.Frame {
        var n: usize = 0;
        var doc_frame: ?ui.Frame = null;
        g.ui_tex[g.canvas_slot] = g.blank.?;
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
            const w: u32 = @intFromFloat(ed.canvas[0]);
            const h: u32 = @intFromFloat(ed.canvas[1]);
            if (g.target == null or g.target.?.width != w or g.target.?.height != h) {
                if (g.target) |old| {
                    try drawer.wait();
                    old.deinit();
                    g.target = null;
                }
                g.target = gpu.Offscreen.init(g.device, w, h) catch |err| {
                    ed.report("frame: creating the canvas target", err);
                    break :blk;
                };
            }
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
            g.layers[1] = .{ .ui = .{ .commands = f.list.commands, .textures = g.doc_tex, .canvas_scale = f.canvas_scale } };
            g.layers[2] = .main;
            n = 3;
        }
        g.layers[n] = .{ .ui = .{ .commands = editor_frame.list.commands, .textures = g.ui_tex, .canvas_scale = editor_frame.canvas_scale } };
        n += 1;
        if (!ed.doc_live or doc_frame != null) ed.ok("frame");
        return .{ .layers = g.layers[0..n], .text = .capture(ed.engine.apiEngine()), .clear = bg };
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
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
        const ed = try Editor.create(init.gpa, init.io, .mouse, o);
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
        if (ed.doc_live) {
            const p = try ed.docToEditor(ed.canvas[0] * 0.2, ed.canvas[1] * 0.4);
            try ed.hoverAt(p[0], p[1]);
        }
        try ed.step(0.1);
        try ed.step(0.1);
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

const Check = struct {
    a: Allocator,
    io: std.Io,
    ed: *Editor,
    /// The scratch directory of the run.
    root: []const u8 = "",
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
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(c.io, to);
        var src = try cwd.openDir(c.io, from, .{ .iterate = true });
        defer src.close(c.io);
        var walk = try src.walk(c.a);
        defer walk.deinit();
        while (try walk.next(c.io)) |entry| {
            if (entry.kind != .file) continue;
            const bytes = try src.readFileAlloc(c.io, entry.path, c.a, .limited(16 << 20));
            defer c.a.free(bytes);
            const dest = try std.fs.path.join(c.a, &.{ to, entry.path });
            defer c.a.free(dest);
            try cwd.writeFile(c.io, .{ .sub_path = dest, .data = bytes });
        }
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

    /// Input that exercises every steady-state path, for the allocation count.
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

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;
var window_opts: Options = .{};

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit UI editor", .width = 1280, .height = 720, .hover_and_wheel = true, .secondary_button = false, .alt_tap = true };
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
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.ed.setView(ctx.metrics.pixels, @max(1, ctx.metrics.pixels[0] / ctx.metrics.window[0]));
    }

    fn cursorAt(w: *Window, ctx: *host.app.Context) void {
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
        ed.controls.setPointerMods(.{ .shift = held & sdl.SDL_KMOD_SHIFT != 0, .ctrl = ctrl });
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
            .editing => |edit| if (ed.open_field.isFocused()) ed.open_field.editing(edit.text, edit.start),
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
            else => null,
        };
        if (mapped) |k| try ed.key(k, mods);
    }

    /// The soft keyboard and IME follow the path field's focus.
    fn syncText(w: *Window, ctx: *host.app.Context) !void {
        const focused = w.ed.open_field.isFocused();
        if (focused != w.text_target) {
            w.text_target = focused;
            w.text_area = null;
            if (!focused) return ctx.stopText();
        }
        if (!focused) return;
        const caret = try w.ed.open_field.caretRect();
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
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
