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
const Drag = struct { handle: giz.Handle, amount: f32, second: f32 = 0 };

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
            try editor.catalog.ensureRoot(index);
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
            try editor.model.setTransform(obj.id, t.apply(obj.transform));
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
        fn drag(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const spec = try parse(Drag, arena.allocator(), args);
            if (!std.math.isFinite(spec.amount + spec.second)) return error.InvalidDrag;
            const g = (try editor.stage.gizmo(arena.allocator(), &editor.model)) orelse return error.NoGizmo;
            const camera = editor.stage.camera();
            const vp = editor.stage.viewport;
            const p = g.target(camera, vp, spec.handle) orelse return error.HandleHidden;
            if (!editor.viewportHit(.{ p.x, p.y })) return error.HandleOutsideViewport;
            try editor.down(.{ p.x, p.y }, false);
            errdefer editor.cancel() catch {};
            const d = (editor.viewport_drag orelse return error.HandleNotCaptured).data;
            if (d.handle != spec.handle) return error.WrongHandle;
            const end = switch (d.tool) {
                .rotate => d.center.add(g3.Quat.fromAxisAngle(d.axis, spec.amount * std.math.pi / 180.0).rotate(d.anchor.sub(d.center))),
                .move, .scale => blk: {
                    const delta = d.axis.scale(if (d.tool == .scale) spec.amount * d.size else spec.amount);
                    break :blk d.anchor.add(delta).add((d.second orelse g3.Vec3.zero).scale(spec.second));
                },
            };
            for (1..9) |i| {
                const intermediate = if (d.tool == .rotate)
                    d.center.add(g3.Quat.fromAxisAngle(d.axis, spec.amount * std.math.pi / 180.0 * @as(f32, @floatFromInt(i)) / 8).rotate(d.anchor.sub(d.center)))
                else
                    d.anchor.lerp(end, @as(f32, @floatFromInt(i)) / 8);
                const q = camera.project(intermediate, vp) orelse return error.DragBehindCamera;
                try editor.move(.{ q.x, q.y });
            }
            const q = camera.project(end, vp) orelse return error.DragBehindCamera;
            try editor.up(.{ q.x, q.y });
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
                const camera = editor.stage.camera();
                for (std.enums.values(giz.Handle)) |h| {
                    if (g.target(camera, editor.stage.viewport, h)) |p| {
                        try json.objectField(@tagName(h));
                        try json.write(p);
                    }
                }
            }
            try json.endObject();
        }
    };
    const commands = .{
        .{ "select_path", C.select },       .{ "preview_asset", C.preview },        .{ "open_root", C.openRoot },
        .{ "place_asset", C.place },        .{ "set_transform", C.transform },      .{ "undo", C.undo },
        .{ "redo", C.redo },                .{ "frame", C.frame },                  .{ "play_clip", C.play },
        .{ "pause_clip", C.pause },         .{ "drag_handle", C.drag },             .{ "expect_transform", C.expectTransform },
        .{ "expect_count", C.expectCount }, .{ "expect_playing", C.expectPlaying },
    };
    inline for (commands) |binding| try ctx.agent.register(binding[0], w, binding[1]);
    try ctx.agent.registerQuery("scene", w, C.scene);
    try ctx.agent.registerQuery("selection", w, C.selection);
    try ctx.agent.registerQuery("handles", w, C.handles);
}
