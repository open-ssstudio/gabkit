test {
    _ = @import("model.zig");
    _ = @import("navigation.zig");
    _ = @import("gizmo.zig");
    _ = @import("picking.zig");
    _ = @import("overlay.zig");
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
    _ = try c.ensureFile(2);
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(0));
    try std.testing.expectEqual(@as(usize, 1), c.diagnostics.items.len);
    c.reload();
    try std.testing.expectError(error.AssetBakeFailed, c.ensureFile(0));
    try std.testing.expectEqual(@as(usize, 2), c.diagnostics.items.len);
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
        try tmp.dir.createDirPath(io, "root");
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
