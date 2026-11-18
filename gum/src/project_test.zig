//! Whole-project check, enabled with `zig build test-core -Dgum-project=/path/to/Project.gumx`: bakes the project
//! (roots `Kit/`, `Gallery/`, `Forge`, `Shop`), reads the bytes back, and
//! lays out and emits every screen. Fails on any unsupported variable, NaN, infinity or negative size.

const std = @import("std");
const Io = std.Io;
const opts = @import("gk_gum_options");
const data = @import("data.zig");
const project = @import("project.zig");
const bake = @import("bake.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const hit = @import("hit.zig");
const controls = @import("controls/ui.zig");

fn checkNode(n: *const tree.Node, path: []const u8) !void {
    const vals = [_]f32{ n.x, n.y, n.w, n.h };
    for (vals) |v| if (!std.math.isFinite(v)) {
        std.debug.print("non-finite layout at {s}/{s}: x={d} y={d} w={d} h={d}\n", .{ path, n.name, n.x, n.y, n.w, n.h });
        return error.NonFiniteLayout;
    };
    if (n.w < 0 or n.h < 0) {
        std.debug.print("negative size at {s}/{s}: w={d} h={d}\n", .{ path, n.name, n.w, n.h });
        return error.NegativeSize;
    }
    for (n.children.items) |c| try checkNode(c, n.name);
}

/// Bakes the project at `-Dgum-project` into `arena` and reads it back; null when the option is unset.
fn loadProject(arena: std.mem.Allocator) !?data.Data {
    const gumx = opts.gum_project orelse return null;
    const io = std.testing.io;

    const dir_path = std.fs.path.dirname(gumx) orelse ".";
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    var ds: bake.DirSource = .{ .dir = dir, .io = io };
    var diag: project.Diag = .{ .arena = arena };
    const roots = [_][]const u8{ "Kit/", "Gallery/", "Forge", "Shop" };
    const bytes = bake.bakeToBytes(std.testing.allocator, arena, ds.source(), &diag, std.fs.path.basename(gumx), &roots) catch |e| {
        for (diag.msgs.items) |m| std.debug.print("{s}\n", .{m});
        return e;
    };
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), diag.msgs.items.len);
    return try data.read(arena, bytes);
}

test "bake the project, then lay out and emit every screen" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = (try loadProject(arena)) orelse return error.SkipZigTest;
    var screens: usize = 0;
    var components: usize = 0;
    for (d.elements) |el| {
        if (el.kind != .screen and el.kind != .component) continue;
        if (el.kind == .screen) screens += 1 else components += 1;
        const t = tree.Tree.init(std.testing.allocator, &d, el.name) catch |e| {
            std.debug.print("cannot instantiate '{s}': {s}\n", .{ el.name, @errorName(e) });
            return e;
        };
        defer t.deinit();
        layout.layout(t, d.canvas_w, d.canvas_h) catch |e| {
            std.debug.print("layout of '{s}' failed: {s}\n", .{ el.name, @errorName(e) });
            return e;
        };
        try checkNode(t.root, el.name);
        var out = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer out.deinit();
        const list = try emit.emit(t, out.allocator());
        for (list.commands) |c| switch (c) {
            .quad => |q| {
                try std.testing.expect(q.texture < list.textures.len);
                try std.testing.expect(std.math.isFinite(q.dst.x) and std.math.isFinite(q.dst.y) and q.dst.w >= 0 and q.dst.h >= 0);
            },
            .nine_slice => |q| try std.testing.expect(q.texture < list.textures.len and q.dst.w >= 0 and q.dst.h >= 0),
            else => {},
        };
    }
    try std.testing.expect(screens >= 2);
    std.debug.print("project test: {d} screens, {d} components, {d} textures, {d} fonts\n", .{ screens, components, d.textures.len, d.fonts.len });
}

/// Everything state-dependent in a tree (colours, geometry, texture, text) as one hash.
fn fingerprint(n: *const tree.Node, h: *std.hash.Wyhash) void {
    const p = n.p;
    h.update(std.mem.asBytes(&[_]f32{ n.x, n.y, n.w, n.h }));
    h.update(&[_]u8{ p.r, p.g, p.b, p.a, @intFromBool(p.visible) });
    h.update(p.source);
    h.update(p.text);
    h.update(std.mem.asBytes(&[_]i32{ p.tex_l, p.tex_t, p.tex_w, p.tex_h }));
    for (n.children.items) |c| fingerprint(c, h);
}

fn print(t: *tree.Tree) u64 {
    var h = std.hash.Wyhash.init(0);
    fingerprint(t.root, &h);
    return h.final();
}

fn center(n: *const tree.Node) struct { x: f32, y: f32 } {
    const r = hit.absRect(n);
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

test "controls on the real Kit button: states, click, disabled" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const d = (try loadProject(arena_state.allocator())) orelse return error.SkipZigTest;
    const t = try tree.Tree.init(std.testing.allocator, &d, "Kit/KitButton");
    defer t.deinit();
    const u = try controls.Ui.init(std.testing.allocator, t, .{ .device = .mouse });
    defer u.deinit();
    try std.testing.expectEqual(@as(usize, 1), u.controls.items.len);
    const c = center(t.root);

    const enabled = print(t);
    try u.pointerMove(0, c.x, c.y);
    const highlighted = print(t);
    try std.testing.expectEqual(enabled, highlighted); // the Kit draws no hover state: Highlighted equals Enabled
    try u.pointerDown(0, c.x, c.y);
    const pushed = print(t);
    try std.testing.expect(pushed != enabled and pushed != highlighted);
    try std.testing.expectEqual(controls.EventKind.pressed, u.poll().?.kind);
    try u.pointerUp(0, c.x, c.y);
    const ev = u.poll().?;
    try std.testing.expectEqual(controls.EventKind.clicked, ev.kind);
    try std.testing.expectEqual(t.root, ev.node);
    try std.testing.expectEqual(highlighted, print(t)); // mouse still over it
    try u.pointerMove(0, -50, -50);
    try std.testing.expectEqual(enabled, print(t));

    try u.setEnabled(t.root, false);
    const disabled = print(t);
    try std.testing.expect(disabled != enabled);
    try u.pointerDown(0, c.x, c.y);
    try u.pointerUp(0, c.x, c.y);
    try std.testing.expect(u.poll() == null);
    try u.setEnabled(t.root, true);
    try std.testing.expectEqual(enabled, print(t));
}

test "controls on the real Kit tab bar: clicking a tab selects it and restyles the bar" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const d = (try loadProject(arena_state.allocator())) orelse return error.SkipZigTest;
    const t = try tree.Tree.init(std.testing.allocator, &d, "Kit/TabBar");
    defer t.deinit();
    const u = try controls.Ui.init(std.testing.allocator, t, .{});
    defer u.deinit();
    const before = print(t);
    const tab3 = t.find("Tab3").?;
    const c = center(tab3);
    try u.pointerDown(0, c.x, c.y);
    try u.pointerUp(0, c.x, c.y);
    try std.testing.expectEqual(controls.EventKind.pressed, u.poll().?.kind);
    var ev = u.poll().?;
    try std.testing.expectEqual(controls.EventKind.clicked, ev.kind);
    try std.testing.expectEqual(tab3, ev.node);
    ev = u.poll().?;
    try std.testing.expectEqual(controls.EventKind.selected, ev.kind);
    try std.testing.expectEqual(@as(u32, 2), ev.index);
    try std.testing.expectEqual(t.root, ev.node);
    try std.testing.expect(print(t) != before); // Tab3 is now the gold one
    const tab3_selected = print(t);
    const c1 = center(t.find("Tab1").?);
    try u.pointerDown(0, c1.x, c1.y);
    try u.pointerUp(0, c1.x, c1.y);
    u.clearEvents();
    try std.testing.expect(print(t) != tab3_selected);
    try std.testing.expectEqual(@as(?u32, 0), u.selectedTab(t.root));
}
