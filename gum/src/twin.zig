//! Incremental-update check: two trees of one element receive the same random writes. `inc` is updated the way a
//! host does (setters, `layout.ensure`, `emit.Cache`: partial layouts and patched lists); `ref` is touched, laid out
//! and emitted in full after every step. Their geometry, command ranges and draw lists (texture ids resolved to
//! paths) must be bit-identical. Used by the core tests on fixtures and by `gum-bench --verify` on baked screens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("data.zig");
const draw = @import("draw.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const Node = tree.Node;
const Tree = tree.Tree;

pub const Stats = struct { steps: u32 = 0, patched: u64 = 0, rebuilt: u64 = 0 };

pub const Twin = struct {
    gpa: Allocator,
    inc: *Tree,
    ref: *Tree,
    cache: emit.Cache,
    ref_arena: std.heap.ArenaAllocator,
    inc_nodes: std.ArrayList(*Node) = .empty,
    ref_nodes: std.ArrayList(*Node) = .empty,
    w: f32,
    h: f32,

    pub fn init(gpa: Allocator, d: *const data.Data, element: []const u8, w: f32, h: f32) !Twin {
        const inc = try Tree.init(gpa, d, element);
        errdefer inc.deinit();
        const ref = try Tree.init(gpa, d, element);
        errdefer ref.deinit();
        var tw: Twin = .{ .gpa = gpa, .inc = inc, .ref = ref, .cache = .init(gpa), .ref_arena = .init(gpa), .w = w, .h = h };
        errdefer tw.deinit();
        try collect(gpa, &tw.inc_nodes, inc.root);
        try collect(gpa, &tw.ref_nodes, ref.root);
        std.debug.assert(tw.inc_nodes.items.len == tw.ref_nodes.items.len);
        return tw;
    }

    pub fn deinit(tw: *Twin) void {
        tw.cache.deinit();
        tw.ref_arena.deinit();
        tw.inc_nodes.deinit(tw.gpa);
        tw.ref_nodes.deinit(tw.gpa);
        tw.inc.deinit();
        tw.ref.deinit();
    }

    fn collect(gpa: Allocator, out: *std.ArrayList(*Node), n: *Node) !void {
        try out.append(gpa, n);
        for (n.children.items) |c| try collect(gpa, out, c);
    }

    /// Applies one write to both trees. Errors a write may legitimately return (a missing font, a texture the bake
    /// lacks) apply to both alike and are ignored.
    fn set(tw: *Twin, i: usize, name: []const u8, v: data.Value) !void {
        const ra = tw.inc.set(tw.inc_nodes.items[i], name, v);
        const rb = tw.ref.set(tw.ref_nodes.items[i], name, v);
        if (std.meta.isError(ra) != std.meta.isError(rb)) return error.TwinDiverged;
        ra catch |e| if (e == error.OutOfMemory) return e;
    }

    const texts = [_][]const u8{ "", "7", "42", "1,234", "12,345", "99,999", "HELLO", "A B C", "WRAP ME INTO SEVERAL LINES PLEASE", "LONGER TEXT VALUE\nWITH A NEWLINE" };

    const units = [_]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 10 };

    /// One random step: one to three writes, sometimes a zoom, text scale or canvas change, then the comparison.
    pub fn step(tw: *Twin, r: std.Random, stats: *Stats) !void {
        const writes = r.intRangeAtMost(u8, 1, 3);
        for (0..writes) |_| {
            const i = r.uintLessThan(usize, tw.inc_nodes.items.len);
            const n = tw.inc_nodes.items[i];
            const roll = r.uintLessThan(u8, 100);
            const d: f32 = @floatFromInt(r.intRangeAtMost(i32, -10, 10));
            if (n.kind == .text and roll < 40) {
                try tw.set(i, "Text", .{ .str = texts[r.uintLessThan(usize, texts.len)] });
            } else if (roll < 48) {
                try tw.set(i, "Red", .{ .int = @as(i32, r.uintLessThan(u8, 255)) + 1 });
            } else if (roll < 53) {
                try tw.set(i, "Alpha", .{ .int = if (r.boolean()) 255 else @as(i32, r.uintLessThan(u8, 255)) });
            } else if (roll < 60) {
                try tw.set(i, "X", .{ .float = n.p.x + d * 0.5 });
            } else if (roll < 66) {
                try tw.set(i, "Y", .{ .float = n.p.y + d * 0.5 });
            } else if (roll < 72) {
                try tw.set(i, "Width", .{ .float = @max(0, n.p.w + d) });
            } else if (roll < 77) {
                try tw.set(i, "Height", .{ .float = @max(0, n.p.h + d) });
            } else if (roll < 80) {
                if (i != 0) try tw.set(i, "Visible", .{ .boolean = !n.p.visible });
            } else if (roll < 83) {
                try tw.set(i, "WidthUnits", .{ .int = units[r.uintLessThan(usize, units.len)] });
            } else if (roll < 86) {
                try tw.set(i, "HeightUnits", .{ .int = units[r.uintLessThan(usize, units.len)] });
            } else if (roll < 88) {
                try tw.set(i, "ChildrenLayout", .{ .int = @as(i32, r.uintLessThan(u8, 3)) });
            } else if (roll < 89) {
                try tw.set(i, "StackSpacing", .{ .float = @max(0, n.p.spacing + d * 0.5) });
            } else if (roll < 90) {
                try tw.set(i, "ClipsChildren", .{ .boolean = r.boolean() });
            } else if (roll < 91) {
                try tw.set(i, "IgnoredByParentSize", .{ .boolean = r.boolean() });
            } else if (roll < 92) {
                try tw.set(i, "XOrigin", .{ .int = @as(i32, r.uintLessThan(u8, 3)) });
            } else if (roll < 93) {
                const e = r.boolean();
                try tw.inc.setEnabled(n, e);
                try tw.ref.setEnabled(tw.ref_nodes.items[i], e);
            } else if (roll < 95) {
                const z: f32 = if (r.boolean()) 1 else 8.0 / 3.0;
                tw.inc.setZoom(z);
                tw.ref.setZoom(z);
            } else if (roll < 96) {
                const k: f32 = if (r.boolean()) 1 else 8.0 / 3.0;
                tw.inc.setTextScale(k);
                tw.ref.setTextScale(k);
            } else if (roll < 98) {
                tw.w += if (r.boolean()) 2 else -2;
            } else if (roll < 99) {
                tw.h += if (r.boolean()) 2 else -2;
            } else {
                // Another emitter draws the tree between frames: the cache must not patch over it.
                if (try layout.ensure(tw.inc, tw.w, tw.h)) try tw.layoutRef();
                _ = tw.ref_arena.reset(.retain_capacity);
                _ = try emit.emit(tw.inc, tw.ref_arena.allocator());
            }
        }
        if (r.uintLessThan(u8, 4) == 0) {
            const i = r.uintLessThan(usize, tw.inc_nodes.items.len);
            const sx = 0.5 + r.float(f32);
            const transform: tree.PaintTransform = if (r.boolean()) .{} else .{
                .sx = sx,
                .sy = if (r.boolean()) sx else 0.5 + r.float(f32),
                .dx = r.float(f32) * 10 - 5,
                .dy = r.float(f32) * 10 - 5,
                .px = r.float(f32),
                .py = r.float(f32),
            };
            try tw.inc.setPaintTransform(tw.inc_nodes.items[i], transform);
            try tw.ref.setPaintTransform(tw.ref_nodes.items[i], transform);
        }
        try tw.check(stats);
    }

    fn layoutRef(tw: *Twin) !void {
        tw.ref.touch();
        try layout.layout(tw.ref, tw.w, tw.h);
    }

    /// Brings `inc` up to date incrementally and `ref` in full, and requires identical results.
    pub fn check(tw: *Twin, stats: *Stats) !void {
        const changed = try layout.ensure(tw.inc, tw.w, tw.h);
        const before_patches = tw.cache.patches;
        const before_rebuilds = tw.cache.rebuilds;
        const fa = try tw.cache.get(tw.inc);
        stats.patched += tw.cache.patches - before_patches;
        stats.rebuilt += tw.cache.rebuilds - before_rebuilds;
        // A full layout per change, the behaviour incremental updates must reproduce. Not per step: some trees never
        // settle (a parent-relative child of a children-sized parent grows every pass), so an extra pass would differ.
        if (changed or tw.ref.layout_key == null) try tw.layoutRef();
        _ = tw.ref_arena.reset(.retain_capacity);
        const lb = try emit.emit(tw.ref, tw.ref_arena.allocator());
        for (tw.inc_nodes.items, tw.ref_nodes.items) |x, y| {
            if (!sameRect(x, y)) {
                std.log.err("geometry of {s}: inc {d} {d} {d} {d}, ref {d} {d} {d} {d}", .{ x.name, x.x, x.y, x.w, x.h, y.x, y.y, y.w, y.h });
                return error.GeometryMismatch;
            }
            if (x.cmd_begin != y.cmd_begin or x.cmd_end != y.cmd_end or x.cmd_self_end != y.cmd_self_end) {
                std.log.err("ranges of {s}: inc [{d} {d} {d}), ref [{d} {d} {d})", .{ x.name, x.cmd_begin, x.cmd_self_end, x.cmd_end, y.cmd_begin, y.cmd_self_end, y.cmd_end });
                return error.RangeMismatch;
            }
        }
        if (fa.list.commands.len != lb.commands.len) {
            std.log.err("command count: inc {d}, ref {d}", .{ fa.list.commands.len, lb.commands.len });
            return error.CommandMismatch;
        }
        for (fa.list.commands, lb.commands, 0..) |ca, cb, k| {
            if (!sameCommand(fa.list, ca, lb, cb)) {
                std.log.err("command {d} differs: inc {any}, ref {any}", .{ k, ca, cb });
                return error.CommandMismatch;
            }
        }
        stats.steps += 1;
    }
};

fn bits(v: f32) u32 {
    return @bitCast(v);
}

fn sameRect(x: *const Node, y: *const Node) bool {
    return bits(x.x) == bits(y.x) and bits(x.y) == bits(y.y) and bits(x.w) == bits(y.w) and bits(x.h) == bits(y.h);
}

fn sameRectD(a: draw.Rect, b: draw.Rect) bool {
    return bits(a.x) == bits(b.x) and bits(a.y) == bits(b.y) and bits(a.w) == bits(b.w) and bits(a.h) == bits(b.h);
}

fn sameCommand(la: draw.CommandList, a: draw.Command, lb: draw.CommandList, b: draw.Command) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .quad => |q| blk: {
            const r = b.quad;
            break :blk std.mem.eql(u8, la.textures[q.texture], lb.textures[r.texture]) and sameRectD(q.src, r.src) and
                sameRectD(q.dst, r.dst) and std.meta.eql(q.tint, r.tint) and bits(q.glyph_scale) == bits(r.glyph_scale);
        },
        .nine_slice => |q| blk: {
            const r = b.nine_slice;
            break :blk std.mem.eql(u8, la.textures[q.texture], lb.textures[r.texture]) and sameRectD(q.src, r.src) and
                sameRectD(q.dst, r.dst) and std.meta.eql(q.tint, r.tint) and bits(q.border) == bits(r.border) and
                bits(q.dst_border) == bits(r.dst_border);
        },
        .scissor_push => |q| sameRectD(q, b.scissor_push),
        .scissor_pop => true,
    };
}

test "twin: incremental layout and patched lists equal a full rebuild under random writes" {
    var fx = layout.Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const F = layout.Fixture;
    const vf = struct {
        fn f(v: f32) data.Value {
            return .{ .float = v };
        }
    }.f;
    const vi = struct {
        fn f(v: i32) data.Value {
            return .{ .int = v };
        }
    }.f;
    const vs = struct {
        fn f(v: []const u8) data.Value {
            return .{ .str = v };
        }
    }.f;
    try fx.build(&.{
        // A column sized by its children: a text sized by its text, a ratio row, a clipping panel.
        .{ .name = "Col", .vars = &.{ .{ "ChildrenLayout", vi(1) }, .{ "StackSpacing", vf(3) }, .{ "WidthUnits", vi(4) }, .{ "Width", vf(4) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) }, .{ "X", vf(10.5) }, .{ "Y", vf(7.25) } } },
        .{ .name = "Title", .parent = "Col", .base = F.text, .vars = &.{ .{ "WidthUnits", vi(4) }, .{ "Width", vf(0) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) }, .{ "Text", vs("TITLE") } } },
        .{ .name = "Row", .parent = "Col", .vars = &.{ .{ "ChildrenLayout", vi(2) }, .{ "StackSpacing", vf(2) }, .{ "Width", vf(200) }, .{ "Height", vf(30) } } },
        .{ .name = "Fixed", .parent = "Row", .base = F.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "WidthUnits", vi(0) }, .{ "Width", vf(40) }, .{ "HeightUnits", vi(0) }, .{ "Height", vf(30) } } },
        .{ .name = "R1", .parent = "Row", .base = F.nine_slice, .vars = &.{ .{ "SourceFile", vs("Kit/n.png") }, .{ "WidthUnits", vi(7) }, .{ "Width", vf(1) }, .{ "Height", vf(30) } } },
        .{ .name = "R2", .parent = "Row", .base = F.text, .vars = &.{ .{ "WidthUnits", vi(7) }, .{ "Width", vf(2) }, .{ "Height", vf(30) }, .{ "Text", vs("RATIO TEXT") } } },
        .{ .name = "Panel", .parent = "Col", .vars = &.{ .{ "ClipsChildren", .{ .boolean = true } }, .{ "Width", vf(120) }, .{ "Height", vf(40) } } },
        .{ .name = "Body", .parent = "Panel", .base = F.text, .vars = &.{ .{ "Width", vf(110) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) }, .{ "Text", vs("BODY TEXT THAT WRAPS") } } },
        .{ .name = "Badge", .parent = "Panel", .base = F.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "XUnits", vi(4) }, .{ "XOrigin", vi(2) } } },
        // A fixed panel elsewhere: changes inside it stay inside it.
        .{ .name = "Side", .vars = &.{ .{ "X", vf(300) }, .{ "Width", vf(100) }, .{ "Height", vf(100) } } },
        .{ .name = "Count", .parent = "Side", .base = F.text, .vars = &.{.{ "Text", vs("1,234") }} },
        .{ .name = "Icon", .parent = "Side", .base = F.sprite, .vars = &.{ .{ "SourceFile", vs("Kit/t.png") }, .{ "Y", vf(60) } } },
    });
    var tw = try Twin.init(std.testing.allocator, &fx.d, "S", 540, 960);
    defer tw.deinit();
    var stats: Stats = .{};
    try tw.check(&stats);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    for (0..4000) |_| try tw.step(prng.random(), &stats);
    // Both paths ran: some steps patched the list in place, others rebuilt it.
    try std.testing.expect(stats.patched > 100);
    try std.testing.expect(stats.rebuilt > 100);
}
