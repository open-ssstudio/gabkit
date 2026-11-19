const std = @import("std");
const host = @import("gk_host");
const Rng = @import("gk_rng").Rng;
const ui = host.ui;
const text = host.text;
const rich = ui.host.rich;

pub const width = 1080;
pub const height = 2160;
pub const canvas = [2]f32{ width, height };
pub const fps = 60;
pub const phase_seconds = 5;
pub const phase_frames = phase_seconds * fps;
pub const seed = 0x4741424b4954;

pub const Phase = enum {
    fill,
    colour,
    rich_text,
    rainbow,

    pub fn name(phase: Phase) [:0]const u8 {
        return switch (phase) {
            .fill => "Fill",
            .colour => "Random colour",
            .rich_text => "Random rich text",
            .rainbow => "Rainbow",
        };
    }
};

pub const Preset = enum {
    standard,
    dense,

    fn spec(preset: Preset) struct { rows: usize, columns: usize, size: f32 } {
        return switch (preset) {
            .standard => .{ .rows = 54, .columns = 57, .size = 30 },
            .dense => .{ .rows = 108, .columns = max_columns, .size = 16 },
        };
    }
};

const max_columns = 110;
const ink = "#9BCDE4";
const words = [_][]const u8{
    "amber", "bloom", "cedar", "delta", "ember", "fable", "grove", "honey",
    "ivory", "jewel", "khaki", "lunar", "maple", "north", "ocean", "pearl",
    "quill", "river", "solar", "tiger", "ultra", "vivid", "waltz", "yacht",
};
const plain = "The quick brown fox jumps over a lazy dog. Pack my box with five dozen liquor jugs. ";

pub const Fonts = struct {
    files: [4]text.FontFile = undefined,
    count: usize = 0,

    pub fn detect(io: std.Io, custom: ?[]const u8) !Fonts {
        var fonts: Fonts = .{};
        if (custom) |path| {
            try std.Io.Dir.cwd().access(io, path, .{});
            fonts.files[0] = .{ .path = path };
            fonts.count = 1;
            return fonts;
        }
        for ([_][4][]const u8{
            family("/usr/share/fonts/liberation-mono-fonts/LiberationMono-"),
            family("/usr/share/fonts/truetype/liberation2/LiberationMono-"),
            family("/usr/share/fonts/truetype/liberation/LiberationMono-"),
            family("/usr/share/fonts/adwaita-mono-fonts/AdwaitaMono-"),
            .{
                "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Oblique.ttf",
                "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-BoldOblique.ttf",
            },
        }) |paths| {
            std.Io.Dir.cwd().access(io, paths[0], .{}) catch continue;
            for (paths) |path| {
                std.Io.Dir.cwd().access(io, path, .{}) catch continue;
                fonts.files[fonts.count] = .{ .path = path };
                fonts.count += 1;
            }
            break;
        }
        return fonts;
    }

    fn family(comptime prefix: []const u8) [4][]const u8 {
        return .{ prefix ++ "Regular.ttf", prefix ++ "Bold.ttf", prefix ++ "Italic.ttf", prefix ++ "BoldItalic.ttf" };
    }

    pub fn chain(fonts: *const Fonts) []const text.FontFile {
        return if (fonts.count == 0) text.bundled_fonts else fonts.files[0..fonts.count];
    }
};

const document: ui.uib.Document = .{
    .name = "Stress",
    .kind = .screen,
    .canvas = canvas,
    .base = null,
    .root = 0,
    .exposes = &.{},
    .states = &.{},
    .behaviors = &.{},
};

pub fn makeScreen(a: std.mem.Allocator, engine: ui.text_api.Engine, nodes: []const ui.uib.Node) !ui.Screen {
    const project: ui.Project = .{
        .arena = .init(a),
        .model = .{ .documents = &.{document}, .nodes = nodes, .textures = &.{} },
        .content_hash = 0,
    };
    return project.create(a, document.name, .{ .pixels = canvas, .engine = engine });
}

pub fn root(count: usize) ui.uib.Node {
    return .{ .end = @intCast(count), .component = null, .local = .{ .name = "Root" } };
}

pub fn label(index: usize, name: []const u8, style: []const u8, line: []const u8, tint: []const u8, x: f32, y: f32, pitch: f32) ui.uib.Node {
    return .{
        .end = @intCast(index + 1),
        .component = null,
        .local = .{
            .name = name,
            .offset = .{ x, y },
            .size = .{ .w = .{ .px = width - x }, .h = .{ .px = pitch } },
            .text = .{ .style = style, .str = .{ .literal = line }, .tint = tint, .wrap = .none },
        },
    };
}

pub const Scene = struct {
    memory: std.heap.ArenaAllocator,
    screen: ui.Screen,
    nodes: []const ui.uib.Node,
    buffers: rich.Buffers,
    rng: Rng = .init(seed),
    preset: Preset,
    share: u8,

    pub fn init(a: std.mem.Allocator, ui_a: std.mem.Allocator, engine: *text.Engine, api: ui.text_api.Engine, fonts: *const Fonts, preset: Preset, mode: ui.text_api.GlyphMode, share: u8) !Scene {
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const temp = arena.allocator();
        const spec = preset.spec();
        _ = try engine.addStyle(.{
            .name = "stress",
            .fonts = fonts.chain(),
            .size = spec.size,
            .mode = mode,
            .features = &.{ "-liga", "-clig", "-kern" },
        });

        const nodes = try temp.alloc(ui.uib.Node, spec.rows + 1);
        nodes[0] = root(nodes.len);
        const pitch = @as(f32, height) / @as(f32, @floatFromInt(spec.rows));
        for (nodes[1..], 0..) |*node, row| {
            const line = try temp.alloc(u8, spec.columns);
            for (line, 0..) |*ch, col| ch.* = plain[(col + row * 11) % plain.len];
            node.* = label(row + 1, try std.fmt.allocPrint(temp, "Row{d}", .{row}), "stress", line, ink, 12, pitch * @as(f32, @floatFromInt(row)), pitch);
        }
        const buffers = try (rich.Capacity{
            .text = max_columns,
            .runs = max_columns,
            .styles = max_columns,
            .depth = 1,
            .objects = 0,
            .links = 0,
            .slots = 0,
        }).alloc(temp);
        return .{ .memory = arena, .screen = try makeScreen(ui_a, api, nodes), .nodes = nodes, .buffers = buffers, .preset = preset, .share = share };
    }

    pub fn deinit(scene: *Scene) void {
        scene.screen.deinit();
        scene.memory.deinit();
    }

    pub fn reset(scene: *Scene, phase: Phase) !void {
        scene.rng = .init(seed);
        const tint = if (phase == .rich_text or phase == .rainbow) "#FFFFFF" else ink;
        for (scene.nodes[1..], 1..) |node, index| {
            const handle = scene.nodeAt(index);
            try handle.set(.text, node.local.text.?.str);
            try handle.set(.tint, tint);
        }
    }

    pub fn update(scene: *Scene, phase: Phase, frame: usize) !void {
        switch (phase) {
            .fill => {},
            .colour => for (1..scene.nodes.len) |index| {
                var tint = [1]u8{'#'} ++ std.fmt.bytesToHex(scene.randomTint()[0..3].*, .upper);
                const handle = scene.nodeAt(index);
                if (std.mem.eql(u8, &tint, scene.screen.runtime.readNode(handle.id).?.p.text.?.tint))
                    tint[6] = if (tint[6] == 'F') 'E' else 'F';
                try handle.set(.tint, &tint);
            },
            .rich_text => {
                var remaining = scene.richRows();
                for (1..scene.nodes.len) |index| {
                    if (remaining == 0) break;
                    if (scene.rng.below(@intCast(scene.nodes.len - index)) >= remaining) continue;
                    try scene.setRandomRich(index);
                    remaining -= 1;
                }
            },
            .rainbow => {
                const period = 28;
                const speed: f32 = 0.18;
                const offset = @as(f32, @floatFromInt(frame)) * (speed / fps);
                for (scene.nodes[1..], 1..) |node, index| {
                    var builder: rich.Builder = .init(scene.buffers);
                    for (node.local.text.?.str.literal, 0..) |_, col| {
                        const diagonal: f32 = @floatFromInt(col + index - 1);
                        try builder.pushColor(hue(diagonal / period - offset));
                        try builder.text(node.local.text.?.str.literal[col..][0..1]);
                        try builder.pop();
                    }
                    try scene.nodeAt(index).setRich(builder.result());
                }
            },
        }
    }

    pub fn richRows(scene: *const Scene) usize {
        return ((scene.nodes.len - 1) * scene.share + 50) / 100;
    }

    fn setRandomRich(scene: *Scene, index: usize) !void {
        const columns = scene.preset.spec().columns;
        const sizes = [_]f32{ 0.75, 0.875, 1, 1.0625 };
        var builder: rich.Builder = .init(scene.buffers);
        var col: usize = 0;
        while (col < columns) {
            if (col != 0) {
                try builder.text(" ");
                col += 1;
            }
            const word = words[scene.rng.below(words.len)];
            const style: ui.text_api.RichStyle = .{
                .tint = scene.randomTint(),
                .size = sizes[scene.rng.below(sizes.len)],
                .bold = scene.rng.below(2) != 0,
                .italic = scene.rng.below(2) != 0,
            };
            // This flattened push/pop is equivalent to nesting colour, size and emphasis tags.
            try builder.push(style);
            const len = @min(word.len, columns - col);
            try builder.text(word[0..len]);
            try builder.pop();
            col += len;
        }
        try scene.nodeAt(index).setRich(builder.result());
    }

    fn nodeAt(scene: *Scene, index: usize) ui.NodeHandle {
        return scene.screen.node(scene.screen.runtime.publicId(@intCast(index)));
    }

    fn randomTint(scene: *Scene) ui.text_api.Tint {
        return .{
            @intCast(80 + scene.rng.below(176)),
            @intCast(80 + scene.rng.below(176)),
            @intCast(80 + scene.rng.below(176)),
            255,
        };
    }
};

fn hue(value: f32) ui.text_api.Tint {
    const h = (value - @floor(value)) * 6;
    const high: u8 = 255;
    const low: u8 = 78;
    const step: u8 = @intFromFloat((h - @floor(h)) * (high - low));
    return switch (@as(u8, @intFromFloat(h)) % 6) {
        0 => .{ high, low + step, low, 255 },
        1 => .{ high - step, high, low, 255 },
        2 => .{ low, high, low + step, 255 },
        3 => .{ low, high - step, high, 255 },
        4 => .{ low + step, low, high, 255 },
        else => .{ high, low, high - step, 255 },
    };
}
