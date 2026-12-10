//! Sprite materials: a fragment shader plus a 64-byte parameter block, applied to a `SpriteLayer` or a world
//! `Sprite` (docs/host.md, "Sprite materials"). The default material is the plain sprite shader; this module only
//! describes the others, the drawer owns their pipelines.
const std = @import("std");
const host = @import("../../root.zig");
const draw = host.ui.draw;
const batch = @import("batch.zig");

pub const Texture = batch.Texture;

/// The version of the material shader contract (`GABKIT_MATERIAL_ABI` in `shaders/material.glsl`, the one source).
pub const abi: u32 = parseAbi(@embedFile("../../shaders/material.glsl"));

fn parseAbi(text: []const u8) u32 {
    @setEvalBranchQuota(100_000);
    const key = "#define GABKIT_MATERIAL_ABI ";
    const at = std.mem.indexOf(u8, text, key) orelse @compileError("material.glsl has no GABKIT_MATERIAL_ABI");
    var end = at + key.len;
    while (end < text.len and text[end] >= '0' and text[end] <= '9') end += 1;
    return std.fmt.parseInt(u32, text[at + key.len .. end], 10) catch @compileError("bad GABKIT_MATERIAL_ABI");
}

/// Ids 1 to 8 are the built-ins (one shared shader, switched by the id), 9 to 15 are free, and `first_custom` and up are
/// the ids that `Drawer.registerMaterial` hands out.
pub const MaterialId = enum(u16) {
    default = 0,
    flash = 1,
    tint = 2,
    outline = 3,
    dissolve = 4,
    palette = 5,
    grayscale = 6,
    glow = 7,
    cracks = 8,
    _,
};

pub const first_custom: u16 = 16;
pub const max_custom = 15;
/// Pipeline groups: the built-ins' shared shader, then one per custom material.
pub const shader_slots = 1 + max_custom;
/// Distinct materials one frame can draw (the table `Run.material` indexes, default included).
pub const max_frame_materials = 256;
/// Largest padding in texels: the room a material may ask for around each sprite (`Material.pad`, the reach of a glow).
pub const max_pad = 16;
/// Largest outline width in texels.
pub const max_outline = 4;

pub fn shaderSlot(id: MaterialId) ?usize {
    const v = @intFromEnum(id);
    return switch (v) {
        0 => null,
        1...8 => 0,
        first_custom...first_custom + max_custom - 1 => v - first_custom + 1,
        else => null,
    };
}

pub const TintMode = enum(u8) { multiply = 0, add = 1 };

/// What a draw carries: which shader, its parameters and the room it needs around each sprite.
pub const Material = struct {
    id: MaterialId = .default,
    /// Texels added around every region, so an outline or glow has room to draw. The quad grows by this on all
    /// sides; the shader clamps reads to the region, so a neighbour in the atlas never bleeds in.
    pad: u8 = 0,
    /// std140 block at fragment set 3, binding 0. Built-ins use `p0..p3` as documented on each constructor.
    params: [16]f32 = @splat(0),
    /// Second sampler (palette LUT, noise): a game's texture, borrowed. Null binds the drawer's white texture.
    texture: ?Texture = null,

    pub const default: Material = .{};

    fn color(c: draw.Color) [4]f32 {
        return .{ @as(f32, @floatFromInt(c.r)) / 255, @as(f32, @floatFromInt(c.g)) / 255, @as(f32, @floatFromInt(c.b)) / 255, @as(f32, @floatFromInt(c.a)) / 255 };
    }

    fn builtin(id: MaterialId, base: f32, y: f32, z: f32, rgba: [4]f32) Material {
        var m: Material = .{ .id = id };
        m.params[0..4].* = .{ base, y, z, @floatFromInt(@intFromEnum(id)) };
        m.params[4..8].* = rgba;
        return m;
    }

    /// Mixes the sprite toward `color.rgb` by `amount` plus the instance's weight (`SpriteInstance.flash`,
    /// `Sprite.flash.a`), coverage unchanged.
    pub fn flash(c: draw.Color, amount: f32) Material {
        return builtin(.flash, amount, 0, 0, color(c));
    }

    /// Multiplies the sprite by `color` (rgb and alpha), or adds `color.rgb * color.a` clamped to coverage. Fully
    /// applied at 1; `amount` is mixed in like flash, starting from 1.
    pub fn tint(c: draw.Color, mode: TintMode) Material {
        return builtin(.tint, 1, @floatFromInt(@intFromEnum(mode)), 0, color(c));
    }

    /// A ring of `color` around the sprite, `width` texels wide (up to `max_outline`, at 8 taps per ring), clamped to
    /// the region. Grows the quad by ceil(width) texels, so the outline can sit outside the sprite's own bounds.
    pub fn outline(c: draw.Color, width: f32) Material {
        const w = std.math.clamp(width, 0, max_outline);
        var m = builtin(.outline, 1, w, 0, color(c));
        m.pad = @intFromFloat(@ceil(w));
        return m;
    }

    /// Hides sprite pixels whose noise is below `threshold` plus the instance's weight: 0 shows all, 1 none. Noise
    /// is a blocky integer hash of `cell` texels, sampled in the sprite's region: the same pattern on every GPU, though edge
    /// pixels may differ at non-integer scales.
    /// Pixels within `edge_width` (noise units, 0 to 1) above the threshold take the `edge` colour.
    pub fn dissolve(threshold: f32, edge: draw.Color, edge_width: f32, cell: f32) Material {
        return builtin(.dissolve, threshold, edge_width, cell, color(edge));
    }

    /// A soft glow that follows the sprite's own alpha, never a round halo: `color` at full strength for `core` texels
    /// beyond the sprite's edge, then fading out smoothly over the next `soft` texels. `core + soft` is the reach, up to
    /// `max_pad` (16); the quad grows by ceil(reach) texels so the glow has room, and `amount` plus the instance's weight
    /// scales it. Cost: every pixel the sprite does not cover does 32 gathers (2 x 2 texels each), whatever the reach, and a
    /// covered pixel does none. The tint's alpha fades the glow with the sprite. Texels are the sprite's own, so a sprite drawn at 3x grows a glow of 3x the width on screen.
    pub fn glow(c: draw.Color, core: f32, soft: f32, amount: f32) Material {
        const inner = std.math.clamp(core, 0, max_pad);
        const outer = std.math.clamp(soft, 0, max_pad - inner);
        var m = builtin(.glow, amount, inner, outer, color(c));
        m.pad = @intFromFloat(@ceil(inner + outer));
        return m;
    }

    /// Cracks drawn over the sprite, only where it is opaque. `pattern` is a tiling greyscale mask (read nearest, its red
    /// channel): a texel of value v (0 to 1) shows once `damage` is above 1 - v, so 0 never shows and 1 shows at any damage
    /// above 0. A mask of 255 for early cracks and 128 for heavy ones gives two stages: pass 0 for whole, anything from
    /// above 0 up to 0.49 for the early cracks, and 0.5 or more for both. Pass `1 - health` for cracks that grow as it falls.
    /// The pattern is read at the sprite's own texel size with its centre on the centre of the sprite's region (both centres rounded
    /// down to a texel), moved by
    /// `offset` texels, so give each sprite its own offset to keep neighbours from cracking alike. Crack pixels take
    /// `ink`; the pixel one texel right and down of a crack takes `edge`, a highlight. Both are blended by their alpha and
    /// drawn over the sprite's own alpha, so the sprite's silhouette never changes. Unlike the other built-ins the damage
    /// ignores the per-instance weight, because a hit flash must not draw cracks.
    pub fn cracks(pattern: Texture, damage: f32, ink: draw.Color, edge: draw.Color, offset: [2]f32) Material {
        var m = builtin(.cracks, damage, offset[0], offset[1], color(ink));
        m.params[8..12].* = color(edge);
        m.texture = pattern;
        return m;
    }

    /// Looks up each sprite pixel's red channel (0 to 1 across the LUT's width) in row `row` of `lut` (rows count
    /// from the texture's own height, read in the shader), keeping coverage. The LUT is sampled nearest.
    pub fn palette(lut: Texture, row: u32) Material {
        var m = builtin(.palette, 1, @floatFromInt(row), 0, .{ 0, 0, 0, 0 });
        m.texture = lut;
        return m;
    }

    /// Mixes the sprite toward its Rec. 709 luma by `amount` plus the instance's weight.
    pub fn grayscale(amount: f32) Material {
        return builtin(.grayscale, amount, 0, 0, .{ 0, 0, 0, 0 });
    }

    /// A registered material (`Drawer.registerMaterial`) with its parameter block: any extern struct of at most 64
    /// bytes laid out as the shader's std140 block (use vec4 members). `pad` is the texels of room it needs. Pass a named
    /// extern struct: an anonymous literal of constants has `comptime` fields, which hold no bytes, and is a compile error.
    pub fn custom(id: MaterialId, params: anytype, pad: u8, aux: ?Texture) Material {
        const P = @TypeOf(params);
        comptime if (@typeInfo(P) == .@"struct") {
            const info = @typeInfo(P).@"struct";
            for (info.field_names, info.field_attrs) |name, attrs| {
                if (attrs.@"comptime") @compileError("Material.custom: field '" ++ name ++ "' is a comptime field, which has no bytes in the parameter block. Pass a named extern struct (const Params = extern struct { ... }) instead of an anonymous literal of constants.");
            }
        };
        comptime std.debug.assert(@sizeOf(P) <= 64 and @sizeOf(P) % 4 == 0);
        std.debug.assert(@intFromEnum(id) >= first_custom);
        var m: Material = .{ .id = id, .pad = pad, .texture = aux };
        @memcpy(std.mem.sliceAsBytes(m.params[0 .. @sizeOf(P) / 4]), std.mem.asBytes(&params));
        return m;
    }

    /// Same shader, parameters, padding and texture; floats compare by bits, so a NaN equals itself.
    pub fn eql(a: *const Material, b: *const Material) bool {
        if (a == b) return true;
        if (a.id != b.id or a.pad != b.pad) return false;
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(&a.params), std.mem.sliceAsBytes(&b.params))) return false;
        const at = a.texture orelse return b.texture == null;
        const bt = b.texture orelse return false;
        return at.handle == bt.handle;
    }
};

/// The layouts of the built-in materials, which a screen names in its `.materials` (`gk_ui.material_layout.builtins`).
pub const layouts = host.ui.material_layout;

/// The material a UI node draws with: `id` with the parameter block `block` (64 bytes, as a screen bakes it) and texture
/// `texture`. A custom material takes `pad` as given; a built-in's padding, clamps and id word follow its constructor, so an
/// outline or glow whose width a clip animates keeps room around the sprite.
pub fn fromBlock(id: MaterialId, block: *const [16]u32, pad: u8, texture: ?Texture) Material {
    var m: Material = .{ .id = id, .pad = pad, .texture = texture };
    m.params = @bitCast(block.*);
    switch (id) {
        .outline => {
            m.params[1] = std.math.clamp(m.params[1], 0, max_outline);
            m.pad = @intFromFloat(@ceil(m.params[1]));
        },
        .glow => {
            m.params[1] = std.math.clamp(m.params[1], 0, max_pad);
            m.params[2] = std.math.clamp(m.params[2], 0, max_pad - m.params[1]);
            m.pad = @intFromFloat(@ceil(m.params[1] + m.params[2]));
        },
        else => {},
    }
    if (shaderSlot(id) == 0) m.params[3] = @floatFromInt(@intFromEnum(id));
    return m;
}

/// Hash of what `Material.eql` compares, for the frame's intern table.
pub fn hash(m: *const Material) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&m.id));
    h.update(&.{m.pad});
    h.update(std.mem.sliceAsBytes(&m.params));
    const texture: usize = if (m.texture) |t| @intFromPtr(t.handle) else 0;
    h.update(std.mem.asBytes(&texture));
    return h.final();
}

/// SPIR-V and MSL of one compiled variant, as `pipeline.shader` takes them.
pub const Code = [2][]const u8;

/// A game's own fragment shader: the variants `host/scripts/shaders.sh` builds from one source that includes
/// material.glsl. The straight variants are optional; without them the material cannot draw with
/// `.straight_alpha` blend.
pub const Desc = struct {
    /// Shown in registration errors.
    name: []const u8 = "",
    /// The `GABKIT_MATERIAL_ABI` the shader was compiled against (`NAME.abi`, written by shaders.sh);
    /// `registerMaterial` refuses a mismatch with `abi`.
    abi: u32,
    fragment: Code,
    fragment_array: Code,
    fragment_straight: ?Code = null,
    fragment_straight_array: ?Code = null,
    /// The variants a UI node's material draws with under a soft mask (`NAME-masked-straight.frag` and `-array`, built with
    /// `-DMATERIAL_MASKED`). Optional: a shader compiled before they existed still draws, but a mask over it fails the
    /// frame with `error.UnmaskableMaterial` until it is compiled again with `host/scripts/shaders.sh --material`.
    fragment_masked_straight: ?Code = null,
    fragment_masked_straight_array: ?Code = null,
    /// The variants a UI text's material draws its glyphs with (`NAME-glyph-straight-array.frag`, and `NAME-glyph-masked-
    /// straight-array.frag` under a soft mask, built with `-DMATERIAL_GLYPH`): `materialSource()` reads the glyph atlas as
    /// the glyph's shape. Optional: a shader compiled before they existed still draws sprites, and text with it draws plain
    /// until it is compiled again with `host/scripts/shaders.sh --material`.
    fragment_glyph: ?Code = null,
    fragment_glyph_masked: ?Code = null,
    /// Samplers the shader reads: 1 (the sprite) or 2 (plus `Material.texture`).
    samplers: u8 = 2,
    /// `gk_ui.material_layout.hash` of the shader's parameter block, which `addMaterialShader` fills from the layout file.
    /// A screen that names this shader was baked against a layout hash, and `UiMaterials` refuses a mismatch. Null: a shader
    /// compiled without a layout file, which works from code but cannot be named in a screen.
    layout_hash: ?u64 = null,
    /// Live builds only: the `.frag` this material was compiled from, when the build knows it (`addMaterialShader` fills it for a
    /// `NAME.frag` beside the compiled files). `host.shader_reload` watches it without any game code. Empty when unknown.
    source: if (live) []const u8 else void = if (live) "" else {},
};

/// Live shader reload exists: live control on a desktop target (`host.shader_reload`). Everything it adds to the drawer is
/// compiled out otherwise. Android has an os tag of .linux, so it is excluded by its abi (as `live_shaders` in host/build.zig).
pub const live = @import("host_options").agent_control and !@import("builtin").abi.isAndroid() and switch (@import("builtin").os.tag) {
    .linux, .windows, .macos => true,
    else => false,
};

/// The materials a drawer has pipelines for. Opt in before the first frame (or any warm): a game that never
/// registers one pays nothing.
pub const Registry = struct {
    builtin: bool = false,
    /// A live reload's build of the built-in material shader (dev builds); null means the embedded one. Points into `builtin_owned`.
    builtin_desc: if (live) ?Desc else void = if (live) null else {},
    builtin_owned: if (live) []align(4) u8 else void = if (live) &.{} else {},
    custom: [max_custom]?Desc = @splat(null),
    /// Moves whenever a shader is registered, enabled or reloaded, so a `UiMaterials` resolves its presets again.
    generation: u32 = 0,
    /// The drawer's own copy of each registered shader's bytes (`Desc`'s slices point into it): the game may free
    /// what it registered, and a rebuild for a new swapchain format still finds the code.
    owned: [max_custom][]align(4) u8 = @splat(&.{}),

    /// Whether `id` can draw: registered, and with the straight-alpha variant when `straight` (atlas array pages
    /// when `array`, which sprite layers always use).
    pub fn supports(r: *const Registry, id: MaterialId, straight: bool, array: bool) bool {
        if (id == .default) return true;
        const slot = shaderSlot(id) orelse return false;
        if (slot == 0) return r.builtin;
        const desc = r.custom[slot - 1] orelse return false;
        if (!straight) return true;
        return (if (array) desc.fragment_straight_array else desc.fragment_straight) != null;
    }

    /// The material registered under `name` (`Desc.name`), or a built-in by its layout name (`flash`, `glow`, ...; the
    /// built-ins need `enableMaterials`). Null when there is none.
    pub fn find(r: *const Registry, name: []const u8) ?MaterialId {
        if (layouts.builtin(name)) |b| return if (r.builtin) @enumFromInt(b.id) else null;
        for (r.custom, 0..) |entry, slot| {
            const desc = entry orelse continue;
            if (std.mem.eql(u8, desc.name, name)) return @enumFromInt(first_custom + slot);
        }
        return null;
    }

    /// The layout hash `id` was registered with (a built-in's from its hand-written layout), or null when it has none.
    pub fn layoutHash(r: *const Registry, id: MaterialId) ?u64 {
        const slot = shaderSlot(id) orelse return null;
        if (slot == 0) {
            for (layouts.builtins) |b| if (b.id == @intFromEnum(id)) return layouts.hash(b.layout);
            return null;
        }
        const desc = r.custom[slot - 1] orelse return null;
        return desc.layout_hash;
    }

    /// Whether `id` can draw under a soft mask: a UI node's material (straight-alpha blend, `array` for atlas pages). The
    /// built-ins always can; a custom shader needs its masked variants.
    pub fn supportsMasked(r: *const Registry, id: MaterialId, array: bool) bool {
        const slot = shaderSlot(id) orelse return id == .default;
        if (slot == 0) return r.builtin;
        const desc = r.custom[slot - 1] orelse return false;
        return (if (array) desc.fragment_masked_straight_array else desc.fragment_masked_straight) != null;
    }

    /// Whether `id` can draw a UI text's glyphs (`masked`: under a soft mask). The built-ins always can; a custom shader
    /// needs its glyph variants.
    pub fn supportsGlyph(r: *const Registry, id: MaterialId, masked: bool) bool {
        const slot = shaderSlot(id) orelse return id == .default;
        if (slot == 0) return r.builtin;
        const desc = r.custom[slot - 1] orelse return false;
        return (if (masked) desc.fragment_glyph_masked else desc.fragment_glyph) != null;
    }
};

test "material equality and constructors" {
    const white: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    try std.testing.expect(Material.flash(white, 0.5).eql(&Material.flash(white, 0.5)));
    try std.testing.expect(!Material.flash(white, 0.5).eql(&Material.flash(white, 0.25)));
    try std.testing.expect(!Material.flash(white, 0.5).eql(&Material.grayscale(0.5)));
    try std.testing.expectEqual(@as(u8, 3), Material.outline(white, 2.5).pad);
    try std.testing.expectEqual(@as(?usize, 0), shaderSlot(.dissolve));
    try std.testing.expectEqual(@as(?usize, 2), shaderSlot(@enumFromInt(first_custom + 1)));
    try std.testing.expectEqual(@as(?usize, 0), shaderSlot(.glow));
    try std.testing.expectEqual(@as(?usize, 0), shaderSlot(.cracks));
    try std.testing.expectEqual(@as(?usize, null), shaderSlot(@enumFromInt(9)));
    try std.testing.expectEqual(@as(u8, 9), Material.glow(white, 2, 7, 1).pad);
    try std.testing.expectEqual(@as(u8, max_pad), Material.glow(white, 2, 100, 1).pad);
    const C = extern struct { a: [4]f32, b: [4]f32 };
    const m = Material.custom(@enumFromInt(first_custom), C{ .a = .{ 1, 2, 3, 4 }, .b = .{ 5, 6, 7, 8 } }, 1, null);
    try std.testing.expectEqual(@as(f32, 6), m.params[5]);
}

test "every built-in read from its hand-written layout's block equals its constructor" {
    const c: draw.Color = .{ .r = 255, .g = 51, .b = 0, .a = 102 };
    const e: draw.Color = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    const rgba = Material.color(c);
    const edge = Material.color(e);
    const tex: Texture = .{ .handle = @ptrFromInt(64), .width = 4, .height = 4 };
    const Value = struct { []const u8, []const f32 };
    const Case = struct { name: []const u8, values: []const Value, texture: ?Texture = null, want: Material };
    const cases = [_]Case{
        .{ .name = "flash", .values = &.{ .{ "amount", &.{0.5} }, .{ "color", &rgba } }, .want = .flash(c, 0.5) },
        .{ .name = "tint", .values = &.{ .{ "amount", &.{1} }, .{ "mode", &.{1} }, .{ "color", &rgba } }, .want = .tint(c, .add) },
        .{ .name = "outline", .values = &.{ .{ "width", &.{2.5} }, .{ "color", &rgba } }, .want = .outline(c, 2.5) },
        .{ .name = "dissolve", .values = &.{ .{ "threshold", &.{0.3} }, .{ "edge_width", &.{0.1} }, .{ "cell", &.{4} }, .{ "edge", &rgba } }, .want = .dissolve(0.3, c, 0.1, 4) },
        .{ .name = "palette", .values = &.{.{ "row", &.{2} }}, .texture = tex, .want = .palette(tex, 2) },
        .{ .name = "grayscale", .values = &.{.{ "amount", &.{0.75} }}, .want = .grayscale(0.75) },
        .{ .name = "glow", .values = &.{ .{ "amount", &.{0.8} }, .{ "core", &.{2} }, .{ "soft", &.{5} }, .{ "color", &rgba } }, .want = .glow(c, 2, 5, 0.8) },
        .{ .name = "cracks", .values = &.{ .{ "damage", &.{0.6} }, .{ "offset_x", &.{3} }, .{ "offset_y", &.{-2} }, .{ "ink", &rgba }, .{ "edge", &edge } }, .texture = tex, .want = .cracks(tex, 0.6, c, e, .{ 3, -2 }) },
    };
    try std.testing.expectEqual(layouts.builtins.len, cases.len);
    for (cases) |case| {
        const b = layouts.builtin(case.name).?;
        var block: [16]f32 = b.block;
        for (case.values) |v| {
            const member = b.layout.member(v[0]).?;
            @memcpy(block[member.offset / 4 ..][0..v[1].len], v[1]);
        }
        const got = fromBlock(@enumFromInt(b.id), @ptrCast(&block), 0, case.texture);
        if (!got.eql(&case.want)) {
            std.debug.print("built-in '{s}': pad {d} params {any}, wanted pad {d} params {any}\n", .{ case.name, got.pad, got.params, case.want.pad, case.want.params });
            return error.TestUnexpectedResult;
        }
    }
}
