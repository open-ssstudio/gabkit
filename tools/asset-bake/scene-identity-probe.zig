//! Links the in-process scene baker paths so their implementation participates in the editor's cache identity.
const std = @import("std");
const bake = @import("root.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.ExpectedRootMeshAndCache;

    var dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer dir.close(init.io);
    const textures = try bake.project.sceneTexturePaths(arena, init.io, dir, args[2]);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var received: usize = 0;
    const outcome = try bake.run(init.gpa, init.io, .{
        .source = args[1],
        .out = "",
        .cache = args[3],
        .embed_mesh_images = true,
        .scene_mesh = .{ .path = args[2], .texture_paths = textures, .context = &received, .receive = receive },
    }, &sink.writer, &sink.writer);
    if (outcome.status != .ok or received == 0) return error.ProbeBakeFailed;
}

fn receive(context: *anyopaque, _: []const u8, bytes: []const u8) !void {
    const received: *usize = @ptrCast(@alignCast(context));
    received.* += bytes.len;
}
