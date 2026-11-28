//! Agent commands use the same edit and viewport paths as window input.
const std = @import("std");
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const model = @import("model.zig");
const giz = @import("gizmo.zig");
const picking = @import("picking.zig");
const props = @import("gk_ui_controls").props;
const a = std.heap.c_allocator;

fn parse(comptime T: type, arena: std.mem.Allocator, args: []const u8) !T {
    const input = try arena.dupeSentinel(u8, args, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{ .gpa = a, .arena = arena, .source = input, .diagnostics = &diagnostics }) catch |err| {
        if (err == error.ParseZon) std.debug.print("{f}\n", .{diagnostics.fmt("scene-edit command")});
        return err;
    };
}

const Transform = struct {
    position: ?[3]f32 = null,
    rotation: ?[3]f32 = null,
    scale: ?[3]f32 = null,

    fn apply(t: Transform, initial: g3.Trs) g3.Trs {
        return .{
            .translation = if (t.position) |p| picking.vec(p) else initial.translation,
            .rotation = if (t.rotation) |r| picking.quat(props.rotationFromDegrees(r)) else initial.rotation,
            .scale = if (t.scale) |s| picking.vec(s) else initial.scale,
        };
    }
};
const Place = struct { path: []const u8, position: [3]f32 = .{ 0, 0, 0 } };

pub fn register(comptime Window: type, w: *Window, ctx: *host.app.Context) !void {
    const C = struct {
        fn window(ud: ?*anyopaque) *Window {
            return @ptrCast(@alignCast(ud.?));
        }
        fn select(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            try editor.select(if (args.len == 0) null else editor.model.find(args) orelse return error.NoSuchObject);
        }
        fn preview(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            try editor.preview(try editor.assetIndex(args));
        }
        fn openRoot(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const index = try std.fmt.parseInt(usize, args, 10);
            if (index >= editor.catalog.roots.len) return error.NoSuchRoot;
            const started = std.Io.Clock.awake.now(editor.catalog.io);
            var count: usize = 0;
            defer editor.showDiagnostics();
            for (editor.catalog.files.items, 0..) |file, i| {
                if (file.root != index) continue;
                _ = editor.catalog.ensureFile(i) catch |err| switch (err) {
                    error.AssetBakeFailed => continue,
                    else => return err,
                };
                count += 1;
            }
            const elapsed = started.durationTo(std.Io.Clock.awake.now(editor.catalog.io));
            std.debug.print("scene-edit: checked {d} models in {d} ms\n", .{ count, elapsed.toMilliseconds() });
        }
        fn place(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const p = try parse(Place, arena.allocator(), args);
            try editor.place(try editor.assetIndex(p.path), picking.vec(p.position));
        }
        fn transform(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            try editor.finishInteraction();
            const obj = editor.selected() orelse return error.NoSelection;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const t = try parse(Transform, arena.allocator(), args);
            try editor.model.setTransform(obj.id, t.apply(obj.transform), t.rotation orelse obj.rotation_hint);
            try editor.inspector();
        }
        fn undo(ud: ?*anyopaque, _: []const u8) !void {
            if (!try window(ud).undo(false)) return error.NothingToUndo;
        }
        fn redo(ud: ?*anyopaque, _: []const u8) !void {
            if (!try window(ud).undo(true)) return error.NothingToRedo;
        }
        fn frame(ud: ?*anyopaque, _: []const u8) !void {
            const editor = window(ud);
            editor.stage.frameSelected(&editor.model);
        }
        fn play(ud: ?*anyopaque, args: []const u8) !void {
            try window(ud).play(if (args.len == 0) null else args, true);
        }
        fn pause(ud: ?*anyopaque, _: []const u8) !void {
            try window(ud).play(null, false);
        }
        /// Both the live handles query and scripted pointer targets use these projected positions.
        fn handlePoint(editor: *Window, g: giz.Gizmo, handle: giz.Handle) ?g3.camera.Projected {
            const p = g.target(editor.stage.camera(), editor.stage.viewport, handle) orelse return null;
            return if (editor.viewportHit(.{ p.x, p.y })) p else null;
        }

        fn pointerTarget(ud: ?*anyopaque, path: []const u8, press: bool) ?host.input.Vec2 {
            const rest = std.mem.cutPrefix(u8, path, "handles/") orelse return null;
            var parts = std.mem.splitScalar(u8, rest, '/');
            const handle = std.meta.stringToEnum(giz.Handle, parts.next().?) orelse return null;
            const editor = window(ud);
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const g = (editor.stage.gizmo(arena.allocator(), &editor.model) catch return null) orelse return null;
            const p = handlePoint(editor, g, handle) orelse return null;
            const delta = parts.next() orelse return .{ .x = p.x, .y = p.y };
            if (press or parts.next() != null) return null;
            const amount = std.fmt.parseFloat(f32, delta) catch return null;
            if (!std.math.isFinite(amount)) return null;
            const camera = editor.stage.camera();
            const ray = editor.stage.ray(.{ p.x, p.y }) orelse return null;
            const d = giz.Drag.begin(g, editor.stage.tool, handle, camera, ray, .{}, .identity, .identity, .identity) orelse return null;
            const radians = amount * std.math.pi / 180;
            const end = switch (d.tool) {
                .rotate => if (d.screen_tangent)
                    d.anchor.add(d.tangent.scale(d.size * radians))
                else
                    d.center.add(g3.Quat.fromAxisAngle(d.axis, radians).rotate(d.anchor.sub(d.center))),
                .move => d.anchor.add(d.axis.scale(amount)),
                .scale => d.anchor.add(d.axis.scale(amount * d.size)),
            };
            const projected = camera.project(end, editor.stage.viewport) orelse return null;
            return .{ .x = projected.x, .y = projected.y };
        }

        fn expectSelection(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const expected = editor.model.find(args) orelse return error.NoSuchObject;
            if (expected != editor.model.selection) return error.SelectionMismatch;
        }

        fn expectTransform(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const obj = editor.selected() orelse return error.NoSelection;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const spec = try parse(Transform, arena.allocator(), args);
            const expected = spec.apply(obj.transform);
            if (obj.transform.translation.sub(expected.translation).length() > 0.001 or
                obj.transform.scale.sub(expected.scale).length() > 0.001 or
                @abs(obj.transform.rotation.dot(expected.rotation)) < 1 - 1e-5)
            {
                std.debug.print("scene-edit {s} has transform {any}; expected {any}\n", .{ obj.name, obj.transform, expected });
                return error.TransformMismatch;
            }
        }
        fn expectRotationFields(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const panels = &editor.panels;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const degrees = try parse([3]f32, arena.allocator(), args);
            const row = panels.controls.propRowNode(panels.grid, @TypeOf(panels.*).rotation) orelse return error.NoRotationRow;
            const paths = [_][]const u8{ "Num1/Value", "Num2/Value", "Num3/Value" };
            for (degrees, paths) |expected, path| {
                const node = panels.screen.runtime.findFrom(row, path) orelse return error.NoRotationField;
                const text = host.agent.Agent.textOfId(.{ .screen = &panels.screen, .id = node }) orelse return error.NoRotationText;
                var buf: [24]u8 = undefined;
                const want = try std.fmt.bufPrint(&buf, "{d:.1}", .{expected});
                if (!std.mem.eql(u8, text, want)) {
                    std.debug.print("scene-edit {s} displays {s}, expected {s}\n", .{ path, text, want });
                    return error.RotationDisplayMismatch;
                }
            }
        }
        fn expectCount(ud: ?*anyopaque, args: []const u8) !void {
            var count: usize = 0;
            for (window(ud).model.objects.items) |slot| {
                if (slot != null) count += 1;
            }
            if (count != try std.fmt.parseInt(usize, args, 10)) return error.ObjectCountMismatch;
        }
        fn expectPlaying(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const p = editor.stage.pose(editor.model.selection) orelse return error.NoAnimation;
            if (!p.playing or p.time <= 0 or !std.mem.eql(u8, p.items[p.clip], args)) return error.ClipNotPlaying;
        }
        fn scene(ud: ?*anyopaque, writer: *std.Io.Writer) !void {
            const editor = window(ud);
            var json: std.json.Stringify = .{ .writer = writer };
            try json.beginObject();
            try json.objectField("mode");
            try json.write(@tagName(editor.model.mode));
            try json.objectField("objects");
            try json.beginArray();
            for (editor.model.objects.items) |slot| {
                if (slot) |obj| try json.write(obj);
            }
            try json.endArray();
            try json.endObject();
        }
        fn selection(ud: ?*anyopaque, writer: *std.Io.Writer) !void {
            try std.json.Stringify.value(window(ud).selected(), .{}, writer);
        }
        fn handles(ud: ?*anyopaque, writer: *std.Io.Writer) !void {
            const editor = window(ud);
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            var json: std.json.Stringify = .{ .writer = writer };
            try json.beginObject();
            if (try editor.stage.gizmo(arena.allocator(), &editor.model)) |g| {
                for (std.enums.values(giz.Handle)) |h| {
                    if (handlePoint(editor, g, h)) |p| {
                        try json.objectField(@tagName(h));
                        try json.write(p);
                    }
                }
            }
            try json.endObject();
        }
    };
    const commands = .{
        .{ "select_path", C.select },                          .{ "preview_asset", C.preview },            .{ "open_root", C.openRoot },
        .{ "place_asset", C.place },                           .{ "set_transform", C.transform },          .{ "undo", C.undo },
        .{ "redo", C.redo },                                   .{ "frame", C.frame },                      .{ "play_clip", C.play },
        .{ "pause_clip", C.pause },                            .{ "expect_selection", C.expectSelection }, .{ "expect_transform", C.expectTransform },
        .{ "expect_rotation_fields", C.expectRotationFields }, .{ "expect_count", C.expectCount },         .{ "expect_playing", C.expectPlaying },
    };
    inline for (commands) |binding| try ctx.agent.register(binding[0], w, binding[1]);
    try ctx.agent.registerQuery("scene", w, C.scene);
    try ctx.agent.registerQuery("selection", w, C.selection);
    try ctx.agent.registerQuery("handles", w, C.handles);
    ctx.agent.pointer_targets = .{ .userdata = w, .resolve = C.pointerTarget };
}
