test {
    _ = @import("model.zig");
    _ = @import("navigation.zig");
    _ = @import("gizmo.zig");
    _ = @import("picking.zig");
    _ = @import("overlay.zig");
    _ = @import("agent.zig");
    _ = @import("command-error.zig");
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
