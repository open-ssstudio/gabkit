test {
    _ = @import("model.zig");
    _ = @import("navigation.zig");
    _ = @import("gizmo.zig");
    _ = @import("picking.zig");
    _ = @import("overlay.zig");
    _ = @import("agent.zig");
    _ = @import("command-error.zig");
    _ = @import("document.zig");
}

test "a failed mesh is isolated, cached, and retried after its source changes or Reload" {
    var fixture = try ImportFixture.init();
    defer fixture.deinit();
    const c = &fixture.catalog;
    try fixture.write("bad.glb", "invalid");
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(0));
    try std.testing.expectEqual(@as(usize, 1), c.diagnostics.items.len);
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[0], "not a valid glTF") != null);
    _ = try c.ensureFile(1);
    _ = try c.ensureFile(3);
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(0));
    try std.testing.expectEqualStrings("bad.glb: last bake failed; edit it or click Reload", c.diagnostics.items[1]);
    c.reload();
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(0));
    try std.testing.expectEqual(@as(usize, 3), c.diagnostics.items.len);
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[2], "not a valid glTF") != null);
    try fixture.write("bad.glb", @embedFile("bare.glb"));
    _ = try c.ensureFile(0);
}

test "changed model source and import settings are rebaked" {
    var fixture = try ImportFixture.init();
    defer fixture.deinit();
    const c = &fixture.catalog;
    const original = try c.ensureFile(1);
    try std.testing.expectEqual(original, try c.ensureFile(1));
    var model_bytes = @embedFile("bare.glb").*;
    const json_len = std.mem.readInt(u32, model_bytes[12..16], .little);
    const second_vertex_x = 28 + json_len + 3 * @sizeOf(f32);
    std.mem.writeInt(u32, model_bytes[second_vertex_x..][0..4], @bitCast(@as(f32, 0.5)), .little);
    const original_digest = std.hash.Wyhash.hash(0, original.packs.items[0].bytes);
    try fixture.write("first.glb", &model_bytes);
    const changed_source = try c.ensureFile(1);
    try std.testing.expect(original_digest != std.hash.Wyhash.hash(0, changed_source.packs.items[0].bytes));

    try fixture.write("first.glb.import.zon", ".{ .pack = \"changed\" }");
    const changed_settings = try c.ensureFile(1);
    try std.testing.expectEqualStrings("changed.gkpack", changed_settings.packs.items[0].name);
}

test "failed texture bakes retry on texture, sidecar, and folder settings edits" {
    var fixture = try ImportFixture.init();
    defer fixture.deinit();
    const c = &fixture.catalog;
    const index = 2;
    try std.testing.expectEqualStrings("models/textured.gltf", c.files.items[index].relative);

    try fixture.write("textures/hero.png", "corrupt PNG");
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(index));
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[0], "textures/hero.png") != null);
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(index));
    try std.testing.expectEqualStrings("models/textured.gltf: last bake failed; edit it or click Reload", c.diagnostics.items[1]);
    try fixture.write("textures/hero.png", @embedFile("hero.png"));
    _ = try c.ensureFile(index);

    const sidecar = "textures/hero.png.import.zon";
    try fixture.write(sidecar, "invalid");
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(index));
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[2], sidecar) != null);
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[2], "expected a texture asset, found mesh") == null);
    try fixture.write(sidecar, ".{}");
    _ = try c.ensureFile(index);

    const defaults = "textures/folder.import.zon";
    try fixture.write(defaults, "invalid");
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(index));
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[3], defaults) != null);
    try fixture.write(defaults, ".{}");
    _ = try c.ensureFile(index);
}

test "a missing or non-directory texture parent is reported with the referenced path" {
    var fixture = try ImportFixture.init();
    defer fixture.deinit();
    const c = &fixture.catalog;
    const io = std.testing.io;
    const index = 2;
    try fixture.tmp.dir.deleteDir(io, "root/textures");
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(index));
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[0], "textures/hero.png") != null);
    try fixture.write("textures", "a file");
    c.reload();
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(index));
    try std.testing.expect(std.mem.find(u8, c.diagnostics.items[1], "textures/hero.png") != null);
}

test "committed scene-edit shaders match the recorded SHA-256 digests" {
    const manifest = @embedFile("shaders/SHA256SUMS");
    inline for (.{ "line.vert", "line.frag" }) |source| {
        inline for (.{ "", ".spv", ".msl" }) |suffix| {
            const file = source ++ suffix;
            var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
            while (lines.next()) |line| {
                if (line.len < 66 or !std.mem.eql(u8, line[66..], file)) continue;
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(@embedFile("shaders/" ++ file), &digest, .{});
                const hex = std.fmt.bytesToHex(digest, .lower);
                errdefer std.debug.print("scene-edit shader digest mismatch for {s}\n", .{file});
                try std.testing.expectEqualStrings(line[0..64], &hex);
                break;
            } else {
                std.debug.print("missing scene-edit shader digest for {s}\n", .{file});
                return error.MissingShaderDigest;
            }
        }
    }
}

const std = @import("std");
const Catalog = @import("importer.zig").Catalog;
const ImportFixture = struct {
    tmp: std.testing.TmpDir,
    catalog: Catalog,

    fn init() !ImportFixture {
        const io = std.testing.io;
        const a = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "root/models");
        try tmp.dir.createDirPath(io, "root/textures");
        try tmp.dir.writeFile(io, .{ .sub_path = "root/models/textured.gltf", .data = @embedFile("shared_image.gltf") });
        for ([_][]const u8{ "root/bad.glb", "root/first.glb", "root/second.glb" }) |path|
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = @embedFile("bare.glb") });
        const path = try tmp.dir.realPathFileAlloc(io, "root", a);
        defer a.free(path);
        const cache = try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, "cache" });
        defer a.free(cache);
        return .{ .tmp = tmp, .catalog = try Catalog.init(a, io, &.{path}, cache) };
    }

    fn deinit(f: *ImportFixture) void {
        f.catalog.deinit(null);
        f.tmp.cleanup();
    }

    fn write(f: *ImportFixture, name: []const u8, bytes: []const u8) !void {
        var dir = try f.tmp.dir.openDir(std.testing.io, "root", .{});
        defer dir.close(std.testing.io);
        try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    }
};

test "opening a missing or non-glTF asset cannot add a catalog root" {
    var fixture = try ImportFixture.init();
    defer fixture.deinit();
    const c = &fixture.catalog;
    const dir = try fixture.tmp.dir.realPathFileAlloc(c.io, ".", c.a);
    defer c.a.free(dir);
    try fixture.tmp.dir.createDirPath(c.io, "directory.glb");
    try fixture.tmp.dir.writeFile(c.io, .{ .sub_path = "file.txt", .data = "" });
    for ([_][]const u8{ "missing.glb", "directory.glb", "file.txt" }) |name| {
        const path = try std.fs.path.join(c.a, &.{ dir, name });
        defer c.a.free(path);
        if (std.mem.eql(u8, name, "missing.glb")) {
            try std.testing.expectError(error.FileNotFound, c.openAsset(path));
        } else {
            try std.testing.expectError(error.AssetNotFound, c.openAsset(path));
        }
        try std.testing.expectEqual(1, c.roots.len);
    }
    try fixture.tmp.dir.writeFile(c.io, .{ .sub_path = "only.GLTF", .data = @embedFile("shared_image.gltf") });
    const valid = try std.fs.path.join(c.a, &.{ dir, "only.GLTF" });
    defer c.a.free(valid);
    const index = try c.openAsset(valid);
    try std.testing.expectEqualStrings(valid, c.files.items[index].path);
    try std.testing.expectEqual(2, c.roots.len);
}

const document = @import("document.zig");
const CommandError = @import("command-error.zig").CommandError;
const gk_assets = @import("gk_assets");

const lamp_prefab =
    \\.{
    \\    .root = .{
    \\        .name = "Lamp",
    \\        .mesh = .{ .asset = "props/bare.glb" },
    \\        .children = .{
    \\            .{ .name = "Glow", .position = .{ 0, 2, 0 }, .light = .{ .range = 6 } },
    \\        },
    \\    },
    \\}
    \\
;

const room =
    \\// A room with one lamp.
    \\.{
    \\    .root = .{
    \\        .name = "Room",
    \\        .children = .{
    \\            .{ .name = "Lamp1", .instance = "props/lamp.scene.zon", .position = .{ 1, 0, 0 } },
    \\            // Where the boss stands.
    \\            .{ .name = "Marker", .position = .{ 0, 0, -2 } },
    \\        },
    \\    },
    \\}
    \\
;

const SceneFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]const u8,
    doc: document.Document,

    fn init() !SceneFixture {
        const io = std.testing.io;
        const a = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "assets/props");
        try tmp.dir.createDirPath(io, "assets/levels");
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/props/bare.glb", .data = @embedFile("bare.glb") });
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/props/lamp.scene.zon", .data = lamp_prefab });
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/levels/room.scene.zon", .data = room });
        const root = try tmp.dir.realPathFileAlloc(io, "assets", a);
        errdefer a.free(root);
        return .{ .tmp = tmp, .root = root, .doc = try document.Document.open(a, io, root, "levels/room.scene.zon", null) };
    }

    fn deinit(f: *SceneFixture) void {
        f.doc.deinit();
        std.testing.allocator.free(f.root);
        f.tmp.cleanup();
    }

    fn disk(f: *SceneFixture) ![]u8 {
        return f.tmp.dir.readFileAlloc(std.testing.io, "assets/levels/room.scene.zon", std.testing.allocator, .limited(1 << 20));
    }

    fn index(f: *const SceneFixture, path: []const u8) u32 {
        for (f.doc.objects(), 0..) |o, i| if (std.mem.eql(u8, o.path, path)) return @intCast(i);
        std.debug.panic("no object {s}", .{path});
    }
};

test "a scene file opens with instances expanded, and only its own objects are editable" {
    var f = try SceneFixture.init();
    defer f.deinit();
    const objects = f.doc.objects();
    try std.testing.expectEqual(@as(usize, 4), objects.len);
    const lamp = objects[f.index("Lamp1")];
    try std.testing.expect(lamp.instance);
    try std.testing.expectEqual(@as(?u32, 1), lamp.source);
    // An instance's root is the placing file's object; what it brings in comes from the prefab.
    try std.testing.expectEqualStrings("levels/room.scene.zon", lamp.origin);
    try std.testing.expectEqual(gk_assets.idOfPath("props/bare.glb"), lamp.mesh.?.asset);
    const glow = objects[f.index("Lamp1/Glow")];
    try std.testing.expectEqual(@as(?u32, null), glow.source);
    try std.testing.expectEqualStrings("props/lamp.scene.zon", glow.origin);
    try std.testing.expectEqual(@as(f32, 2), glow.local.translation.y);
    try std.testing.expectEqual(@as(?u32, 2), objects[f.index("Marker")].source);
    try std.testing.expectEqual(@as(?u32, 0), objects[0].source);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try f.doc.writeComponents(f.index("Lamp1/Glow"), &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"light\":{") != null);

    try std.testing.expectError(CommandError.ReadOnlyObject, f.doc.setTransform(f.index("Lamp1/Glow"), .{}, null));
    try std.testing.expectError(CommandError.ReadOnlyObject, f.doc.setField(f.index("Lamp1/Glow"), "light.range", "2"));
}

test "edits are written to the file with comments kept, baked again, and undone by text" {
    var f = try SceneFixture.init();
    defer f.deinit();
    const marker = f.index("Marker");
    var t = f.doc.objects()[marker].local;
    t.translation.z = -3;
    t.scale = .{ .x = 2, .y = 2, .z = 2 };
    try f.doc.setTransform(marker, t, .{ 0, 90, 0 });
    try f.doc.setField(marker, "light.range", "4");
    const text = try f.disk();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        \\// A room with one lamp.
        \\.{
        \\    .root = .{
        \\        .name = "Room",
        \\        .children = .{
        \\            .{ .name = "Lamp1", .instance = "props/lamp.scene.zon", .position = .{ 1, 0, 0 } },
        \\            // Where the boss stands.
        \\            .{ .name = "Marker", .position = .{ 0, 0, -3 }, .rotation = .{ 0, 90, 0 }, .scale = 2, .light = .{ .range = 4 } },
        \\        },
        \\    },
        \\}
        \\
    , text);
    const moved = f.doc.objects()[marker];
    try std.testing.expectEqual(@as(f32, -3), moved.local.translation.z);
    try std.testing.expectEqual([3]f32{ 0, 90, 0 }, moved.euler);
    try std.testing.expectApproxEqAbs(@as(f32, std.math.sqrt1_2), moved.local.rotation.y, 1e-6);

    try std.testing.expect(try f.doc.undo(false));
    try std.testing.expect(try f.doc.undo(false));
    try std.testing.expect(!try f.doc.undo(false));
    const back = try f.disk();
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings(room, back);
    try std.testing.expectEqual(@as(f32, -2), f.doc.objects()[marker].local.translation.z);
    try std.testing.expect(try f.doc.undo(true));
    try std.testing.expectEqual(@as(f32, -3), f.doc.objects()[marker].local.translation.z);

    // An instance's own transform is the file's to edit.
    const lamp = f.index("Lamp1");
    var lt = f.doc.objects()[lamp].local;
    lt.translation = .zero;
    try f.doc.setTransform(lamp, lt, null);
    const cleared = try f.disk();
    defer std.testing.allocator.free(cleared);
    try std.testing.expect(std.mem.find(u8, cleared, ".{ .name = \"Lamp1\", .instance = \"props/lamp.scene.zon\" }") != null);
}

test "a value the bake rejects puts the old text back and says why; another writer's change is never overwritten" {
    var f = try SceneFixture.init();
    defer f.deinit();
    const marker = f.index("Marker");
    try std.testing.expectError(CommandError.SceneBakeRejected, f.doc.setField(marker, "light.colour", "1"));
    const text = try f.disk();
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(room, text);
    try std.testing.expect(!f.doc.canUndo());
    try std.testing.expect(f.doc.diagnostics.items.len != 0);
    try std.testing.expect(std.mem.find(u8, f.doc.diagnostics.items[0], "colour") != null);
    try std.testing.expectEqual(@as(usize, 4), f.doc.objects().len);

    // A value is one ZON expression: text that closes the object and adds fields never reaches the file.
    try std.testing.expectError(CommandError.InvalidArg, f.doc.setField(marker, "light.range", "1 }, .instance = \"props/lamp.scene.zon\", .light = .{ .range = 2"));
    try std.testing.expectError(CommandError.InvalidArg, f.doc.setField(marker, "light.range", "1, .kind = .spot"));
    const untouched = try f.disk();
    defer std.testing.allocator.free(untouched);
    try std.testing.expectEqualStrings(room, untouched);

    try f.doc.setField(marker, "active", "false");
    const edited = try std.mem.replaceOwned(u8, std.testing.allocator, room, "-2", "-5");
    defer std.testing.allocator.free(edited);
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/levels/room.scene.zon", .data = edited });
    try std.testing.expectError(CommandError.ChangedOnDisk, f.doc.setField(marker, "active", "true"));
    try std.testing.expectError(CommandError.ChangedOnDisk, f.doc.undo(false));
    try f.doc.reload();
    try std.testing.expect(!f.doc.canUndo());
    try std.testing.expectEqual(@as(f32, -5), f.doc.objects()[marker].local.translation.z);
}
