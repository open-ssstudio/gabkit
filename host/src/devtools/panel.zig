//! Lazy GabKit UI surface. Its text atlas and target are independent of the game's drawer.
const std = @import("std");
const host = @import("../../root.zig");
const kit = @import("gk_ui_controls");
const tune = @import("tune.zig");
const ProfileTab = @import("profile_panel.zig").Tab;
const console = @import("console.zig");
const overrides = @import("overrides.zig");
const Dev = @import("dev.zig").Dev;
const ui = host.ui;
const gpu = host.gpu;
const sdl = host.sdl;
const Id = ui.host.Id;
const Context = host.app.Context;
const Prop = kit.props.Prop;
const Value = kit.props.Value;

const width = 520;
const height = 630;
const canvas: [2]f32 = .{ width, height };
const max_props = 2 * tune.Registry.capacity;
const max_text = console.line_bytes;
const visible_lines = 17;
const background: ui.draw.Color = .{ .r = 22, .g = 23, .b = 27, .a = 255 };

const View = enum { tunables, console, profiler };
const Edit = struct { row: usize, component: ?u32 };
const Entry = struct { row: usize, section: bool };

pub const Panel = struct {
    a: std.mem.Allocator,
    engine: host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    target: gpu.Offscreen,
    drawer: gpu.Drawer,
    white: [1]?gpu.Texture,
    sprite: [1]gpu.World = undefined,

    grid: Id,
    drop: Id,
    status: Id,
    search_id: Id,
    edit_id: Id,
    prompt_id: Id,
    prompt: kit.TextInput,
    lines: [visible_lines]Id = undefined,
    logged: usize = 0,
    log_offset: usize = 0,
    view: View = .tunables,
    profile_selected: bool = false,
    profile: ProfileTab = .{},
    graph_held: bool = false,
    search: kit.TextInput,
    edit: kit.TextInput,
    editing: ?Edit = null,
    text_owned: bool = false,
    text_previous: bool = false,
    text_edit_keys: bool = false,
    held: bool = false,
    mouse_position: ?host.input.Vec2 = null,
    props: [max_props]Prop = undefined,
    entries: [max_props]Entry = undefined,
    labels: [max_props][128]u8 = undefined,
    tips: [tune.Registry.capacity][128]u8 = undefined,
    number_labels: [tune.Registry.capacity][4][64]u8 = undefined,
    collapsed: [tune.Registry.capacity]bool = @splat(false),
    shown: [tune.Registry.capacity]?tune.Value = @splat(null),
    shown_changes: [tune.Registry.capacity]bool = @splat(false),
    count: usize = 0,
    dirty: bool = true,
    painted: bool = false,
    want_save: bool = false,

    pub fn create(ctx: *Context) !*Panel {
        const a = ctx.gpa;
        const p = try a.create(Panel);
        errdefer a.destroy(p);
        var project = try ui.Project.load(a, @embedFile("devtools.uib"));
        errdefer project.deinit();
        p.* = .{
            .a = a,
            .project = project,
            .engine = try host.text.Engine.init(a, std.Io.Threaded.global_single_threaded.io(), .{}),
            .screen = undefined,
            .controls = undefined,
            .target = undefined,
            .drawer = undefined,
            .white = undefined,
            .grid = undefined,
            .drop = undefined,
            .status = undefined,
            .search_id = undefined,
            .edit_id = undefined,
            .search = undefined,
            .edit = undefined,
            .prompt_id = undefined,
            .prompt = undefined,
        };
        errdefer p.engine.deinit();
        const style = try p.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 15, .mode = .sdf });
        try p.engine.reserveText(.{
            .max_text_bytes = max_text + 32,
            .max_glyphs = max_text + 32,
            .max_lines = 2,
            .max_objects = 0,
            .layouts = 512,
            .atlas_entries = 1024,
        });
        // The UI and diagnostics primarily use ASCII, with a few punctuation glyphs in the skin.
        try p.engine.prewarm(style, &.{ " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~", "— · …" });
        p.screen = try project.create(a, "DevPanel", .{ .pixels = canvas, .engine = p.engine.apiEngine() });
        errdefer p.screen.deinit();
        try p.screen.reserveCommands(4096, max_text + 32);
        p.grid = p.find("Grid");
        p.drop = p.find("Drop");
        p.status = p.find("Status");
        p.search_id = p.find("Search");
        p.edit_id = p.find("Edit");
        p.prompt_id = p.find("Console/Prompt");
        try p.screen.node(p.status).reserveText(max_text, null);
        inline for (.{ "Pause", "Speed" }) |name|
            try p.screen.node(p.find("TimeBar/" ++ name ++ "/Label")).reserveText(32, null);

        if (host.profiler.enabled) {
            try p.profile.bind(&p.screen);
        } else {
            try p.screen.node(p.find("ShowProfiler")).set(.visible, false);
        }
        p.controls = try kit.Controls.init(a, &p.screen, .{ .device = .mouse, .auto_device = true });
        errdefer p.controls.deinit();
        try p.controls.setRows(p.grid, "PropRow", .{ .viewport = 463 });
        try p.controls.setRows(p.find("Drop/List"), "EkListRowPlain", .{ .viewport = 132, .label_bytes = 128 });
        try p.controls.setTooltipNode(p.find("Tip"));
        // Reserve the visibility map once, including room for every registered leaf to start a group.
        p.props = @splat(.{ .name = "", .kind = .section, .collapsed = true });
        try p.controls.setProps(p.grid, &p.props, p.drop);
        try p.controls.setProps(p.grid, p.props[0..0], p.drop);
        try p.controls.setNameWidth(p.grid, 164);
        p.search = try p.makeInput(p.search_id, 64);
        errdefer p.search.deinit();
        p.edit = try p.makeInput(p.edit_id, 128);
        errdefer p.edit.deinit();
        p.prompt = try p.makeInput(p.prompt_id, max_text);
        errdefer p.prompt.deinit();
        const log = p.find("Console/Log");
        try p.screen.reserve("ConsoleLine", visible_lines);
        for (&p.lines, 0..) |*id, i| {
            id.* = try p.screen.addItem(log, "ConsoleLine");
            const node = p.screen.node(id.*);
            try node.setPositionOffset(.{ 8, 8 + 26 * @as(f32, @floatFromInt(i)) });
            try node.reserveText(max_text, null);
        }
        // Hidden labels such as a row's reset button may shape for the first time well after opening.
        for (p.screen.runtime.nodes, 0..) |*node, i| {
            if (node.p.text != null and node.reserved_text == null)
                try p.screen.node(p.screen.runtime.publicId(@intCast(i))).reserveText(32, null);
        }

        p.target = try gpu.Offscreen.init(ctx.device, width, height);
        errdefer p.target.deinit();
        p.drawer = try gpu.Drawer.init(a, ctx.device, .{ .max_quads = 4096 });
        errdefer p.drawer.deinit();
        p.white = .{try p.drawer.loadImage(@embedFile("devtools-white.png"), .{})};
        try p.drawer.warm(.{ .target = p.target, .textures = 8 });
        return p;
    }

    pub fn destroy(p: *Panel) void {
        const a = p.a;
        p.drawer.deinit();
        p.target.deinit();
        p.prompt.deinit();
        p.edit.deinit();
        p.search.deinit();
        p.controls.deinit();
        p.screen.deinit();
        p.project.deinit();
        p.engine.deinit();
        a.destroy(p);
    }

    fn makeInput(p: *Panel, id: Id, capacity: usize) !kit.TextInput {
        const screen = &p.screen;
        return kit.TextInput.init(p.a, .{
            .screen = screen,
            .value = screen.runtime.findFrom(id, "Clip/Value").?,
            .caret = screen.runtime.findFrom(id, "Clip/Caret"),
            .selection = screen.runtime.findFrom(id, "Clip/Selection"),
            .placeholder = screen.runtime.findFrom(id, "Placeholder"),
            .capacity = capacity,
            .preedit_capacity = 32,
        });
    }

    fn find(p: *const Panel, path: []const u8) Id {
        return p.screen.runtime.find(path).?;
    }

    pub fn say(p: *Panel, line: []const u8) !void {
        var buffer: [max_text]u8 = undefined;
        try p.screen.node(p.status).set(.text, .{ .literal = singleLine(&buffer, line) });
    }

    fn prefix(text: []const u8, limit: usize) []const u8 {
        if (text.len <= limit) return text;
        var n = limit;
        while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
        return text[0..n];
    }

    fn singleLine(buffer: []u8, text: []const u8) []const u8 {
        const line = prefix(text, buffer.len);
        for (buffer[0..line.len], line) |*out, byte|
            out.* = if (byte == '\n' or byte == '\r') ' ' else byte;
        return buffer[0..line.len];
    }

    fn rebuild(p: *Panel, registry: *const tune.Registry) !void {
        const rows = registry.rows();
        const filter = std.mem.trim(u8, p.search.value(), " \t");
        p.count = 0;
        for (rows, 0..) |*row, i| {
            p.shown[i] = row.value();
            p.shown_changes[i] = row.changed();
            const group = row.meta.group;
            for (rows[0..i]) |*earlier| {
                if (std.mem.eql(u8, earlier.meta.group, group)) break;
            } else {
                const section = p.count;
                p.count += 1;
                var changed = false;
                for (rows[i..], i..) |*child, j| {
                    if (child.changed() and inGroup(child.meta.path, group)) changed = true;
                    if (!std.mem.eql(u8, child.meta.group, group)) continue;
                    if (filter.len != 0 and std.ascii.findIgnoreCase(child.meta.path, filter) == null and
                        std.ascii.findIgnoreCase(child.meta.doc, filter) == null) continue;
                    p.addProp(child, j);
                }
                if (p.count == section + 1) {
                    p.count -= 1;
                    continue;
                }
                p.entries[section] = .{ .row = i, .section = true };
                p.props[section] = .{
                    .name = prefix(group, 128),
                    .kind = .section,
                    .collapsed = filter.len == 0 and p.collapsed[i],
                    .overridden = changed,
                };
            }
        }
        try p.controls.setProps(p.grid, p.props[0..p.count], p.drop);
        p.dirty = false;
    }

    fn inGroup(path: []const u8, group: []const u8) bool {
        return path.len > group.len and path[group.len] == '.' and std.mem.startsWith(u8, path, group);
    }

    fn addProp(p: *Panel, row: *const tune.Row, i: usize) void {
        const at = p.count;
        p.count += 1;
        p.entries[at] = .{ .row = i, .section = false };
        const meta = row.meta;
        const changed = row.changed();
        const name = std.fmt.bufPrint(&p.labels[at], "{s}{s}{s}{s}", .{
            if (changed) "* " else "",
            prefix(meta.name, 94),
            if (meta.unit.len != 0) "  " else "",
            prefix(meta.unit, 24),
        }) catch unreachable;
        const doc = singleLine(&p.tips[i], meta.doc);
        const safe_min = bounded32(row.min);
        const safe_max = bounded32(row.max);
        const value = row.value();
        p.props[at] = .{
            .name = name,
            .kind = switch (meta.kind) {
                .bool => .bool,
                .int => .int,
                .float => .float,
                .choice => .choice,
                .vec2 => .vec2,
                .vec3 => .vec3,
                .vec4 => .rect,
                .color => .color,
            },
            .value = showValue(row, value),
            .number_text = numberText(row, value, &p.number_labels[i]),
            .overridden = changed,
            .items = meta.display_choices,
            .desc = doc,
            .min = safe_min,
            .max = safe_max,
            .step = bounded32(row.step),
            .decimals = if (row.step >= 1) 0 else @intFromFloat(std.math.clamp(@ceil(-@log10(row.step)), 1, 6)),
        };
    }

    fn numberText(row: *const tune.Row, value: tune.Value, labels: *[4][64]u8) [4]?[]const u8 {
        var result: [4]?[]const u8 = @splat(null);
        if (value == .int) {
            const n: f64 = @floatFromInt(value.int);
            if (n < row.min or n > row.max or @abs(n) > 0x1p24)
                result[0] = std.fmt.bufPrint(&labels[0], "{d}", .{value.int}) catch unreachable;
        } else if (value == .float or (value == .vec and row.meta.kind != .color)) {
            const values = if (value == .float) &.{value.float} else value.vec[0..row.meta.channels];
            for (values, 0..) |n, i| {
                if (n >= row.min and n <= row.max and @abs(n) <= std.math.floatMax(f32)) continue;
                if (!std.math.isFinite(n)) {
                    result[i] = if (std.math.isNan(n)) "nan" else if (n < 0) "-inf" else "inf";
                    continue;
                }
                var writer: std.Io.Writer = .fixed(&labels[i]);
                overrides.writeFloat(row, n, &writer) catch unreachable;
                result[i] = writer.buffered();
            }
        }
        return result;
    }

    fn bounded32(v: f64) f32 {
        return @floatCast(std.math.clamp(v, -std.math.floatMax(f32), std.math.floatMax(f32)));
    }

    fn showValue(row: *const tune.Row, value: tune.Value) Value {
        return switch (value) {
            .bool => |v| .{ .bool = v },
            .int => |v| .{ .int = std.math.lossyCast(i64, v) },
            .float => |v| .{ .float = v },
            .choice => |v| .{ .choice = v },
            .vec => |v| blk: {
                var f: [4]f32 = undefined;
                for (&f, v) |*part, n| part.* = bounded32(n);
                break :blk switch (row.meta.kind) {
                    .vec2 => .{ .vec2 = f[0..2].* },
                    .vec3 => .{ .vec3 = f[0..3].* },
                    .vec4 => .{ .rect = f },
                    .color => color: {
                        var rgba: [4]u8 = @splat(255);
                        for (rgba[0..row.meta.channels], v[0..row.meta.channels]) |*out, component|
                            out.* = @intFromFloat(@round(std.math.clamp(component, 0, 1) * 255));
                        break :color .{ .color = rgba };
                    },
                    else => unreachable,
                };
            },
        };
    }

    fn stageProp(p: *Panel, row: *tune.Row, value: Value, component: u32) !void {
        var edit = row.pending orelse row.value();
        switch (value) {
            .bool => |v| edit = .{ .bool = v },
            .int => |v| edit = .{ .int = v },
            .float => |v| edit = .{ .float = v },
            .choice => |v| edit = .{ .choice = v },
            .vec2 => |v| edit.vec[component] = v[component],
            .vec3 => |v| edit.vec[component] = v[component],
            .rect => |v| edit.vec[component] = v[component],
            else => return,
        }
        if (row.stage(edit) catch return p.say("Invalid value")) try p.say("Value clamped");
    }

    fn beginEdit(p: *Panel, registry: *tune.Registry, row_id: usize, component: ?u32) !void {
        const row = &registry.storage[row_id];
        const v = row.pending orelse row.value();
        var bytes: [128]u8 = undefined;
        var out: std.Io.Writer = .fixed(&bytes);
        if (component) |i| {
            const n = if (v == .vec) v.vec[i] else v.float;
            try overrides.writeFloat(row, n, &out);
        } else try overrides.writeValue(row, v, &out);
        p.editing = .{ .row = row_id, .component = component };
        try p.screen.node(p.edit_id).set(.visible, true);
        p.edit.setValue(out.buffered());
        _ = try p.controls.focus(p.edit_id);
        p.edit.setFocus(true);
        _ = p.edit.key(.select_all, .{});
        try p.say(row.meta.path);
    }

    fn endEdit(p: *Panel, registry: *tune.Registry, commit: bool) !void {
        const what = p.editing orelse return;
        p.editing = null;
        try p.screen.node(p.edit_id).set(.visible, false);
        try p.controls.blur();
        p.edit.setFocus(false);
        if (!commit) return;
        const row = &registry.storage[what.row];
        const clamped = if (what.component) |part| blk: {
            var edit = row.pending orelse row.value();
            edit.vec[part] = std.fmt.parseFloat(f64, p.edit.value()) catch return p.say("Invalid number");
            break :blk row.stage(edit) catch return p.say("Invalid number");
        } else overrides.stageText(row, p.edit.value()) catch return p.say("Invalid value");
        if (clamped) try p.say("Value clamped");
    }

    pub fn beforeFrame(p: *Panel, dev: *Dev, ctx: *Context) !void {
        if (host.profiler.enabled) {
            p.profile.observe(dev.timeFor(ctx));
            if (p.profile.startCapture(&ctx.agent)) |message| try p.say(message);
        }
    }

    fn drain(p: *Panel, dev: *Dev, ctx: *Context) !void {
        while (p.controls.poll()) |e| {
            if (e.node == p.search_id or e.node == p.edit_id or e.node == p.prompt_id) {
                const input = if (e.node == p.search_id) &p.search else if (e.node == p.edit_id) &p.edit else &p.prompt;
                if (e.kind == .focus_changed) input.setFocus(e.focused);
                if (e.kind == .pressed) _ = try input.tap(e.x, e.y);
            }
            if (e.node == p.grid and e.index < p.count) {
                const entry = p.entries[e.index];
                const row = &dev.registry.storage[entry.row];
                switch (e.kind) {
                    .toggled => if (entry.section) {
                        p.collapsed[entry.row] = p.props[e.index].collapsed;
                    },
                    .prop_changed, .prop_committed => try p.stageProp(row, e.prop, e.aux),
                    .edit_request => try p.beginEdit(&dev.registry, entry.row, if (row.meta.channels > 0) e.aux else null),
                    .color_request => try p.beginEdit(&dev.registry, entry.row, null),
                    .reset => _ = dev.registry.reset(if (entry.section) row.meta.group else row.meta.path),
                    else => {},
                }
            }
            if (e.kind == .clicked) {
                const time = dev.timeFor(ctx);
                if (e.node == p.find("Close")) {
                    if (dev.console_open) dev.console_open = false else dev.panel_open = false;
                } else if (e.node == p.find("ShowTunables")) {
                    dev.console_open = false;
                    dev.panel_open = true;
                    p.profile_selected = false;
                } else if (host.profiler.enabled and e.node == p.find("ShowProfiler")) {
                    dev.console_open = false;
                    dev.panel_open = true;
                    p.profile_selected = true;
                } else if (host.profiler.enabled and p.view == .profiler and p.profile.control(&p.screen, e.node)) {
                    // The capture is armed at the next frame boundary.
                } else if (e.node == p.find("TimeBar/Save")) {
                    p.want_save = true;
                } else if (e.node == p.find("TimeBar/ResetAll")) {
                    _ = dev.registry.reset("");
                } else if (e.node == p.find("TimeBar/Pause")) {
                    if (time.step_left != 0) time.interruptStep() else time.setPaused(!time.paused);
                } else if (e.node == p.find("TimeBar/Step")) {
                    time.setPaused(true);
                    if (time.step_left == 0) time.step_left = 1;
                } else if (e.node == p.find("TimeBar/Speed")) {
                    const speeds = [_]f32{ 0.25, 0.5, 1, 2, 4, 8 };
                    for (speeds, 0..) |speed, i| {
                        if (speed > time.speed or i == speeds.len - 1) {
                            time.setSpeed(if (speed > time.speed) speed else speeds[0]);
                            break;
                        }
                    }
                }
            }
        }
        while (p.search.poll()) |e| switch (e) {
            .changed => p.dirty = true,
            .canceled, .submitted => try p.controls.blur(),
        };
        while (p.edit.poll()) |e| switch (e) {
            .changed => {},
            .canceled => try p.endEdit(&dev.registry, false),
            .submitted => try p.endEdit(&dev.registry, true),
        };
        while (p.prompt.poll()) |e| switch (e) {
            .changed => {},
            .submitted => {
                dev.submit(p.prompt.value()) catch |err| dev.log(@errorName(err));
                p.prompt.setValue("");
                p.log_offset = 0;
            },
            .canceled => dev.console_open = false,
        };
        try p.syncText(ctx, dev.visible());
    }

    fn syncText(p: *Panel, ctx: *Context, open: bool) !void {
        const needed = open and (p.search.wantsText() or p.edit.wantsText() or p.prompt.wantsText());
        if (needed == p.text_owned) return;
        if (needed) {
            p.text_previous = sdl.SDL_TextInputActive(ctx.window);
            p.text_edit_keys = ctx.edit_keys;
            // Starting SDL text input can fail after changing ctx.edit_keys.
            p.text_owned = true;
            if (p.text_previous) ctx.edit_keys = true else try ctx.startTextWith(.{});
        } else {
            p.text_owned = false;
            if (p.text_previous) ctx.edit_keys = p.text_edit_keys else try ctx.stopText();
        }
    }

    fn focusedInput(p: *Panel) ?*kit.TextInput {
        if (p.prompt.isFocused()) return &p.prompt;
        if (p.edit.isFocused()) return &p.edit;
        if (p.search.isFocused()) return &p.search;
        return null;
    }

    fn key(p: *Panel, dev: *Dev, k: kit.Key, mods: kit.Mods) !void {
        if (p.prompt.isFocused()) switch (k) {
            .up, .down => {
                p.prompt.setValue(dev.commands.recall(k == .up));
                return;
            },
            .tab => {
                var bytes: [max_text]u8 = undefined;
                if (dev.commands.complete(&dev.registry, p.prompt.value(), &bytes)) |matched| p.prompt.setValue(matched);
                return;
            },
            else => {},
        };
        if (p.focusedInput()) |input| if (input.key(k, mods)) return;
        _ = try p.controls.key(k, mods);
    }

    pub fn sampleMouse(p: *Panel, ctx: *const Context) void {
        if (sdl.SDL_GetMouseFocus() != ctx.window) return;
        var x: f32 = 0;
        var y: f32 = 0;
        _ = sdl.SDL_GetMouseState(&x, &y);
        p.mouse_position = .{
            .x = x * ctx.metrics.pixels[0] / ctx.metrics.window[0],
            .y = y * ctx.metrics.pixels[1] / ctx.metrics.window[1],
        };
    }

    fn ownsKeyboard(p: *const Panel, box: ui.draw.Rect) bool {
        return p.controls.focused() != null or if (p.mouse_position) |point| inside(box, point) else false;
    }

    pub fn consume(p: *Panel, dev: *Dev, ctx: *Context, e: host.app.Event) !bool {
        switch (e) {
            .pointer_up, .pointer_cancel => if (p.held and !dev.visible()) {
                p.held = false;
                p.graph_held = false;
                try p.controls.pointerCancel(1);
                return true;
            },
            else => {},
        }
        if (!dev.visible()) return false;
        const box = place(ctx);
        const scale = box.w / width;
        switch (e) {
            .pointer_down => |v| {
                if (ctx.pointer_device == .mouse) p.mouse_position = v;
                if (!inside(box, v)) return false;
                p.held = true;
                if (host.profiler.enabled and p.view == .profiler and p.profile.clickGraph((v.x - box.x) / scale, (v.y - box.y) / scale)) {
                    p.graph_held = true;
                    return true;
                }
                const device: kit.controls.Device = if (ctx.pointer_device == .mouse) .mouse else .touch;
                try p.controls.pointerDownAs(device, 1, (v.x - box.x) / scale, (v.y - box.y) / scale);
            },
            .pointer_move => |s| {
                if (ctx.pointer_device == .mouse) p.mouse_position = s.position;
                if (!p.held) return false;
                if (p.graph_held) return true;
                const v = s.position;
                try p.controls.pointerMove(1, (v.x - box.x) / scale, (v.y - box.y) / scale);
            },
            .pointer_up => |s| {
                if (ctx.pointer_device == .mouse) p.mouse_position = s.position;
                if (!p.held) return false;
                p.held = false;
                if (p.graph_held) {
                    p.graph_held = false;
                    return true;
                }
                const v = s.position;
                try p.controls.pointerUp(1, (v.x - box.x) / scale, (v.y - box.y) / scale);
            },
            .pointer_cancel => {
                if (!p.held) return false;
                p.held = false;
                p.graph_held = false;
                try p.controls.pointerCancel(1);
            },
            .long_press => return p.held,
            .hover => |v| {
                p.mouse_position = v;
                if (host.profiler.enabled and p.view == .profiler)
                    p.profile.hovered = if (inside(box, v)) .{ (v.x - box.x) / scale, (v.y - box.y) / scale } else null;
                if (!inside(box, v)) {
                    try p.controls.hoverLeave();
                    return false;
                }
                try p.controls.hover((v.x - box.x) / scale, (v.y - box.y) / scale);
            },
            .hover_leave => {
                p.mouse_position = null;
                if (host.profiler.enabled) p.profile.hovered = null;
                try p.controls.hoverLeave();
                try p.drain(dev, ctx);
                return false;
            },
            .wheel => |w| {
                p.mouse_position = w.position;
                if (!inside(box, w.position)) return false;
                const sign: f32 = if (w.flipped) 1 else -1;
                if (host.profiler.enabled and p.view == .profiler and p.profile.wheel((w.position.x - box.x) / scale, (w.position.y - box.y) / scale, sign * w.dy))
                    return true;
                if (p.view == .console) {
                    const max_offset = @min(dev.commands.log_sequence, console.State.max_log) -| visible_lines;
                    if (w.dy * sign < 0) p.log_offset = @min(max_offset, p.log_offset + 3) else p.log_offset -|= 3;
                    try p.refreshLog(dev);
                } else try p.controls.wheel((w.position.x - box.x) / scale, (w.position.y - box.y) / scale, sign * 40 * w.dx, sign * 40 * w.dy);
            },
            .text => |bytes| {
                if (p.focusedInput()) |input| input.insertText(bytes) else return false;
            },
            .editing => |ed| {
                if (p.focusedInput()) |input| input.editing(ed.text, ed.start) else return false;
            },
            .key => |k| {
                if (!p.ownsKeyboard(box)) return false;
                switch (k.key) {
                    .copy, .cut, .paste => {
                        const input = p.focusedInput() orelse return false;
                        clipboard(ctx, input, k.key) catch |err| try p.say(@errorName(err));
                    },
                    inline else => |name| try p.key(dev, @field(kit.Key, @tagName(name)), .{ .shift = k.shift, .ctrl = k.ctrl, .alt = k.alt }),
                }
            },
            .sdl => |raw| {
                if (raw.type != sdl.SDL_EVENT_KEY_DOWN and raw.type != sdl.SDL_EVENT_KEY_UP) return false;
                if (!p.ownsKeyboard(box)) return false;
                const mods: kit.Mods = .{
                    .ctrl = raw.key.mod & sdl.SDL_KMOD_CTRL != 0,
                    .shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0,
                    .alt = raw.key.mod & sdl.SDL_KMOD_ALT != 0,
                };
                if (raw.type == sdl.SDL_EVENT_KEY_DOWN and mods.ctrl and raw.key.key == sdl.SDLK_F and p.view == .tunables) {
                    _ = try p.controls.focus(p.search_id);
                } else if (rawKey(raw.key.key)) |k| {
                    if (raw.type == sdl.SDL_EVENT_KEY_UP) _ = try p.controls.keyUp(k) else try p.key(dev, k, mods);
                } else return p.text_owned;
            },
            else => return false,
        }
        try p.drain(dev, ctx);
        return true;
    }

    fn clipboard(ctx: *Context, input: *kit.TextInput, key_code: host.app.Key) !void {
        var buffer: [max_text:0]u8 = undefined;
        if (key_code == .paste) {
            input.insertText(ctx.clipboardText(&buffer));
            return;
        }
        const selected = input.editor.selection();
        const bytes = input.value()[selected.start..selected.end];
        if (bytes.len == 0) return;
        @memcpy(buffer[0..bytes.len], bytes);
        buffer[bytes.len] = 0;
        try ctx.setClipboardText(buffer[0..bytes.len :0]);
        if (key_code == .cut) _ = input.key(.delete, .{});
    }

    fn rawKey(code: sdl.SDL_Keycode) ?kit.Key {
        return switch (code) {
            sdl.SDLK_TAB => .tab,
            sdl.SDLK_SPACE => .space,
            sdl.SDLK_UP => .up,
            sdl.SDLK_DOWN => .down,
            sdl.SDLK_LEFT => .left,
            sdl.SDLK_RIGHT => .right,
            sdl.SDLK_HOME => .home,
            sdl.SDLK_END => .end,
            sdl.SDLK_PAGEUP => .page_up,
            sdl.SDLK_PAGEDOWN => .page_down,
            sdl.SDLK_RETURN => .enter,
            sdl.SDLK_ESCAPE => .escape,
            else => null,
        };
    }

    pub fn close(p: *Panel, ctx: *Context) !void {
        try p.syncText(ctx, false);
        p.mouse_position = null;
        if (p.controls.isPopupOpen(p.drop)) try p.controls.closePopup(p.drop);
        p.search.setFocus(false);
        p.edit.setFocus(false);
        p.prompt.setFocus(false);
        p.editing = null;
        try p.screen.node(p.edit_id).set(.visible, false);
        try p.controls.blur();
        try p.controls.hoverLeave();
    }

    fn refreshLog(p: *Panel, dev: *const Dev) !void {
        for (p.lines, 0..) |id, i| {
            const line = dev.commands.recent(p.log_offset + (p.lines.len - 1 - i));
            try p.screen.node(id).set(.text, .{ .literal = line });
        }
        p.logged = dev.commands.log_sequence;
    }

    fn updateMode(p: *Panel, dev: *Dev) !void {
        const next: View = if (dev.console_open) .console else if (p.profile_selected) .profiler else .tunables;
        if (p.view == next and !(next == .console and !dev.panel_was_open)) return;
        p.view = next;
        if (p.controls.isPopupOpen(p.drop)) try p.controls.closePopup(p.drop);
        try p.endEdit(&dev.registry, false);
        try p.controls.blur();
        try p.screen.node(p.find("Console")).set(.visible, next == .console);
        try p.screen.node(p.find("Profile")).set(.visible, next == .profiler);
        try p.screen.node(p.search_id).set(.visible, next == .tunables);
        try p.screen.node(p.grid).set(.visible, next == .tunables);
        switch (next) {
            .console => {
                _ = try p.controls.focus(p.prompt_id);
                p.prompt.setFocus(true);
                try p.say("Up/Down history   ·   Tab complete   ·   Esc close");
            },
            .tunables => try p.say("R resets a row or group   ·   Ctrl+S saves overrides"),
            .profiler => try p.say("Select a frame in the graph. GPU sync waits on the fence."),
        }
    }

    pub fn update(p: *Panel, dev: *Dev, ctx: *Context, dt: f32) !void {
        try p.updateMode(dev);
        if (p.view == .console and p.logged != dev.commands.log_sequence) try p.refreshLog(dev);
        if (p.want_save) {
            p.want_save = false;
            if (dev.save()) |_| {
                try p.say("Overrides saved");
            } else |err| try p.say(@errorName(err));
        }
        const time = dev.timeFor(ctx);
        var speed: [32]u8 = undefined;
        const label = std.fmt.bufPrint(&speed, "Speed {d}x", .{time.speed}) catch unreachable;
        try p.screen.node(p.find("TimeBar/Speed/Label")).set(.text, .{ .literal = label });
        try p.screen.node(p.find("TimeBar/Pause/Label")).set(.text, .{ .literal = if (time.paused and time.step_left == 0) "Resume" else "Pause" });
        for (dev.registry.rows(), 0..) |*row, i| {
            if (p.shown[i] == null or p.shown_changes[i] != row.changed() or !tune.equal(p.shown[i].?, row.value())) {
                p.dirty = true;
                break;
            }
        }
        if (p.dirty) try p.rebuild(&dev.registry);
        try p.controls.step(dt);
        try p.search.step(dt);
        try p.edit.step(dt);
        try p.prompt.step(dt);
        try p.drain(dev, ctx);

        const graph = if (host.profiler.enabled and p.view == .profiler) blk: {
            var status: [max_text]u8 = undefined;
            if (p.profile.captureMessage(&status)) |message| try p.say(message);
            break :blk try p.profile.draw(&p.screen);
        } else &.{};
        const display = try p.screen.collectPaint(false);
        if (!p.painted or display.changed or graph.len != 0) {
            const layers = [_]gpu.Layer{ .{ .ui = .{ .commands = display.list.commands, .textures = &p.white } }, .{ .world = graph } };
            _ = try p.drawer.render(p.target, .{
                .clear = background,
                .layers = layers[0..if (graph.len == 0) 1 else 2],
                .text = .capture(p.engine.apiEngine()),
            });
            p.painted = true;
        }
    }

    pub fn layer(p: *Panel, ctx: *const Context) gpu.Layer {
        p.sprite[0] = .{ .sprite = .{
            .texture = p.target.asTexture(),
            .src = .{ .x = 0, .y = 0, .w = width, .h = height },
            .dst = place(ctx),
            .tint = .white,
            .filter = .linear,
        } };
        return .{ .world = &p.sprite };
    }

    fn place(ctx: *const Context) ui.draw.Rect {
        const pixels = ctx.metrics.pixels;
        const scale = @min(1, pixels[0] * 0.85 / width, pixels[1] / height);
        return .{ .x = pixels[0] - width * scale, .y = 0, .w = width * scale, .h = height * scale };
    }

    fn inside(box: ui.draw.Rect, point: host.input.Vec2) bool {
        return point.x >= box.x and point.x < box.x + box.w and point.y >= box.y and point.y < box.y + box.h;
    }
};

test "devtools panel prefix stops at the start of the buffer" {
    try std.testing.expectEqualStrings("a", Panel.prefix("aé", 2));
    try std.testing.expectEqualStrings("", Panel.prefix("\x80\x80", 1));
}
