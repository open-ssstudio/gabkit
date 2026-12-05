//! Tooltip demo (U12): the global tooltip on `gk_ui_controls` (`tools/tooltip/Tooltip.ui.zon`). Two item chips with a
//! chain of cards that drill through their link rows, a Use button whose long-press opens its card without clicking, and
//! two chips at the screen edges whose cards flip. A mouse opens a card by hover dwell; a finger by a tap.
//!
//!   zig build tooltip-demo                              a window: hover or tap the chips and Use; Escape closes
//!   zig build tooltip-demo -- --shot FILE.png           a frame offscreen, in the middle of the drilled chain
//!   zig build tooltip-demo -- --video FILE.mp4 --seconds S   the scripted timeline at a fixed 60 fps, piped to ffmpeg
//!   zig build tooltip-demo -- --check                   headless run of the timeline with asserts and a check that the controls allocate nothing
//!
//! The game owns the subjects (kind 1 = item, ids below), the card components and what a card shows: `fillCard` writes a
//! subject into a card and names its link rows, `linksOf` lists a subject's relations. GabKit does the rest: dwell,
//! travel, drill, swap, tap and long-press rules, the relation resolver and the placement.
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const tips = kit.controls.tooltips;

const blob = @embedFile("tooltip.uib");
const white_png = @embedFile("white.png");
const canvas: [2]f32 = .{ 480, 800 };
const usage = "usage: zig build tooltip-demo -- [--shot FILE.png] [--video FILE.mp4 --seconds S] [--check]\n";
const fps = 60;
const dt: f32 = 1.0 / @as(f32, fps);
const bg: ui.draw.Color = .{ .r = 20, .g = 22, .b = 28, .a = 255 };
/// The scripted timeline's length, seconds.
const script_end: f64 = 25;
/// The shot is taken here: the three-card chain is open.
const shot_at: f64 = 3.2;

// ── the game's data: subjects, names, relations ──────────────────────────────────────────────

const Item = struct { id: u32, name: []const u8, links: []const u32 };
const items = [_]Item{
    .{ .id = 1, .name = "Sword", .links = &.{ 10, 11 } },
    .{ .id = 2, .name = "Shield", .links = &.{ 11, 13 } },
    .{ .id = 3, .name = "Potion", .links = &.{ 10, 11 } },
    .{ .id = 10, .name = "Iron Ore", .links = &.{ 12, 1 } }, // 1 is an ancestor of the Sword's chain: the resolver drops it
    .{ .id = 11, .name = "Forge", .links = &.{ 10, 13 } },
    .{ .id = 12, .name = "Mine", .links = &.{} },
    .{ .id = 13, .name = "Leather", .links = &.{} },
};

fn subject(id: u32) tips.Subject {
    return .{ .kind = 1, .id = id };
}

fn itemOf(id: u32) *const Item {
    for (&items) |*it| if (it.id == id) return it;
    unreachable;
}

fn linksOf(_: ?*anyopaque, s: tips.Subject, out: *tips.LinkList) void {
    for (itemOf(s.id).links) |id| out.add(subject(id));
}

/// A `<link=item:N>` in a text names item N; any other link is no tooltip.
fn linkOf(_: ?*anyopaque, name: []const u8) ?tips.Subject {
    const prefix = "item:";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const id = std.fmt.parseInt(u32, name[prefix.len..], 10) catch return null;
    for (&items) |it| if (it.id == id) return subject(id);
    return null;
}

// ── the scripted timeline ────────────────────────────────────────────────────────────────────

const Action = union(enum) {
    hover: [2]f32,
    leave,
    down: [2]f32, // a finger
    up: [2]f32,
    /// Link `link` of the text node `path`: the point is the middle of the link's own rect.
    hover_link: LinkRef,
    down_link: LinkRef,
    up_link: LinkRef,
};

const LinkRef = struct { path: []const u8, link: u16 };
const words_1: LinkRef = .{ .path = "Words", .link = 1 }; // Sword
const words_2: LinkRef = .{ .path = "Words", .link = 2 }; // Shield
const button_link: LinkRef = .{ .path = "LBtn/Label", .link = 1 }; // Potion, inside a button

const Step = struct { at: f64, action: Action, note: []const u8 = "" };

const sword_c: [2]f32 = .{ 100, 132 };
const shield_c: [2]f32 = .{ 380, 132 };
const use_c: [2]f32 = .{ 240, 358 };
const edge_c: [2]f32 = .{ 410, 770 };
const top_c: [2]f32 = .{ 240, 28 };
const empty_c: [2]f32 = .{ 240, 560 };
const away_c: [2]f32 = .{ 40, 760 }; // clear of every card, for the link timeline
const gap_c: [2]f32 = .{ 100, 157 }; // between the Sword chip and its card
const sword_row1: [2]f32 = .{ 114, 212 }; // Sword card, row 1 (Iron Ore)
const iron_row1: [2]f32 = .{ 330, 250 }; // Iron Ore card, row 1 (Mine)
const iron_body: [2]f32 = .{ 330, 210 }; // Iron Ore card, above its rows (clear of the third card and the way to it)
const shield_row2: [2]f32 = .{ 366, 246 }; // Shield card (pushed in from the right edge), row 2 (Leather)

const script = [_]Step{
    .{ .at = 0.4, .action = .{ .hover = sword_c }, .note = "mouse: hover Sword, wait for the dwell" },
    .{ .at = 1.4, .action = .{ .hover = gap_c }, .note = "mouse: travel to the card over the gap" },
    .{ .at = 1.7, .action = .{ .hover = sword_row1 }, .note = "mouse: hover a link row, it drills" },
    .{ .at = 2.5, .action = .{ .hover = iron_row1 }, .note = "mouse: drill again, the card goes below" },
    .{ .at = 3.4, .action = .{ .hover = iron_body }, .note = "mouse: back on the second card" },
    .{ .at = 4.0, .action = .leave, .note = "mouse: leave, the grace period closes it" },
    .{ .at = 4.0, .action = .{ .hover = empty_c } },
    .{ .at = 4.6, .action = .{ .hover = shield_c }, .note = "mouse: hover Shield" },
    .{ .at = 5.6, .action = .{ .hover = sword_c }, .note = "mouse: another chip swaps the card in place" },
    .{ .at = 6.2, .action = .{ .hover = empty_c }, .note = "mouse: leave" },
    .{ .at = 6.9, .action = .{ .down = sword_c }, .note = "touch: tap Sword" },
    .{ .at = 7.0, .action = .{ .up = sword_c } },
    .{ .at = 7.8, .action = .{ .down = shield_c }, .note = "touch: tap Shield, it swaps in place" },
    .{ .at = 7.9, .action = .{ .up = shield_c } },
    .{ .at = 8.6, .action = .{ .down = shield_row2 }, .note = "touch: tap a link row, it drills" },
    .{ .at = 8.7, .action = .{ .up = shield_row2 } },
    .{ .at = 9.5, .action = .{ .down = empty_c }, .note = "touch: tap empty space, everything closes" },
    .{ .at = 9.6, .action = .{ .up = empty_c } },
    .{ .at = 10.0, .action = .{ .down = use_c }, .note = "touch: press and hold Use" },
    .{ .at = 11.1, .action = .{ .up = use_c }, .note = "touch: release, no click" },
    .{ .at = 11.8, .action = .{ .down = empty_c }, .note = "touch: tap empty space" },
    .{ .at = 11.9, .action = .{ .up = empty_c } },
    .{ .at = 12.2, .action = .{ .down = use_c }, .note = "touch: a quick tap on Use clicks" },
    .{ .at = 12.3, .action = .{ .up = use_c } },
    .{ .at = 13.0, .action = .{ .down = edge_c }, .note = "touch: bottom edge, the card flips above" },
    .{ .at = 13.1, .action = .{ .up = edge_c } },
    .{ .at = 14.0, .action = .{ .down = .{ 100, 500 } }, .note = "touch: tap empty space" },
    .{ .at = 14.1, .action = .{ .up = .{ 100, 500 } } },
    .{ .at = 14.4, .action = .{ .down = top_c }, .note = "touch: top edge, the card flips below" },
    .{ .at = 14.5, .action = .{ .up = top_c } },
    .{ .at = 15.3, .action = .{ .down = .{ 100, 500 } }, .note = "touch: tap empty space" },
    .{ .at = 15.4, .action = .{ .up = .{ 100, 500 } } },
    .{ .at = 15.8, .action = .{ .down = sword_c }, .note = "touch: tap Sword" },
    .{ .at = 15.9, .action = .{ .up = sword_c } },
    .{ .at = 16.4, .action = .{ .hover = sword_c }, .note = "mouse moves: touch card closes, dwell reopens" },
    .{ .at = 17.7, .action = .{ .hover = away_c }, .note = "mouse: leave" },
    .{ .at = 18.6, .action = .{ .hover_link = words_1 }, .note = "mouse: hover the Sword link in the text" },
    .{ .at = 19.6, .action = .{ .hover_link = words_2 }, .note = "mouse: the next link swaps the card in place" },
    .{ .at = 20.6, .action = .{ .hover = away_c }, .note = "mouse: leave" },
    .{ .at = 21.6, .action = .{ .down_link = button_link }, .note = "touch: hold the link inside the button" },
    .{ .at = 22.6, .action = .{ .up_link = button_link }, .note = "touch: release, no click" },
    .{ .at = 23.2, .action = .{ .down = .{ 100, 500 } }, .note = "touch: tap empty space" },
    .{ .at = 23.3, .action = .{ .up = .{ 100, 500 } } },
    .{ .at = 24.0, .action = .{ .down_link = button_link }, .note = "touch: a quick tap on the button clicks" },
    .{ .at = 24.1, .action = .{ .up_link = button_link } },
};

const Options = struct {
    shot: ?[]const u8 = null,
    video: ?[]const u8 = null,
    seconds: f32 = @floatCast(script_end),
    check: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            // `--gk-*` flags (a script, headless, live control) belong to the host in window mode.
            if (std.mem.startsWith(u8, args[i], "--gk-")) break;
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--shot") or std.mem.eql(u8, args[i], "--video")) {
                const is_shot = args[i][2] == 's';
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                if (is_shot) o.shot = args[i] else o.video = args[i];
            } else if (std.mem.eql(u8, args[i], "--seconds")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.seconds = std.fmt.parseFloat(f32, args[i]) catch return error.InvalidArguments;
                if (!(o.seconds > 0 and o.seconds <= 600)) return error.InvalidArguments;
            } else return error.InvalidArguments;
        }
        return o;
    }
};

const Demo = struct {
    a: std.mem.Allocator,
    // apiEngine() captures this address, so the engine must not move.
    engine: *host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    use: ui.host.Id,
    link_button: ui.host.Id,
    uses_text: ui.host.Id,
    status: ui.host.Id,
    cards: [3]ui.host.Id,

    time: f64 = 0,
    next_step: usize = 0,
    clicks: u32 = 0,
    pressed: u32 = 0,
    canceled: u32 = 0,
    link_clicks: u32 = 0,
    link_canceled: u32 = 0,

    fn create(a: std.mem.Allocator, controls_alloc: std.mem.Allocator, io: std.Io) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.* = undefined;
        d.a = a;
        d.time = 0;
        d.next_step = 0;
        d.clicks = 0;
        d.pressed = 0;
        d.canceled = 0;
        d.link_clicks = 0;
        d.link_canceled = 0;
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 20, .mode = .sdf });
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "Tooltip", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        d.use = d.find("Use");
        d.link_button = d.find("LBtn");
        d.uses_text = d.find("Uses");
        d.status = d.find("Status");
        d.cards = .{ d.find("Card0"), d.find("Card1"), d.find("Card2") };
        for ([_]ui.host.Id{ d.uses_text, d.status }) |id| try d.screen.node(id).reserveText(96, null);
        for (d.cards) |card| {
            for ([_][]const u8{ "Title", "Row1/Label", "Row2/Label" }) |path| {
                const id = d.screen.runtime.findFrom(card, path).?;
                try d.screen.node(id).reserveText(32, null);
            }
        }
        // The chips' labels.
        inline for ([_][2][]const u8{ .{ "Top", "Edge top" }, .{ "Sword", "Sword" }, .{ "Shield", "Shield" }, .{ "Edge", "Edge" } }) |pair| {
            try d.screen.node(d.find(pair[0] ++ "/Label")).set(.text, .{ .literal = pair[1] });
        }
        d.controls = try kit.Controls.init(controls_alloc, &d.screen, .{ .device = .mouse, .auto_device = true, .event_capacity = 64 });
        errdefer d.controls.deinit();
        try d.controls.bindButton(d.use, .tap, null);
        try d.controls.bindButton(d.link_button, .tap, null);
        try d.controls.setTooltipCards(&d.cards, .{ .ctx = d, .fill = fillCard, .links = linksOf, .link = linkOf }, .{});
        try d.controls.setTooltipSource(d.find("Words"), .{ .subject = tips.no_subject, .text_links = true, .strategy = .below });
        try d.controls.setTooltipSource(d.find("LBtn/Label"), .{ .subject = tips.no_subject, .text_links = true, .strategy = .above });
        const chips = [_]struct { path: []const u8, id: u32, strategy: tips.Strategy }{
            .{ .path = "Sword", .id = 1, .strategy = .below },
            .{ .path = "Shield", .id = 2, .strategy = .below },
            .{ .path = "Use", .id = 3, .strategy = .below },
            .{ .path = "Edge", .id = 1, .strategy = .below },
            .{ .path = "Top", .id = 2, .strategy = .above },
        };
        for (chips) |ch| try d.controls.setTooltipSource(d.find(ch.path), .{ .subject = subject(ch.id), .strategy = ch.strategy });
        try d.refreshText();
        return d;
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
        d.controls.deinit();
        d.screen.deinit();
        d.project.deinit();
        d.engine.deinit();
        a.destroy(d.engine);
        a.destroy(d);
    }

    fn find(d: *Demo, path: []const u8) ui.host.Id {
        return d.screen.runtime.find(path).?;
    }

    fn put(d: *Demo, id: ui.host.Id, comptime fmt: []const u8, args: anytype) !void {
        var buf: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        try d.screen.node(id).set(.text, .{ .literal = line });
    }

    fn refreshText(d: *Demo) !void {
        try d.put(d.uses_text, "Use clicked {d} times", .{d.clicks});
    }

    /// Writes a subject into a card: its name, and one row per link (rows without a link are hidden).
    fn fillCard(ctx: ?*anyopaque, c: *kit.Controls, f: *tips.Fill) kit.controls.Error!void {
        const d: *Demo = @ptrCast(@alignCast(ctx.?));
        const rt = &d.screen.runtime;
        const it = itemOf(f.subject.id);
        try d.screen.node(rt.findFrom(f.card, "Title").?).set(.text, .{ .literal = it.name });
        const names = [_][]const u8{ "Row1", "Row2" };
        for (names, 0..) |name, i| {
            const row = rt.findFrom(f.card, name).?;
            const has = i < f.links.len;
            try d.screen.node(row).set(.visible, has);
            if (!has) continue;
            f.rows[i] = row;
            var buf: [32]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "> {s}", .{itemOf(f.links[i].id).name}) catch buf[0..];
            try d.screen.node(rt.findFrom(row, "Label").?).set(.text, .{ .literal = line });
        }
        _ = c;
    }

    /// Drains `Controls` into the demo's counters and the status line.
    fn handle(d: *Demo) !void {
        while (d.controls.poll()) |e| {
            if (e.node == d.link_button) switch (e.kind) {
                .clicked => d.link_clicks += 1,
                .canceled => d.link_canceled += 1,
                else => {},
            };
            if (e.node != d.use) continue;
            switch (e.kind) {
                .pressed => d.pressed += 1,
                .clicked => d.clicks += 1,
                .canceled => d.canceled += 1,
                else => {},
            }
        }
        try d.refreshText();
    }

    /// The middle of a link's own rect.
    fn linkPoint(d: *Demo, l: LinkRef) ![2]f32 {
        const r = (try d.screen.linkRect(d.find(l.path), l.link)).?;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }

    fn act(d: *Demo, a: Action) !void {
        switch (a) {
            .hover => |p| try d.controls.hover(p[0], p[1]),
            .leave => try d.controls.hoverLeave(),
            .down => |p| try d.controls.pointerDownAs(.touch, 1, p[0], p[1]),
            .up => |p| try d.controls.pointerUp(1, p[0], p[1]),
            .hover_link => |l| {
                const p = try d.linkPoint(l);
                try d.controls.hover(p[0], p[1]);
            },
            .down_link => |l| {
                const p = try d.linkPoint(l);
                try d.controls.pointerDownAs(.touch, 1, p[0], p[1]);
            },
            .up_link => |l| {
                const p = try d.linkPoint(l);
                try d.controls.pointerUp(1, p[0], p[1]);
            },
        }
    }

    /// One fixed step: the scripted input due now, controls time, then the events.
    fn tick(d: *Demo, scripted: bool) !void {
        if (scripted) while (d.next_step < script.len and d.time >= script[d.next_step].at) {
            const s = script[d.next_step];
            try d.act(s.action);
            if (s.note.len != 0) try d.put(d.status, "{s}", .{s.note});
            d.next_step += 1;
        };
        try d.controls.step(dt);
        d.time += dt;
        try d.handle();
    }

    fn shown(d: *Demo, depth: usize) bool {
        return d.screen.runtime.readNode(d.cards[depth]).?.p.visible;
    }

    fn cardRect(d: *Demo, depth: usize) !ui.draw.Rect {
        return (try d.screen.read(d.cards[depth])).rect;
    }

    fn rowRect(d: *Demo, depth: usize, path: []const u8) !ui.draw.Rect {
        return (try d.screen.read(d.screen.runtime.findFrom(d.cards[depth], path).?)).rect;
    }

    fn cardTitle(d: *Demo, depth: usize) []const u8 {
        const title = d.screen.runtime.findFrom(d.cards[depth], "Title").?;
        return d.screen.runtime.readNode(title).?.p.text.?.str.literal;
    }
};

/// The drawer's texture table: every texture is the white square, tinted by the document.
const Gfx = struct {
    a: std.mem.Allocator,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 0,

    fn init(a: std.mem.Allocator, demo: *Demo) !Gfx {
        const textures = try a.alloc(?gpu.Texture, demo.screen.runtime.textureTableLen());
        @memset(textures, null);
        return .{ .a = a, .textures = textures };
    }

    fn deinit(g: *Gfx, drawer: *gpu.Drawer) void {
        for (g.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        g.a.free(g.textures);
    }

    /// Loads texture `id` when it is not resident; true when it did, which invalidates cached geometry.
    fn ensureTexture(g: *Gfx, drawer: *gpu.Drawer, id: ui.draw.TextureId) !bool {
        if (id >= g.textures.len) return error.BadTextureId;
        if (g.textures[id] != null) return false;
        g.textures[id] = try drawer.loadImage(white_png, .{});
        g.revision +%= 1;
        return true;
    }

    fn frame(g: *Gfx, drawer: *gpu.Drawer, demo: *Demo) !gpu.Frame {
        const display = try demo.screen.collectPaint(true);
        if (display.changed) g.revision +%= 1;
        var patched = display.patched;
        // `draw.Command` is read through a pointer, never copied by value.
        for (display.list.commands) |*cmd| {
            const id = switch (cmd.*) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (try g.ensureTexture(drawer, id)) patched = null;
        }
        for (display.list.mask_table) |entry| {
            if (try g.ensureTexture(drawer, entry.texture orelse continue)) patched = null;
        }
        g.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = g.textures,
            .canvas_scale = display.canvas_scale,
            .revision = g.revision,
            .patched = patched,
        } };
        return .{ .layers = &g.layer, .text = .capture(demo.engine.apiEngine()), .clear = bg };
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(io, dir);
    }
}

fn runShot(init: std.process.Init, path: []const u8) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, @intFromFloat(canvas[0]), @intFromFloat(canvas[1]));
    defer target.deinit();
    const demo = try Demo.create(init.gpa, init.gpa, init.io);
    defer demo.destroy();
    var gfx = try Gfx.init(init.gpa, demo);
    defer gfx.deinit(&drawer);
    // A moment where the three-card chain is open.
    while (demo.time + dt / 2 < shot_at) try demo.tick(true);
    const display = try gfx.frame(&drawer, demo);
    const stats = try drawer.render(target, display);
    try drawer.wait();
    try ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("tooltip-demo: t={d:.2}s, {d} cards, {d} commands, {d} draws on {s}, wrote {s}\n", .{ demo.time, demo.controls.tooltipDepth(), display.layers[0].ui.commands.len, stats.draws, device.name(), path });
}

fn runVideo(init: std.process.Init, path: []const u8, seconds: f32) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, @intFromFloat(canvas[0]), @intFromFloat(canvas[1]));
    defer target.deinit();
    const demo = try Demo.create(init.gpa, init.gpa, init.io);
    defer demo.destroy();
    var gfx = try Gfx.init(init.gpa, demo);
    defer gfx.deinit(&drawer);
    const arena = init.arena.allocator();
    try ensureParent(init.io, path);
    const argv = [_][]const u8{
        "ffmpeg",     "-hide_banner", "-loglevel",                                        "warning", "-nostdin",    "-y",
        "-f",         "rawvideo",     "-pixel_format",                                    "rgba",    "-video_size", "480x800",
        "-framerate", "60",           "-i",                                               "pipe:0",  "-c:v",        "libx264",
        "-preset",    "veryfast",     "-crf",                                             "18",      "-pix_fmt",    "yuv420p",
        "-movflags",  "+faststart",   try std.fmt.allocPrint(arena, "file:{s}", .{path}),
    };
    var encoder = try std.process.spawn(init.io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .inherit });
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(rgba);
    const frames: usize = @intFromFloat(seconds * fps);
    for (0..frames) |_| {
        const display = try gfx.frame(&drawer, demo);
        _ = try drawer.render(target, display);
        try drawer.wait();
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
        try demo.tick(true);
    }
    encoder.stdin.?.close(init.io);
    encoder.stdin = null;
    const term = try encoder.wait(init.io);
    if (term != .exited or term.exited != 0) return error.EncoderFailed;
    const size = (try std.Io.Dir.cwd().statFile(init.io, path, .{})).size;
    std.debug.print("tooltip-demo: wrote {s} ({d} bytes), {d} frames\n", .{ path, size, frames });
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

fn overlaps(a: ui.draw.Rect, b: ui.draw.Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

const Check = struct {
    demo: *Demo,
    passed: usize = 0,
    failed: usize = 0,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("tooltip-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn until(c: *Check, seconds: f64) !void {
        while (c.demo.time + dt / 2 < seconds) try c.demo.tick(true);
    }

    fn depth(c: *Check, at: f64, want: u8) !void {
        try c.until(at);
        const d = c.demo;
        c.expect(d.controls.tooltipDepth() == want, "t={d:.2}: {d} cards open, wanted {d}", .{ at, d.controls.tooltipDepth(), want });
        // The nodes follow the session.
        for (0..3) |i| c.expect(d.shown(i) == (i < want), "t={d:.2}: card {d} shown {}", .{ at, i, d.shown(i) });
    }

    fn inside(c: *Check, at: f64, i: usize) !ui.draw.Rect {
        const r = try c.demo.cardRect(i);
        c.expect(r.x >= 4 - 0.01 and r.y >= 4 - 0.01 and r.x + r.w <= canvas[0] - 4 + 0.01 and r.y + r.h <= canvas[1] - 4 + 0.01, "t={d:.2}: card {d} at {d},{d} is outside the canvas", .{ at, i, r.x, r.y });
        return r;
    }

    fn title(c: *Check, at: f64, i: usize, want: []const u8) void {
        c.expect(std.mem.eql(u8, c.demo.cardTitle(i), want), "t={d:.2}: card {d} shows {s}, wanted {s}", .{ at, i, c.demo.cardTitle(i), want });
    }

    /// Card 0 stays shown on every tick up to `seconds` (a swap in place never hides it).
    fn staysShown(c: *Check, seconds: f64) !void {
        while (c.demo.time + dt / 2 < seconds) {
            try c.demo.tick(true);
            c.expect(c.demo.shown(0), "t={d:.2}: card 0 hidden while swapping", .{c.demo.time});
        }
    }

    fn run(c: *Check) !void {
        const d = c.demo;
        // Mouse: dwell, travel to the card, drill twice (the third goes below the second), grace on the way back.
        try c.depth(0.8, 0);
        try c.depth(1.3, 1);
        c.title(1.3, 0, "Sword");
        var r = try c.inside(1.3, 0);
        c.expect(r.x == 4 and r.y == 160, "Sword card at {d},{d}", .{ r.x, r.y });
        try c.depth(1.65, 1); // across the gap: it stays
        try c.depth(2.2, 2);
        c.title(2.2, 1, "Iron Ore");
        r = try c.inside(2.2, 1);
        c.expect(r.x == 230 and r.y == 198, "Iron Ore card at {d},{d}, beside its parent card", .{ r.x, r.y });
        try c.depth(3.1, 3);
        c.title(3.1, 2, "Mine");
        r = try c.inside(3.1, 2);
        // The third card is clear of both earlier cards and of the row it hangs from (Iron Ore's row 1).
        const row = try d.rowRect(1, "Row1");
        for (0..2) |k| {
            const above = try d.cardRect(k);
            c.expect(!overlaps(r, above), "the Mine card {d},{d} covers card {d} at {d},{d}", .{ r.x, r.y, k, above.x, above.y });
        }
        c.expect(!overlaps(r, row), "the Mine card covers its source row at {d},{d}", .{ row.x, row.y });
        try c.depth(3.9, 2); // back on the second card: the third goes after the grace period
        try c.depth(4.5, 0);
        // Mouse: another chip swaps in place.
        try c.depth(5.3, 1);
        c.title(5.3, 0, "Shield");
        r = try c.inside(5.3, 0);
        c.expect(r.x == 256 and r.y == 160, "Shield card pushed in from the right edge: {d},{d}", .{ r.x, r.y });
        try c.depth(5.9, 1);
        c.title(5.9, 0, "Sword");
        try c.depth(6.7, 0);
        // Touch: tap opens, a tap on another source swaps, a tap on a row drills (the card flips left), a tap elsewhere closes.
        try c.depth(7.05, 1);
        c.title(7.05, 0, "Sword");
        try c.depth(7.95, 1);
        c.title(7.95, 0, "Shield");
        try c.depth(8.8, 2);
        c.title(8.8, 1, "Leather");
        r = try c.inside(8.8, 1);
        c.expect(r.x == 30, "Leather card mirrored left of its parent card: x {d}", .{r.x});
        try c.depth(9.7, 0);
        // Long-press on Use: the card opens at 0.5 s, the release is not a click.
        try c.depth(10.4, 0);
        c.expect(d.pressed == 1 and d.canceled == 0, "press {d}, canceled {d} before the long-press", .{ d.pressed, d.canceled });
        try c.depth(10.7, 1);
        c.title(10.7, 0, "Potion");
        c.expect(d.canceled == 1 and d.clicks == 0, "long-press: canceled {d}, clicks {d}", .{ d.canceled, d.clicks });
        try c.depth(11.3, 1);
        c.expect(d.clicks == 0, "the release after a long-press clicked", .{});
        try c.depth(12.0, 0);
        // A quick tap on Use still clicks and opens nothing.
        try c.depth(12.6, 0);
        c.expect(d.clicks == 1, "{d} clicks after a tap", .{d.clicks});
        // Edges: the preferred side has no room, the card flips once and stays inside.
        try c.depth(13.4, 1);
        r = try c.inside(13.4, 0);
        c.expect(r.y == 632, "bottom chip: card above at y {d}", .{r.y});
        try c.depth(14.2, 0);
        try c.depth(14.9, 1);
        r = try c.inside(14.9, 0);
        c.expect(r.y == 56, "top chip: card below at y {d}", .{r.y});
        try c.depth(15.6, 0);
        // Device switch: the mouse moving closes the touch card; its own dwell opens another.
        try c.depth(16.2, 1);
        try c.depth(16.7, 0);
        try c.depth(17.4, 1);
        c.expect(d.controls.gt.s.cards[0].opened_by == .mouse, "reopened by the mouse", .{});
        // Links in text: each is its own source, anchored on its own rect; the next one swaps in place without flicker.
        try c.depth(18.4, 0);
        try c.depth(19.4, 1);
        c.title(19.4, 0, "Sword");
        const sword_link = (try d.screen.linkRect(d.find("Words"), 1)).?;
        r = try c.inside(19.4, 0);
        c.expect(@abs(r.y - (sword_link.y + sword_link.h + 6)) < 0.01, "Sword card at y {d}, its link ends at {d}", .{ r.y, sword_link.y + sword_link.h });
        try c.staysShown(20.4);
        try c.depth(20.4, 1);
        c.title(20.4, 0, "Shield");
        try c.depth(21.4, 0);
        // A long-press on a link inside a button opens its card and the click is cancelled; a quick tap clicks.
        try c.depth(21.9, 0);
        c.expect(d.link_canceled == 0, "link long-press canceled early", .{});
        try c.depth(22.3, 1);
        c.title(22.3, 0, "Potion");
        c.expect(d.link_canceled == 1 and d.link_clicks == 0, "link in a button: canceled {d}, clicks {d}", .{ d.link_canceled, d.link_clicks });
        try c.depth(22.9, 1);
        c.expect(d.link_clicks == 0, "the release after the link long-press clicked", .{});
        try c.depth(23.8, 0);
        try c.depth(24.7, 0);
        c.expect(d.link_clicks == 1, "{d} link button clicks after a tap", .{d.link_clicks});
        c.expect(d.controls.dropped == 0, "{d} controls events dropped", .{d.controls.dropped});
        _ = try d.screen.collectPaint(true);
    }
};

fn runCheck(init: std.process.Init) !void {
    // The controls get a counting allocator: input, step, poll and the tooltip card fills must not allocate in the
    // controls once set up. The screen, text engine and paint collection (glyph atlas, shaping caches, paint lists) use a
    // second counter that is only reported: they are not part of the tooltip claim.
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    var shared = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(shared.allocator(), counter.allocator(), init.io);
    defer demo.destroy();
    const calls = counter.alloc_index;
    const resizes = counter.resize_index;
    const shared_calls = shared.alloc_index;
    var check: Check = .{ .demo = demo };
    try check.run();
    const alloc_calls = counter.alloc_index - calls;
    const shared_allocs = shared.alloc_index - shared_calls;
    check.expect(alloc_calls == 0 and counter.resize_index == resizes, "the controls made {d} allocations", .{alloc_calls});
    std.debug.print("tooltip-demo check: {d} checks passed, {d} failed, controls allocation {d} calls (screen, text and paint, not asserted: {d})\n", .{ check.passed, check.failed, alloc_calls, shared_allocs });
    if (check.failed != 0) return error.CheckFailed;
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit tooltip", .width = 480, .height = 800, .hover_and_wheel = true };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    demo: *Demo,
    gfx: Gfx,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.demo = try Demo.create(a, a, window_io);
        errdefer w.demo.destroy();
        w.gfx = try Gfx.init(a, w.demo);
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        const d = w.demo;
        w.view(ctx);
        const c = &d.controls;
        switch (e) {
            .back => ctx.stop = true,
            // The device of the press: a finger switches the controls to touch (no hover), a mouse back to mouse.
            .pointer_down => |p| try c.pointerDownAs(if (ctx.pointer_device == .touch) .touch else .mouse, 1, p.x, p.y),
            .pointer_move => |s| try c.pointerMove(1, s.position.x, s.position.y),
            .pointer_up => |s| try c.pointerUp(1, s.position.x, s.position.y),
            .pointer_cancel => try c.pointerCancel(1),
            // Only a mouse hovers: with `auto_device` this switches the controls to the mouse.
            .hover => |p| try c.hover(p.x, p.y),
            .hover_leave => try c.hoverLeave(),
            .sdl => |raw| switch (raw.type) {
                sdl.SDL_EVENT_KEY_DOWN => if (!raw.key.repeat) {
                    const mapped: ?kit.Key = switch (raw.key.key) {
                        sdl.SDLK_TAB => .tab,
                        sdl.SDLK_SPACE => .space,
                        sdl.SDLK_RETURN => .enter,
                        sdl.SDLK_ESCAPE => .escape,
                        else => null,
                    };
                    if (mapped) |k| _ = try c.key(k, .{ .shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0 });
                },
                sdl.SDL_EVENT_KEY_UP => switch (raw.key.key) {
                    sdl.SDLK_SPACE => _ = try c.keyUp(.space),
                    sdl.SDLK_RETURN => _ = try c.keyUp(.enter),
                    else => {},
                },
                else => {},
            },
            else => {},
        }
        try d.handle();
    }

    pub fn tick(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.view(ctx);
        try w.demo.tick(false);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.view(ctx);
        const display = try w.gfx.frame(&w.drawer, w.demo);
        _ = w.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.gfx.deinit(&w.drawer);
        w.demo.destroy();
        w.drawer.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (opts.check) return runCheck(init) catch |err| {
        std.debug.print("tooltip-demo check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, path);
    if (opts.video) |path| return runVideo(init, path, opts.seconds);
    window_io = init.io;
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
