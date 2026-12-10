//! What UI materials cost per frame (docs/ui-stack.md, "Materials"; roadmap P2): 512 sprite nodes of one screen, painted,
//! turned into draw materials (`gpu.UiMaterials`) and batched by a headless drawer, for 600 frames. Cases: no material, one
//! shared preset, the preset with 64 nodes that have values of their own, and the preset with every node's value written each
//! frame in eight phase groups (a clip on every node); then the same 512 nodes as nine-slices and as two-glyph texts, each
//! plain and with the shared preset (M6: a material on every cell and glyph). Prints user-space instructions per frame for the paint (writes included),
//! the fill and the drawer's prepare
//! (Linux `perf_event_open`), the draws and material switches of a frame, and the allocations after warm-up.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;
const uib = ui.uib;
const linux = std.os.linux;
const PERF = linux.PERF;

const count = 512;
const columns = 32;
const frames = 600;
const warm = 10;
const canvas: [2]f32 = .{ columns * 20, count / columns * 20 };

const Case = enum {
    plain,
    shared,
    overrides,
    animated,
    nine_plain,
    nine,
    text_plain,
    text,

    fn plainCase(case: Case) bool {
        return case == .plain or case == .nine_plain or case == .text_plain;
    }
};

const Counter = struct {
    fd: i32 = -1,

    fn open() Counter {
        var attr: linux.perf_event_attr = .{ .type = .HARDWARE, .config = @backingInt(PERF.COUNT.HW.INSTRUCTIONS) };
        attr.flags = .{ .disabled = true, .exclude_kernel = true, .exclude_hv = true };
        const rc = linux.perf_event_open(&attr, 0, -1, -1, PERF.FLAG.FD_CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return .{};
        const fd: i32 = @intCast(rc);
        _ = linux.ioctl(fd, PERF.EVENT_IOC.RESET, 0);
        _ = linux.ioctl(fd, PERF.EVENT_IOC.ENABLE, 0);
        return .{ .fd = fd };
    }

    fn read(c: Counter) u64 {
        if (c.fd < 0) return 0;
        var v: u64 = 0;
        _ = linux.read(c.fd, @ptrCast(&v), 8);
        return v;
    }
};

fn glowBlock(core: f32, color: [4]f32) [16]u32 {
    var block: [16]f32 = ui.material_layout.builtin("glow").?.block;
    block[0] = 1;
    block[1] = core;
    block[2] = 3;
    block[4..8].* = color;
    return @bitCast(block);
}

fn buildModel(a: std.mem.Allocator, case: Case) !uib.Model {
    const nodes = try a.alloc(uib.Node, count + 1);
    nodes[0] = .{ .end = count + 1, .component = null, .local = .{ .name = "Root", .size = .{ .w = .{ .px = canvas[0] }, .h = .{ .px = canvas[1] } } } };
    var blocks: std.ArrayList([16]u32) = .empty;
    for (nodes[1..], 0..) |*n, i| {
        const x: f32 = @floatFromInt(i % columns * 20);
        const y: f32 = @floatFromInt(i / columns * 20);
        n.* = .{ .end = @intCast(i + 2), .component = null, .local = .{
            .name = try std.fmt.allocPrint(a, "S{d}", .{i}),
            .offset = .{ x + 2, y + 2 },
            .size = .{ .w = .{ .px = 16 }, .h = .{ .px = 16 } },
        } };
        switch (case) {
            .nine_plain, .nine => n.local.nine = .{ .tex = "star.png", .border = 4 },
            .text_plain, .text => n.local.text = .{ .style = "ui", .str = .{ .literal = "Go" }, .wrap = .none },
            else => n.local.sprite = .{ .tex = "star.png" },
        }
        if (case.plainCase()) continue;
        n.material = 0;
        if (case == .overrides and i % 8 == 0) {
            n.material_block = @intCast(blocks.items.len);
            const shade: f32 = @as(f32, @floatFromInt(i)) / count;
            try blocks.append(a, glowBlock(2, .{ shade, 1 - shade, 1, 1 }));
        }
    }
    const materials = try a.alloc(uib.Material, 1);
    materials[0] = .{ .name = "halo", .shader = "glow", .layout_hash = ui.material_layout.hash(ui.material_layout.builtin("glow").?.layout), .size = 32, .pad = 0, .texture = uib.no_index, .node_size = uib.no_index, .time = uib.no_index, .block = glowBlock(2, .{ 1, 1, 1, 1 }) };
    const documents = try a.alloc(uib.Document, 1);
    documents[0] = .{ .name = "Bench", .kind = .screen, .canvas = canvas, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
    const textures = try a.alloc(uib.Texture, 1);
    textures[0] = .{ .path = "star.png", .width = 64, .height = 64 };
    return .{ .documents = documents, .nodes = nodes, .textures = textures, .materials = if (case.plainCase()) &.{} else materials, .material_blocks = blocks.items };
}

const Result = struct { paint: u64 = 0, fill: u64 = 0, prepare: u64 = 0, draws: usize = 0, switches: usize = 0, allocations: usize = 0 };

fn run(backing: std.mem.Allocator, io: std.Io, case: Case, counter: Counter) !Result {
    var arena: std.heap.ArenaAllocator = .init(backing);
    defer arena.deinit();
    // Counts allocations (it never fails): a warm frame must make none.
    var counting: std.testing.FailingAllocator = .init(backing, .{});
    const a = counting.allocator();
    const model = try buildModel(arena.allocator(), case);
    var drawer = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 4 * count });
    defer drawer.deinit();
    try drawer.enableMaterials();
    const project: ui.Project = .{ .arena = .init(backing), .model = model, .content_hash = 0 };
    const engine = try backing.create(host.text.Engine);
    defer backing.destroy(engine);
    engine.* = try host.text.Engine.init(backing, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
    defer engine.deinit();
    _ = try engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 12, .mode = .sdf });
    var screen = try project.create(a, "Bench", .{ .pixels = canvas, .engine = engine.apiEngine() });
    defer screen.deinit();
    var materials = try gpu.UiMaterials.init(a, &drawer.inner.materials, model.materials);
    defer materials.deinit(a);
    const textures = [_]?gpu.Texture{drawer.texture(64, 64)};
    const ids = try arena.allocator().alloc(ui.tree.Id, count);
    for (ids, 0..) |*id, i| id.* = screen.runtime.find(model.nodes[i + 1].local.name).?;
    var result: Result = .{};
    var allocations_warm: usize = 0;
    for (0..warm + frames) |frame| {
        if (frame == warm) allocations_warm = counting.allocations + counting.resize_index;
        const measured = frame >= warm;
        const t0 = counter.read();
        // Eight phase groups: a frame may hold at most 255 distinct materials (`max_frame_materials`), so every node
        // with a value of its own fails the frame with `error.TooManyMaterials`.
        if (case == .animated) for (ids, 0..) |id, i| {
            const phase: f32 = @floatFromInt(frame + i % 8);
            try screen.runtime.setMaterialParam(id, 4, 1.5 + @sin(phase * 0.1));
        };
        const painted = try screen.collectPaint(true);
        const t1 = counter.read();
        const table = try materials.fill(a, painted.list, &textures, 0);
        const t2 = counter.read();
        const stats = try drawer.prepare(@intFromFloat(canvas[0]), @intFromFloat(canvas[1]), .{ .layers = &.{.{ .ui = .{
            .commands = painted.list.commands,
            .paint_table = painted.list.paint_table,
            .materials = table,
            .textures = &textures,
        } }}, .text = .capture(engine.apiEngine()) });
        const t3 = counter.read();
        if (!measured) continue;
        result.paint += t1 - t0;
        result.fill += t2 - t1;
        result.prepare += t3 - t2;
        result.draws = stats.draws;
        result.switches = stats.material_switches;
    }
    result.allocations = counting.allocations + counting.resize_index - allocations_warm;
    return result;
}

pub fn main(init: std.process.Init) !void {
    const counter = Counter.open();
    if (counter.fd < 0) std.debug.print("(no instruction counter: perf_event_open denied, instruction columns read 0)\n", .{});
    std.debug.print("material-bench: {d} sprites, {d} frames; user instructions per frame\n", .{ count, frames });
    std.debug.print("{s:<10} {s:>10} {s:>10} {s:>10} {s:>6} {s:>9} {s:>7}\n", .{ "case", "paint", "fill", "prepare", "draws", "switches", "allocs" });
    for (std.enums.values(Case)) |case| {
        const r = try run(init.gpa, init.io, case, counter);
        std.debug.print("{s:<10} {d:>10} {d:>10} {d:>10} {d:>6} {d:>9} {d:>7}\n", .{ @tagName(case), r.paint / frames, r.fill / frames, r.prepare / frames, r.draws, r.switches, r.allocations });
    }
}
