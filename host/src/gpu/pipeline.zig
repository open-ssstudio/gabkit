const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const device_api = @import("device.zig");
const batch = @import("batch.zig");
const materials = @import("materials.zig");
const Vertex = batch.Vertex;

pub fn shader(device: device_api.Device, files: [2][]const u8, stage: sdl.SDL_GPUShaderStage, samplers: u32, uniforms: u32, storage: u32) !*sdl.SDL_GPUShader {
    const bytes = files[@intFromBool(device.metal)];
    return sdl.SDL_CreateGPUShader(device.handle, &.{
        .code_size = bytes.len,
        .code = bytes.ptr,
        .entrypoint = if (device.metal) "main0" else "main",
        .format = if (device.metal) sdl.SDL_GPU_SHADERFORMAT_MSL else sdl.SDL_GPU_SHADERFORMAT_SPIRV,
        .stage = stage,
        .num_samplers = samplers,
        .num_uniform_buffers = uniforms,
        .num_storage_buffers = storage,
    }) orelse error.ShaderCreation;
}

const sprite_blends = std.enums.values(batch.SpritePipeline);
const straight_slot = sprite_blends.len;

/// Pipelines of one material shader: world sprites by `[array][straight]`, sprite layers and particle layers by `[straight]`,
/// a UI node's material under a soft mask by `[array]` (straight-alpha only; built with the masks), and a UI text's glyphs
/// by `[masked]` (the glyph variants; the masked one is built with the masks).
pub const MaterialPipes = struct {
    world: [2][2]?*sdl.SDL_GPUGraphicsPipeline = @splat(@splat(null)),
    masked: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    glyph: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    instanced: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    particles: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
};

/// Tests only: `Set.addMaterial` and `Set.addMaterialParticles` fail for this format, to prove a reload that fails in a later set restores the earlier ones.
pub var test_fail_format: if (builtin.is_test) ?sdl.SDL_GPUTextureFormat else void = if (builtin.is_test) null else {};

/// The built-in material shader of `registry`: its embedded build, or the one a live reload swapped in.
pub fn builtinFor(registry: *const materials.Registry) materials.Desc {
    if (comptime materials.live) return registry.builtin_desc orelse builtinMaterial();
    return builtinMaterial();
}

pub fn builtinMaterial() materials.Desc {
    return .{
        .name = "builtin",
        .abi = materials.abi,
        .fragment = host.shaders.sprite_material,
        .fragment_array = host.shaders.sprite_material_array,
        .fragment_straight = host.shaders.sprite_material_straight,
        .fragment_straight_array = host.shaders.sprite_material_straight_array,
        .fragment_masked_straight = host.shaders.sprite_material_masked_straight,
        .fragment_masked_straight_array = host.shaders.sprite_material_masked_straight_array,
        .fragment_glyph = host.shaders.sprite_material_glyph,
        .fragment_glyph_masked = host.shaders.sprite_material_glyph_masked,
        .samplers = 2,
    };
}

pub const Set = struct {
    /// One group per material shader (`materials.shaderSlot`), built only for the registered ones.
    materials: [materials.shader_slots]MaterialPipes = @splat(.{}),
    sprites: [2][sprite_blends.len + 1]?*sdl.SDL_GPUGraphicsPipeline = @splat(@splat(null)),
    /// `Filter.sharp` sprites by `[array][straight]` (premultiplied and additive share the first), and the vertex-less
    /// sprite layers by `[straight]`. Built by `initSharp` for a game that enabled the filter; null otherwise.
    sharp: [2][2]?*sdl.SDL_GPUGraphicsPipeline = @splat(@splat(null)),
    sharp_instanced: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// Vertex-less sprite layers: premultiplied-over, then straight-over.
    instanced: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// Vertex-less particle layers, in the same order.
    particles: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    glyph: ?*sdl.SDL_GPUGraphicsPipeline = null,
    /// UI runs under a soft mask: straight-alpha sprite, sprite on an array texture, glyph, then the vertex-less particle
    /// runs of a UI effect node, premultiplied-over (additive too) and straight-over, then the premultiplied sprite on a
    /// 2D and on an array texture (a UI 3D view; `maskedFor`).
    masked: [7]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// The masked variants of the materials exist (`initMaskedMaterials`): `addMaterial` builds them for a material registered later.
    masked_materials: bool = false,
    /// The UI text pipelines of the materials exist (`initMaterialGlyphs`): `addMaterial` builds them for a material
    /// registered or reloaded later, so a shader that gains its glyph variants in a live reload gets them too.
    material_glyphs: bool = false,
    /// Post-processing (`initPost`); all null for a game that never enables it.
    post: PostPipes = .{},
    /// Lighting (`initLight`, RGBA8 set only); null for a game that never enables it.
    light: LightPipes = .{},
    /// 2D shapes (`initShape`); null for a game that never enables them.
    shape: ?*sdl.SDL_GPUGraphicsPipeline = null,

    pub fn init(device: device_api.Device, format: sdl.SDL_GPUTextureFormat, registry: *const materials.Registry) !Set {
        const vs = try shader(device, .{ host.builtinShader("vertex")[0], host.builtinShader("vertex")[1] }, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const glyph = try shader(device, .{ host.builtinShader("glyph")[0], host.builtinShader("glyph")[1] }, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, glyph);

        const instanced_vs = try shader(device, host.builtinShader("sprite_instanced"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, instanced_vs);
        const particle_vs = try shader(device, host.builtinShader("sprite_particle"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, particle_vs);

        var set: Set = .{};
        errdefer set.deinit(device);
        const straight = over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA);
        for (
            &set.sprites,
            [_][2][]const u8{ host.builtinShader("sprite"), host.builtinShader("sprite_array") },
            [_][2][]const u8{ host.builtinShader("sprite_straight"), host.builtinShader("sprite_straight_array") },
            [_]bool{ false, true },
        ) |*sprites, shared_files, straight_files, array| {
            const fs = try shader(device, shared_files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            const raw = try shader(device, straight_files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, raw);
            for (sprite_blends) |blend| {
                sprites[@backingInt(blend)] = try create(device, vs, if (blend == .alpha) fs else raw, format, blendState(blend), true);
            }
            sprites[straight_slot] = try create(device, vs, raw, format, straight, true);
            if (array) {
                set.instanced[0] = try create(device, instanced_vs, fs, format, blendState(.alpha), false);
                set.instanced[1] = try create(device, instanced_vs, raw, format, straight, false);
                set.particles[0] = try create(device, particle_vs, fs, format, blendState(.alpha), false);
                set.particles[1] = try create(device, particle_vs, raw, format, straight, false);
            }
        }
        set.glyph = try create(device, vs, glyph, format, straight, true);
        if (registry.builtin) try set.addMaterial(device, format, 0, builtinFor(registry));
        for (registry.custom, 1..) |desc, slot| {
            if (desc) |d| try set.addMaterial(device, format, slot, d);
        }
        return set;
    }

    /// Builds the `Filter.sharp` sprite pipelines (`Drawer.enableSharp`): the material vertex stages, which carry the sprite's
    /// source bounds, with the sharp fragment shaders. Six pipelines per set. Once; atomic. Creating pipelines mid-frame
    /// breaks the compose rule.
    pub fn initSharp(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !void {
        device_api.Guard.pipelineCreation();
        if (set.sharp[0][0] != null) return;
        errdefer set.releaseSharp(device);
        const vs = try shader(device, host.builtinShader("vertex_material"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const instanced_vs = try shader(device, host.builtinShader("sprite_instanced_material"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, instanced_vs);
        const straight = over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA);
        for (
            &set.sharp,
            [_][2][]const u8{ host.builtinShader("sprite_sharp"), host.builtinShader("sprite_sharp_array") },
            [_][2][]const u8{ host.builtinShader("sprite_straight_sharp"), host.builtinShader("sprite_straight_sharp_array") },
            [_]bool{ false, true },
        ) |*pipes, shared_files, straight_files, array| {
            const fs = try shader(device, shared_files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            const raw = try shader(device, straight_files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, raw);
            pipes[0] = try create(device, vs, fs, format, blendState(.alpha), true);
            pipes[1] = try create(device, vs, raw, format, straight, true);
            if (array) {
                set.sharp_instanced[0] = try create(device, instanced_vs, fs, format, blendState(.alpha), false);
                set.sharp_instanced[1] = try create(device, instanced_vs, raw, format, straight, false);
            }
        }
    }

    /// Live shader reload: a new set for `format` with the same parts as `old` has (sharp, shapes, post, lighting, masks, particle
    /// materials), built from the shaders `builtinShader` gives now. Atomic: on an error nothing is left built. The caller releases `old`.
    pub fn rebuildLike(old: *const Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, registry: *const materials.Registry) !Set {
        var set = try init(device, format, registry);
        errdefer set.deinit(device);
        if (old.sharp[0][0] != null) try set.initSharp(device, format);
        if (old.shape != null) try set.initShape(device, format);
        if (old.post.composite != null) try set.initPost(device, format);
        if (old.light.point != null) try set.initLight(device, format) else if (old.light.apply != null) try set.initLightApply(device, format);
        if (old.masked[0] != null) try set.initMasked(device, format);
        if (old.masked_materials) try set.initMaskedMaterials(device, format, registry);
        if (old.masked[3] != null) try set.initMaskedParticles(device, format);
        for (old.materials) |pipes| {
            if (pipes.particles[0] != null) {
                try set.initMaterialParticles(device, format, registry);
                break;
            }
        }
        if (old.material_glyphs) try set.initMaterialGlyphs(device, format, registry);
        return set;
    }

    /// Builds the 2D shape pipeline (`Drawer.enableShapes`): the sprite vertex stage, the shape fragment shader (no samplers,
    /// no uniforms) and the premultiplied-over blend, which adds when the shader writes alpha 0.
    pub fn initShape(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !void {
        device_api.Guard.pipelineCreation();
        if (set.shape != null) return;
        const vs = try shader(device, host.builtinShader("vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const fs = try shader(device, host.builtinShader("shape"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
        set.shape = try create(device, vs, fs, format, blendState(.alpha), true);
    }

    /// Releases the shape pipeline. Call it before the device goes away.
    pub fn releaseShape(set: *Set, device: device_api.Device) void {
        if (set.shape) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        set.shape = null;
    }

    pub fn releaseSharp(set: *Set, device: device_api.Device) void {
        for (&set.sharp) |*row| for (row) |*p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        };
        for (&set.sharp_instanced) |*p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        }
    }

    /// Builds the soft-mask pipelines (`maskedFor`), once: the sprite texture, then a 2D and an array sampler per mask
    /// level, and one uniform block (shaders/mask.glsl). A game that never draws a mask never pays for them, so the drawer
    /// calls this at the first frame boundary with a masked UI layer; one built while composing is a violation. Atomic.
    /// The two masked particle pipelines are separate (`initMaskedParticles`): a masked game without UI particles skips them.
    /// The masked variants of materials are separate (`initMaskedMaterials`): a masked game with no material on a UI node skips them.
    pub fn initMasked(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !void {
        device_api.Guard.pipelineCreation();
        if (set.masked[0] != null) return;
        const vs = try shader(device, .{ host.builtinShader("vertex")[0], host.builtinShader("vertex")[1] }, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        var made: [5]?*sdl.SDL_GPUGraphicsPipeline = @splat(null);
        errdefer for (made) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        const straight = over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA);
        const files = [_][2][]const u8{ host.builtinShader("sprite_mask"), host.builtinShader("sprite_mask_array"), host.builtinShader("glyph_mask"), host.builtinShader("sprite_mask_premul"), host.builtinShader("sprite_mask_shared") };
        for (&made, files, 0..) |*slot, pair, i| {
            const fs = try shader(device, pair, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 5, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            slot.* = try create(device, vs, fs, format, if (i >= 3) blendState(.alpha) else straight, true);
        }
        set.masked[0..3].* = made[0..3].*;
        set.masked[5..7].* = made[3..5].*;
    }

    /// Builds the masked variants of every material in `registry` (`addMaterialMasked`), and from then on those of a material
    /// registered later by its `addMaterial`. Needs the masks (`initMasked`). The drawer calls it at the first frame boundary
    /// whose frame has a masked UI layer with a material table, or from `prepareMaskedMaterials`. Once; atomic.
    pub fn initMaskedMaterials(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, registry: *const materials.Registry) !void {
        device_api.Guard.pipelineCreation();
        std.debug.assert(set.masked[0] != null);
        if (set.masked_materials) return;
        errdefer set.releaseMaskedMaterials(device);
        if (registry.builtin) try set.addMaterialMasked(device, format, 0, builtinFor(registry));
        for (registry.custom, 1..) |desc, slot| {
            if (desc) |d| try set.addMaterialMasked(device, format, slot, d);
        }
        set.masked_materials = true;
    }

    /// Releases the pipelines of materials under a soft mask.
    pub fn releaseMaskedMaterials(set: *Set, device: device_api.Device) void {
        for (&set.materials) |*pipes| for ([_]*?*sdl.SDL_GPUGraphicsPipeline{ &pipes.masked[0], &pipes.masked[1], &pipes.glyph[1] }) |p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        };
        set.masked_materials = false;
    }

    /// Builds the pipelines a UI node's material draws with under a soft mask (`MaterialPipes.masked`): the material vertex
    /// stage with the `-DMATERIAL_MASKED` fragment variants of `desc`, whose samplers are the sprite, the material's second
    /// texture and the four mask ones, with the material's parameters at uniform 0 and the mask block at 1. A shader without the
    /// variants gets none, and a mask over it fails the frame. Needs the slot's `addMaterial` and the masks (`initMasked`); once; atomic.
    pub fn addMaterialMasked(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, slot: usize, desc: materials.Desc) !void {
        device_api.Guard.pipelineCreation();
        std.debug.assert(set.masked[0] != null and set.materials[slot].world[0][0] != null);
        const pipes = &set.materials[slot];
        if (pipes.masked[0] != null) return;
        const straight = desc.fragment_masked_straight orelse return;
        const straight_array = desc.fragment_masked_straight_array orelse return;
        errdefer for ([_]*?*sdl.SDL_GPUGraphicsPipeline{ &pipes.masked[0], &pipes.masked[1], &pipes.glyph[1] }) |p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        };
        const vs = try shader(device, host.builtinShader("vertex_material"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        for (&pipes.masked, [_]materials.Code{ straight, straight_array }) |*slot_pipe, code| {
            const fs = try shader(device, code, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 6, 2, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            slot_pipe.* = try create(device, vs, fs, format, over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA), true);
        }
        try set.addGlyphMasked(device, format, vs, slot, desc);
    }

    /// Builds the vertex-less particle pipelines of a UI effect node under a soft mask (`maskedFor`): premultiplied-over
    /// and additive, then straight-over. Needs the mask uniform block, so it follows `initMasked`. Once; atomic.
    pub fn initMaskedParticles(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !void {
        device_api.Guard.pipelineCreation();
        std.debug.assert(set.masked[0] != null);
        if (set.masked[3] != null) return;
        const particle_vs = try shader(device, host.builtinShader("sprite_particle"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, particle_vs);
        var made: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null);
        errdefer for (made) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        const files = [_][2][]const u8{ host.builtinShader("sprite_mask_shared"), host.builtinShader("sprite_mask_array") };
        for (&made, files, 0..) |*slot, pair, i| {
            const fs = try shader(device, pair, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 5, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            slot.* = try create(device, particle_vs, fs, format, if (i == 0) blendState(.alpha) else over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA), false);
        }
        set.masked[3..5].* = made;
    }

    pub fn releaseMaskedParticles(set: *Set, device: device_api.Device) void {
        for (set.masked[3..5]) |*p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        }
    }

    pub fn releaseMasked(set: *Set, device: device_api.Device) void {
        for (&set.masked) |*p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        }
        set.releaseMaskedMaterials(device);
    }

    /// Builds the pipelines of material shader `slot`. Creating a pipeline inside a frame breaks the compose rule
    /// (`Guard`), so the drawer calls this at registration, at init and from `warm`.
    pub fn addMaterial(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, slot: usize, desc: materials.Desc) !void {
        device_api.Guard.pipelineCreation();
        std.debug.assert(set.materials[slot].world[0][0] == null);
        if (comptime builtin.is_test) if (test_fail_format == format) return error.InjectedPipelineFailure;
        // Atomic: a failure halfway releases what this call built.
        errdefer set.removeMaterial(device, slot);
        // Material pipelines have their own vertex variants (GABKIT_MATERIAL): they carry the region bounds and the
        // padding, so the default sprite pipelines and their shaders are unchanged by materials.
        const vs = try shader(device, host.builtinShader("vertex_material"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const instanced_vs = try shader(device, host.builtinShader("sprite_instanced_material"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, instanced_vs);
        const pipes = &set.materials[slot];
        for (0..2) |array| for (0..2) |straight| {
            const code = switch (array * 2 + straight) {
                0 => desc.fragment,
                1 => desc.fragment_straight orelse continue,
                2 => desc.fragment_array,
                else => desc.fragment_straight_array orelse continue,
            };
            const fs = try shader(device, code, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, desc.samplers, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            const blend = if (straight == 1) over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA) else blendState(.alpha);
            pipes.world[array][straight] = try create(device, vs, fs, format, blend, true);
            if (array == 1) {
                pipes.instanced[straight] = try create(device, instanced_vs, fs, format, blend, false);
            }
        };
        if (set.masked_materials) try set.addMaterialMasked(device, format, slot, desc);
        if (set.material_glyphs) try set.addMaterialGlyph(device, format, slot, desc);
    }

    /// Builds the pipelines a UI text draws material shader `slot` with (`MaterialPipes.glyph`): the glyph variant, and its
    /// masked one once the set has masked materials. Separate from `addMaterial`, like the particle pipelines: a game that
    /// never puts a material on a text never pays for them. The drawer builds them at the first frame boundary with such a
    /// text (or `Drawer.prepareTextMaterials`) and, once built (`material_glyphs`), `addMaterial` builds them for every later
    /// material, and `rebuildLike` for every later format. Needs the slot's `addMaterial` first. A shader without the glyph variants gets none. Once per slot; atomic.
    pub fn addMaterialGlyph(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, slot: usize, desc: materials.Desc) !void {
        device_api.Guard.pipelineCreation();
        std.debug.assert(set.materials[slot].world[0][0] != null);
        const pipes = &set.materials[slot];
        if (pipes.glyph[0] != null) return;
        const code = desc.fragment_glyph orelse return;
        errdefer set.removeMaterialGlyph(device, slot);
        const vs = try shader(device, host.builtinShader("vertex_material"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const fs = try shader(device, code, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, desc.samplers, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
        pipes.glyph[0] = try create(device, vs, fs, format, over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA), true);
        if (set.masked_materials) try set.addGlyphMasked(device, format, vs, slot, desc);
    }

    /// The masked glyph pipeline of `slot`, when the set has both masked materials and the slot's glyph pipeline.
    fn addGlyphMasked(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, vs: *sdl.SDL_GPUShader, slot: usize, desc: materials.Desc) !void {
        const pipes = &set.materials[slot];
        if (pipes.glyph[0] == null or pipes.glyph[1] != null) return;
        const code = desc.fragment_glyph_masked orelse return;
        const fs = try shader(device, code, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 6, 2, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
        pipes.glyph[1] = try create(device, vs, fs, format, over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA), true);
    }

    /// `addMaterialGlyph` for every material shader the registry holds. Slots that have it are kept.
    pub fn initMaterialGlyphs(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, registry: *const materials.Registry) !void {
        errdefer set.releaseMaterialGlyphs(device);
        if (registry.builtin) try set.addMaterialGlyph(device, format, 0, builtinFor(registry));
        for (registry.custom, 1..) |desc, slot| {
            if (desc) |d| try set.addMaterialGlyph(device, format, slot, d);
        }
        set.material_glyphs = true;
    }

    /// Releases the glyph pipelines of material shader `slot`, for a shader that is unregistered or reloaded.
    pub fn removeMaterialGlyph(set: *Set, device: device_api.Device, slot: usize) void {
        for (&set.materials[slot].glyph) |*p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        }
    }

    /// Releases the glyph pipelines of every material shader.
    pub fn releaseMaterialGlyphs(set: *Set, device: device_api.Device) void {
        for (0..materials.shader_slots) |slot| set.removeMaterialGlyph(device, slot);
        set.material_glyphs = false;
    }

    /// Builds the particle-layer pipelines of material shader `slot` (`MaterialPipes.particles`): the array fragment shaders of
    /// `desc` behind `sprite-particle-material.vert`, so one compiled material draws sprite layers and particle layers alike. Separate
    /// from `addMaterial`: a game that never draws a material on a particle layer never pays for them. The drawer builds them at the
    /// first frame boundary with such a layer (or `Drawer.prepareParticleMaterials`) and, once built, for every later material and
    /// format. Needs the slot's `addMaterial` first. Once per slot; atomic.
    pub fn addMaterialParticles(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, slot: usize, desc: materials.Desc) !void {
        device_api.Guard.pipelineCreation();
        std.debug.assert(set.materials[slot].world[0][0] != null);
        const pipes = &set.materials[slot];
        if (pipes.particles[0] != null) return;
        if (comptime builtin.is_test) if (test_fail_format == format) return error.InjectedPipelineFailure;
        errdefer set.removeMaterialParticles(device, slot);
        const particle_vs = try shader(device, host.builtinShader("sprite_particle_material"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, particle_vs);
        for (0..2) |straight| {
            const code = if (straight == 1) (desc.fragment_straight_array orelse continue) else desc.fragment_array;
            const fs = try shader(device, code, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, desc.samplers, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            const blend = if (straight == 1) over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA) else blendState(.alpha);
            pipes.particles[straight] = try create(device, particle_vs, fs, format, blend, false);
        }
    }

    /// `addMaterialParticles` for every material shader the registry holds (the built-ins and the custom ones). Slots that have it are kept.
    pub fn initMaterialParticles(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, registry: *const materials.Registry) !void {
        errdefer set.releaseMaterialParticles(device);
        if (registry.builtin) try set.addMaterialParticles(device, format, 0, builtinFor(registry));
        for (registry.custom, 1..) |desc, slot| {
            if (desc) |d| try set.addMaterialParticles(device, format, slot, d);
        }
    }

    pub fn removeMaterialParticles(set: *Set, device: device_api.Device, slot: usize) void {
        for (&set.materials[slot].particles) |*p| {
            if (p.*) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
            p.* = null;
        }
    }

    pub fn releaseMaterialParticles(set: *Set, device: device_api.Device) void {
        for (0..materials.shader_slots) |slot| set.removeMaterialParticles(device, slot);
    }

    /// Releases a slot built by `addMaterial` (also after it failed halfway).
    pub fn removeMaterial(set: *Set, device: device_api.Device, slot: usize) void {
        releaseMaterialPipes(device, set.materials[slot]);
        set.materials[slot] = .{};
    }

    /// Releases every pipeline of one material shader. SDL defers the destruction until the commands that use it finish.
    pub fn releaseMaterialPipes(device: device_api.Device, pipes: MaterialPipes) void {
        for (pipes.world) |row| for (row) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (pipes.masked) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (pipes.glyph) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (pipes.instanced) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (pipes.particles) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
    }

    /// Live reload: builds material `slot` again from `desc` (and its particle pipelines when it had them) and returns the
    /// pipelines it replaced, which stay alive until the caller commits (`releaseMaterialPipes`) or rolls back
    /// (`restoreMaterial`). Atomic: on failure the old pipelines are still the slot's.
    pub fn stageMaterial(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat, slot: usize, desc: materials.Desc) !MaterialPipes {
        const old = set.materials[slot];
        set.materials[slot] = .{};
        set.addMaterial(device, format, slot, desc) catch |err| {
            set.materials[slot] = old;
            return err;
        };
        if (old.particles[0] != null) set.addMaterialParticles(device, format, slot, desc) catch |err| {
            set.removeMaterial(device, slot);
            set.materials[slot] = old;
            return err;
        };
        return old;
    }

    /// Undoes `stageMaterial`: drops the new pipelines and makes `old` the slot's again.
    pub fn restoreMaterial(set: *Set, device: device_api.Device, slot: usize, old: MaterialPipes) void {
        set.removeMaterial(device, slot);
        set.materials[slot] = old;
    }

    /// Builds the post-processing pipelines of this set's format: the composite and the pixel-art upscale. (The bloom's are the built-in effect's,
    /// `defaults/bloom.zig`.) Pieces that exist are kept, so a lit-only game can enable post later. Atomic: a failure releases what this call built.
    /// Creating pipelines mid-frame breaks the compose rule.
    pub fn initPost(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !void {
        device_api.Guard.pipelineCreation();
        if (set.post.composite != null) return;
        const vs = try shader(device, host.builtinShader("post_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        var made: PostPipes = .{};
        errdefer made.deinit(device);
        const composite = try shader(device, host.builtinShader("post_composite"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 3, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, composite);
        made.composite = try create(device, vs, composite, format, .{}, false);
        const upscale = try shader(device, host.builtinShader("post_upscale"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, upscale);
        made.upscale = try create(device, vs, upscale, format, .{}, false);
        set.post.composite = made.composite;
        set.post.upscale = made.upscale;
    }

    /// Builds the lighting pipelines for `format`, the format of the world and light targets (RGBA8, or RGBA16F in the HDR
    /// set): the point light quad, drawn additively into the light target, and the multiply of the light target onto the world.
    pub fn initLight(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !void {
        device_api.Guard.pipelineCreation();
        if (set.light.point != null) return;
        const vs = try shader(device, host.builtinShader("vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const point_fs = try shader(device, host.builtinShader("light_point"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, point_fs);
        const post_vs = try shader(device, host.builtinShader("post_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, post_vs);
        const apply_fs = try shader(device, host.builtinShader("light_apply"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, apply_fs);
        var made: LightPipes = .{};
        errdefer made.deinit(device);
        made.point = try create(device, vs, point_fs, format, additive, true);
        made.apply = try applyPipeline(device, post_vs, apply_fs, format);
        set.light = made;
    }

    /// Builds only the light multiply for `format`, for the set of a window's swapchain: a lit bracket with post off multiplies
    /// into the primary pass. The point light quads draw into the light target, so that set needs nothing else.
    pub fn initLightApply(set: *Set, device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !void {
        device_api.Guard.pipelineCreation();
        if (set.light.apply != null) return;
        const post_vs = try shader(device, host.builtinShader("post_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, post_vs);
        const apply_fs = try shader(device, host.builtinShader("light_apply"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, apply_fs);
        set.light.apply = try applyPipeline(device, post_vs, apply_fs, format);
    }

    /// Multiply: result = light * world, world alpha kept.
    fn applyPipeline(device: device_api.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
        const zero = sdl.SDL_GPU_BLENDFACTOR_ZERO;
        return create(device, vs, fs, format, .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_DST_COLOR,
            .dst_color_blendfactor = zero,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = zero,
            .dst_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        }, false);
    }

    pub fn deinit(set: Set, device: device_api.Device) void {
        set.post.deinit(device);
        set.light.deinit(device);
        if (set.shape) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (set.materials) |pipes| releaseMaterialPipes(device, pipes);
        for (set.sprites) |sprites| {
            for (sprites) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        }
        for (set.sharp) |sharp| {
            for (sharp) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        }
        for (set.sharp_instanced) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (set.instanced) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (set.particles) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        if (set.glyph) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (set.masked) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
    }

    pub fn bindAll(set: Set, pass: *sdl.SDL_GPURenderPass) void {
        set.post.bindAll(pass);
        set.light.bindAll(pass);
        if (set.shape) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        for (set.materials) |pipes| {
            for (pipes.world) |row| for (row) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
            for (pipes.instanced) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
            for (pipes.particles) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        }
        for (set.sprites) |sprites| {
            for (sprites) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        }
        for (set.sharp) |sharp| {
            for (sharp) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        }
        for (set.sharp_instanced) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        for (set.instanced) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        for (set.particles) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        if (set.glyph) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        for (set.masked) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
    }

    /// The pipeline of a UI node's material run under a soft mask (`Run.mask`); the run is a straight-alpha quad run.
    pub fn maskedMaterialFor(set: Set, run: batch.Run, id: materials.MaterialId) *sdl.SDL_GPUGraphicsPipeline {
        if (run.sample == .glyph_linear or run.sample == .glyph_point) return set.materials[materials.shaderSlot(id).?].glyph[1].?; // checked by `Drawer.uiMaterialGlyph`
        std.debug.assert(run.straight_only and !run.instanced and !run.particles);
        return set.materials[materials.shaderSlot(id).?].masked[@intFromBool(run.array)].?;
    }

    /// The pipeline of a run drawn with a non-default material; the drawer checked that it exists (`Registry.supports`).
    pub fn forMaterial(set: Set, run: batch.Run, id: materials.MaterialId) *sdl.SDL_GPUGraphicsPipeline {
        const pipes = set.materials[materials.shaderSlot(id).?];
        const straight = @intFromBool(run.straight_only);
        if (run.sample == .glyph_linear or run.sample == .glyph_point) return pipes.glyph[0].?;
        if (run.particles) return pipes.particles[straight].?;
        if (run.instanced) return pipes.instanced[straight].?;
        return pipes.world[@intFromBool(run.array)][straight].?;
    }

    /// The pipeline of a UI run under a soft mask (`Run.mask`); null for a run no mask shader covers.
    pub fn maskedFor(set: Set, run: batch.Run) ?*sdl.SDL_GPUGraphicsPipeline {
        if (run.mask[0] == 0 or run.light or run.shape) return null;
        if (run.particles) return set.masked[3 + @as(usize, @intFromBool(run.straight_only))];
        if (run.instanced) return null;
        return switch (run.sample) {
            .glyph_linear, .glyph_point => set.masked[2],
            // `Batch.quad` draws a masked run nearest, never sharp.
            .sprite_sharp, .sprite_mip_sharp => unreachable,
            // The premultiplied pipeline (a UI 3D view's texture); the other blends have no mask shader.
            .sprite_linear, .sprite_point, .sprite_mip_point, .sprite_mip_linear => if (run.straight_only)
                set.masked[@intFromBool(run.array)]
            else if (run.sprite_pipeline == .alpha)
                set.masked[5 + @as(usize, @intFromBool(run.array))]
            else
                null,
        };
    }

    pub fn forRun(set: Set, run: batch.Run) *sdl.SDL_GPUGraphicsPipeline {
        if (run.light) return set.light.point.?;
        if (run.shape) return set.shape.?;
        if (run.particles) return set.particles[@intFromBool(run.straight_only)].?;
        if (run.instanced) return (if (run.sample.isSharp()) set.sharp_instanced else set.instanced)[@intFromBool(run.straight_only)].?;
        return switch (run.sample) {
            .glyph_linear, .glyph_point => set.glyph.?,
            // `Batch.quad` leaves only the alpha family sharp, so the pipeline is the straight or the shared one.
            .sprite_sharp, .sprite_mip_sharp => set.sharp[@intFromBool(run.array)][@intFromBool(run.straight_only)].?,
            .sprite_linear, .sprite_point, .sprite_mip_point, .sprite_mip_linear => set.sprites[@intFromBool(run.array)][if (run.straight_only) straight_slot else @backingInt(run.sprite_pipeline)].?,
        };
    }
};

/// The pipelines of the post chain: the fused composite (also the resolve pass of pixel-art mode, from the RGBA8 set) and the pixel-art upscale.
pub const PostPipes = struct {
    composite: ?*sdl.SDL_GPUGraphicsPipeline = null,
    upscale: ?*sdl.SDL_GPUGraphicsPipeline = null,

    fn all(post: PostPipes) [2]?*sdl.SDL_GPUGraphicsPipeline {
        return .{ post.composite, post.upscale };
    }

    pub fn deinit(post: PostPipes, device: device_api.Device) void {
        for (post.all()) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
    }

    pub fn bindAll(post: PostPipes, pass: *sdl.SDL_GPURenderPass) void {
        for (post.all()) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
    }
};

/// The pipelines of the lighting passes: the additive point light quad and the multiply onto the world.
pub const LightPipes = struct {
    point: ?*sdl.SDL_GPUGraphicsPipeline = null,
    apply: ?*sdl.SDL_GPUGraphicsPipeline = null,

    pub fn deinit(light: LightPipes, device: device_api.Device) void {
        for ([_]?*sdl.SDL_GPUGraphicsPipeline{ light.point, light.apply }) |p|
            if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
    }

    pub fn bindAll(light: LightPipes, pass: *sdl.SDL_GPURenderPass) void {
        for ([_]?*sdl.SDL_GPUGraphicsPipeline{ light.point, light.apply }) |p|
            if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
    }
};

/// A point-light batch that samples the pre-light stage's optional polar atlas.
pub fn pointOcclusion(device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
    device_api.Guard.pipelineCreation();
    const vs = try shader(device, host.builtinShader("vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
    defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
    const fs = try shader(device, host.builtinShader("light_point_occluded"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
    defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
    return create(device, vs, fs, format, additive, true);
}

/// One plus one on every channel: the bloom upsample and the point lights.
pub const additive: sdl.SDL_GPUColorTargetBlendState = .{
    .enable_blend = true,
    .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
    .dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
    .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
    .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
    .dst_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
    .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
};

fn create(device: device_api.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, blend: sdl.SDL_GPUColorTargetBlendState, vertex_input: bool) !*sdl.SDL_GPUGraphicsPipeline {
    const streams = [_]sdl.SDL_GPUVertexBufferDescription{.{
        .slot = 0,
        .pitch = @sizeOf(Vertex),
        .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX,
    }};
    const glyph = @offsetOf(Vertex, "glyph");
    const attrs = [_]sdl.SDL_GPUVertexAttribute{
        .{ .location = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "xy") },
        .{ .location = 1, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "uv") },
        .{ .location = 2, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = @offsetOf(Vertex, "tint") },
        .{ .location = 3, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = glyph + @offsetOf(batch.GlyphStyle, "mode") },
        .{ .location = 7, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UINT, .offset = glyph },
        .{ .location = 4, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = @offsetOf(Vertex, "glyph") + 16 },
        .{ .location = 5, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = @offsetOf(Vertex, "glyph") + 32 },
        .{ .location = 6, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = @offsetOf(Vertex, "glyph") + 48 },
    };
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format, .blend_state = blend }};
    device_api.bump(&device_api.counters.pipelines_created, 1);
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .vertex_input_state = if (!vertex_input) .{} else .{
            .vertex_buffer_descriptions = &streams,
            .num_vertex_buffers = streams.len,
            .vertex_attributes = &attrs,
            .num_vertex_attributes = attrs.len,
        },
        .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
    }) orelse error.PipelineCreation;
}

fn blendState(blend: batch.SpritePipeline) sdl.SDL_GPUColorTargetBlendState {
    const one = sdl.SDL_GPU_BLENDFACTOR_ONE;
    return switch (blend) {
        .alpha => over(one),
        .replace => .{},
        .reverse_subtract => .{
            .enable_blend = true,
            .src_color_blendfactor = one,
            .dst_color_blendfactor = one,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_REVERSE_SUBTRACT,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ZERO,
            .dst_alpha_blendfactor = one,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        },
        .red_only, .green_only, .blue_only => .{
            .enable_color_write_mask = true,
            .color_write_mask = switch (blend) {
                .red_only => sdl.SDL_GPU_COLORCOMPONENT_R,
                .green_only => sdl.SDL_GPU_COLORCOMPONENT_G,
                .blue_only => sdl.SDL_GPU_COLORCOMPONENT_B,
                else => unreachable,
            },
        },
    };
}

fn over(src: sdl.SDL_GPUBlendFactor) sdl.SDL_GPUColorTargetBlendState {
    const inv_alpha = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    return .{
        .enable_blend = true,
        .src_color_blendfactor = src,
        .dst_color_blendfactor = inv_alpha,
        .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
        .dst_alpha_blendfactor = inv_alpha,
        .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
    };
}
