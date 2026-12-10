//! The built-in shaders every GabKit pipeline is made from, and the table live shader reload overrides them with
//! (docs/host.md "Live shaders"). Pipelines name a shader with `builtinShader("post_composite")`, never `host.shaders.post_composite`:
//! in a build without live shaders (`materials.live` false: releases and the mobile hosts) the call is the embedded pair at
//! compile time and the table does not exist; in a live build it looks in the table first, only when a pipeline is built.
const std = @import("std");
const host = @import("../../root.zig");
const materials = @import("materials.zig");

/// A `{ spirv, msl }` pair, as `pipeline.shader` takes it.
pub const Code = [2][]const u8;

/// Live shader reload exists in this build.
pub const live = materials.live;

/// The shader `name` (a declaration of `host.shaders`): the embedded one, or in a live build the reloaded one.
pub inline fn builtinShader(comptime name: []const u8) Code {
    const embedded: Code = @field(host.shaders, name);
    if (comptime !live) return embedded;
    return overrides.get(name) orelse embedded;
}

/// Most shaders live reload keeps overridden at once. One edit of `pbr.frag` rebuilds 26 of them and `pbr.vert` another 12.
pub const max_overrides = 128;

/// Which `Reload.watchBuiltins` group a built-in shader is in.
pub const Group = enum { ui, post, scene3d };

/// One built-in shader: its name in `host.shaders`, its compiled file in `host/shaders` (a row of `scripts/shaders.sh --list`) and
/// the group that watches it. The compute shaders of the fog, the sprite materials and the environment, impostor and Effekseer shaders
/// are not here: they have their own ways to reload or none.
pub const Row = struct { name: []const u8, artifact: []const u8, group: Group };

/// Every built-in shader that a live build can reload.
pub const rows = [_]Row{
    .{ .name = "vertex", .artifact = "quad.vert", .group = .ui },
    .{ .name = "sprite_straight", .artifact = "sprite-straight.frag", .group = .ui },
    .{ .name = "sprite", .artifact = "sprite.frag", .group = .ui },
    .{ .name = "sprite_array", .artifact = "sprite-array.frag", .group = .ui },
    .{ .name = "sprite_straight_array", .artifact = "sprite-straight-array.frag", .group = .ui },
    .{ .name = "sprite_sharp", .artifact = "sprite-sharp.frag", .group = .ui },
    .{ .name = "sprite_sharp_array", .artifact = "sprite-sharp-array.frag", .group = .ui },
    .{ .name = "sprite_straight_sharp", .artifact = "sprite-straight-sharp.frag", .group = .ui },
    .{ .name = "sprite_straight_sharp_array", .artifact = "sprite-straight-sharp-array.frag", .group = .ui },
    .{ .name = "vertex_material", .artifact = "quad-material.vert", .group = .ui },
    .{ .name = "sprite_instanced_material", .artifact = "sprite-instanced-material.vert", .group = .ui },
    .{ .name = "sprite_instanced", .artifact = "sprite-instanced.vert", .group = .ui },
    .{ .name = "sprite_particle_material", .artifact = "sprite-particle-material.vert", .group = .ui },
    .{ .name = "sprite_particle", .artifact = "sprite-particle.vert", .group = .ui },
    .{ .name = "glyph", .artifact = "glyph.frag", .group = .ui },
    .{ .name = "sprite_mask", .artifact = "sprite-mask.frag", .group = .ui },
    .{ .name = "sprite_mask_array", .artifact = "sprite-mask-array.frag", .group = .ui },
    .{ .name = "sprite_mask_shared", .artifact = "sprite-mask-shared.frag", .group = .ui },
    .{ .name = "sprite_mask_premul", .artifact = "sprite-mask-premul.frag", .group = .ui },
    .{ .name = "glyph_mask", .artifact = "glyph-mask.frag", .group = .ui },
    .{ .name = "post_vertex", .artifact = "post.vert", .group = .post },
    .{ .name = "post_down", .artifact = "post-down.frag", .group = .post },
    .{ .name = "post_down_first", .artifact = "post-down-first.frag", .group = .post },
    .{ .name = "post_down_first_hdr", .artifact = "post-down-first-hdr.frag", .group = .post },
    .{ .name = "post_up", .artifact = "post-up.frag", .group = .post },
    .{ .name = "post_composite", .artifact = "post-composite.frag", .group = .post },
    .{ .name = "post_composite_reinhard", .artifact = "post-composite-reinhard.frag", .group = .post },
    .{ .name = "post_upscale", .artifact = "post-upscale.frag", .group = .post },
    .{ .name = "post_shockwave", .artifact = "post-shockwave.frag", .group = .post },
    .{ .name = "post_rotate", .artifact = "post-rotate.frag", .group = .post },
    .{ .name = "post_copy", .artifact = "post-copy.frag", .group = .post },
    .{ .name = "post_edgewipe", .artifact = "post-edgewipe.frag", .group = .post },
    .{ .name = "post_scanline", .artifact = "post-scanline.frag", .group = .post },
    .{ .name = "light_point", .artifact = "light-point.frag", .group = .post },
    .{ .name = "light_point_occluded", .artifact = "light-point-occluded.frag", .group = .post },
    .{ .name = "light_apply", .artifact = "light-apply.frag", .group = .post },
    .{ .name = "shape", .artifact = "shape.frag", .group = .ui },
    .{ .name = "pbr_vertex", .artifact = "pbr.vert", .group = .scene3d },
    .{ .name = "pbr", .artifact = "pbr.frag", .group = .scene3d },
    .{ .name = "pbr_mask", .artifact = "pbr-mask.frag", .group = .scene3d },
    .{ .name = "pbr_blend", .artifact = "pbr-blend.frag", .group = .scene3d },
    .{ .name = "pbr_lit", .artifact = "pbr-lit.frag", .group = .scene3d },
    .{ .name = "pbr_lit_mask", .artifact = "pbr-lit-mask.frag", .group = .scene3d },
    .{ .name = "pbr_lit_blend", .artifact = "pbr-lit-blend.frag", .group = .scene3d },
    .{ .name = "pbr_lit_slim", .artifact = "pbr-lit-slim.frag", .group = .scene3d },
    .{ .name = "pbr_lit_slim_mask", .artifact = "pbr-lit-slim-mask.frag", .group = .scene3d },
    .{ .name = "pbr_lit_slim_blend", .artifact = "pbr-lit-slim-blend.frag", .group = .scene3d },
    .{ .name = "pbr_lit_slim_wet", .artifact = "pbr-lit-slim-wet.frag", .group = .scene3d },
    .{ .name = "pbr_lit_slim_wet_mask", .artifact = "pbr-lit-slim-wet-mask.frag", .group = .scene3d },
    .{ .name = "pbr_lit_slim_wet_blend", .artifact = "pbr-lit-slim-wet-blend.frag", .group = .scene3d },
    .{ .name = "shadow", .artifact = "shadow.frag", .group = .scene3d },
    .{ .name = "shadow_mask", .artifact = "shadow-mask.frag", .group = .scene3d },
    .{ .name = "pbr_skin_vertex", .artifact = "pbr-skin.vert", .group = .scene3d },
    .{ .name = "pbr_vat_vertex", .artifact = "pbr-vat.vert", .group = .scene3d },
    .{ .name = "pbr_vertex_clip", .artifact = "pbr-clip.vert", .group = .scene3d },
    .{ .name = "pbr_skin_vertex_clip", .artifact = "pbr-skin-clip.vert", .group = .scene3d },
    .{ .name = "pbr_vat_vertex_clip", .artifact = "pbr-vat-clip.vert", .group = .scene3d },
    .{ .name = "outline_vertex", .artifact = "outline.vert", .group = .scene3d },
    .{ .name = "outline_skin_vertex", .artifact = "outline-skin.vert", .group = .scene3d },
    .{ .name = "outline_vat_vertex", .artifact = "outline-vat.vert", .group = .scene3d },
    .{ .name = "outline_vertex_clip", .artifact = "outline-clip.vert", .group = .scene3d },
    .{ .name = "outline_skin_vertex_clip", .artifact = "outline-skin-clip.vert", .group = .scene3d },
    .{ .name = "outline_vat_vertex_clip", .artifact = "outline-vat-clip.vert", .group = .scene3d },
    .{ .name = "outline", .artifact = "outline.frag", .group = .scene3d },
    .{ .name = "shadow_vertex", .artifact = "pbr-shadow.vert", .group = .scene3d },
    .{ .name = "shadow_vertex_clip", .artifact = "pbr-shadow-clip.vert", .group = .scene3d },
    .{ .name = "shadow_skin_vertex", .artifact = "pbr-skin-shadow.vert", .group = .scene3d },
    .{ .name = "shadow_skin_vertex_clip", .artifact = "pbr-skin-shadow-clip.vert", .group = .scene3d },
    .{ .name = "shadow_vat_vertex", .artifact = "pbr-vat-shadow.vert", .group = .scene3d },
    .{ .name = "shadow_vat_vertex_clip", .artifact = "pbr-vat-shadow-clip.vert", .group = .scene3d },
    .{ .name = "billboard_vertex", .artifact = "billboard.vert", .group = .scene3d },
    .{ .name = "billboard", .artifact = "billboard.frag", .group = .scene3d },
    .{ .name = "billboard_blend", .artifact = "billboard-blend.frag", .group = .scene3d },
    .{ .name = "pbr_fog", .artifact = "pbr-fog.frag", .group = .scene3d },
    .{ .name = "pbr_fog_mask", .artifact = "pbr-fog-mask.frag", .group = .scene3d },
    .{ .name = "pbr_fog_blend", .artifact = "pbr-fog-blend.frag", .group = .scene3d },
    .{ .name = "pbr_lit_fog", .artifact = "pbr-lit-fog.frag", .group = .scene3d },
    .{ .name = "pbr_lit_fog_mask", .artifact = "pbr-lit-fog-mask.frag", .group = .scene3d },
    .{ .name = "pbr_lit_fog_blend", .artifact = "pbr-lit-fog-blend.frag", .group = .scene3d },
    .{ .name = "billboard_fog", .artifact = "billboard-fog.frag", .group = .scene3d },
    .{ .name = "billboard_fog_blend", .artifact = "billboard-fog-blend.frag", .group = .scene3d },
    .{ .name = "blob_shadow_vertex", .artifact = "blob-shadow.vert", .group = .scene3d },
    .{ .name = "blob_shadow", .artifact = "blob-shadow.frag", .group = .scene3d },
    .{ .name = "blob_shadow_fog", .artifact = "blob-shadow-fog.frag", .group = .scene3d },
    .{ .name = "pbr_ao", .artifact = "pbr-ao.frag", .group = .scene3d },
    .{ .name = "pbr_ao_mask", .artifact = "pbr-ao-mask.frag", .group = .scene3d },
    .{ .name = "pbr_lit_ao", .artifact = "pbr-lit-ao.frag", .group = .scene3d },
    .{ .name = "pbr_lit_ao_mask", .artifact = "pbr-lit-ao-mask.frag", .group = .scene3d },
    .{ .name = "pbr_fog_ao", .artifact = "pbr-fog-ao.frag", .group = .scene3d },
    .{ .name = "pbr_fog_ao_mask", .artifact = "pbr-fog-ao-mask.frag", .group = .scene3d },
    .{ .name = "pbr_lit_fog_ao", .artifact = "pbr-lit-fog-ao.frag", .group = .scene3d },
    .{ .name = "pbr_lit_fog_ao_mask", .artifact = "pbr-lit-fog-ao-mask.frag", .group = .scene3d },
    .{ .name = "ao", .artifact = "ao.frag", .group = .scene3d },
    .{ .name = "ao_depth", .artifact = "ao-depth.frag", .group = .scene3d },
    .{ .name = "ao_blur", .artifact = "ao-blur.frag", .group = .scene3d },
    .{ .name = "ao_up", .artifact = "ao-up.frag", .group = .scene3d },
    .{ .name = "dof", .artifact = "dof.frag", .group = .post },
    .{ .name = "dof_low", .artifact = "dof-low.frag", .group = .post },
    .{ .name = "dof_low_down", .artifact = "dof-low-down.frag", .group = .post },
    .{ .name = "dof_low_blur", .artifact = "dof-low-blur.frag", .group = .post },
    .{ .name = "dof_mid", .artifact = "dof-mid.frag", .group = .post },
    .{ .name = "dof_mid_down", .artifact = "dof-mid-down.frag", .group = .post },
    .{ .name = "dof_mid_gather", .artifact = "dof-mid-gather.frag", .group = .post },
};

/// The row of the compiled file `artifact` (as `shaders.sh --list` names it), or null.
pub fn rowOfArtifact(artifact: []const u8) ?Row {
    for (rows) |row| if (std.mem.eql(u8, row.artifact, artifact)) return row;
    return null;
}

/// The overridden shaders. The bytes belong to the caller (`shader_reload`), which keeps them until the entry is replaced or removed.
pub const Overrides = struct {
    names: [max_overrides][]const u8 = undefined,
    codes: [max_overrides]Code = undefined,
    len: usize = 0,
    /// Counts every change (and `bump`): a pipeline built before the current value may hold an older shader.
    epoch: u32 = 0,

    /// A copy of the override table, taken before a reload so a failed reload can put it back.
    pub const Snapshot = struct { names: [max_overrides][]const u8, codes: [max_overrides]Code, len: usize };

    /// The override of `name`, or null when the embedded shader is in use.
    pub fn get(o: *const Overrides, name: []const u8) ?Code {
        for (o.names[0..o.len], o.codes[0..o.len]) |known, code| if (std.mem.eql(u8, known, name)) return code;
        return null;
    }

    /// Sets or replaces the override of `name` (a string that outlives the table). `error.OverrideTableFull` when it is new and
    /// there is no room.
    pub fn put(o: *Overrides, name: []const u8, code: Code) !void {
        for (o.names[0..o.len], 0..) |known, i| if (std.mem.eql(u8, known, name)) {
            o.codes[i] = code;
            o.epoch +%= 1;
            return;
        };
        if (o.len == max_overrides) return error.OverrideTableFull;
        o.names[o.len] = name;
        o.codes[o.len] = code;
        o.len += 1;
        o.epoch +%= 1;
    }

    /// Copies the table, to give to `restore`.
    pub fn snapshot(o: *const Overrides) Snapshot {
        return .{ .names = o.names, .codes = o.codes, .len = o.len };
    }

    /// Puts the table back as it was at `snap` (a reload that failed). The epoch still moves: nothing is stale, but it is not the
    /// epoch a pipeline saw either.
    pub fn restore(o: *Overrides, snap: Snapshot) void {
        o.names = snap.names;
        o.codes = snap.codes;
        o.len = snap.len;
        o.epoch +%= 1;
    }

    /// Drops every override, so the embedded shaders are used again.
    pub fn clear(o: *Overrides) void {
        o.len = 0;
        o.epoch +%= 1;
    }
};

/// Whether `code` is a GabKit shader: an embedded one a row names, or an override `builtinShader` hands out. A game's own shader is not,
/// so a reload of the built-ins does not mark the pipelines built from it stale.
pub fn isBuiltin(code: Code) bool {
    inline for (rows) |row| {
        if (@field(host.shaders, row.name)[0].ptr == code[0].ptr) return true;
    }
    if (comptime live) {
        for (overrides.codes[0..overrides.len]) |known| if (known[0].ptr == code[0].ptr) return true;
    }
    return false;
}

/// Counts the reloads that landed, of the built-in table or of a watched effect's shader (`shader_reload`): the drawer refreshes its
/// effects once per change.
pub var reloads: u32 = 0;

/// The table `builtinShader` reads. Only the game thread, at a frame boundary, changes it.
pub var overrides: Overrides = .{};

test "every row names a declaration of host.shaders and the compiled file it embeds" {
    inline for (rows) |row| {
        const pair = @field(host.shaders, row.name);
        try std.testing.expectEqualSlices(u8, pair[0], @embedFile("../../shaders/" ++ row.artifact ++ ".spv"));
        try std.testing.expectEqualSlices(u8, pair[1], @embedFile("../../shaders/" ++ row.artifact ++ ".msl"));
    }
}

test "every host.shaders declaration is a row, a material, or a compute shader" {
    @setEvalBranchQuota(100_000);
    inline for (comptime std.meta.declarations(host.shaders)) |name| {
        const known = comptime for (rows) |row| {
            if (std.mem.eql(u8, row.name, name)) break true;
        } else false;
        const other = comptime for (.{ "sprite_material", "checker", "lit_normal", "sheen", "fog_" }) |prefix| {
            if (std.mem.startsWith(u8, name, prefix)) break true;
        } else false;
        if (!known and !other) @compileError("host.shaders." ++ name ++ " is not in builtin_shaders.rows");
    }
}

test "the override table puts, replaces, restores and refuses past its size" {
    var table: Overrides = .{};
    const a: Code = .{ "a0", "a1" };
    const b: Code = .{ "b0", "b1" };
    try std.testing.expect(table.get("pbr") == null);
    try table.put("pbr", a);
    try std.testing.expectEqualStrings("a0", table.get("pbr").?[0]);
    const before = table.epoch;
    const snap = table.snapshot();
    try table.put("pbr", b);
    try table.put("dof", b);
    try std.testing.expectEqual(@as(usize, 2), table.len);
    try std.testing.expectEqualStrings("b1", table.get("pbr").?[1]);
    table.restore(snap);
    try std.testing.expectEqual(@as(usize, 1), table.len);
    try std.testing.expectEqualStrings("a0", table.get("pbr").?[0]);
    try std.testing.expect(table.get("dof") == null);
    try std.testing.expect(table.epoch != before);
    var name_buf: [max_overrides + 1][8]u8 = undefined;
    table.clear();
    for (0..max_overrides) |i| try table.put(std.fmt.bufPrint(&name_buf[i], "s{d}", .{i}) catch unreachable, a);
    try std.testing.expectError(error.OverrideTableFull, table.put("extra", a));
    // An existing name is replaced even when the table is full.
    try table.put("s3", b);
    try std.testing.expectEqualStrings("b0", table.get("s3").?[0]);
}
