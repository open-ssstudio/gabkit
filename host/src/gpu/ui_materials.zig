//! A screen's materials for the drawer (docs/host.md, "Materials on UI nodes"). The screen names each material's shader in
//! its `.materials`; `init` finds those shaders in the drawer once, and `fill` turns the frame's material table
//! (`CommandList.material_table`) into the `UiLayer.materials` a quad's `material` indexes. Warm frames do not allocate.
const std = @import("std");
const host = @import("../../root.zig");
const uib = host.ui.uib;
const draw = host.ui.draw;
const materials = @import("materials.zig");
const hostlog = @import("../log.zig");
const Material = materials.Material;
const MaterialId = materials.MaterialId;
const Texture = materials.Texture;

pub const UiMaterials = struct {
    /// The screen project's presets (`Model.materials`).
    presets: []const uib.Material,
    /// The drawer's shader for each preset.
    shaders: []MaterialId,
    /// The last frame's materials; grows only when a frame has more material sprites than any before it.
    out: std.ArrayList(Material) = .empty,

    pub const Error = error{
        /// A screen names a shader the drawer has not registered (or the built-ins without `enableMaterials`).
        MissingMaterialShader,
        /// The shader was compiled with a parameter block other than the one the screen was baked against: bake the
        /// screens again with the shader's current layout file.
        MaterialLayoutMismatch,
    } || std.mem.Allocator.Error;

    /// Finds the shader of each preset (`Model.materials` of the screen's project) in `registry` (`Drawer.materials`):
    /// register custom shaders and call `enableMaterials` first. A missing shader or a layout hash that differs from the
    /// baked one is logged with its name and fails. `presets` must outlive the result.
    pub fn init(gpa: std.mem.Allocator, registry: *const materials.Registry, presets: []const uib.Material) Error!UiMaterials {
        const shaders = try gpa.alloc(MaterialId, presets.len);
        errdefer gpa.free(shaders);
        for (presets, shaders) |m, *id| {
            id.* = registry.find(m.shader) orelse {
                problem("ui material '{s}': no shader '{s}' is registered (Drawer.registerMaterial, or enableMaterials for a built-in)", .{ m.name, m.shader });
                return error.MissingMaterialShader;
            };
            if (registry.layoutHash(id.*) != m.layout_hash) {
                problem("ui material '{s}': shader '{s}' has another parameter layout than the screen was baked against; bake the screens again", .{ m.name, m.shader });
                return error.MaterialLayoutMismatch;
            }
        }
        return .{ .presets = presets, .shaders = shaders };
    }

    pub fn deinit(u: *UiMaterials, gpa: std.mem.Allocator) void {
        gpa.free(u.shaders);
        u.out.deinit(gpa);
    }

    /// The materials of `list` (a paint of a screen of the presets' project), indexed like its `material_table`. `textures` is the
    /// screen's texture table (`UiLayer.textures`): a material's second texture (`.texture` in the screen) comes from it
    /// and is null while not resident, so the game's loader makes it resident like a sprite's. `time` goes to the
    /// shaders' `time` member; pass the screen's clock (`Tree.fx_clock`). The slice is valid until the next call.
    pub fn fill(u: *UiMaterials, gpa: std.mem.Allocator, list: draw.CommandList, textures: []const ?Texture, time: f32) std.mem.Allocator.Error![]const Material {
        try u.out.resize(gpa, list.material_table.len);
        for (list.material_table, u.out.items) |entry, *out| {
            const preset = &u.presets[entry.material];
            var block = entry.block;
            if (preset.time != uib.no_index) block[preset.time / 4] = @bitCast(time);
            const texture = if (preset.texture != uib.no_index and preset.texture < textures.len) textures[preset.texture] else null;
            out.* = materials.fromBlock(u.shaders[entry.material], &block, @intCast(preset.pad), texture);
        }
        return u.out.items;
    }
};

fn problem(comptime fmt: []const u8, args: anytype) void {
    if (@import("builtin").is_test) hostlog.scoped(.default).warn(fmt, args) else hostlog.scoped(.default).err(fmt, args);
}

test "ui materials: shaders resolve by name, a layout mismatch fails, and a frame's table becomes draw materials" {
    const gpa = std.testing.allocator;
    var registry: materials.Registry = .{ .builtin = true };
    const glow = materials.layouts.builtin("glow").?;
    var block: [16]u32 = @bitCast(glow.block);
    block[0] = @bitCast(@as(f32, 1));
    block[1] = @bitCast(@as(f32, 2));
    block[2] = @bitCast(@as(f32, 7));
    for (block[4..8]) |*w| w.* = @bitCast(@as(f32, 1));
    const presets = [_]uib.Material{.{ .name = "halo", .shader = "glow", .layout_hash = materials.layouts.hash(glow.layout), .size = 32, .pad = 0, .texture = uib.no_index, .node_size = uib.no_index, .time = uib.no_index, .block = block }};
    var u = try UiMaterials.init(gpa, &registry, &presets);
    defer u.deinit(gpa);
    const table = [_]draw.MaterialEntry{ .{ .material = 0, .block = block }, .{ .material = 0, .block = block } };
    const out = try u.fill(gpa, .{ .textures = &.{}, .commands = &.{}, .material_table = &table }, &.{}, 0);
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expect(out[0].eql(&Material.glow(.{ .r = 255, .g = 255, .b = 255, .a = 255 }, 2, 7, 1)));
    // Warm: the same table size allocates nothing.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    _ = try u.fill(failing.allocator(), .{ .textures = &.{}, .commands = &.{}, .material_table = &table }, &.{}, 1);

    var wrong = presets;
    wrong[0].layout_hash +%= 1;
    try std.testing.expectError(error.MaterialLayoutMismatch, UiMaterials.init(gpa, &registry, &wrong));
    wrong[0].shader = "nope";
    try std.testing.expectError(error.MissingMaterialShader, UiMaterials.init(gpa, &registry, &wrong));
    registry.builtin = false;
    try std.testing.expectError(error.MissingMaterialShader, UiMaterials.init(gpa, &registry, &presets));
}
