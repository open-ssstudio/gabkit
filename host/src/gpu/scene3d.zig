//! The 3D layer of the drawer (docs/3d.md "Renderer"): GPU meshes, the draw-list builder (frustum culling, sorting,
//! instancing), the PBR and billboard pipelines and the scene render pass. 3D is a layer in the frame, not a mode:
//! `Layer.scene3d` breaks the active 2D pass, draws the scene with a depth buffer, and the 2D layers after it resume the
//! same target on top. The CPU half (`addScene`) needs no GPU, so a `HeadlessDrawer` runs and tests it.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const draw = host.ui.draw;
const gk_mesh = @import("gk_mesh");
const g3 = @import("gk_scene3d");
const gk_rng = @import("gk_rng");
const dev = @import("device.zig");
const lights3d = @import("lights3d.zig");
const wet3d = @import("wet3d.zig");
const batch = @import("batch.zig");
const pipeline = @import("pipeline.zig");
const builtin_shaders = @import("builtin_shaders.zig");
const hooks = @import("hooks3d.zig");
const hdr_format = @import("post.zig").hdr_format;
const profiler = @import("../profiler.zig");
const hostlog = @import("../log.zig");
const gpu_timing = dev.gpu_timing;

pub const Texture = batch.Texture;
pub const Filter = batch.Filter;
pub const Mat4 = g3.Mat4;
pub const Vec3 = g3.Vec3;
pub const Camera = g3.Camera;
pub const Wet3d = wet3d.Wet3d;
pub const WetOcclusion3d = wet3d.Occlusion;
/// How much of the wet look is drawn: `full` has puddles, ripples and the rain map, `cheap` only darkens and glosses the surfaces.
pub const WetQuality3d = wet3d.Quality;
pub const OcclusionRefresh3d = wet3d.Refresh;
pub const WetPuddles3d = wet3d.Puddles;
pub const WetStamp3d = wet3d.Stamp;
pub const WetPool3d = wet3d.Pool;

/// GPU slots in flight; the drawer asserts it matches its own.
pub const slots = 3;
/// UI 3D views one frame can render.
pub const max_views = 8;
const max_depth_targets = 12;
/// Primitives one loaded model may hold (every node's primitives counted): the sort key gives them 13 bits.
const max_prims = 8191;
/// Bucket of a view texture's sides: a view that tweens its size reallocates once per bucket, not once per frame.
const view_bucket = 64;
pub const depth_format = sdl.SDL_GPU_TEXTUREFORMAT_D32_FLOAT;
/// The most bytes of VAT atlas one `loadVat` takes: the guaranteed minimum `maxStorageBufferRange` of Vulkan (128 MiB; Metal
/// and D3D12 allow more). The atlas is read from a storage buffer (docs/3d.md "VAT crowds"), so this is the device limit.
const default_max_vat_bytes: usize = 128 << 20;
const record_floats = 24;
/// A skinned model's default culling margin, as a fraction of its bind pose's longest edge (`State.setSkinMargin`).
pub const default_skin_margin = 0.25;

/// A loaded model: every mesh primitive of a GKMS file with its node transform baked in. The low 16 bits are the slot
/// plus one (so 0 is never valid) and the high 16 bits count the slot's unloads: an id of an unloaded model never matches
/// the model that later reuses its slot, and `addScene` skips it.
pub const MeshId = enum(u32) { _ };

/// What a scene does to the target before drawing. Depth is always cleared (to 0: reversed-Z); `color_depth` also clears
/// the whole target, not only the viewport.
///
/// `fog` is `color_depth` with the colour of the scene's `distance_fog`, encoded exactly as the shaders encode a fully fogged
/// surface on this target (sRGB on an 8-bit target, gamma 2.2 on the HDR world, nothing for `Lighting.output = .linear`), so the
/// background and the fogged horizon are one colour on screen through the tonemap and the grade (docs/3d.md "Distance fog").
/// Without a `distance_fog` it only clears depth, like `.depth`.
pub const Clear = union(enum) { none, depth, color_depth: draw.Color, fog };

pub const Sun = struct {
    /// The direction the light travels (from the sun to the scene). Need not be normalised.
    direction: [3]f32 = .{ -0.4, -1.0, -0.3 },
    color: [3]f32 = .{ 1, 1, 1 },
    /// 1 lights a white diffuse surface facing the sun to exactly 1.
    intensity: f32 = 1,
    /// How dark the sun's shadow is, 0 to 1 (clamped; docs/3d.md "Shadow strength"). 1 is the full shadow, 0.5 lights a shadowed
    /// surface with half of the sun, 0 shows no sun shadow at all. Needs `Scene3d.shadows`.
    shadow_strength: f32 = 1,
};

pub const Ambient = union(enum) {
    flat: [3]f32,
    /// Light from above and from below, blended by the normal's (or the reflection's) world Y.
    hemisphere: struct { sky: [3]f32, ground: [3]f32 },
};

/// How the shader writes its colour. `.srgb` (the default) encodes the linear result: clamped sRGB on an 8-bit target, and
/// on an RGBA16F target (the HDR world) unclamped gamma 2.2, which the post composite decodes and tonemaps. `.linear` writes
/// linear radiance unencoded; keep `.srgb` in an HDR world.
pub const Output = enum { srgb, linear };

pub const Lighting = struct {
    sun: ?Sun = .{},
    ambient: Ambient = .{ .flat = .{ 0.15, 0.15, 0.15 } },
    output: Output = .srgb,
};

/// Which shadow maps an instance casts into (docs/host.md "3D scenes", "Shadow casters per instance"): one bit per sun
/// cascade (`cascade0` is the nearest the camera) and one for every point and spot light map. A map whose bit is clear skips
/// the instance before any frustum test. The default, `.all`, casts everywhere, as before the mask existed. Only shadow maps
/// read it: the colour pass and the occlusion map (`occluder`) do not.
pub const CastMask = packed struct(u8) {
    cascade0: bool = true,
    cascade1: bool = true,
    cascade2: bool = true,
    cascade3: bool = true,
    /// Point and spot light maps.
    local: bool = true,
    _pad: u3 = 0,

    pub const all: CastMask = .{};
    pub const none: CastMask = .{ .cascade0 = false, .cascade1 = false, .cascade2 = false, .cascade3 = false, .local = false };
    /// The nearest cascade only: a far crowd member, whose shadow is a few texels in the far cascades, still shadows the
    /// ground near the camera.
    pub const near_only: CastMask = .{ .cascade1 = false, .cascade2 = false, .cascade3 = false, .local = false };
    /// Every cascade, no point or spot map.
    pub const sun_only: CastMask = .{ .local = false };

    /// The bit of sun cascade `k` (0 to `lights3d.max_cascades - 1`), and of the local light maps.
    fn cascadeBit(k: u32) u8 {
        std.debug.assert(k < lights3d.max_cascades);
        return @as(u8, 1) << @intCast(k);
    }
    const local_bit: u8 = 1 << 4;
};

/// A coloured outline around an instance (docs/3d.md "Outline and see-through silhouette"): the instance is drawn once more, a little larger on
/// the screen, behind itself. The width is in logical pixels of the scene's viewport, so it looks the same at any render scale, any distance
/// and any field of view. The colour is linear, with alpha. A width of 0 or less, or a colour with no alpha, draws nothing.
pub const Outline = struct {
    /// Linear colour with alpha.
    color: [4]f32 = .{ 0, 0, 0, 1 },
    /// Thickness in logical pixels.
    width: f32 = 2,
};

/// A flat colour where the instance is hidden behind other geometry (docs/3d.md "Outline and see-through silhouette"): the part of the
/// instance that fails the depth test is drawn in `color` (linear, with alpha). A colour with no alpha draws nothing.
pub const Silhouette = struct {
    /// Linear colour with alpha.
    color: [4]f32 = .{ 1, 1, 1, 0.5 },
};

/// A soft dark ellipse on the ground under a character or a card (docs/3d.md "Blob shadows"): a cheap stand-in for a shadow map. Every
/// blob of a scene is drawn in one draw, after the opaque draws and before the blended ones. It is a flat quad at the ground height, so it is for
/// flat ground. A blob darkens what is under it (the ground and anything else that passes the depth test), the fog thins it with the distance,
/// and where blobs overlap they darken each other (they multiply, like two shadows would).
pub const Blob = struct {
    /// Half sizes along the blob's own x and z axes. For `Instance.blob` and `VatInstance.blob` they are in the instance's own units (they grow with
    /// the instance's horizontal scale); for `Billboard.blob` and `BlobShadow` they are metres.
    radius: [2]f32 = .{ 0.5, 0.5 },
    /// A right-handed turn about the world +Y axis in radians, the engine's own (`Quat.fromAxisAngle(unit_y, yaw)` sends +x toward -z). For `Instance.blob` and `VatInstance.blob` it is added to the instance's
    /// heading (the world direction of its x axis), so a stretched blob follows the way the unit faces; for `Billboard.blob` and `BlobShadow` it is
    /// the world yaw.
    yaw: f32 = 0,
    /// How dark the centre is, from 0 (nothing) to 1 (black).
    opacity: f32 = 0.4,
    /// How much of the radius is a soft edge: 0 is a hard edge, 1 fades from the centre.
    softness: f32 = 0.6,
};

/// A blob shadow of `Scene3d.blob_shadows`: `Blob` at a world point. The point is on the ground: its y is the ground height there.
pub const BlobShadow = struct {
    /// A point on the ground: its y is the ground height there.
    position: [3]f32,
    /// The half size along x and z, before `yaw`.
    radius: [2]f32 = .{ 0.5, 0.5 },
    /// The right-handed turn about +Y, in radians.
    yaw: f32 = 0,
    /// The strength at the centre, from 0 to 1.
    opacity: f32 = 0.4,
    /// How much of the radius is a soft edge: 0 is hard, 1 fades from the centre.
    softness: f32 = 0.6,
};

pub const Instance = struct {
    mesh: MeshId,
    world: Mat4 = Mat4.identity,
    /// Multiplies the material's base colour and alpha (linear).
    tint: [4]f32 = .{ 1, 1, 1, 1 },
    /// Replace the material's (and its texture's) metallic and roughness for this instance.
    metallic: ?f32 = null,
    roughness: ?f32 = null,
    /// Added to the material's emissive (linear).
    emissive: [3]f32 = .{ 0, 0, 0 },
    /// The skin matrices of a model with skinned primitives (docs/3d.md "GPU skinning"): one column-major matrix per joint
    /// of the skin `skin_index` names, in the skin's joint order, in the space of the model's node hierarchy
    /// (`gk_anim3d.Instance.skinMatrices()`: joint model matrix times inverse bind), at least as many as the skin has
    /// joints. `world` places that space. Read during `addScene` only, so the slice may be reused afterwards.
    /// Null, or too short for the skin (or `skin_index` naming no skin): the model draws as it did before skinning, every
    /// skinned primitive in its bind pose with its node's transform, through the static pipeline.
    skin: ?[]const [16]f32 = null,
    /// Which skin of the file `skin` is the palette of. A skinned primitive of another skin is not drawn by this instance, so
    /// a model with several skins needs one instance per skin, each with its own palette; its static primitives draw with
    /// every one of them.
    skin_index: u32 = 0,
    /// Metres added on every side of the skinned bound for culling, overriding the model's margin
    /// (`State.setSkinMargin`). Animation can reach outside the bind pose, and the bound does not follow it.
    skin_margin: ?f32 = null,
    /// The instance is in the scene's occlusion map (`Wet3d.occlusion` or an effect's `Needs.occlusion`, docs/3d.md "Occlusion map"): what is
    /// under it is covered (rain stops at it, the ground under it stays dry). Mark roofs, awnings, canopies and walls; not the ground. Only
    /// static and skinned instances count (not VAT crowds).
    occluder: bool = false,
    /// A colour flash (docs/3d.md "Colour flash"): rgb and an amount, all 0 to 1 (clamped; a non-finite component is 0). After the
    /// lighting and the emissive, the shaded colour is mixed toward `rgb` by the amount, in linear radiance, before the fog and the
    /// output encoding, so a white or red hit flash needs no second texture. Amount 0 (the default) leaves the shading, the draw
    /// list and the output as they were. rgb and amount each reach the shader in 12 bits.
    flash: [4]f32 = .{ 0, 0, 0, 0 },
    /// Wading (docs/3d.md "Wading clip"): in a scene with `clip_height`, everything of this instance below that world height is clipped, in the
    /// colour pass, the shadow maps, the occlusion prepass and the occlusion map. Heroes, enemies and bosses standing in water opt in; props and
    /// terrain do not. Ignored (the instance draws whole) while the scene's `clip_height` is null or the drawer was not opted in to the wading clip or its device cannot clip (`Stats.wade_ignored`).
    wade: bool = false,
    /// The shadow maps this instance casts into (`CastMask`); every one by default.
    cast: CastMask = .all,
    /// An outline and a see-through silhouette, each one more draw per opaque primitive (docs/3d.md "Outline and see-through silhouette").
    /// Null, the default, draws neither and costs nothing. Alpha-tested and blended primitives are left out of both.
    outline: ?Outline = null,
    /// A flat colour where the instance is hidden behind geometry. Null draws none.
    silhouette: ?Silhouette = null,
    /// A blob shadow on the ground under the instance's origin, at `Scene3d.blob_ground` (docs/3d.md "Blob shadows"). Null draws none.
    blob: ?Blob = null,
};

/// A loaded vertex-animation texture (`Drawer.loadVat`): the baked clips of one skinned model. Like `MeshId`, the low 16 bits
/// are the slot plus one and the high 16 count the slot's unloads.
pub const VatId = enum(u32) { _ };

/// One crowd member (docs/3d.md "VAT crowds"): the model of `vat` at `world`, playing clip `clip` at `time` seconds, and
/// optionally a second clip at `blend_time` mixed in by `blend` (0 to 1). The game supplies the times; nothing here advances
/// them. A loop clip wraps its time and a one-shot clip holds its last frame. An out-of-range clip skips the instance. VAT
/// instances take the material's metallic and roughness and no emissive.
pub const VatInstance = struct {
    vat: VatId,
    world: Mat4 = Mat4.identity,
    tint: [4]f32 = .{ 1, 1, 1, 1 },
    clip: u32 = 0,
    time: f32 = 0,
    blend_clip: ?u32 = null,
    blend_time: f32 = 0,
    blend: f32 = 0,
    /// A colour flash, as `Instance.flash`.
    flash: [4]f32 = .{ 0, 0, 0, 0 },
    /// Wading, as `Instance.wade` (not to be confused with `clip`, the animation clip).
    wade: bool = false,
    /// The shadow maps this unit casts into, as `Instance.cast`: `.near_only` for a crowd whose far shadows are not worth their cost.
    cast: CastMask = .all,
    /// An outline and a see-through silhouette, as `Instance.outline` and `Instance.silhouette`.
    outline: ?Outline = null,
    /// A flat colour where the instance is hidden behind geometry. Null draws none.
    silhouette: ?Silhouette = null,
    /// A blob shadow under the unit, as `Instance.blob`. Null takes `Scene3d.crowd_blobs`, unless `cast` is `.none` (then none).
    blob: ?Blob = null,
};

pub const BillboardMode = enum {
    /// The quad faces the camera plane (screen aligned).
    camera,
    /// The quad turns around the world Y axis to face the camera and stays upright.
    axis_y,
    /// A sprite card standing on the ground (docs/3d.md "Sprite cards"): the quad turns around the world Y axis toward the eye
    /// position (the camera's forward direction for an orthographic camera) and leans back by the camera's pitch around its own
    /// right axis, so every card shares the camera's tilt and no card rolls. Height runs along the tilted up axis from the feet, so
    /// the bottom edge stays on the ground at pivot y = 0.
    card,
};

/// A sprite in the scene: a region of a texture on a quad that faces the camera, depth tested with the meshes. Unlit,
/// drawn in display colours. `blend = false` alpha-tests at 0.5 (opaque, writes depth); `blend = true` is straight alpha,
/// sorted back to front after the opaque pass, no depth write. Array textures are not supported.
pub const Billboard = struct {
    texture: Texture,
    /// Region in texels.
    src: draw.Rect,
    position: [3]f32,
    /// World size in metres.
    size: [2]f32,
    /// Where `position` sits on the quad, as fractions from its left and its bottom.
    pivot: [2]f32 = .{ 0.5, 0 },
    mode: BillboardMode = .camera,
    flip_x: bool = false,
    tint: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    blend: bool = false,
    /// `.sharp` draws `.point` here: the billboard shaders have no sharp variant.
    filter: Filter = .point,
    /// `.card` only: the lean in radians (positive tilts the top away from the eye) in place of the camera's pitch. Null, or a
    /// non-finite value: the camera's.
    pitch: ?f32 = null,
    /// A blob shadow on the ground under `position`, at `Scene3d.blob_ground` (docs/3d.md "Blob shadows"). Null draws none.
    blob: ?Blob = null,
    /// A colour flash (docs/3d.md "Colour flash"), as `tint` and the 2D `Sprite` flash are: rgb is the colour and alpha the weight. After
    /// the texture, the tint and the alpha test, the sprite's display colour is mixed toward `rgb` by `a / 255` (display colour
    /// space, not linear), before the fog. The sprite's own alpha is untouched. Alpha 0 (the default) changes nothing.
    flash: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 0 },
    /// A turn in the quad's own plane about `pivot`, in radians. Positive turns clockwise as the camera sees the front of the sprite,
    /// the same way as the 2D `Sprite.rotation`. It works in every mode and after `pitch`, `flip_x` and the pixel snap: the pivot stays
    /// where `position` puts it. Zero and a non-finite value draw the sprite as it was.
    roll: f32 = 0,
    /// Pixel-exact drawing for 2D-HD sprites (docs/3d.md "Pixel-exact billboards"). Null (the default) draws the sprite at `size`. A
    /// number draws it at exactly that many screen pixels per texel, with `size` ignored: the quad is `src.w * pixel_scale` by
    /// `src.h * pixel_scale` pixels at its real depth, whatever the camera's distance, field of view or pitch. The pivot is moved
    /// across the camera plane (never toward or away from it) so the quad's bottom left corner is on a pixel of the render target, and its
    /// feet are within a pixel of `position`: a sprite walking on the ground moves in whole pixels and keeps its depth. A `.card` without
    /// a `pitch` then lies in the camera's plane, not yawed toward the eye. Pixels are the units of the scene's viewport; a render scale below 1 or the
    /// pixel-art mode snaps to the world target's own pixels. A value that is not above zero, an empty `src`, a point at or behind the
    /// camera plane and an empty viewport draw the sprite at `size` instead.
    pixel_scale: ?f32 = null,
};

/// The axes a billboard's quad is built on, unit length: the quad's point (x, y) metres from the pivot is
/// `position + right * x + up * y`. Its normal is `right x up`.
pub const BillboardAxes = struct { right: Vec3, up: Vec3 };

/// What the billboard axes depend on: the camera's view axes and position. One value serves a whole scene.
pub const BillboardBasis = struct {
    right: Vec3,
    up: Vec3,
    to_camera: Vec3,
    eye: Vec3,
    ortho: bool,
    /// What `pixel_scale` billboards need; null until `withPixels`.
    pixel: ?PixelView = null,

    /// The screen a `pixel_scale` billboard is measured on: the centre of the viewport, the metres per pixel (per metre of depth for
    /// a perspective camera), and the render target's pixels per viewport pixel.
    pub const PixelView = struct { cx: f32, cy: f32, k: f32, grid: [2]f32 };

    pub fn of(camera: *const Camera) BillboardBasis {
        const view = camera.view;
        return .{
            .right = Vec3.init(view.m[0], view.m[4], view.m[8]),
            .up = Vec3.init(view.m[1], view.m[5], view.m[9]),
            .to_camera = Vec3.init(view.m[2], view.m[6], view.m[10]),
            .eye = camera.position() orelse Vec3.zero,
            .ortho = camera.projection == .ortho,
        };
    }

    /// The axes of `bb`: the one function the vertex builder and `pickBillboards` share.
    pub fn axes(basis: BillboardBasis, bb: *const Billboard) BillboardAxes {
        const flat = basis.unrolledAxes(bb);
        if (bb.roll == 0 or !std.math.isFinite(bb.roll)) return flat;
        const s = @sin(bb.roll);
        const c = @cos(bb.roll);
        return .{ .right = flat.right.scale(c).sub(flat.up.scale(s)), .up = flat.right.scale(s).add(flat.up.scale(c)) };
    }

    /// Whether `bb` asks for a usable `pixel_scale`.
    fn pixelScaled(bb: *const Billboard) bool {
        const scale = bb.pixel_scale orelse return false;
        return scale > 0 and std.math.isFinite(scale);
    }

    fn unrolledAxes(basis: BillboardBasis, bb: *const Billboard) BillboardAxes {
        const p = Vec3.init(bb.position[0], bb.position[1], bb.position[2]);
        switch (bb.mode) {
            .camera => return .{ .right = basis.right, .up = basis.up },
            .axis_y => {
                const to = if (basis.ortho) basis.to_camera else basis.eye.sub(p);
                return .{ .right = Vec3.unit_y.cross(to).normalize(basis.right), .up = Vec3.unit_y };
            },
            // A pixel-exact card without a pitch override lies in the camera's plane, so its edges stay on pixel rows and columns
            // whatever its yaw toward the eye would have been.
            .card => return if (pixelScaled(bb) and !(if (bb.pitch) |angle| std.math.isFinite(angle) else false))
                .{ .right = basis.right, .up = basis.up }
            else
                basis.cardAxes(p, bb.pitch),
        }
    }

    /// This basis for billboards with `pixel_scale`, drawn into `viewport` (pixels of the scene's layer) of a target that has `grid`
    /// pixels per viewport pixel on each axis (1 unless the world target is scaled). An empty viewport leaves `pixel` null, and
    /// those billboards keep their `size`.
    pub fn withPixels(basis: BillboardBasis, camera: *const Camera, viewport: g3.Viewport, grid: [2]f32) BillboardBasis {
        var out = basis;
        if (!(viewport.width > 0 and viewport.height > 0) or !std.math.isFinite(viewport.x + viewport.y + viewport.width + viewport.height)) return out;
        const k = switch (camera.projection) {
            .perspective => |p| 2 * @tan(p.fov_y * 0.5) / viewport.height,
            .ortho => |p| p.height / viewport.height,
        };
        const gx = if (grid[0] > 0 and std.math.isFinite(grid[0])) grid[0] else 1;
        const gy = if (grid[1] > 0 and std.math.isFinite(grid[1])) grid[1] else 1;
        out.pixel = .{ .cx = viewport.x + viewport.width * 0.5, .cy = viewport.y + viewport.height * 0.5, .k = k, .grid = .{ gx, gy } };
        return out;
    }

    /// Gives a `pixel_scale` billboard its pixel-exact `size` and `position` (see `Billboard.pixel_scale`); any other, and one the
    /// basis cannot resolve (see `withPixels`), is left as it is. The size is chosen so the quad's own axes, as they land on screen
    /// at the pivot, are `src` times `pixel_scale` pixels long: exact for a quad parallel to the camera plane (`.camera`, and `.card` without
    /// a `pitch`, which `axes` then puts in the camera's plane). The snap moves the quad's bottom left corner to a pixel of the
    /// target, so every texel covers whole pixels for a whole `pixel_scale`. The pivot is then within one pixel of the position
    /// (the same offset for every frame of one width); a rolled quad snaps its pivot. The one function the vertex builder, the
    /// culling and `pickBillboards` share.
    pub fn resolvePixels(basis: BillboardBasis, bb: *Billboard) void {
        const scale = bb.pixel_scale orelse return;
        const view = basis.pixel orelse return;
        const w_px = @abs(bb.src.w) * scale;
        const h_px = @abs(bb.src.h) * scale;
        if (!(scale > 0 and w_px > 0 and h_px > 0) or !std.math.isFinite(w_px + h_px)) return;
        const p = Vec3.init(bb.position[0], bb.position[1], bb.position[2]);
        const off = p.sub(basis.eye);
        const metres = if (basis.ortho) view.k else view.k * -basis.to_camera.dot(off);
        if (!(metres > 0) or !std.math.isFinite(metres)) return;
        const flat = basis.unrolledAxes(bb);
        const long_x = std.math.hypot(flat.right.dot(basis.right), flat.right.dot(basis.up));
        const long_y = std.math.hypot(flat.up.dot(basis.right), flat.up.dot(basis.up));
        if (!(long_x > 1e-3 and long_y > 1e-3)) return;
        const sx = view.cx + off.dot(basis.right) / metres;
        const sy = view.cy - off.dot(basis.up) / metres;
        // The pivot goes to a pixel and the corner sits a whole number of pixels from it: left edge on a pixel column, bottom edge on a
        // pixel row. Rounding the pivot and the offset apart keeps the offset the same while the pivot moves, and the pivot of a
        // sprite whose animation frames differ in width does not jump sideways.
        const turned = bb.roll != 0 and std.math.isFinite(bb.roll);
        const fx = if (turned) 0 else bb.pivot[0] * w_px * view.grid[0];
        const fy = if (turned) 0 else bb.pivot[1] * h_px * view.grid[1];
        const nx = (snapPixel(sx * view.grid[0]) - snapPixel(fx) + fx) / view.grid[0];
        const ny = (snapPixel(sy * view.grid[1]) + snapPixel(fy) - fy) / view.grid[1];
        if (!std.math.isFinite(nx + ny)) return;
        const moved = p.add(basis.right.scale((nx - sx) * metres)).sub(basis.up.scale((ny - sy) * metres));
        bb.position = .{ moved.x, moved.y, moved.z };
        bb.size = .{ w_px * metres / long_x, h_px * metres / long_y };
    }

    /// Rounds to the nearest whole pixel, a tie (half a pixel) up and a hair beyond it up too: a camera that follows a sprite keeps
    /// the sprite on exact halves, where a plain round would flip back and forth with float noise.
    fn snapPixel(v: f32) f32 {
        return @floor(v + 0.5 + 1.0 / 64.0);
    }

    /// The sprite card's axes at the foot `p`. The yaw is toward the eye on the XZ plane, kept inside the camera's frame: with `b`
    /// the camera's back vector on XZ (for a camera looking straight down, the reverse of its up axis, and last +Z), `r = Y x b`,
    /// `toward = eye - p` on XZ, `ts = toward . r` and `tf = toward . b`, the heading is
    /// `normalize(r * ts + b * max(tf, |ts|))`: a foot in front of the eye turns toward it, one beside or behind the eye (a steep
    /// camera, a foot between the eye's nadir and the bottom of the screen) turns no more than 45 degrees off the camera's own
    /// heading, so the card never mirrors or flips, and the heading is continuous across the nadir. An orthographic camera, and a
    /// foot straight under the eye, use `b`. `right = Y x heading`, and the card leans back by the pitch about it:
    /// `up = Y * cos(pitch) - heading * sin(pitch)`. The camera's pitch comes from its forward vector, so it holds at any yaw.
    pub fn cardAxes(basis: BillboardBasis, p: Vec3, pitch: ?f32) BillboardAxes {
        const forward = basis.to_camera.neg().normalize(Vec3.init(0, 0, -1));
        const b = Vec3.init(-forward.x, 0, -forward.z).normalizeOrNull() orelse
            Vec3.init(-basis.up.x, 0, -basis.up.z).normalizeOrNull() orelse Vec3.unit_z;
        const r = Vec3.unit_y.cross(b);
        const h = if (basis.ortho) b else blk: {
            const toward = Vec3.init(basis.eye.x - p.x, 0, basis.eye.z - p.z);
            const ts = toward.dot(r);
            const tf = toward.dot(b);
            break :blk r.scale(ts).add(b.scale(@max(tf, @abs(ts)))).normalizeOrNull() orelse b;
        };
        const right = Vec3.unit_y.cross(h).normalize(Vec3.unit_x);
        const heading = right.cross(Vec3.unit_y);
        var rise = std.math.hypot(forward.x, forward.z);
        var lean = -forward.y;
        if (pitch) |angle| if (std.math.isFinite(angle)) {
            rise = @cos(angle);
            lean = @sin(angle);
        };
        return .{ .right = right, .up = Vec3.unit_y.scale(rise).sub(heading.scale(lean)) };
    }
};

/// The nearest billboard `pickBillboards` found: its index in the list and the distance `t` along the picking ray.
pub const BillboardHit = struct { index: usize, t: f32 };

pub const PickOptions = struct {
    /// Hits farther along the ray than this are rejected: pass the distance to the ground along the same ray
    /// (`Ray.intersectPlane`) to ignore a card behind the point the player tapped.
    max_t: f32 = std.math.inf(f32),
    /// The viewport the ray was cast in: needed to place billboards with `pixel_scale`, which keep their `size` without it.
    /// `pickBillboards` fills it in.
    viewport: ?g3.Viewport = null,
    /// The render target's pixels per viewport pixel on each axis, as the drawer snaps to them: `Drawer.worldPixels` over
    /// `worldLayerPixels` in pixel-art mode or with a render scale, 1 otherwise. Only `pixel_scale` billboards read it.
    grid: [2]f32 = .{ 1, 1 },
};

/// The nearest billboard under the screen point (`x`, `y`, pixels in `viewport`) for `camera`: each billboard's real quad, built
/// from the same axes as the vertex path (`BillboardBasis.axes`), tested against the camera ray `Camera.unproject` gives. `t` is
/// the distance along that ray (which starts on the near plane). Edges count as inside; the texture's alpha and the tint do
/// not. Null for a miss, an empty viewport or a non-finite point. Allocation-free.
pub fn pickBillboards(camera: *const Camera, viewport: g3.Viewport, x: f32, y: f32, billboards: []const Billboard, options: PickOptions) ?BillboardHit {
    // The drawer sets the camera's aspect from the viewport (`addScene`); so does the pick, whatever aspect the caller's camera has.
    var cam = camera.*;
    if (viewport.width > 0 and viewport.height > 0) cam.setAspect(viewport.width / viewport.height);
    const ray = cam.unproject(x, y, viewport) orelse return null;
    var with_viewport = options;
    with_viewport.viewport = viewport;
    return pickBillboardsRay(&cam, ray, billboards, with_viewport);
}

/// `pickBillboards` for a ray the caller already has (to share it with a ground test).
pub fn pickBillboardsRay(camera: *const Camera, ray: g3.Ray, billboards: []const Billboard, options: PickOptions) ?BillboardHit {
    var basis = BillboardBasis.of(camera);
    if (options.viewport) |viewport| basis = basis.withPixels(camera, viewport, options.grid);
    var best: ?BillboardHit = null;
    for (billboards, 0..) |*bb, index| {
        const t = quadHit(basis, bb, ray) orelse continue;
        if (!(t <= options.max_t)) continue;
        if (best == null or t < best.?.t) best = .{ .index = index, .t = t };
    }
    return best;
}

fn quadHit(basis: BillboardBasis, bb_in: *const Billboard, ray: g3.Ray) ?f32 {
    var placed: Billboard = undefined;
    const bb = if (bb_in.pixel_scale == null) bb_in else blk: {
        placed = bb_in.*;
        basis.resolvePixels(&placed);
        break :blk &placed;
    };
    const axes = basis.axes(bb);
    const p = Vec3.init(bb.position[0], bb.position[1], bb.position[2]);
    const normal = axes.right.cross(axes.up);
    const denom = ray.dir.dot(normal);
    if (!(@abs(denom) > 1e-9)) return null;
    const t = p.sub(ray.origin).dot(normal) / denom;
    if (!(t >= 0)) return null;
    const d = ray.at(t).sub(p);
    const rr = axes.right.dot(axes.right);
    const uu = axes.up.dot(axes.up);
    if (!(rr > 0) or !(uu > 0)) return null;
    const lx = d.dot(axes.right) / rr;
    const ly = d.dot(axes.up) / uu;
    const x0 = -bb.pivot[0] * bb.size[0];
    const x1 = (1 - bb.pivot[0]) * bb.size[0];
    const y0 = -bb.pivot[1] * bb.size[1];
    const y1 = (1 - bb.pivot[1]) * bb.size[1];
    if (lx >= @min(x0, x1) and lx <= @max(x0, x1) and ly >= @min(y0, y1) and ly <= @max(y0, y1)) return t;
    return null;
}

/// The scene's water level, or null when there is none or it is not finite.
fn sanitizedClip(h: ?f32) ?f32 {
    const v = h orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

/// 0 to 1 for a component of a flash; a non-finite one is 0.
fn flashUnit(x: f32) f32 {
    return if (std.math.isFinite(x)) std.math.clamp(x, 0, 1) else 0;
}

/// A billboard's flash as four unorm bytes.
fn flashBytes(f: draw.Color) [4]u8 {
    return .{ f.r, f.g, f.b, f.a };
}

/// The largest finite half float: the mesh vertex stages write the emissive as a `mediump` varying, which is infinite above it on fp16 hardware.
const half_max: f32 = 65504;

fn halfClamp(v: f32) f32 {
    return std.math.clamp(v, -half_max, half_max);
}

/// An instance's flash as the two record floats (pbr.vert): 12 bits each of red and green in the first, blue and the amount in the
/// second, as integers a float holds exactly. An amount that rounds to zero is two zeros, whatever the colour.
fn flashFloats(f: [4]f32) [2]f32 {
    var q: [4]u32 = undefined;
    for (f, 0..) |c, i| q[i] = @intFromFloat(@round(flashUnit(c) * 4095));
    if (q[3] == 0) return .{ 0, 0 };
    return .{ @floatFromInt(q[0] << 12 | q[1]), @floatFromInt(q[2] << 12 | q[3]) };
}

pub const LightKind = enum { point, spot };

/// A dynamic light (docs/3d.md "Lights and shadows"). `intensity` is in the sun's units, so a white diffuse surface facing the light at
/// one metre is lit to about 0.94 x `intensity` (the 0.0625 in the falloff keeps it finite near the light; HDR, no upper bound). The reach is the windowed inverse square
/// `saturate(1 - (d / range)^4)^2 / (d^2 + 0.0625)`: smooth to exactly zero at `range`.
pub const Light = struct {
    kind: LightKind = .point,
    position: [3]f32,
    /// Spot only: the direction the cone points (need not be normalised).
    direction: [3]f32 = .{ 0, -1, 0 },
    /// Metres. A light with a non-positive or non-finite range is ignored.
    range: f32,
    color: [3]f32 = .{ 1, 1, 1 },
    intensity: f32 = 1,
    /// Spot only: half angles in radians; full intensity inside `inner_angle`, none beyond `outer_angle`.
    inner_angle: f32 = 0.35,
    outer_angle: f32 = 0.6,
    /// Casts a shadow when the scene's `Shadows` budget has room; an over-budget light draws unshadowed (and is counted in
    /// `Stats.shadow_lights_over_budget`).
    shadow: bool = false,
    /// How dark this light's shadow is, 0 to 1 (clamped; docs/3d.md "Shadow strength"). 1 is the full shadow, 0 lets the
    /// light through as if it cast none. Only used by a shadowed light.
    shadow_strength: f32 = 1,
};

/// The shadow lift the shader reads for a strength: 0 (the full shadow, the default) up to 1 (no shadow). Stored as the lift so a
/// scene that never sets a strength writes the zeros it always wrote.
fn shadowLift(strength: f32) f32 {
    return if (std.math.isFinite(strength)) 1 - std.math.clamp(strength, 0, 1) else 0;
}

/// Shadow settings of a scene. A scene with `shadows = null` renders no shadow map (and its sun and lights are unshadowed).
/// The atlas holding every map is sized from these numbers, ahead of the frame (docs/3d.md "Shadow atlas").
pub const Shadows = struct {
    /// Sun cascades, 1 to 4 (clamped). Ignored when the scene has no sun.
    cascades: u8 = 2,
    /// Texels per side of one cascade, rounded to a power of two in 64..4096.
    sun_resolution: u32 = 1024,
    /// Texels per side of one spot map or one point-light cube face, rounded to a power of two in 64..2048.
    light_resolution: u32 = 512,
    /// Most shadowed spot lights (up to 4) and point lights (up to 4; each takes six faces) per scene.
    spots: u8 = 4,
    points: u8 = 2,
    /// How far from the camera (view depth, metres) the cascades reach. 0: the camera's far plane, and at most 80 m for a
    /// perspective camera.
    max_distance: f32 = 0,
    /// 0 splits the cascades evenly, 1 logarithmically (perspective cameras; an orthographic view always splits evenly).
    split_lambda: f32 = 0.7,
    /// The receiver is moved along its normal by this many map texels (scaled by the slope) and toward the light by
    /// `depth_bias` texels before the lookup.
    normal_bias: f32 = 1.5,
    depth_bias: f32 = 1.0,
    /// Draw the simplified caster list of a model baked with `shadow_ratio` (GKMS version 4) in the shadow maps, instead of its full
    /// list. Models without one are unaffected. The graphics preset turns it on at `medium` and leaves it to the game at `high`.
    simple_casters: bool = true,
    /// The most texels either side of the shadow atlas may have (512 to 16384). Settings whose atlas would be larger have
    /// their resolutions halved until it fits, counted in `Stats.shadow_resolution_clamped`.
    max_atlas_side: u32 = lights3d.atlas_side_default,
};

/// What `Drawer.prepareLights` should get ready: the lit pipelines for the static meshes always, for skinned and VAT geometry
/// on request, the shadow pipelines and the shadow atlas of `shadows` (null: lights without shadows, which still bind a small
/// dummy map), and `sun`: whether the scenes have a sun that casts (cascades in the atlas).
pub const LightsHint = struct {
    shadows: ?Shadows = null,
    sun: bool = true,
    skinned: bool = false,
    vat: bool = false,
    /// The pipeline sets the scenes draw into, for the slim lit pipelines of a game without shadows, as bits of `State.pipeBit`: 1 the RGBA8 targets
    /// (offscreen targets and views), 2 the window's swapchain format, 4 the HDR world's RGBA16F. `Drawer.prepareLights` adds the world target's
    /// (post on) or the window's, so set it only for a scene drawn into another target.
    formats: u8 = 0,
    /// The game has rain (`Scene3d.wet`) in scenes without shadows: also warm the slim shader that keeps the wet code, so rain that starts in
    /// play draws with it and creates no pipeline. Games without rain leave it off and pay nothing.
    wet: bool = false,
};

/// The resolution of the fog grid (`Fog3d.quality`): the froxel footprint in physical viewport pixels (the pixels of the target the scene draws into) and the slice count. The
/// grid is the viewport divided by the footprint (rounded up to a multiple of 8, at most 256 a side) by the slice count.
pub const FogQuality = enum {
    low,
    medium,
    high,

    fn cellPixels(q: FogQuality) f32 {
        return switch (q) {
            .low => 16,
            .medium => 12,
            .high => 8,
        };
    }

    fn sliceCount(q: FogQuality) u32 {
        return switch (q) {
            .low => 32,
            .medium => 64,
            .high => 96,
        };
    }
};

/// The animated variation of the fog density: two octaves of integer-hash value noise sampled at `world * scale`, drifting
/// along a fixed direction by `speed` metres per second of `Fog3d.time`. The same time gives the same fog.
pub const FogNoise = struct {
    pub const tune = .{
        .scale = .{ .min = 0, .max = 100, .step = 0.01, .unit = "/m" },
        .speed = .{ .min = -1000, .max = 1000, .step = 0.01, .unit = "m/s" },
        .strength = .{ .min = 0, .max = 1, .step = 0.01 },
    };

    /// Cycles per metre of the first octave.
    scale: f32 = 0.15,
    /// Drift in metres per second.
    speed: f32 = 0.3,
    /// 0 (flat) to 1 (the density swings between zero and twice its mean).
    strength: f32 = 0.4,
};

/// A top-down density modulation (G3-5's interaction field plugs in here, `carved`): the red channel of a 2D texture covers the world
/// rectangle `rect` on the ground plane (u from x, v from z, `rect` = min x, min z, max x, max z) and multiplies the fog density
/// where it lies; outside the rectangle the density is multiplied by `outside`. 0 clears the fog, 1 leaves it.
pub const FogModulation = struct {
    texture: Texture,
    rect: [4]f32,
    outside: f32 = 1,
    /// The red channel is a carved amount (0 rest, 1 cleared, < 0 piled), as the interaction field writes it (`Field.modulation`): the
    /// density is multiplied by `1 - red` (clamped at 0) instead of by `red`. `outside` still multiplies outside the rectangle.
    carved: bool = false,
};

/// Volumetric fog of a scene (docs/3d.md "Volumetric fog"). Null on `Scene3d.fog` means no fog at all and a byte-identical
/// image. Densities are extinction per metre; colours are linear.
pub const Fog3d = struct {
    pub const tune = .{
        .density = .{ .min = 0, .max = 10, .step = 0.01, .unit = "/m", .doc = "Light extinction at the ground height." },
        .height_falloff = .{ .min = 0, .max = 100, .step = 0.01, .unit = "/m" },
        .anisotropy = .{ .min = -0.95, .max = 0.95, .step = 0.01, .doc = "Positive values scatter forward." },
        .max_distance = .{ .min = 0, .max = 100, .step = 0.1, .unit = "m" },
        .ambient = .{ .min = 0, .max = 1000, .step = 0.01 },
        .sun_scale = .{ .min = 0, .max = 1000, .step = 0.01 },
        .lights_scale = .{ .min = 0, .max = 1000, .step = 0.01 },
        .albedo = .{ .min = 0, .max = 16, .step = 0.01 },
        .history_weight = .{ .min = 0, .max = 0.98, .step = 0.01 },
        .modulation = .skip,
        .quality = .skip,
        .time = .skip,
        .history_reset = .skip,
    };

    /// Extinction per metre at `height` and below (0.03 sees through about 30 m). Limits `sanitizeFog` applies: density 0 to 10,
    /// albedo 0 to 16, `height_falloff` 0 to 100, `ambient`, `sun_scale` and `lights_scale` 0 to 1000, `noise.scale` 0 to 100,
    /// `noise.speed` -1000 to 1000, `noise.strength` 0 to 1, `history_weight` 0 to 0.98; non-finite values fall back to the default.
    density: f32 = 0.03,
    /// The ground's world Y: the density falls off above it by `height_falloff`.
    height: f32 = 0,
    /// Per metre above `height`: density * exp(-height_falloff * (y - height)). 0 is a uniform fog.
    height_falloff: f32 = 0,
    /// The medium's colour: what it scatters of the light that reaches it.
    albedo: [3]f32 = .{ 1, 1, 1 },
    /// Henyey-Greenstein g, -0.95 to 0.95: 0 scatters evenly, towards 1 mostly forward (light shafts when looking at the light).
    anisotropy: f32 = 0.3,
    noise: FogNoise = .{},
    /// The view depth the volume reaches (the cascade rule of `Shadows.max_distance`): 0 is the camera's far plane, and at
    /// most 100 m for a perspective camera. Past it the fog stops accumulating.
    max_distance: f32 = 0,
    /// Scales of the in-scattered light: the sky and ground ambient, the sun (cascaded shadow makes its shafts), and every
    /// point and spot light.
    ambient: f32 = 1,
    sun_scale: f32 = 1,
    lights_scale: f32 = 1,
    modulation: ?FogModulation = null,
    quality: FogQuality = .medium,
    /// Seconds, for the noise: the game's clock.
    time: f32 = 0,
    /// How much of the reprojected last frame each froxel keeps (0 to 0.98); 0 turns the temporal filter off. The sample
    /// offsets inside a froxel follow a fixed sequence of the fog frame count, so the same frames give the same pixels.
    history_weight: f32 = 0.9,
    /// Drop the history this frame (a camera cut, a teleport).
    history_reset: bool = false,
};

/// The ramp of a classic distance fog between `start` and `end` (`DistanceFog3d.curve`).
pub const DistanceFogCurve = enum {
    /// Straight from 0 at `start` to the full amount at `end`: the N64 fog.
    linear,
    /// `1 - exp(-density * t)` over the ramp `t` (0 at `start`, 1 at `end`), scaled so it still ends at the full amount: a quick
    /// start that flattens out. Small densities approach `linear`.
    exp,
    /// `1 - exp(-(density * t)^2)`, scaled the same: a slow start that closes in toward `end`.
    exp2,
};

/// What distance the classic fog measures (`DistanceFog3d.distance`).
pub const DistanceFogMetric = enum {
    /// The distance from the eye to the point: the fog does not change when the camera turns in place, and an object does not slide
    /// in or out of it toward the screen edges. An orthographic camera has no eye, so it uses `depth`.
    radial,
    /// The planar distance along the view axis (the view depth), as an N64 fog was: the fog is thinner toward the screen edges
    /// than the same distance along a ray, and an object at the edge of the view swims as the camera turns.
    depth,
    /// The flat distance on the ground from `DistanceFog3d.point`, whatever the camera does: a clear circle round a hero that
    /// moves with them. Height is ignored. Set `point` every frame. It works with a perspective and an orthographic camera alike,
    /// and the effects that follow the scene's fog (water, rain, ground fog, impostors) take it too.
    around_point,
};

/// Classic distance fog of a scene, the cheap per-scene fog of N64-era games (docs/3d.md "Distance fog"): one flat colour, nothing
/// up to `start`, a ramp, and a surface at `end` or beyond is that colour (times `max_opacity`). It is applied to the shaded colour
/// of every 3D fragment (static, skinned and VAT meshes, opaque, mask and blended, lit and unlit, and billboards) after the lighting,
/// the occlusion and the volumetric fog, as `mix(color, fog.color, factor)`; a blended fragment keeps its alpha. Null on
/// `Scene3d.distance_fog` adds nothing and renders byte-identically to before. Inputs are sanitised like the volumetric fog's:
/// non-finite values fall back to the defaults and the limits below apply.
pub const DistanceFog3d = struct {
    /// Linear, the space the scene renders in (0 to 64 a channel). To match the background use `Clear.fog`.
    color: [3]f32 = .{ 0.6, 0.65, 0.7 },
    /// Metres of distance (see `distance`) where the fog starts (0 to 1e6) and where it is complete (`start` plus 0.001, or 1e-6 of `start` if larger, to 1e7).
    start: f32 = 10,
    end: f32 = 100,
    curve: DistanceFogCurve = .linear,
    /// The shape of `exp` and `exp2` (0.05 to 32; ignored by `linear`).
    density: f32 = 3,
    /// Radial by default: the fog is a function of the distance to the camera, so it does not swim as the camera turns, and a
    /// ground that reaches `end` metres around the eye is enough to hide its edge. `depth` is the N64's.
    distance: DistanceFogMetric = .radial,
    /// Where `.around_point` measures from, in world metres (the height is ignored). Ignored by the other metrics.
    point: [3]f32 = .{ 0, 0, 0 },
    /// The most fog there is, 0 to 1. Below 1 the horizon never reaches the fog colour; 0 turns the fog off.
    max_opacity: f32 = 1,
    /// Compute the factor in the vertex stage and interpolate it across the triangle: the soft, coarse fog of a large N64 polygon (a
    /// vertex that is already past `end` fogs the whole long edge). False: per pixel.
    per_vertex: bool = false,

    /// This fog with every field inside its limits (non-finite values take the defaults).
    pub fn sanitized(in: DistanceFog3d) DistanceFog3d {
        const d: DistanceFog3d = .{};
        var f = in;
        for (&f.color, d.color) |*c, fallback| c.* = std.math.clamp(if (std.math.isFinite(c.*)) c.* else fallback, 0, 64);
        f.start = std.math.clamp(if (std.math.isFinite(f.start)) f.start else d.start, 0, 1e6);
        // The ramp must stay representable: from start 32768 on, start + 0.001 is start in f32, so the gap scales with start.
        f.end = std.math.clamp(if (std.math.isFinite(f.end)) f.end else d.end, f.start + @max(0.001, f.start * 1e-6), 1e7);
        f.density = std.math.clamp(if (std.math.isFinite(f.density)) f.density else d.density, 0.05, 32);
        f.max_opacity = std.math.clamp(if (std.math.isFinite(f.max_opacity)) f.max_opacity else d.max_opacity, 0, 1);
        for (&f.point) |*c| c.* = if (std.math.isFinite(c.*)) c.* else 0;
        return f;
    }

    /// What the shaders mix at distance `d` (the CPU reference of `classic-fog.glsl`): 0 up to `start`, `max_opacity` from `end`.
    pub fn factor(in: DistanceFog3d, distance_m: f32) f32 {
        const f = in.sanitized();
        const t = std.math.clamp((distance_m - f.start) / (f.end - f.start), 0, 1);
        if (!(t < 1)) return f.max_opacity;
        const shaped = switch (f.curve) {
            .linear => t,
            .exp => (1 - @exp(-f.density * t)) / (1 - @exp(-f.density)),
            .exp2 => (1 - @exp(-(f.density * t) * (f.density * t))) / (1 - @exp(-f.density * f.density)),
        };
        return @min(shaped, 1) * f.max_opacity;
    }

    /// The fog amount (0 to `max_opacity`) at world position `pos` for a `.around_point` fog: the same maths as the shader, for a game
    /// that fades its own markers (health bars, names) with the haze. The other metrics depend on the camera, so they give 0.
    pub fn amountAt(in: DistanceFog3d, pos: [3]f32) f32 {
        const f = in.sanitized();
        if (f.distance != .around_point) return 0;
        return f.factor(std.math.hypot(pos[0] - f.point[0], pos[2] - f.point[2]));
    }

    /// The colour a fully fogged fragment is written as on a target: what `Clear.fog` clears to. `float_target` is the HDR world
    /// (RGBA16F: gamma 2.2, unclamped), else an 8-bit target (sRGB, clamped); `Lighting.output = .linear` writes it raw.
    pub fn encoded(in: DistanceFog3d, float_target: bool, output: Output) [3]f32 {
        const f = in.sanitized();
        var out: [3]f32 = undefined;
        for (&out, f.color) |*o, c| o.* = switch (output) {
            .linear => c,
            .srgb => if (float_target) std.math.pow(f32, @max(c, 0), 1.0 / 2.2) else linearToSrgbScalar(c),
        };
        return out;
    }
};

fn finiteOrDefault(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

fn linearToSrgbScalar(v: f32) f32 {
    const c = std.math.clamp(v, 0, 1);
    return if (c < 0.0031308) c * 12.92 else 1.055 * std.math.pow(f32, c, 1.0 / 2.4) - 0.055;
}

/// What `Drawer.prepareFog` should get ready: the fog pipelines (the unlit and billboard ones always, the lit ones, skinned and VAT
/// on request), the volumes for a viewport of `viewport` physical pixels at `quality` and the lit chunk a fog scene uses (the
/// shadow atlas at its least size), so the first fogged frame creates nothing. Call `Drawer.prepareLights` too for a scene
/// with lights or shadows (a bigger atlas, the lit and shadow pipelines).
pub const FogHint = struct {
    quality: FogQuality = .medium,
    /// The scene's viewport in the physical pixels of the pass target it renders into (`Drawer.worldPixels` for a scene that
    /// fills the post world target; the grid follows those pixels, not the logical size); 0 x 0 means 1280 x 720. A frame with
    /// another size recreates the volumes at the frame boundary.
    viewport: [2]u32 = .{ 0, 0 },
    lit: bool = true,
    skinned: bool = false,
    vat: bool = false,
};

/// How many horizon slices and steps the occlusion takes per pixel (`Ao3d.quality`): 2 x 3, 3 x 4, 4 x 6 and 6 x 8.
pub const AoQuality = enum { low, medium, high, ultra };

/// Screen-space ambient occlusion (ground-truth AO over the depth buffer, docs/3d.md "Ambient occlusion"). It darkens the
/// ambient and indirect light of opaque and alpha-tested surfaces, never the sun or the point lights, and runs before the fog.
pub const Ao3d = struct {
    /// How far an occluder darkens a surface, in world units.
    radius: f32 = 0.5,
    /// 0 turns the occlusion off, 1 is the plain horizon integral, more darkens further.
    intensity: f32 = 1,
    /// The outer part of the radius over which an occluder fades out, 0.05 to 1 (0.5: the outer half).
    falloff: f32 = 0.5,
    quality: AoQuality = .medium,
    /// The occlusion is computed at half the target's resolution in each axis (a quarter of the pixels) and upsampled by the
    /// depth-aware blur; false computes it at full resolution.
    half_resolution: bool = true,
};

/// What `Drawer.prepareAo` builds ahead of a frame that has occlusion: the textures for the viewport, the depth texture
/// the scene's pass can read and the pipelines of the scene shapes the game draws.
pub const AoHint = struct {
    half_resolution: bool = true,
    /// The physical pixels of the pass target the scene renders into; 0 x 0 means 1280 x 720.
    viewport: [2]u32 = .{ 0, 0 },
    lit: bool = true,
    skinned: bool = false,
    vat: bool = false,
    /// The scene is fogged.
    fog: bool = false,
    /// The scene also has depth of field or soft particles: its depth is then the kept texture, and no readable pooled one is made.
    /// A frame whose scene ends up with occlusion only (the others dropped or refused) creates the pooled readable depth at its
    /// own first frame boundary instead.
    dof: bool = false,
    soft_particles: bool = false,
    /// The pipeline sets the pass target uses, as bits of `State.pipeBit` (0 RGBA8, 1 swapchain, 2 RGBA16F); `Drawer.prepareAo` adds
    /// the world target's (post on) or the drawable's, so set it only for a scene drawn into another target, such as a view or an
    /// offscreen. A frame that draws into a set not named here builds its occlusion pipelines at its own frame boundary.
    formats: u8 = 0,
};

/// The depth of field's level (docs/3d.md "Depth of field"): `low` blurs a half-size copy with a Gaussian and mixes it in by the radius, `medium`
/// and `high` gather 24 taps a pixel, `medium` at half size and `high` at full size. Changeable every frame once the pipelines are warm.
pub const DofQuality = enum { low, medium, high };

/// A thin lens (perspective cameras). The circle of confusion follows the physical formula for a lens of this focal length and
/// f-number focused at `focus_distance` on a sensor of this height; the units are the world's (metres for the defaults).
pub const DofLens = struct {
    focus_distance: f32 = 10,
    focal_length: f32 = 0.05,
    f_number: f32 = 2.8,
    sensor_height: f32 = 0.024,
};

/// A band of the screen (orthographic tilt-shift): in focus within `half_width` of `center`, then blurring over `falloff`,
/// all as fractions of the viewport's height from its top. Pixels above the band are behind the focus, those below in front.
pub const DofBand = struct { center: f32 = 0.5, half_width: f32 = 0.15, falloff: f32 = 0.25 };

/// A world plane through `point` with `normal`: in focus within `half_width` of it (world units), blurring over `falloff`. The
/// normal's side is the far side. A ground plane through the hero with an upward normal makes the usual miniature look.
pub const DofPlane = struct { point: [3]f32 = .{ 0, 0, 0 }, normal: [3]f32 = .{ 0, 1, 0 }, half_width: f32 = 1, falloff: f32 = 4 };

pub const DofFocus = union(enum) { lens: DofLens, band: DofBand, plane: DofPlane };

/// Depth of field on the HDR world colour (docs/3d.md "Depth of field"): after the scene and the fog, before bloom and the
/// tonemap, at the world target's resolution. Only a scene inside a `post_world` bracket has it, and one scene per frame.
pub const Dof3d = struct {
    pub const tune = .{
        .focus = .skip,
        .max_radius = .{ .min = 0.5, .max = 32, .step = 0.1, .unit = "px", .doc = "Largest blur radius at world target resolution." },
    };

    focus: DofFocus,
    /// The largest blur radius in pixels of the world target (0.5 to 32).
    max_radius: f32 = 6,
    /// The level (`DofQuality`). Half-size levels cost less and have less grain; `.high` is the full-size gather.
    quality: DofQuality = .medium,
    /// A blurred foreground also spreads over the sharp pixels behind it (softens silhouettes). Only the full-size gather does it, so a scene with it
    /// draws that gather at any `quality`, at the price of `.high`.
    near_spread: bool = false,

    /// What `dof_effect.uniformFor` returns (it calls this): the blur's numbers for a scene drawn with `camera` in a target of `target` logical
    /// pixels at `viewport` (null: the whole target), for a world target of `size` physical pixels. The same function as `Scene3d.dof`'s.
    pub fn uniform(settings: Dof3d, camera: Camera, size: [2]u32, target: [2]u32, viewport: ?g3.Viewport) ?DofUniform {
        const d = State.sanitizeDof(settings) orelse return null;
        if (target[0] == 0 or target[1] == 0 or size[0] == 0 or size[1] == 0) return null;
        const vp = viewport orelse g3.Viewport{ .x = 0, .y = 0, .width = @floatFromInt(target[0]), .height = @floatFromInt(target[1]) };
        const cam = State.drawCamera(camera, vp);
        const vproj = cam.viewProjection();
        return State.dofUniformOf(d, State.clipMap(vproj, cam.viewMatrix()), vproj.m, .{ vp.x, vp.y, vp.width, vp.height }, target, size);
    }
};

/// What `Drawer.prepareDof` builds: the pass and the target for a world target of this size and format, and the depth texture the
/// scene keeps for it.
pub const DofHint = struct {
    /// The world target's physical pixels; 0 x 0 means 1280 x 720.
    viewport: [2]u32 = .{ 0, 0 },
    /// The world target is RGBA16F (the HDR path) or the RGBA8 fallback; null: what the drawer's post setup uses (`Drawer.prepareDof`).
    hdr: ?bool = null,
    /// The level the scene starts with: `.high` makes no half-size targets (they are made, and released, with the level).
    quality: DofQuality = .medium,
};

/// What `Drawer.prepareSoftParticles` builds ahead of a frame with soft particles: the depth texture the scene keeps.
pub const SoftHint = struct {
    /// The physical pixels of the pass target the scene renders into; 0 x 0 means 1280 x 720.
    viewport: [2]u32 = .{ 0, 0 },
};

pub const Scene3d = struct {
    /// Its projection and view; the aspect is replaced by the viewport's and the clip space by the drawer's.
    camera: Camera,
    /// In target pixels. Null: the whole target.
    viewport: ?g3.Viewport = null,
    clear: Clear = .none,
    lighting: Lighting = .{},
    instances: []const Instance = &.{},
    /// The crowd: baked-animation instances, drawn instanced from the vertex-animation texture.
    vat_instances: []const VatInstance = &.{},
    billboards: []const Billboard = &.{},
    /// Point and spot lights, lit per pixel with the PBR shader (billboards stay unlit). Empty and `shadows == null`: the
    /// scene renders exactly as before lights existed.
    lights: []const Light = &.{},
    shadows: ?Shadows = null,
    /// The water level (docs/3d.md "Wading clip"): world height, in metres, under which an instance with `wade` set is clipped away. Null: off,
    /// and every output, pipeline and digest is as before the wading clip existed. A non-finite value is null.
    clip_height: ?f32 = null,
    /// Volumetric fog lit by the sun, the lights and the ambient and drawn into every pass of the scene. Null: none. One fogged
    /// scene per frame shares the volume; a second one draws unfogged (`Stats.fog_refused`).
    fog: ?Fog3d = null,
    /// Classic distance fog (see `DistanceFog3d`): one flat colour by distance, over every 3D fragment, after the volumetric fog if
    /// the scene has both. Unlike `fog` it needs no compute, no volume and no pipeline of its own, works in several scenes of a
    /// frame and in UI 3D views, and is the fog to use where `fog` is unsupported. Null: none.
    distance_fog: ?DistanceFog3d = null,
    /// Environment effects of an optional module (`gk_env3d`: ground fog, rain, later snow and water), each drawn after the scene's main pass in
    /// passes of its own over the scene's target, or inside the main pass (docs/3d.md "Environment module hooks"). A module's `effect(&settings)`
    /// builds one; the slice and the settings it points to need to outlive this scene's `addScene` call only. Works in several scenes of a frame
    /// and in UI 3D views.
    effects: []const hooks.SceneEffect = &.{},
    /// Screen-space ambient occlusion, applied to the ambient light before the fog. Null: none. One scene per frame has it; a
    /// second one draws without (`Stats.ao_refused`).
    ao: ?Ao3d = null,
    /// Depth of field on the world colour; see `Dof3d`. Null: none.
    dof: ?Dof3d = null,
    /// Wetness, puddles, ripples and, with `Wet3d.occlusion`, the occlusion map (docs/3d.md "Wet surfaces and the occlusion map"): the renderer's
    /// built-in half of rain, which every lit PBR surface reads. A wet scene that is not raining is `intensity = 0`. It lights the scene's
    /// surfaces through the lit pipelines (even a scene without lights). The streaks and splashes are the `gk_env3d` module's `RainEffect`
    /// in `effects`. Null: nothing changes, byte for byte.
    wet: ?Wet3d = null,
    /// The scene's depth is kept for the Effekseer layers after it, which fade soft particles against it (docs/effects.md
    /// "Soft particles"; `efk.Manager.setSceneCamera`). It costs the depth's store and its memory, like depth of field; one scene
    /// per frame has it (`Stats.soft_refused`), and not together with depth of field on another scene.
    soft_particles: bool = false,
    /// The scene's depth is kept for its post bracket's `hdr_*` effects (`PassParams.depth`) without the built-in depth of field: what a
    /// game-owned `dof_effect.Dof` or another depth-reading effect needs. It costs the depth's store and its memory; it shares the one kept
    /// depth texture with `dof` and `soft_particles`, so one scene per frame keeps its depth (`Stats.keep_depth_refused`). Outside a
    /// `post_world` bracket it does nothing. In the digest.
    keep_depth: bool = false,
    /// Blob shadows (docs/3d.md "Blob shadows"): soft dark ellipses on the ground, all drawn in one draw after the opaque draws and before the blended
    /// ones, in the colour pass. The list is the game's own blobs (a card's, a prop's); `Instance.blob`, `VatInstance.blob` and `Billboard.blob` add
    /// more from the lists the scene already has. Empty and no blob options: the scene is drawn as it was, byte for byte. A scene that draws
    /// only blobs and nothing else draws nothing, as for impostors: keep the ground in the scene.
    blob_shadows: []const BlobShadow = &.{},
    /// The ground height of the blobs that `Instance.blob`, `VatInstance.blob`, `Billboard.blob` and `crowd_blobs` make (world y, metres).
    blob_ground: f32 = 0,
    /// A blob for every `VatInstance` that has no `blob` of its own and does not opt out with `cast = .none`: the crowd's shadow without a shadow map.
    /// `Preset.shadowsAndBlobs` turns it on at `low`, where there are no shadow maps. Null: none.
    crowd_blobs: ?Blob = null,
};

/// A view a UI node can show (`ui.draw.Command.view3d`): called once per frame with the node's size in pixels.
pub const ViewCallback = *const fn (ctx: ?*anyopaque, width: u32, height: u32) Scene3d;
pub const View = struct { ctx: ?*anyopaque = null, scene: ViewCallback };

/// Maps an image path of a mesh (`gk_assets.idOfPath` keys it in a pack) to a texture the game loaded. A null result, or
/// no resolver, uses the slot's default (white; no normal map).
pub const TextureResolver = struct {
    ctx: ?*anyopaque = null,
    resolve: *const fn (ctx: ?*anyopaque, uri: []const u8) ?Texture,
};

pub const Resolver = struct {
    ctx: *anyopaque,
    resolve: *const fn (ctx: *anyopaque, handle: *sdl.SDL_GPUTexture) *sdl.SDL_GPUTexture,
};

// ---------------------------------------------------------------------------------------------------------------------
// GPU records

/// The fragment uniform of a primitive's material (set 3, binding 1 of pbr.frag).
const MaterialUniform = extern struct {
    base_color: [4]f32,
    emissive: [4]f32,
    params: [4]f32,
    flags: [4]u32,
    /// Lit variants only: x is the porosity (how much of the rain's darkening the material takes; 1 default).
    wet: [4]f32 = .{ 1, 0, 0, 0 },
};

/// The vertex uniform (set 1, binding 0) of both vertex shaders and the fragment scene block of pbr.frag.
const VertexUniform = extern struct { view_proj: [16]f32, draw: [4]u32, cfog: ClassicFogUniform = .{} };
/// The classic distance fog's block (`ClassicFog` in classic-fog.glsl): the last member of the scene block of every 3D vertex and
/// fragment shader. All zero is the fog off; a vertex shader gets it only in a per-vertex fog's scene.
pub const ClassicFogUniform = extern struct {
    /// Linear fog colour, and the largest amount (0: off).
    color: [4]f32 = @splat(0),
    /// Start, 1 / (end - start), the curve (0 linear, 1 exp, 2 exp2) and the density.
    curve: [4]f32 = @splat(0),
    /// 1 for the eye distance (2 around a point, held in `eye`), 1 for per-vertex, the target's output encoding (set at encode), the exp normaliser.
    mode: [4]f32 = @splat(0),
    /// The view depth of a world point is dot(view_z.xyz, p) + view_z.w.
    view_z: [4]f32 = @splat(0),
    eye: [4]f32 = @splat(0),
};
/// What the fragment shaders take in slot 0: the scene block, then the classic fog (the lit shaders' fields sit between).
const SceneFull = extern struct { base: SceneUniform, cfog: ClassicFogUniform };
const LitFull = extern struct { base: LitUniform, wet: WetUniform, cfog: ClassicFogUniform };
/// What the lit fragment shaders add to the scene block for wetness (pbr.frag `wet`..`wet_pool`): all zero is dry, and the wet path does not run.
const WetUniform = extern struct {
    wet: [4]f32 = @splat(0),
    wet2: [4]f32 = @splat(0),
    map: [4]f32 = @splat(0),
    map2: [4]f32 = @splat(0),
    stamps: [wet3d.max_stamps][4]f32 = @splat(@splat(0)),
    pools: [wet3d.max_pools][4]f32 = @splat(@splat(0)),
    /// x: 1 for `Wet3d.Quality.cheap`.
    cheap: [4]f32 = @splat(0),
};
/// A scene's wet settings, sanitised, with its stamps and pools (`State.acceptWet`).
const WetDraw = struct {
    settings: Wet3d,
    stamps: [wet3d.max_stamps][4]f32,
    stamp_count: u32,
    pools: [wet3d.max_pools][4]f32,
    pool_count: u32,
};
/// A scene's occlusion request, sanitised, with what the draw needs (`State.acceptOcclusion`).
const OccDraw = struct {
    request: wet3d.Request,
    /// The scene owns this frame's map. False: refused (another scene has it, or the scene is not lit), and the scene sees no map.
    granted: bool,
    /// The window the map has after this frame: the new one when `refresh`, else the stored one.
    window: wet3d.Window = .{ .x = 0, .z = 0, .half = 1, .texel = 1 },
    /// The map is drawn this frame: `map_begin..map_end` of `shadow_draws` with `matrix`.
    refresh: bool = false,
    matrix: [16]f32 = Mat4.identity.m,
    map_begin: u32 = 0,
    map_end: u32 = 0,
    /// The wading level (float bits) the map is drawn with, null: none.
    clip: ?u32 = null,
};
/// The VAT vertex shader's uniform (pbr-vat.vert): draw is first instance, 0, vertices per frame and the primitive's first
/// vertex in a frame; then the quantisation box.
/// Material flag bit 6 (`pbr.frag`): the primitive is flat.
const flat_flag: u32 = 64;

const VatUniform = extern struct { view_proj: [16]f32, draw: [4]u32, bound_min: [4]f32, bound_size: [4]f32, cfog: ClassicFogUniform = .{} };
/// The vertex uniforms of the outline and silhouette stages (outline.vert and outline-skin.vert, then outline-vat.vert): `pixel` is the clip-space size
/// of one logical viewport pixel in xy and the cropped box in target pixels in zw (outline.glsl).
const FxUniform = extern struct { view_proj: [16]f32, draw: [4]u32, pixel: [4]f32 };
const FxVatUniform = extern struct { view_proj: [16]f32, draw: [4]u32, bound_min: [4]f32, bound_size: [4]f32, pixel: [4]f32 };
pub const SceneUniform = extern struct {
    sun_dir: [4]f32,
    sun_color: [4]f32,
    sky: [4]f32,
    ground: [4]f32,
    camera: [4]f32,
    misc: [4]f32,
};
/// What the lit fragment shaders (pbr-lit*.frag) add to the scene block: where the scene's chunk of the light buffer is, the
/// cluster grid, the view depth of a world point, the cascade splits and the bias. `screen` and `shadow_bias.zw` are filled
/// at encode, when the target and the atlas are known.
const LitExtra = extern struct {
    lit_info: [4]u32,
    grid: [4]f32,
    depth_map: [4]f32,
    view_z: [4]f32,
    screen: [4]f32,
    sun_shadow: [4]f32,
    splits: [4]f32,
    shadow_bias: [4]f32,
};
const LitUniform = extern struct { base: SceneUniform, extra: LitExtra };

/// The fog compute passes' uniform (fog-inject.comp / fog-integrate.comp, std140): the camera and the last frame's, the grid,
/// the density and light settings.
const FogUniform = extern struct {
    inv_view_proj: [16]f32,
    prev_view_proj: [16]f32,
    /// The grid size and, in w, 1 when the history is usable.
    dims: [4]f32,
    /// 1 when orthographic, the volume's near and far view depth, the slice scale.
    map: [4]f32,
    /// a, b, c, e of `clip z = a * d + b`, `clip w = c * d + e` for a view depth d.
    clip_map: [4]f32,
    prev_map: [4]f32,
    prev_clip_map: [4]f32,
    /// The sample offset inside a froxel and the history weight.
    jitter: [4]f32,
    f0: [4]f32,
    f1: [4]f32,
    f2: [4]f32,
    f3: [4]f32,
    rect: [4]f32,
};

/// The fog fragment variants' uniform (FogApply in pbr.frag and billboard.frag).
pub const FogApply = extern struct {
    screen: [4]f32,
    /// b, e, c, a: view depth = (x - y * z) / (z' * z - w) for the fragment depth z.
    depth: [4]f32,
    slice: [4]f32,
};

/// The fog of the scene that has it this frame, built by `addScene`.
const FogFrame = struct {
    scene: u32,
    settings: Fog3d,
    grid: lights3d.Grid,
    uniform: FogUniform,
    /// The part of FogApply that does not depend on the target.
    depth: [4]f32,
    view_proj: [16]f32,
    encoded: bool = false,
};

/// The fog volumes: two scatter volumes (this frame's and the last frame's, swapped each frame) and the integrated one the
/// fragment shaders sample. All RGBA16F 3D textures.
const FogVolumes = struct {
    scatter: [2]?*sdl.SDL_GPUTexture = @splat(null),
    integrated: ?*sdl.SDL_GPUTexture = null,
    dims: [3]u32 = .{ 0, 0, 0 },
    bytes: u64 = 0,

    fn release(v: FogVolumes, device: dev.Device) void {
        for (v.scatter) |t| if (t) |x| sdl.SDL_ReleaseGPUTexture(device.handle, x);
        if (v.integrated) |x| sdl.SDL_ReleaseGPUTexture(device.handle, x);
    }
};

pub const FogState = enum { unknown, ready, unsupported };
const fog_format = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
const fog_usage = sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER | sdl.SDL_GPU_TEXTUREUSAGE_COMPUTE_STORAGE_WRITE;
/// The widest the fog grid may be in either screen axis.
const fog_max_side = 256;
/// The most `Fog3d.density` (extinction per metre) and the most of each in-scatter scale `sanitizeFog` lets through: far past
/// anything that looks like fog, and low enough that the shader's cap (6e4, under RGBA16F's 65504) is a backstop.
pub const fog_max_density: f32 = 10;
pub const fog_max_scale: f32 = 1000;

/// One shadow map to render: the light's view-projection, its atlas tile in texels (x, y, w, h) and its caster draws.
const ShadowView = struct { matrix: [16]f32, rect: [4]u32, draws_begin: u32, draws_end: u32 };

/// Per-instance record: world columns and translation, tint, metallic and roughness override, emissive, padding.
pub const Record = extern struct {
    v: [record_floats]f32,

    pub fn vatForDigest(r: Record) struct { v: [record_floats]f32, flash: [2]u32 } {
        var v = r.v;
        const frame0: u32 = @bitCast(v[16]);
        const frame1: u32 = @bitCast(v[17]);
        const flash_rg = ((frame0 >> 20) << 12) | (frame1 >> 20);
        const flash_ba: u32 = @intFromFloat(@abs(v[23]));
        // Retain the unpacked frame numbers and the original numeric wade flag in existing digests.
        v[16] = @floatFromInt(frame0 & 0xfffff);
        v[17] = @floatFromInt(frame1 & 0xfffff);
        v[23] = if (@as(u32, @bitCast(v[23])) >> 31 != 0) 1 else 0;
        return .{ .v = v, .flash = .{ flash_rg, flash_ba } };
    }
};
comptime {
    std.debug.assert(@sizeOf(Record) == record_floats * 4);
}

const BillboardVertex = extern struct { pos: [3]f32, uv: [2]f32, color: [4]u8, flash: [4]u8 };

const PrimRec = struct {
    vertices: ?*sdl.SDL_GPUBuffer = null,
    indices: ?*sdl.SDL_GPUBuffer = null,
    /// The primitive shares another's buffers (a mesh used by several nodes); only the owner releases them.
    owner: bool = true,
    /// The skin vertex stream (GKMS v2 skinned primitive), else null.
    skin_vertices: ?*sdl.SDL_GPUBuffer = null,
    index_count: u32,
    vertex_count: u32 = 0,
    /// The shadow caster list (GKMS version 4): indices into the same vertices, drawn by the shadow views instead of `indices`.
    /// `caster_index_count` is 0 when the primitive has none; `caster_vertex_count` is how many vertices it uses.
    caster_indices: ?*sdl.SDL_GPUBuffer = null,
    caster_index_count: u32 = 0,
    caster_vertex_count: u32 = 0,
    wide: bool,
    /// The primitive's index in the GKMS file (a VAT names its primitives so).
    gk_index: u32 = 0,
    /// Skinned primitive: its skin vertices are wide (u16 joints), the joints its skin has and its skin's index in the
    /// file (`Instance.skin_index` selects which skin an instance's palette is for).
    skin_wide: bool = false,
    joints: u32 = 0,
    skin: u32 = 0,
    /// Where a skinned primitive's vertices can be with a palette (docs/3d.md "GPU skinning"): its raw box through
    /// `world[joint] * inverse bind` of every joint of its skin, in the palette's space (before the culling margin).
    skin_aabb: g3.Aabb = .{ .min = Vec3.zero, .max = Vec3.zero },
    /// Bounds in model space with the node transform applied: how the primitive draws without a palette (every primitive of
    /// a model without skin, and a skinned one in its bind pose).
    aabb: g3.Aabb,
    local: Mat4,
    identity: bool,
    /// `alpha mode * 2 + double sided`.
    variant: u8,
    material: MaterialUniform,
    textures: [5]?Texture = @splat(null),
    samplers: [5]?*sdl.SDL_GPUSampler = @splat(null),
};

const MeshSlot = struct {
    rec: ?MeshRec = null,
    /// Counts this slot's unloads: the high half of its ids.
    gen: u16 = 0,
    /// `unloadMesh` ran: the id is dead at once, the record stays until the next `reset` so draws already built finish.
    dead: bool = false,
};

const MeshRec = struct {
    prims: []PrimRec,
    aabb: g3.Aabb,
    sphere: g3.Sphere,
    /// `gk_mesh.vat.meshHash` of the blob: the identity a VAT binds to.
    hash: u64,
    /// Most joints of any skin, 0 for a model with none (a capacity bound for the palette list).
    joints: u32 = 0,
    /// Joints of each skin of the file, by skin index: the palette entries an instance with that `skin_index` needs.
    skin_joints: []u32 = &.{},
    /// With a palette: the union of the static primitives' boxes (node transform applied) and of the skinned primitives'
    /// `skin_aabb` (before the margin). Each is meaningful only when its flag is set.
    static_aabb: g3.Aabb = .{ .min = Vec3.zero, .max = Vec3.zero },
    skin_aabb: g3.Aabb = .{ .min = Vec3.zero, .max = Vec3.zero },
    has_static: bool = false,
    /// Metres added to the skinned bound for culling.
    skin_margin: f32 = 0,
    /// Primitives in the GKMS file.
    gk_prims: u32,
};

/// A loaded VAT: the atlas buffer and what the shader and the CPU need of it.
const VatRec = struct {
    mesh: MeshId,
    /// The atlas texels (8 bytes each, as GKVT stores them) as a storage buffer; null on the headless path.
    atlas: ?*sdl.SDL_GPUBuffer,
    vertex_count: u32,
    bound_min: [4]f32,
    bound_size: [4]f32,
    clips: []gk_mesh.vat.Clip,
    /// By GKMS primitive index: the primitive's first vertex in a frame, or `no_vat_base`.
    bases: []u32,
};
const no_vat_base = std.math.maxInt(u32);

const VatSlot = struct { rec: ?VatRec = null, gen: u16 = 0, dead: bool = false };

const variant_count = 6;
/// Lit pipelines: static by variant, skinned by variant * 2 + wide, VAT by variant.
const lit_count = variant_count * 4;
const blend_variants = [2]u8{ 4, 5 };
/// Slim lit pipelines built at one frame boundary (`State.ensureSlim`): the first frames of a scene draw through the full ones meanwhile.
const slim_per_frame = 1;
/// A blended item's `b` with this bit names a VAT instance's primitive; skinned ones are told by their primitive.
const vat_marker: u32 = 0x4000_0000;
/// Set in a blended item's `b` when it draws through the palette (a skinned primitive of an instance with a usable palette).
const skin_marker: u32 = 0x2000_0000;
const no_base = std.math.maxInt(u32);

const Pipes = struct {
    mesh: [variant_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    billboard: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// The blob shadow pipeline (`State.ensureBlob`), built when a scene first has a blob.
    blob: ?*sdl.SDL_GPUGraphicsPipeline = null,
    /// Built when a frame first draws one (`State.ensureAnim`): skinned by variant * 2 + wide, VAT by variant.
    skin: [variant_count * 2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    vat: [variant_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// The lit variants of the above (`litMeshBit` and friends), built when a frame first draws a lit scene (`ensureLit`).
    lit: [lit_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),

    fn deinit(p: Pipes, device: dev.Device) void {
        for (p.lit) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        for (p.skin) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        for (p.vat) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        for (p.mesh) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        for (p.billboard) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        if (p.blob) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
    }
};

/// An accepted environment effect of a scene: the module's owner and vtable, and where its payload sits in `State.effect_bytes`.
/// The effects one scene accepted (a range of `State.effects`) and whether any asked for the depth.
const EffectRange = struct { begin: u32, end: u32, depth: bool, occlusion: ?wet3d.Request = null };

const EffectRef = struct { owner: *anyopaque, vtable: *const hooks.VTable, at: u32, len: u32 };

/// Capacity `prepareEffect` reserves for effects and their payloads, so a game that prepares its modules allocates nothing in a frame. Without a prepare the
/// lists grow once, on the first frame that has effects, and keep their capacity (a frame without effects never reserves).
const effect_reserve = 8;
const effect_payload_reserve = 16 << 10;

/// The slim lit variants of one pipe set: the layout of `Pipes.lit`, built only for the bits a scene without shadows has drawn or
/// `prepareLights` warmed (`State.ensureSlim`), so the full lit pipeline draws until its slim twin exists.
const SlimPipes = [lit_count]?*sdl.SDL_GPUGraphicsPipeline;

/// Which slim lit shader a scene can use: `dry` (pbr-lit-slim*) has no shadow and no wet code, `wet` (pbr-lit-slim-wet*) keeps the wet code.
const SlimKind = enum { none, dry, wet };

/// `fog` holds the fog variants (pbr-fog*, pbr-lit-fog*, billboard-fog*) of the same pipelines, built by `ensureFog`.
/// `ao` and `ao_fog` hold the occlusion variants (pbr-*-ao*) of the opaque and alpha-tested pipelines, plain and fogged, built by `ensureAo`.
const PipeSet = struct {
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    pipes: Pipes = .{},
    fog: Pipes = .{},
    ao: Pipes = .{},
    ao_fog: Pipes = .{},
    /// Indexed by `SlimKind` less one: dry, wet.
    slim: [2]SlimPipes = .{ @splat(null), @splat(null) },
    /// The outline and silhouette pipelines (`State.ensureFx`), by `fxIndex`.
    fx: [fx_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),

    fn deinitFx(set: PipeSet, device: dev.Device) void {
        for (set.fx) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
    }
};

/// The pipeline slots the occlusion variants fill, by the layout of `anim_mask` and `lit_mask`: variants 0 to 3 (opaque and
/// alpha-tested, single and double sided).
const ao_skin_mask: u32 = (1 << 8) - 1;
const ao_vat_mask: u32 = 0b1111 << (variant_count * 2);
const ao_lit_mesh_mask: u32 = (1 << 4) - 1;
const ao_lit_skin_mask: u32 = ((1 << 8) - 1) << variant_count;
const ao_lit_vat_mask: u32 = 0b1111 << (variant_count * 3);
/// What the scenes with occlusion have asked for, like `anim_mask`, `lit_mask` and the fog's.
const AoMasks = struct { anim: u32 = 0, lit: u32 = 0, fog_anim: u32 = 0, fog_lit: u32 = 0 };
/// The full-size texture the lit shaders sample.
const ao_format = sdl.SDL_GPU_TEXTUREFORMAT_R8_UNORM;
/// The occlusion's own size: x the visibility, y the view depth of the pixel the texel stands for, -1e30 for none (one fetch gives a tap both).
const ao_mid_format = sdl.SDL_GPU_TEXTUREFORMAT_R32G32_FLOAT;
/// The view depths the horizon search's taps read, at the occlusion's size (ao-depth.frag): one float a texel.
const ao_view_format = sdl.SDL_GPU_TEXTUREFORMAT_R32_FLOAT;

/// The occlusion pass's uniform (ao.frag, std140).
const AoUniform = extern struct { zmap: [4]f32, xmap: [4]f32, ymap: [4]f32, box: [4]f32, radius: [4]f32, setup: [4]f32, scale: [4]f32 };
/// The view depth pass's (ao-depth.frag).
const AoViewUniform = extern struct { zmap: [4]f32, setup: [4]f32 };
/// The denoise's (ao-blur.frag): the step between taps and the depth tolerance.
const AoBlurUniform = extern struct { setup: [4]f32 };
/// The upsample's (ao-up.frag).
const AoUpUniform = extern struct { setup: [4]f32, clip_map: [4]f32 };
/// The depth of field's (dof.frag).
const DofEffect = @import("defaults/dof.zig");
const DofUniform = DofEffect.Uniform;

/// A grow-only GPU buffer with its upload staging, one per slot (the slot's fence guards both).
const Buf = struct {
    staging: ?*sdl.SDL_GPUTransferBuffer = null,
    buffer: ?*sdl.SDL_GPUBuffer = null,
    capacity: u32 = 0,

    fn reserve(b: *Buf, device: dev.Device, usage: sdl.SDL_GPUBufferUsageFlags, bytes: usize) !void {
        if (bytes <= b.capacity) return;
        const size = std.math.cast(u32, std.math.ceilPowerOfTwoAssert(usize, @max(bytes, 256))) orelse return error.StorageSize;
        const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, size);
        errdefer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
        const gpu = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = usage, .size = size }) orelse return error.BufferCreation;
        b.release(device);
        b.* = .{ .staging = staging, .buffer = gpu, .capacity = size };
    }

    fn release(b: Buf, device: dev.Device) void {
        if (b.staging) |t| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, t);
        if (b.buffer) |g| sdl.SDL_ReleaseGPUBuffer(device.handle, g);
    }

    fn write(b: Buf, device: dev.Device, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, b.staging, false) orelse return error.TransferMap;
        const memory: [*]u8 = @ptrCast(raw);
        @memcpy(memory[0..bytes.len], bytes);
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, b.staging);
    }
};

const SlotBuffers = struct { records: Buf = .{}, vertices: Buf = .{}, palette: Buf = .{}, lit: Buf = .{}, caster_indices: Buf = .{}, effect_storage: Buf = .{} };

/// `readable`: the texture can be sampled (a scene with occlusion renders into it); such a texture is never shared with a scene that cannot.
const DepthTarget = struct { w: u32 = 0, h: u32 = 0, texture: ?*sdl.SDL_GPUTexture = null, used: u64 = 0, readable: bool = false };

const ViewTarget = struct {
    id: u16 = 0,
    /// The view's size in pixels: the part of the texture it renders into.
    w: u32 = 0,
    h: u32 = 0,
    /// The texture's size, the view's size rounded up to `view_bucket` (never null of size 0 once created).
    tw: u32 = 0,
    th: u32 = 0,
    texture: ?*sdl.SDL_GPUTexture = null,
    /// The frame (`State.frame`) a pass last recorded this view: a slot used this frame is never swept or replaced.
    used: u64 = 0,
};

// ---------------------------------------------------------------------------------------------------------------------
// The frame's draw lists

/// Appended after the original kinds: `skin` and `vat` draws exist only in frames that use them.
const DrawKind = enum(u8) { mesh, billboard, skin, vat };

const Draw = struct {
    kind: DrawKind,
    /// Mesh draws: the mesh index, the primitive, the pipeline variant. Billboard draws: the blend flag in `variant`.
    mesh: u32 = 0,
    prim: u16 = 0,
    variant: u8 = 0,
    filter: Filter = .point,
    texture: ?*sdl.SDL_GPUTexture = null,
    /// Mesh draws: first record and instance count. Billboard draws: first vertex and quad count.
    first: u32,
    count: u32,
    /// VAT draws: the VAT slot.
    aux: u32 = 0,
    /// A shadow draw of the primitive's caster list (`PrimRec.caster_indices`) instead of its full one.
    caster: bool = false,
};

/// Which vertex stage and pipeline family an outline or silhouette draw uses.
const FxGeo = enum(u8) { mesh, skin, vat };

/// One draw of the outline or see-through silhouette pass (`State.fx_draws`): `count` consecutive records of one primitive. `outline` is the
/// hull pass, else the silhouette. `mesh` is the mesh slot, `aux` the VAT slot of a VAT draw.
const FxDraw = struct { geo: FxGeo, outline: bool, mesh: u32, prim: u16, aux: u32 = 0, first: u32, count: u32 };

/// The pipelines of the pass in a format set: silhouette and outline, each for a single and a double sided primitive, of each geometry (`fxIndex`).
const fx_count = 16;

pub const SceneDraw = struct {
    view_proj: [16]f32,
    scene: SceneUniform,
    /// The target's logical size and the scene's viewport in it: x, y, w, h.
    target: [2]u32,
    viewport: [4]f32,
    clear: Clear,
    /// The depth texture and its size, set by `State.bindDepth` once the pass's target is known.
    depth: ?*sdl.SDL_GPUTexture = null,
    depth_size: [2]u32 = .{ 0, 0 },
    draws_begin: u32,
    draws_blended: u32,
    draws_end: u32,
    /// The opaque draws from here to `draws_blended` belong to instances with a silhouette: they come after the silhouette pass.
    draws_late: u32 = 0,
    /// The scene's outline and silhouette draws, `fx_begin..fx_end` of `State.fx_draws`: the silhouettes (`fx_begin..fx_outline`) go between the
    /// two opaque groups, the outlines (`fx_outline..fx_end`) after them.
    fx_begin: u32 = 0,
    fx_outline: u32 = 0,
    fx_end: u32 = 0,
    /// The scene's blob shadows: `blob_count` quads from vertex `blob_first` of the frame's billboard vertex buffer.
    blob_first: u32 = 0,
    blob_count: u32 = 0,
    /// The scene is lit: the lit pipelines draw it and `lit_extra` feeds them. Its shadow maps are the views
    /// `shadow_begin..shadow_end` of the state's `shadow_views`.
    lit: bool = false,
    /// The lit scene has no shadow maps, no fog and no occlusion, so the slim lit pipelines can draw it: the dry ones without `wet`, the wet ones with.
    slim: SlimKind = .none,
    lit_extra: LitExtra = std.mem.zeroes(LitExtra),
    shadow_begin: u32 = 0,
    shadow_end: u32 = 0,
    /// Includes the occlusion map's casters after the shadow views.
    caster_draws_begin: u32 = 0,
    caster_draws_end: u32 = 0,
    /// The scene has the frame's fog: its passes draw through the fog pipelines.
    fog: bool = false,
    /// The scene's classic distance fog (all zero: none), whether the vertex stage computes its factor, and whether `Clear.fog`
    /// clears the colour (the scene has a distance fog at all, even one with no opacity).
    cfog: ClassicFogUniform = .{},
    cfog_per_vertex: bool = false,
    cfog_clear: ?[3]f32 = null,
    /// The scene's accepted environment effects: a range of `State.effects`.
    effects_begin: u32 = 0,
    effects_end: u32 = 0,
    /// An accepted effect asked for the scene's depth (`Needs.depth`): it is stored and `PassParams.depth` is set.
    effects_depth: bool = false,
    /// The scene keeps its depth for the effects layers after it.
    soft: bool = false,
    /// The scene keeps its depth for its bracket's post effects (`Scene3d.keep_depth`).
    keep: bool = false,
    /// The occlusion and depth of field the scene was accepted with (sanitised), with what their passes need: the projection
    /// alone, the view depth to clip map (`clipMap`), whether the camera is orthographic.
    ao: ?Ao3d = null,
    dof: ?Dof3d = null,
    proj: [16]f32 = Mat4.identity.m,
    clip_map: [4]f32 = @splat(0),
    ortho: bool = false,
    /// The scene's depth texture is sampled (by the occlusion, the depth of field or a soft particle layer), so it is a readable one.
    depth_sampled: bool = false,
    /// The colour pass's depth is read after it (by the depth of field, a soft layer, a kept depth or a scene effect), so the pass stores it.
    /// The occlusion reads the prepass's depth, which that pass stores: the colour pass redraws the depth and a tiler need not write it out.
    depth_kept: bool = false,
    /// The scene's wet settings, and its occlusion map (asked for by them or by an effect).
    wet: ?WetDraw = null,
    occ: ?OccDraw = null,
    /// The water level's bits for `VertexUniform.draw[1]` (0 when the scene has no wading clip: no record is flagged then).
    clip_bits: u32 = 0,
};

/// Bytes `stage` left in the slot's staging buffers, for the copy pass.
pub const Staged = struct {
    records: usize = 0,
    vertices: usize = 0,
    palette: usize = 0,
    lit: usize = 0,
    caster_indices: usize = 0,
    effect_storage: usize = 0,

    pub fn any(s: Staged) bool {
        return s.records != 0 or s.vertices != 0 or s.palette != 0 or s.lit != 0 or s.caster_indices != 0 or s.effect_storage != 0;
    }
};

const SortItem = struct { key: u64, a: u32, b: u32 };

/// A total order, so the sort is deterministic whatever the algorithm does with equal keys.
fn lessItem(_: void, x: SortItem, y: SortItem) bool {
    if (x.key != y.key) return x.key < y.key;
    if (x.a != y.a) return x.a < y.a;
    return x.b < y.b;
}

/// Sorts `items` by `lessItem`, into the order `std.sort.pdq` gives (the order is total, so it is the only one): a stable LSD
/// radix sort on the key, skipping the bytes every item shares, then each run of equal keys (rare) by `a` and `b`. Linear in
/// the count, where a comparison sort of a large crowd costs tens of nanoseconds an item. `tmp` holds at least `items.len`.
fn sortItems(items: []SortItem, tmp: []SortItem) void {
    if (items.len < 256) return std.sort.pdq(SortItem, items, {}, lessItem);
    // Counted for the long lists only: the short ones cost less than the two counter reads.
    const counted = profiler.stage(.@"scene3d.sort");
    defer counted.end();
    std.debug.assert(tmp.len >= items.len);
    var counts: [8][256]u32 = @splat(@splat(0));
    for (items) |it| {
        inline for (0..8) |d| counts[d][@as(u8, @truncate(it.key >> (d * 8)))] += 1;
    }
    var src = items;
    var dst = tmp[0..items.len];
    inline for (0..8) |d| {
        const c = &counts[d];
        if (c[@as(u8, @truncate(src[0].key >> (d * 8)))] != src.len) {
            var sum: u32 = 0;
            for (c) |*x| {
                const n = x.*;
                x.* = sum;
                sum += n;
            }
            for (src) |it| {
                const k: u8 = @truncate(it.key >> (d * 8));
                dst[c[k]] = it;
                c[k] += 1;
            }
            std.mem.swap([]SortItem, &src, &dst);
        }
    }
    if (src.ptr != items.ptr) @memcpy(items, src);
    var i: usize = 0;
    while (i < items.len) {
        var j = i + 1;
        while (j < items.len and items[j].key == items[i].key) j += 1;
        if (j - i > 1) std.sort.pdq(SortItem, items[i..j], {}, lessItem);
        i = j;
    }
}

fn validViewport(x: f32, y: f32, w: f32, h: f32) bool {
    return std.math.isFinite(x) and std.math.isFinite(y) and std.math.isFinite(w) and std.math.isFinite(h) and w >= 1 and h >= 1;
}

/// How far above the ground a blob quad floats, in metres, so it wins the depth test against the ground at any distance.
const blob_lift: f32 = 0.01;
/// The bits of `State.blob_mask`: the pipeline without fog, and the one with it.
const blob_plain: u8 = 1;
const blob_fog: u8 = 2;

/// A number from 0 to 1 as an unorm byte; a number that is not finite is 0.
fn unorm8(v: f32) u8 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

fn depthBits(d: f32) u64 {
    const clamped = if (d > 0) d else 0;
    return @as(u32, @bitCast(clamped));
}

/// The widest outline `Outline.width` is kept to, in logical pixels.
pub const outline_max_width: f32 = 32;

/// An outline or silhouette as the shader gets it: the colour kept in range (a component that is not finite is 0), and the width in pixels
/// (0 for the silhouette).
const Fx = struct { color: [4]f32, width: f32 };

fn fxColor(c: [4]f32) ?[4]f32 {
    var out: [4]f32 = undefined;
    for (c, &out, 0..) |v, *o, i| o.* = if (std.math.isFinite(v)) std.math.clamp(v, 0, if (i == 3) 1 else half_max) else 0;
    return if (out[3] > 0) out else null;
}

fn outlineFx(o: ?Outline) ?Fx {
    const v = o orelse return null;
    if (!std.math.isFinite(v.width) or v.width <= 0) return null;
    return .{ .color = fxColor(v.color) orelse return null, .width = @min(v.width, outline_max_width) };
}

/// Whether a primitive of this variant draws after its instance's silhouette: every opaque or alpha-tested primitive of an instance that has one, so a
/// cape or a hair card in front of the body does not let the body's silhouette show through (only the opaque primitives get a silhouette themselves).
fn lateGroup(variant: u8, silhouette: ?Silhouette) bool {
    return variant < 4 and silhouetteFx(silhouette) != null;
}

fn silhouetteFx(o: ?Silhouette) ?Fx {
    const v = o orelse return null;
    return .{ .color = fxColor(v.color) orelse return null, .width = 0 };
}

/// How many draws of the pass an instance with these settings makes of each opaque primitive.
fn fxPasses(outline: ?Outline, silhouette: ?Silhouette) usize {
    return @as(usize, @intFromBool(outlineFx(outline) != null)) + @intFromBool(silhouetteFx(silhouette) != null);
}

/// The slot of a pipeline in `PipeSet.fx`: the silhouette or the outline, for a single or a double sided primitive, of a static, skinned (narrow
/// or wide joint indices) or VAT primitive.
fn fxIndex(geo: FxGeo, outline: bool, double: bool, wide: bool) usize {
    const k: usize = (if (outline) @as(usize, 2) else 0) + @intFromBool(double);
    return switch (geo) {
        .mesh => k,
        .skin => 4 + k * 2 + @intFromBool(wide),
        .vat => 12 + k,
    };
}

const FxKey = struct { geo: FxGeo, kind: u8, wide: bool };

/// What `Drawer.prepareOutline` builds: the pipelines of the outline and the silhouette for static meshes, and for the kinds of geometry named.
/// The pipelines of a scene's instances that are not named are still built, at the first frame that uses them.
pub const OutlineHint = struct {
    /// Build the outline pipelines.
    outline: bool = true,
    /// Build the silhouette pipelines.
    silhouette: bool = true,
    /// GPU skinned models, with the usual narrow joint indices.
    skinned: bool = true,
    /// Skinned models of more than 255 joints.
    wide_skin: bool = false,
    /// VAT crowds.
    vat: bool = true,
    /// Double sided materials (thin sheets such as leaves and cloth).
    double_sided: bool = false,

    fn mask(h: OutlineHint) u32 {
        var m: u32 = 0;
        for (0..fx_count) |i| {
            const k = fxKey(i);
            if (if (k.kind >= 2) !h.outline else !h.silhouette) continue;
            if (k.kind & 1 == 1 and !h.double_sided) continue;
            if (k.geo == .skin and !(h.skinned and (h.wide_skin or !k.wide))) continue;
            if (k.geo == .vat and !h.vat) continue;
            m |= @as(u32, 1) << @intCast(i);
        }
        return m;
    }
};

/// `fxIndex` backwards: `kind` is 0 and 1 for the silhouette of a single and a double sided primitive, 2 and 3 for the outline.
fn fxKey(i: usize) FxKey {
    if (i < 4) return .{ .geo = .mesh, .kind = @intCast(i), .wide = false };
    if (i < 12) return .{ .geo = .skin, .kind = @intCast((i - 4) / 2), .wide = (i - 4) % 2 == 1 };
    return .{ .geo = .vat, .kind = @intCast(i - 12), .wide = false };
}

/// The record of an outline or silhouette draw (outline.vert): the colour in the tint, the width in float 16 (float 23 for VAT, whose words 16 to 22
/// hold the animation), nothing in the emissive, override and flash, and the wading flag and the palette's first matrix kept.
fn fxRecord(base: Record, fx: Fx, vat: bool) Record {
    var r = base;
    r.v[12..16].* = fx.color;
    if (vat) {
        const sign = @as(u32, @bitCast(base.v[23])) & 0x8000_0000;
        r.v[23] = @bitCast(sign | @as(u32, @bitCast(fx.width)));
    } else {
        const wade = @as(u32, @bitCast(base.v[22])) >> 31 != 0;
        r.v[16] = fx.width;
        r.v[17] = 0;
        r.v[18..21].* = .{ 0, 0, 0 };
        r.v[22] = @bitCast(@as(u32, if (wade) 0x8000_0000 else 0));
        r.v[23] = 0;
    }
    return r;
}

pub const Stats = struct {
    instances: u32 = 0,
    /// Draws that used a slim lit pipeline, dry or wet (`PipeSet.slim`).
    slim_draws: u32 = 0,
    culled: u32 = 0,
    draws: u32 = 0,
    billboards: u32 = 0,
    /// Blob shadows drawn (not culled) and the draw calls they took (one, up to the drawer's `max_quads` blobs a draw; also counted in `draws`).
    blobs: u32 = 0,
    /// Draw calls the blob shadows took.
    blob_draws: u32 = 0,
    /// Skinned instances and VAT instances drawn (not culled, with a usable palette or clip), and the palette bytes staged.
    skinned: u32 = 0,
    vat: u32 = 0,
    palette_bytes: u32 = 0,
    /// Lights the scenes submitted, the ones kept (valid and inside the view's frustum) and the ones past `max_lights`.
    lights_submitted: u32 = 0,
    lights_visible: u32 = 0,
    lights_dropped: u32 = 0,
    /// Clusters that held more than `max_per_cluster` lights (the rest are not lit there).
    cluster_overflows: u32 = 0,
    /// Instances drawn into each sun cascade's map, into all light maps, the shadow draw calls and the maps rendered.
    shadow_casters_cascade: [4]u32 = @splat(0),
    shadow_casters_lights: u32 = 0,
    /// Instances left out by their `cast` mask: per cascade map, and per shadowed point or spot light (once for all its maps).
    shadow_casters_masked: u32 = 0,
    shadow_draws: u32 = 0,
    /// Triangles and vertex references the shadow draws submit (per instance, every view), and how many of those triangles come
    /// from a simplified caster list (`Shadows.simple_casters`). With no caster list in use, the first two are the full meshes'.
    shadow_triangles: u64 = 0,
    /// Vertex references the shadow draws submit.
    shadow_vertices: u64 = 0,
    /// Triangles of those that come from a simplified caster list.
    shadow_triangles_simple: u64 = 0,
    /// Bytes of pooled caster records and per-view indices, including a refreshed occlusion map.
    shadow_record_bytes: u64 = 0,
    shadow_index_bytes: u64 = 0,
    shadow_views: u32 = 0,
    /// Lights that asked for a shadow past the spot or point budget.
    shadow_lights_over_budget: u32 = 0,
    /// Scenes whose shadow resolutions were lowered to keep the atlas within `Shadows.max_atlas_side`.
    shadow_resolution_clamped: u32 = 0,
    /// Fog: scenes drawn with fog, scenes whose fog was refused (a second fogged scene in the frame) or unsupported (the
    /// device lacks compute or RGBA16F storage volumes, or the fog pipelines failed), the grid and the volumes' bytes.
    fog_scenes: u32 = 0,
    /// Scenes with a classic `distance_fog` (any number per frame; none is refused or unsupported).
    distance_fog_scenes: u32 = 0,
    /// The frame's number (`State.frame`, the same for every `encode` of it): an environment module resets its own counters when it changes.
    frame: u64 = 0,
    fog_refused: u32 = 0,
    fog_unsupported: u32 = 0,
    /// Outline and silhouette (docs/3d.md "Outline and see-through silhouette"): primitives drawn with each, and the draw calls of both
    /// (also counted in `draws`).
    outlines: u32 = 0,
    /// Primitives drawn with a silhouette.
    silhouettes: u32 = 0,
    /// Draw calls of the outlines and silhouettes together.
    fx_draws: u32 = 0,
    /// Instances flagged `wade` that were drawn (not culled) in a scene with `clip_height`, and those whose flag was ignored because the device
    /// was not opted in or the device cannot clip (`Device.clip_distance`, which needs `Device.Options.wading_clip`).
    wade: u32 = 0,
    wade_ignored: u32 = 0,
    /// Fog scenes whose `FogModulation` was ignored: an array texture cannot be bound as the 2D modulation.
    fog_modulation_ignored: u32 = 0,
    fog_grid: [3]u32 = .{ 0, 0, 0 },
    fog_bytes: u64 = 0,
    /// Ambient occlusion: scenes drawn with it, scenes refused (a second one in the frame) or unsupported (the device cannot
    /// sample depth or render R8, or its resources failed), the render passes recorded for it (depth prepass, occlusion, two
    /// blurs), the prepass's draw calls and the textures' bytes.
    ao_scenes: u32 = 0,
    ao_refused: u32 = 0,
    ao_unsupported: u32 = 0,
    ao_passes: u32 = 0,
    ao_prepass_draws: u32 = 0,
    ao_bytes: u64 = 0,
    /// Depth of field: scenes drawn with it, scenes refused (a second one) or ignored (outside a `post_world` bracket), the
    /// passes recorded and the bytes of its target and kept depth texture.
    dof_scenes: u32 = 0,
    dof_refused: u32 = 0,
    dof_ignored: u32 = 0,
    soft_scenes: u32 = 0,
    soft_refused: u32 = 0,
    /// `Scene3d.keep_depth`: scenes that kept their depth, and scenes refused (another scene of the frame keeps it).
    keep_depth_scenes: u32 = 0,
    keep_depth_refused: u32 = 0,
    dof_passes: u32 = 0,
    dof_bytes: u64 = 0,
    /// Wet scenes drawn with `Scene3d.wet`; the occlusion map: scenes that own one (at most one per frame), requests refused (a second scene
    /// asked, or the scene is not lit), its casters (instances) and draw calls this frame (0 when the map was not refreshed) and its bytes.
    wet_scenes: u32 = 0,
    occlusion_scenes: u32 = 0,
    occlusion_refused: u32 = 0,
    occlusion_casters: u32 = 0,
    occlusion_draws: u32 = 0,
    occlusion_bytes: u64 = 0,
};

pub const max_lights = lights3d.max_lights;
pub const max_lights_per_cluster = lights3d.max_per_cluster;

/// Per-instance world bounds for the shadow casters of one scene, computed once and tested against each shadow map.
const CasterBound = struct {
    box: g3.Aabb,
    center: Vec3,
    radius: f32,
    ok: bool,
    skin_mode: bool,
    statics: bool,
    /// The instance's `cast` mask, read with the bound (rebuilt with it every frame); `.none` when the bound is not `ok`, so a
    /// mask test also rejects unusable bounds (`reachSubset`). No default: every bound states it.
    cast: CastMask,
    /// The static primitives can have distinct node transforms. Skin and VAT each share one record per instance.
    static_base: usize = 0,
    animated_record: u32 = no_base,
};
const CasterGroup = struct { kind: DrawKind, mesh: u32, prim: u16, variant: u8, wide: bool, aux: u32, count: u32 = 0, base: u32 = 0, fill: u32 = 0 };
/// One slot of the caster group index: valid when its stamp is the current view's.
const GroupSlot = struct { stamp: u32 = 0, group: u32 = 0 };
const CasterItem = struct { record: u32, group: u32 };
/// A shadow slice the light buffer holds: 4 matrix columns, the atlas rectangle and the bias parameters.
const Slice = struct { matrix: [16]f32, rect: lights3d.Rect, params: [4]f32 };
const FroxelKey = struct { grid: lights3d.Grid, proj: [16]f32 };
/// `surface`: the scene's surfaces are lit (it has lights or a sun that casts); a fog-only scene still gets the chunk, which
/// the fog's light pass reads, but draws its surfaces unlit.
const LitOut = struct { extra: LitExtra, shadow_begin: u32, shadow_end: u32, surface: bool };
const CullKind = union(enum) { cascade: *lights3d.Cascade, frustum: g3.Frustum };
/// The instances (indices into `sh_mesh` and `sh_vat`, ascending) a local light's shadow maps test, when not all of them.
const CasterSubset = struct { mesh: []const u32, vat: []const u32 };

/// The reach of one local light's shadow maps (GKIT-51): a caster bound it rejects is rejected by the sphere test of every
/// map of the light, so testing it once per light before the maps' frustum tests keeps each map's caster set. A map's
/// frustum (`lights3d.cubeShadow`, `spotShadow`) has its far plane at `lights3d.shadowFar` (the range, or past the near
/// plane for a tiny range), its near plane in front of the light and side planes at `tan_half`. A sphere (centre at `d` from the light, radius `r`) that no plane of a face along axis `a`
/// puts outside has `d.a` in [near - r, far + r] and each other axis within `tan_half (far + r) + r sqrt(1 +
/// tan_half^2)`; that bound is at least `far + r`, so a point light's six faces lie inside a cube of it (a Chebyshev
/// test: the cube's corners reach past the range sphere, which a face still takes). A spot's one map bounds the axial
/// distance (along the forward axis of its view matrix) the same way and the lateral one by a square cone. The margins (relative, and absolute for the positions'
/// magnitude) keep the matrices' float error on the accepting side; NaN and negative radii are always accepted.
const LightReach = struct {
    pos: Vec3,
    /// The forward axis of the spot map's view; unused for a point light.
    dir: Vec3,
    /// The maps' far plane distance (`lights3d.shadowFar`).
    far: f32,
    tan_half: f32,
    /// sqrt(1 + tan_half^2): a side plane's distance per unit of radius.
    secant: f32,
    margin: f32,
    spot: bool,

    const rel: f32 = 1e-3;

    /// `dir` is the spot's direction as `lights3d.spotShadow` takes it; `range` the light's.
    fn init(pos: Vec3, dir: Vec3, range: f32, tan_half: f32, spot: bool) LightReach {
        const extent = @max(@abs(pos.x), @max(@abs(pos.y), @abs(pos.z)));
        const far = lights3d.shadowFar(range);
        const axis = if (spot) blk: {
            const v = lights3d.shadowView(pos, dir);
            break :blk Vec3.init(-v.m[2], -v.m[6], -v.m[10]);
        } else Vec3.zero;
        return .{ .pos = pos, .dir = axis, .far = far, .tan_half = tan_half, .secant = @sqrt(1 + tan_half * tan_half), .margin = 1e-4 * (1 + far + extent), .spot = spot };
    }

    /// False only when every shadow map of the light rejects `b` (each comparison is false for a NaN, which accepts).
    fn accepts(l: *const LightReach, b: *const CasterBound) bool {
        const r = b.radius;
        if (!(r >= 0)) return true;
        const d = b.center.sub(l.pos);
        const t = l.tan_half;
        if (!l.spot) {
            const side = (t * (l.far + r) + r * l.secant) * (1 + rel) + l.margin;
            return !(@abs(d.x) > side or @abs(d.y) > side or @abs(d.z) > side);
        }
        const a = d.dot(l.dir);
        if (a > (l.far + r) * (1 + rel) + l.margin or a < -r - l.margin) return false;
        // Each lateral axis of the map is within `t a + r secant` of the axis: the lateral distance within sqrt(2) of that.
        const k = t * a + r * l.secant + rel * (t * @abs(a) + r * l.secant) + l.margin;
        if (k < 0) return false;
        const lat2 = d.dot(d) - a * a;
        return !(lat2 > 2 * k * k * (1 + rel));
    }
};

/// The casters of one kind (static and skinned, or VAT) in the sun's light space (GKIT-56). A scene's cascades share one
/// basis (`lights3d.fitCascades`) and differ only in their centre, half extent and depth range, so the dot products
/// `Cascade.cullSphere` and `Cascade.cullBox` make per cascade are made once per caster here, and each cascade then tests
/// eight casters at a time on them. The values and comparisons are those of the two culls, so a cascade takes exactly the
/// casters `State.casterTestAs` takes. Columns of `padded` floats (`Col`); `elig` holds the instance's `CastMask` cascade
/// bits when it can cast at all (its bound is usable and it is not under the wading level) and 0 otherwise and in the padding.
const LightSpace = struct {
    data: std.ArrayList(f32) = .empty,
    elig: std.ArrayList(u8) = .empty,
    padded: usize = 0,

    const lanes = 8;
    const V = @Vector(lanes, f32);
    const Col = enum(u3) { sx, sy, r, bx, by, rx, ry, t_lo };
    /// Every value of the `u3` is a column.
    const cols = 8;

    fn deinit(t: *LightSpace, a: std.mem.Allocator) void {
        t.data.deinit(a);
        t.elig.deinit(a);
    }

    fn col(t: *const LightSpace, c: Col) []f32 {
        return t.data.items[@as(usize, @backingInt(c)) * t.padded ..][0..t.padded];
    }

    /// Fills the table for `bounds`, one per element of `instances` (`Instance` or `VatInstance`: their `wade`), with the
    /// cascades `cascade_bits` names. Returns the cascade views the instances' masks leave them out of, summed.
    fn fill(t: *LightSpace, a: std.mem.Allocator, bounds: []const CasterBound, instances: anytype, basis: lights3d.Basis, clip: ?f32, cascade_bits: u8) !u32 {
        std.debug.assert(bounds.len == instances.len);
        const padded = std.mem.alignForward(usize, bounds.len, lanes);
        try t.data.resize(a, padded * cols);
        try t.elig.resize(a, padded);
        t.padded = padded;
        const sx = t.col(.sx);
        const sy = t.col(.sy);
        const r = t.col(.r);
        const bx = t.col(.bx);
        const by = t.col(.by);
        const rx = t.col(.rx);
        const ry = t.col(.ry);
        const t_lo = t.col(.t_lo);
        const all_bits: u32 = @popCount(cascade_bits);
        var masked: u32 = 0;
        for (bounds, instances, 0..) |*b, *inst, i| {
            var e: u8 = 0;
            if (b.ok) {
                const bits = @as(u8, @bitCast(b.cast)) & cascade_bits;
                masked += all_bits - @popCount(bits);
                // The wading clip: a wading caster entirely under the water level casts nothing (as `addShadowViewOf`).
                if (!(clip != null and inst.wade and b.box.max.y <= clip.?)) e = bits;
            }
            t.elig.items[i] = e;
            const sp = basis.span(b.box);
            sx[i] = b.center.dot(basis.x);
            sy[i] = b.center.dot(basis.y);
            r[i] = b.radius;
            bx[i] = sp.x;
            by[i] = sp.y;
            rx[i] = sp.rx;
            ry[i] = sp.ry;
            t_lo[i] = sp.t_lo;
        }
        @memset(t.elig.items[bounds.len..], 0);
        for (0..cols) |c| @memset(t.data.items[c * padded + bounds.len ..][0 .. padded - bounds.len], 0);
        return masked;
    }

    /// Appends, ascending, the instances cascade `c` (bit `bit` of the masks) takes: inside its four sides by the bounding
    /// sphere and by the box, and not past its far end (`casterTestAs` for a cascade, the same comparisons, NaN accepting).
    fn accept(t: *const LightSpace, c: *const lights3d.Cascade, bit: u8, out: *std.ArrayList(u32)) void {
        const Mask = @Int(.unsigned, lanes);
        const cx: V = @splat(c.cx);
        const cy: V = @splat(c.cy);
        const half: V = @splat(c.half);
        const t_max: V = @splat(c.t_max);
        const want: @Vector(lanes, u8) = @splat(bit);
        const zero: @Vector(lanes, u8) = @splat(0);
        const sx = t.col(.sx);
        const sy = t.col(.sy);
        const r = t.col(.r);
        const bx = t.col(.bx);
        const by = t.col(.by);
        const rx = t.col(.rx);
        const ry = t.col(.ry);
        const t_lo = t.col(.t_lo);
        var i: usize = 0;
        while (i < t.padded) : (i += lanes) {
            const e: @Vector(lanes, u8) = t.elig.items[i..][0..lanes].*;
            const on: Mask = @bitCast(e & want != zero);
            if (on == 0) continue;
            const vr: V = r[i..][0..lanes].*;
            const out_s: Mask = @as(Mask, @bitCast(@abs(@as(V, sx[i..][0..lanes].*) - cx) - vr > half)) | @as(Mask, @bitCast(@abs(@as(V, sy[i..][0..lanes].*) - cy) - vr > half));
            const out_b: Mask = @as(Mask, @bitCast(@abs(@as(V, bx[i..][0..lanes].*) - cx) - @as(V, rx[i..][0..lanes].*) > half)) | @as(Mask, @bitCast(@abs(@as(V, by[i..][0..lanes].*) - cy) - @as(V, ry[i..][0..lanes].*) > half));
            const far: Mask = @bitCast(@as(V, t_lo[i..][0..lanes].*) > t_max);
            var m = on & ~(out_s | out_b | far);
            while (m != 0) : (m &= m - 1) out.appendAssumeCapacity(@intCast(i + @ctz(m)));
        }
    }
};

/// The target formats a scene is built for (RGBA8, the other 8-bit one, RGBA16F): `State.pipes` has one set each.
const pipe_sets = 3;

pub const State = struct {
    a: std.mem.Allocator,
    /// No GPU object is ever created (HeadlessDrawer).
    headless: bool,
    device: ?dev.Device = null,
    meshes: std.ArrayList(MeshSlot) = .empty,
    /// Slots `unloadMesh` marked dead; `reset` frees them.
    dead_meshes: u32 = 0,
    vats: std.ArrayList(VatSlot) = .empty,
    dead_vats: u32 = 0,
    /// The skinned and VAT pipelines some frame has needed (`skin_bit`, `vat_bit`); `ensureAnim` builds them for every
    /// built target format at the frame boundary, so encoding never creates one.
    anim_mask: u32 = 0,
    /// By target format: RGBA8, the swapchain's, and the HDR world's RGBA16F (`pipeIndex`).
    pipes: [pipe_sets]PipeSet = @splat(.{}),
    ready: bool = false,
    samplers: [36]?*sdl.SDL_GPUSampler = @splat(null),
    depth: [max_depth_targets]DepthTarget = @splat(.{}),
    views: [max_views]ViewTarget = @splat(.{}),
    view_regs: [max_views]?struct { id: u16, view: View } = @splat(null),
    /// Counts frames (`reset`); a depth target used this frame is never replaced.
    frame: u64 = 1,
    /// View textures created so far (a tweened view size must not raise it every frame).
    view_creates: u32 = 0,
    staged: Staged = .{},
    /// The most quads one billboard draw may hold (the drawer's shared quad index buffer).
    quad_cap: u32 = 1,
    bufs: [slots]SlotBuffers = @splat(.{}),

    scenes: std.ArrayList(SceneDraw) = .empty,
    draws: std.ArrayList(Draw) = .empty,
    /// The outline and silhouette draws of the frame, and while a scene is added the primitives that want them, sorted into groups.
    fx_draws: std.ArrayList(FxDraw) = .empty,
    fx_items: std.ArrayList(SortItem) = .empty,
    /// The outline pipelines some frame has needed (bits of `fxIndex`); `ensureFx` builds them at the frame boundary.
    fx_mask: u32 = 0,
    /// The outline pipelines that failed to build (bits of `fxIndex`): never asked for again, and their draws are skipped.
    fx_failed: u32 = 0,
    /// Tests: the next `ensureFx` fails as if the driver refused the pipelines.
    fail_fx_build: bool = false,
    /// The blob pipelines some frame has needed (`blob_plain`, `blob_fog`); `ensureBlob` builds them at the frame boundary.
    blob_mask: u8 = 0,
    /// A blob pipeline failed to build: never asked for again, and the blobs are skipped. A live reload tries again.
    blob_failed: bool = false,
    /// Tests: the next blob pipeline build fails as if the driver refused it.
    fail_blob_build: bool = false,
    records: std.ArrayList(Record) = .empty,
    vertices: std.ArrayList(BillboardVertex) = .empty,
    /// The frame's skin palettes: each skinned instance drawn appends its joints' matrices once.
    palette: std.ArrayList([16]f32) = .empty,
    /// Per instance of the scene being built: its palette's first matrix in `palette`, once appended.
    skin_base: std.ArrayList(u32) = .empty,
    /// The most bytes of atlas `loadVat` takes (`default_max_vat_bytes`; a test lowers it to trip the error with a small blob).
    max_vat_bytes: usize = default_max_vat_bytes,
    items: std.ArrayList(SortItem) = .empty,
    bb_items: std.ArrayList(SortItem) = .empty,
    skin_items: std.ArrayList(SortItem) = .empty,
    vat_items: std.ArrayList(SortItem) = .empty,
    blend_items: std.ArrayList(SortItem) = .empty,
    /// Scratch for `sortItems`: as long as the longest list above.
    sort_tmp: std.ArrayList(SortItem) = .empty,
    /// The textures the scene's opaque billboards use, in first-seen order: an alpha-tested billboard sorts by its texture's
    /// index here, which does not depend on where the allocator put the texture.
    bb_textures: std.ArrayList(*sdl.SDL_GPUTexture) = .empty,
    /// The render target's pixels per layer unit for the scene `addScene` is about to add (`Billboard.pixel_scale`'s snap grid);
    /// the drawer sets it before each scene. 1 unless the world target is scaled.
    pixel_grid: [2]f32 = .{ 1, 1 },
    stats: Stats = .{},

    /// The accepted environment effects of the frame's scenes (`SceneDraw.effects_begin`), and their per-scene payloads (`hooks.PayloadWriter`).
    /// Both are cleared by `reset`, so a frame encoded more than once (`Drawer.warm`) reads the same records each time.
    effects: std.ArrayList(EffectRef) = .empty,
    effect_bytes: std.ArrayListAligned(u8, .@"16") = .empty,
    /// What the effects appended through `PayloadWriter.storage`, uploaded as one storage buffer (`PassParams.effect_storage`).
    effect_storage: std.ArrayListAligned(u8, .@"16") = .empty,
    /// The lit and shadow pipelines some frame has needed (`ensureLit`, `ensureShadow` build them at the frame boundary).
    lit_mask: u32 = 0,
    /// By `SlimKind` less one, the lit pipelines (the layout of `lit_mask`) that scenes without shadows have drawn, or `prepareLights` warmed for a game without shadows:
    /// `ensureSlim` builds their slim twins. The full ones in `lit_mask` stay built, so a scene that gains shadows or rain, or whose slim
    /// pipeline is not ready, draws without a stall.
    slim_mask: [2]u32 = .{ 0, 0 },
    /// The slim sets (dry, wet) `prepareLights` was asked to warm: a model loaded later adds its bits to their masks.
    slim_warm: [2]bool = .{ false, false },
    /// The lit pipelines (`litMeshBit` and friends) of every model loaded so far (`loadMesh`, `loadVat`).
    model_bits: u32 = 0,
    /// Test only: the next slim pipeline build fails as if the driver refused it.
    fail_slim_build: bool = false,
    /// The pipeline sets (`pipeIndex`) that slim scenes draw into or `prepareLights` was told of: only those get slim pipelines.
    slim_formats: u8 = 0,
    /// `prepareLights` ran: the lit pipelines are warm, so `stage` builds no slim pipeline (a scene whose slim twin is missing draws with the full one).
    /// Without it (a game that never prepares) the slim pipelines are built `slim_per_frame` a frame, like its lit ones.
    lit_prepared: bool = false,
    /// A test turns the slim pipelines off to compare their pixels with the full shader's.
    slim: bool = true,
    shadow_mask: u32 = 0,
    shadow_pipes: [8]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// The occlusion's depth-only prepass pipelines, by `aoDepthBit`: they cull like the colour pass's variants (the shadow casters do not).
    ao_depth_mask: u32 = 0,
    ao_depth_pipes: [16]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// The pipeline sets (`pipeIndex`) whose targets an occluded scene drew into or was prepared for: only those get occlusion variants.
    ao_formats: u8 = 0,
    /// A lit scene was added this frame, and the atlas size the frame's scenes want. The atlas only grows, at the frame boundary.
    lit_frame: bool = false,
    atlas_need: [2]u32 = .{ 0, 0 },
    atlas: ?*sdl.SDL_GPUTexture = null,
    atlas_size: [2]u32 = .{ 0, 0 },
    atlas_sampler: ?*sdl.SDL_GPUSampler = null,
    /// Linear, clamped on all three axes, no mips: the fog volumes' (a repeating W would blend the last slice with the first).
    fog_sampler: ?*sdl.SDL_GPUSampler = null,
    /// The frame's light buffer (every lit scene's chunk, in vec4s) and shadow maps.
    lit: std.ArrayList([4]u32) = .empty,
    shadow_views: std.ArrayList(ShadowView) = .empty,
    shadow_draws: std.ArrayList(Draw) = .empty,
    caster_indices: std.ArrayList(u32) = .empty,
    // Scratch of the lighting build, kept between frames.
    froxels: std.ArrayList(g3.Aabb) = .empty,
    froxel_key: ?FroxelKey = null,
    l_vis: std.ArrayList(u32) = .empty,
    l_spheres: std.ArrayList(g3.Sphere) = .empty,
    l_lamps: std.ArrayList(lights3d.Lamp) = .empty,
    l_scores: std.ArrayList(f32) = .empty,
    l_first: std.ArrayList(f32) = .empty,
    l_counts: std.ArrayList(u32) = .empty,
    l_cells: std.ArrayList(u32) = .empty,
    l_indices: std.ArrayList(u32) = .empty,
    /// The frame and scene index `sh_mesh` and `sh_vat` hold the bounds of.
    sh_bounds_frame: ?u64 = null,
    sh_bounds_index: u32 = 0,
    sh_mesh: std.ArrayList(CasterBound) = .empty,
    sh_vat: std.ArrayList(CasterBound) = .empty,
    /// Per VAT instance of the scene being built: its record, made once by `addScene`'s cull for the colour pass and its
    /// shadow views (valid where `vat_cached` is set: the instances the colour pass draws).
    vat_cache: std.ArrayList(Record) = .empty,
    vat_cached: std.ArrayList(bool) = .empty,
    /// Which scene filled the cache (the frame and the scene's index) and its wading clip: a shadow view of another scene, or
    /// one with another clip, makes its records itself.
    vat_cache_frame: u64 = 0,
    vat_cache_index: u32 = std.math.maxInt(u32),
    vat_cache_clip_on: bool = false,
    sh_static_records: std.ArrayList(u32) = .empty,
    /// The instances of the bounds whose `cast` mask leaves out local lights (`Stats.shadow_casters_masked`, per light).
    sh_masked_local: u32 = 0,
    /// The instances within reach of the local light whose shadow maps are being built (`LightReach`).
    sh_reach_mesh: std.ArrayList(u32) = .empty,
    /// Local light maps test only the casters in the light's reach (GKIT-51); a test turns it off to compare.
    reach_filter: bool = true,
    sh_reach_vat: std.ArrayList(u32) = .empty,
    /// The casters in the sun's light space, built once per scene for its cascades (GKIT-56); a cascade view's casters go
    /// through `sh_reach_mesh` and `sh_reach_vat` too. A test turns the prefilter off to compare.
    sh_sun_mesh: LightSpace = .{},
    sh_sun_vat: LightSpace = .{},
    cascade_prefilter: bool = true,
    sh_items: std.ArrayList(CasterItem) = .empty,
    sh_groups: std.ArrayList(CasterGroup) = .empty,
    /// Open-addressing index over `sh_groups` (stamped, so a new view needs no clearing).
    sh_table: []GroupSlot = &.{},
    sh_stamp: u32 = 0,

    // Volumetric fog (docs/3d.md "Volumetric fog").
    /// `unsupported` once the device cannot run the fog (no RGBA16F storage volumes or compute) or a fog pipeline failed.
    fog_state: FogState = .unknown,
    /// The fog of the frame's one fogged scene, and the grid this frame's fog wants (0: none).
    fog_frame: ?FogFrame = null,
    fog_need: [3]u32 = .{ 0, 0, 0 },
    fog_volumes: FogVolumes = .{},
    /// Inject and integrate.
    fog_compute: [2]?*sdl.SDL_GPUComputePipeline = @splat(null),
    /// The skinned, VAT and lit fog pipelines fogged scenes have asked for (the layout of `anim_mask` and `lit_mask`).
    fog_anim_mask: u32 = 0,
    fog_lit_mask: u32 = 0,
    /// Which scatter volume this frame writes (the other is the history), whether the history holds the last frame, the fog
    /// frames since the history began (the jitter index), the `frame` of the last fogged pass and that pass's camera.
    fog_cur: u1 = 0,
    fog_hist: bool = false,
    fog_counter: u32 = 0,
    fog_last: u64 = 0,
    fog_prev: struct { view_proj: [16]f32 = Mat4.identity.m, map: [4]f32 = @splat(0), clip_map: [4]f32 = @splat(0) } = .{},

    // Ambient occlusion (docs/3d.md "Ambient occlusion").
    /// `unsupported` once the device cannot sample depth or render R8, RG32F and R32F, or an occlusion resource failed.
    ao_state: FogState = .unknown,
    /// The frame's one scene with occlusion, and the target size (and resolution) this frame's occlusion wants (0: none).
    ao_frame: ?u32 = null,
    ao_need: [2]u32 = .{ 0, 0 },
    ao_need_half: bool = true,
    /// The raw occlusion and its horizontal blur (the occlusion's size, RG32F: visibility and view depth; the vertical blur
    /// writes the first again), the final texture the lit shaders sample (the target's size, R8) and the view z of the pixel
    /// each occlusion texel stands for (the occlusion's size, R32F), which the horizon taps read.
    ao_tex: [4]?*sdl.SDL_GPUTexture = @splat(null),
    ao_size: [2]u32 = .{ 0, 0 },
    ao_half: bool = true,
    ao_bytes: u64 = 0,
    /// The view z pass (R32F), the occlusion and blur passes (RG32F), then the upsample (R8).
    ao_view: ?*sdl.SDL_GPUGraphicsPipeline = null,
    ao_gen: ?*sdl.SDL_GPUGraphicsPipeline = null,
    ao_blur: ?*sdl.SDL_GPUGraphicsPipeline = null,
    ao_up: ?*sdl.SDL_GPUGraphicsPipeline = null,
    ao_masks: AoMasks = .{},
    ao_plain: bool = false,
    ao_fogged: bool = false,

    // The occlusion map (docs/3d.md "Occlusion map").
    /// The frame's one scene with a map, and the map side this frame wants (0: none).
    occ_frame: ?u32 = null,
    occ_need: u32 = 0,
    /// The occlusion map: a depth texture of its own (the shadow atlas is redrawn every frame; this one persists between refreshes).
    occ_tex: ?*sdl.SDL_GPUTexture = null,
    occ_size: u32 = 0,
    /// The map holds a drawn frame (false after it is created), the frame of the last refresh and what that refresh covered.
    occ_valid: bool = false,
    occ_last: ?u64 = null,
    /// The frame and the scene index the map was last granted to: a map is reused only by the same scene on the frame after (a frame without
    /// it, or a different scene in its place, leaves it stale).
    occ_seen: ?u64 = null,
    occ_owner: ?u32 = null,
    occ_win: wet3d.Window = .{ .x = 0, .z = 0, .half = 1, .texel = 1 },
    occ_top: f32 = 0,
    /// The wading level the map was last drawn with (null: none), so a changed level redraws it.
    occ_clip: ?u32 = null,
    occ_range: f32 = 1,

    // Depth of field (docs/3d.md "Depth of field").
    dof_state: FogState = .unknown,
    /// The frame's one scene with depth of field; the world target's size and format it wants (0: none).
    dof_frame: ?u32 = null,
    /// The depth texture of the scene that has depth of field or soft particles: kept for what reads it after the scene, never shared.
    kept_depth: DepthTarget = .{},
    /// The frame's one scene with soft particles.
    soft_frame: ?u32 = null,
    /// That scene's pass has run and cleared and stored its depth this frame (a scene that could not draw leaves it false).
    soft_written: bool = false,
    /// The scene that asked for soft particles first this frame (`soft_frame` on the GPU; also set headless, where soft particles are not
    /// drawn): what the one-kept-depth rule checks.
    soft_claim: ?u32 = null,
    /// The frame's one scene with `Scene3d.keep_depth`, and whether its pass has stored its depth this frame.
    keep_frame: ?u32 = null,
    keep_written: bool = false,

    pub fn init(a: std.mem.Allocator, headless: bool) State {
        return .{ .a = a, .headless = headless };
    }

    pub fn deinit(s: *State) void {
        if (s.device) |device| {
            for (&s.pipes) |*set| {
                set.pipes.deinit(device);
                set.fog.deinit(device);
                set.ao.deinit(device);
                set.ao_fog.deinit(device);
                set.deinitFx(device);
                for (set.slim) |list| for (list) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
            }
            s.fog_volumes.release(device);
            for (s.fog_compute) |h| if (h) |x| sdl.SDL_ReleaseGPUComputePipeline(device.handle, x);
            for (s.ao_tex) |t| if (t) |x| sdl.SDL_ReleaseGPUTexture(device.handle, x);
            for ([_]?*sdl.SDL_GPUGraphicsPipeline{ s.ao_view, s.ao_gen, s.ao_blur, s.ao_up }) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
            if (s.kept_depth.texture) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            for (s.shadow_pipes) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
            if (s.occ_tex) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            for (s.ao_depth_pipes) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
            if (s.atlas) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            if (s.atlas_sampler) |h| sdl.SDL_ReleaseGPUSampler(device.handle, h);
            if (s.fog_sampler) |h| sdl.SDL_ReleaseGPUSampler(device.handle, h);
            for (s.samplers) |x| if (x) |h| sdl.SDL_ReleaseGPUSampler(device.handle, h);
            for (s.depth) |d| if (d.texture) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            for (s.views) |v| if (v.texture) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            for (&s.bufs) |*b| {
                b.records.release(device);
                b.vertices.release(device);
                b.palette.release(device);
                b.lit.release(device);
                b.caster_indices.release(device);
                b.effect_storage.release(device);
            }
        }
        for (s.meshes.items) |m| if (m.rec) |rec| s.releaseMesh(rec);
        s.meshes.deinit(s.a);
        for (s.vats.items) |v| if (v.rec) |rec| s.releaseVat(s.device, rec);
        s.vats.deinit(s.a);
        s.palette.deinit(s.a);
        s.skin_base.deinit(s.a);
        s.skin_items.deinit(s.a);
        s.vat_items.deinit(s.a);
        s.scenes.deinit(s.a);
        s.effects.deinit(s.a);
        s.effect_bytes.deinit(s.a);
        s.effect_storage.deinit(s.a);
        s.draws.deinit(s.a);
        s.fx_draws.deinit(s.a);
        s.fx_items.deinit(s.a);
        s.records.deinit(s.a);
        s.vertices.deinit(s.a);
        s.items.deinit(s.a);
        s.bb_items.deinit(s.a);
        s.blend_items.deinit(s.a);
        s.sort_tmp.deinit(s.a);
        s.bb_textures.deinit(s.a);
        s.lit.deinit(s.a);
        s.shadow_views.deinit(s.a);
        s.shadow_draws.deinit(s.a);
        s.caster_indices.deinit(s.a);
        s.froxels.deinit(s.a);
        s.l_vis.deinit(s.a);
        s.l_spheres.deinit(s.a);
        s.l_lamps.deinit(s.a);
        s.l_scores.deinit(s.a);
        s.l_first.deinit(s.a);
        s.l_counts.deinit(s.a);
        s.l_cells.deinit(s.a);
        s.l_indices.deinit(s.a);
        s.sh_mesh.deinit(s.a);
        s.sh_vat.deinit(s.a);
        s.vat_cache.deinit(s.a);
        s.vat_cached.deinit(s.a);
        s.sh_static_records.deinit(s.a);
        s.sh_reach_mesh.deinit(s.a);
        s.sh_reach_vat.deinit(s.a);
        s.sh_sun_mesh.deinit(s.a);
        s.sh_sun_vat.deinit(s.a);
        s.sh_items.deinit(s.a);
        s.sh_groups.deinit(s.a);
        if (s.sh_table.len != 0) s.a.free(s.sh_table);
    }

    pub fn reset(s: *State) void {
        s.frame += 1;
        s.staged = .{};
        if (s.dead_meshes != 0) {
            for (s.meshes.items) |*slot| if (slot.dead) {
                if (slot.rec) |rec| s.releaseMesh(rec);
                slot.rec = null;
                slot.dead = false;
            };
            s.dead_meshes = 0;
        }
        if (s.dead_vats != 0) {
            for (s.vats.items) |*slot| if (slot.dead) {
                if (slot.rec) |rec| s.releaseVat(s.device, rec);
                slot.rec = null;
                slot.dead = false;
            };
            s.dead_vats = 0;
        }
        if (s.device) |device| {
            // A depth target nothing has used for a while (every slot's frames have finished) goes back to the device.
            for (&s.depth) |*d| if (d.texture) |t| if (s.frame - d.used > slots + 1) {
                sdl.SDL_ReleaseGPUTexture(device.handle, t);
                d.* = .{};
            };
            s.sweepViews(device);
        }
        s.scenes.clearRetainingCapacity();
        s.effects.clearRetainingCapacity();
        s.effect_bytes.clearRetainingCapacity();
        s.effect_storage.clearRetainingCapacity();
        s.draws.clearRetainingCapacity();
        s.fx_draws.clearRetainingCapacity();
        s.records.clearRetainingCapacity();
        s.vertices.clearRetainingCapacity();
        s.palette.clearRetainingCapacity();
        s.lit.clearRetainingCapacity();
        s.shadow_views.clearRetainingCapacity();
        s.shadow_draws.clearRetainingCapacity();
        s.caster_indices.clearRetainingCapacity();
        s.lit_frame = false;
        s.atlas_need = .{ 0, 0 };
        s.fog_frame = null;
        s.fog_need = .{ 0, 0, 0 };
        s.ao_frame = null;
        s.ao_need = .{ 0, 0 };
        s.occ_frame = null;
        s.occ_need = 0;
        s.dof_frame = null;
        s.soft_frame = null;
        s.soft_written = false;
        s.soft_claim = null;
        s.keep_frame = null;
        s.keep_written = false;
        s.stats = .{ .frame = s.frame };
    }

    // -- views --------------------------------------------------------------------------------------------------------

    /// Registers (or with null removes) the scene behind UI view `id`. At most `max_views` at a time. A removed view's
    /// texture is released by the next `reset` (or when another view needs its slot), not here: a frame may be half built.
    pub fn setView(s: *State, id: u16, view: ?View) !void {
        if (id == 0) return error.InvalidViewId;
        for (&s.view_regs) |*r| if (r.*) |x| if (x.id == id) {
            r.* = if (view) |v| .{ .id = id, .view = v } else null;
            return;
        };
        const v = view orelse return;
        for (&s.view_regs) |*r| if (r.* == null) {
            r.* = .{ .id = id, .view = v };
            return;
        };
        return error.TooManyViews;
    }

    pub fn viewFor(s: *const State, id: u16) ?View {
        for (s.view_regs) |r| if (r) |x| if (x.id == id) return x.view;
        return null;
    }

    pub fn hasViews(s: *const State) bool {
        for (s.view_regs) |r| if (r != null) return true;
        return false;
    }

    // -- meshes -------------------------------------------------------------------------------------------------------

    pub const MeshStats = struct { primitives: u32, vertices: u32, indices: u32 };

    pub fn meshInfo(s: *const State, id: MeshId) ?MeshStats {
        const rec = s.meshRec(id) orelse return null;
        var out: MeshStats = .{ .primitives = @intCast(rec.prims.len), .vertices = 0, .indices = 0 };
        for (rec.prims) |p| {
            out.indices += p.index_count;
            out.vertices += p.vertex_count;
        }
        return out;
    }

    /// The slot an id names (its low half minus one), whether or not the id is still alive.
    fn slotOf(s: *const State, id: MeshId) ?usize {
        const low = @backingInt(id) & 0xFFFF;
        if (low == 0 or low > s.meshes.items.len) return null;
        return low - 1;
    }

    /// The drawer's device runs the wading clip's vertex stages (`Device.Options.wading_clip` was asked and the backend can). The CPU-only path (no device)
    /// says yes, so its draw lists carry the flags; only the device-less CPU unit tests reach that, every drawer has a device.
    fn clipSupported(s: *const State) bool {
        return if (s.device) |d| d.clip_distance else true;
    }

    /// The three vertex stages (static, skinned, VAT) as shader files: the ones that write the clip distance on a device that has it, else the
    /// plain ones (docs/3d.md "Wading clip"). One choice per device, so no pipeline count depends on it.
    fn meshVertex(device: dev.Device) [2][]const u8 {
        return if (device.clip_distance) .{ host.builtinShader("pbr_vertex_clip")[0], host.builtinShader("pbr_vertex_clip")[1] } else .{ host.builtinShader("pbr_vertex")[0], host.builtinShader("pbr_vertex")[1] };
    }
    fn skinVertex(device: dev.Device) [2][]const u8 {
        return if (device.clip_distance) .{ host.builtinShader("pbr_skin_vertex_clip")[0], host.builtinShader("pbr_skin_vertex_clip")[1] } else .{ host.builtinShader("pbr_skin_vertex")[0], host.builtinShader("pbr_skin_vertex")[1] };
    }
    fn vatVertex(device: dev.Device) [2][]const u8 {
        return if (device.clip_distance) .{ host.builtinShader("pbr_vat_vertex_clip")[0], host.builtinShader("pbr_vat_vertex_clip")[1] } else .{ host.builtinShader("pbr_vat_vertex")[0], host.builtinShader("pbr_vat_vertex")[1] };
    }

    /// The model of a live id; null for an id that was unloaded, even when a later model reuses its slot.
    pub fn meshRec(s: *const State, id: MeshId) ?*const MeshRec {
        const at = s.slotOf(id) orelse return null;
        const slot = &s.meshes.items[at];
        if (slot.dead or slot.gen != @as(u16, @truncate(@backingInt(id) >> 16))) return null;
        if (slot.rec) |*rec| return rec;
        return null;
    }

    /// Parses `bytes` (a GKMS blob) and uploads its vertex and index buffers. `solid` stands in for a missing texture.
    /// Needs a frame boundary: creates buffers and submits a copy.
    pub fn loadMesh(s: *State, device: dev.Device, bytes: []const u8, resolver: ?TextureResolver) !MeshId {
        const id = try s.parseMesh(device, bytes, resolver);
        s.noteModel(device, meshLitBits(s.meshRec(id).?));
        return id;
    }

    fn parseMesh(s: *State, device: dev.Device, bytes: []const u8, resolver: ?TextureResolver) !MeshId {
        const mesh = try gk_mesh.Mesh.parse(bytes);
        if (mesh.mesh_count == 0) return error.EmptyMesh;
        var list: std.ArrayList(PrimRec) = .empty;
        errdefer {
            for (list.items) |p| s.releasePrim(p);
            list.deinit(s.a);
        }
        // Node transforms within the model. A file without nodes draws each mesh once at the origin.
        const worlds = try s.a.alloc(Mat4, @max(mesh.node_count, 1));
        defer s.a.free(worlds);
        var uses: usize = 0;
        var i: u32 = 0;
        while (i < mesh.node_count) : (i += 1) {
            const n = mesh.node(i);
            const local = Mat4.fromTrs(.{
                .translation = Vec3.init(n.translation[0], n.translation[1], n.translation[2]),
                .rotation = g3.Quat.init(n.rotation[0], n.rotation[1], n.rotation[2], n.rotation[3]),
                .scale = Vec3.init(n.scale[0], n.scale[1], n.scale[2]),
            });
            worlds[i] = if (n.parent) |p| worlds[p].mul(local) else local;
            if (n.mesh != null) uses += 1;
        }
        const Use = struct { mesh: u32, world: Mat4, identity: bool };
        const placed = try s.a.alloc(Use, if (uses == 0) mesh.mesh_count else uses);
        defer s.a.free(placed);
        if (uses == 0) {
            for (placed, 0..) |*u, k| u.* = .{ .mesh = @intCast(k), .world = Mat4.identity, .identity = true };
        } else {
            var k: usize = 0;
            i = 0;
            while (i < mesh.node_count) : (i += 1) {
                const n = mesh.node(i);
                if (n.mesh) |m| {
                    placed[k] = .{ .mesh = m, .world = worlds[i], .identity = std.mem.eql(f32, &worlds[i].m, &Mat4.identity.m) };
                    k += 1;
                }
            }
        }
        // The primitives the model draws, counted over its nodes (a mesh used by several nodes counts for each).
        var placed_prims: usize = 0;
        for (placed) |use| placed_prims += mesh.mesh(use.mesh).primitive_count;
        if (placed_prims > max_prims) return error.TooManyPrimitives;
        // One transfer buffer for every primitive's vertices and indices.
        var total: usize = 0;
        for (0..mesh.primitive_count) |p| {
            const prim = mesh.primitive(@intCast(p));
            total += mesh.vertexBytes(@intCast(p)).len + mesh.skinVertexBytes(@intCast(p)).len + mesh.casterIndexBytes(@intCast(p)).len + if (prim.index32()) prim.index_count * 4 else prim.index_count * 2;
        }
        const staging = if (s.headless) null else try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, std.math.cast(u32, total) orelse return error.TooLarge);
        defer if (staging) |t| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, t);
        const Upload = struct { vertex: ?*sdl.SDL_GPUBuffer, index: ?*sdl.SDL_GPUBuffer, skin: ?*sdl.SDL_GPUBuffer = null, caster: ?*sdl.SDL_GPUBuffer = null, vbytes: u32, ibytes: u32, sbytes: u32 = 0, cbytes: u32 = 0, voff: u32, ioff: u32, soff: u32 = 0, coff: u32 = 0 };
        const uploads = try s.a.alloc(Upload, mesh.primitive_count);
        defer s.a.free(uploads);
        const claimed = try s.a.alloc(bool, mesh.primitive_count);
        defer s.a.free(claimed);
        @memset(claimed, false);
        // A primitive no node uses, or one a failed load never handed to `list`, is released here.
        errdefer for (uploads, claimed) |*u, c| if (!c) {
            if (u.vertex) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            if (u.index) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            if (u.skin) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            if (u.caster) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            u.vertex = null;
            u.index = null;
            u.skin = null;
            u.caster = null;
        };
        @memset(uploads, .{ .vertex = null, .index = null, .vbytes = 0, .ibytes = 0, .voff = 0, .ioff = 0 });
        if (staging) |t| {
            const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, t, false) orelse return error.TransferMap;
            const memory: [*]u8 = @ptrCast(raw);
            var at: usize = 0;
            for (uploads, 0..) |*u, p| {
                const v = mesh.vertexBytes(@intCast(p));
                const x = mesh.indexBytes(@intCast(p));
                @memcpy(memory[at..][0..v.len], v);
                u.voff = @intCast(at);
                u.vbytes = @intCast(v.len);
                at += v.len;
                @memcpy(memory[at..][0..x.len], x);
                u.ioff = @intCast(at);
                u.ibytes = @intCast(x.len);
                at += x.len;
                const sv = mesh.skinVertexBytes(@intCast(p));
                @memcpy(memory[at..][0..sv.len], sv);
                u.soff = @intCast(at);
                u.sbytes = @intCast(sv.len);
                at += sv.len;
                const cv = mesh.casterIndexBytes(@intCast(p));
                @memcpy(memory[at..][0..cv.len], cv);
                u.coff = @intCast(at);
                u.cbytes = @intCast(cv.len);
                at += cv.len;
            }
            sdl.SDL_UnmapGPUTransferBuffer(device.handle, t);
            for (uploads) |*u| {
                u.vertex = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_VERTEX, .size = u.vbytes }) orelse return error.BufferCreation;
                u.index = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_INDEX, .size = u.ibytes }) orelse return error.BufferCreation;
                if (u.sbytes != 0) u.skin = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_VERTEX, .size = u.sbytes }) orelse return error.BufferCreation;
                if (u.cbytes != 0) u.caster = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_INDEX, .size = u.cbytes }) orelse return error.BufferCreation;
            }
            const cmd = try device.command();
            const copy = sdl.SDL_BeginGPUCopyPass(cmd);
            for (uploads) |u| {
                sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = t, .offset = u.voff }, &.{ .buffer = u.vertex, .size = u.vbytes }, false);
                sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = t, .offset = u.ioff }, &.{ .buffer = u.index, .size = u.ibytes }, false);
                if (u.sbytes != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = t, .offset = u.soff }, &.{ .buffer = u.skin, .size = u.sbytes }, false);
                if (u.cbytes != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = t, .offset = u.coff }, &.{ .buffer = u.caster, .size = u.cbytes }, false);
            }
            sdl.SDL_EndGPUCopyPass(copy);
            if (!device.submit(cmd)) return error.GpuSubmit;
        }
        const inf = Vec3.splat(std.math.inf(f32));
        var bounds_min = inf;
        var bounds_max = inf.neg();
        var static_min = inf;
        var static_max = inf.neg();
        var skin_min = inf;
        var skin_max = inf.neg();
        var joints: u32 = 0;
        for (placed) |use| {
            const info = mesh.mesh(use.mesh);
            var k: u32 = 0;
            while (k < info.primitive_count) : (k += 1) {
                const index = info.first_primitive + k;
                const prim = mesh.primitive(index);
                const bind: g3.Aabb = .{
                    .min = Vec3.init(prim.aabb_min[0], prim.aabb_min[1], prim.aabb_min[2]),
                    .max = Vec3.init(prim.aabb_max[0], prim.aabb_max[1], prim.aabb_max[2]),
                };
                const skin_info = if (prim.skin) |sk| mesh.skin(sk) else null;
                var rec: PrimRec = .{
                    .vertices = uploads[index].vertex,
                    .indices = uploads[index].index,
                    .skin_vertices = uploads[index].skin,
                    .caster_indices = uploads[index].caster,
                    .caster_index_count = prim.caster_index_count,
                    .caster_vertex_count = try s.casterVertexCount(mesh, index),
                    .owner = !claimed[index],
                    .index_count = prim.index_count,
                    .vertex_count = prim.vertex_count,
                    .wide = prim.index32(),
                    .gk_index = index,
                    .skin_wide = if (skin_info) |si| si.wide else false,
                    .joints = if (skin_info) |si| si.joint_count else 0,
                    .skin = prim.skin orelse 0,
                    // Without a palette a skinned primitive draws in its bind pose through the static pipeline, placed by its
                    // node's transform; below, a skin whose joints agree on one rest matrix replaces that (glTF ignores the
                    // node transform of a skinned mesh).
                    .aabb = bind.transform(use.world),
                    .local = use.world,
                    .identity = use.identity,
                    .variant = 0,
                    .material = defaultMaterial(),
                };
                if (skin_info) |si| {
                    joints = @max(joints, si.joint_count);
                    // With a palette the node's transform is ignored and the joints place the vertices: bound them by the raw
                    // box through every joint's bind matrix (`world * inverse bind`, which is the identity for a model
                    // whose inverse binds undo the joints' worlds, and the armature's own transform when they do not).
                    var box: g3.Aabb = .{ .min = inf, .max = inf.neg() };
                    var rest: ?Mat4 = null;
                    var rest_agrees = true;
                    var j: u32 = 0;
                    while (j < si.joint_count) : (j += 1) {
                        const joint = mesh.skinJoint(prim.skin.?, j);
                        std.debug.assert(joint.node < mesh.node_count); // `Mesh.parse` checked it
                        const bind_matrix = worlds[joint.node].mul(.{ .m = joint.ibm });
                        const moved = bind.transform(bind_matrix);
                        box = .{ .min = box.min.min(moved.min), .max = box.max.max(moved.max) };
                        if (rest) |r| {
                            rest_agrees = rest_agrees and nearMatrix(r, bind_matrix);
                        } else rest = bind_matrix;
                    }
                    rec.skin_aabb = box;
                    if (rest_agrees) if (rest) |r| {
                        // The bind pose the palette starts from: the fallback without a palette sits there, so an instance
                        // does not jump when its palette drops.
                        rec.aabb = bind.transform(r);
                        rec.local = r;
                        rec.identity = std.mem.eql(f32, &r.m, &Mat4.identity.m);
                    };
                    skin_min = skin_min.min(box.min);
                    skin_max = skin_max.max(box.max);
                } else {
                    static_min = static_min.min(rec.aabb.min);
                    static_max = static_max.max(rec.aabb.max);
                }
                try s.fillMaterial(device, &rec, mesh, prim.material, resolver);
                // A flat primitive (GKMS version 3): pbr.frag takes the facet normal from the derivatives of the world position, and the
                // VAT vertex stage skips the normal (the VAT draw passes the same bit on).
                if (prim.flatNormals()) rec.material.flags[0] |= flat_flag;
                bounds_min = bounds_min.min(rec.aabb.min);
                bounds_max = bounds_max.max(rec.aabb.max);
                try list.append(s.a, rec);
                claimed[index] = true;
            }
        }
        // Released here and nulled, so the errdefer above never releases them a second time.
        if (!s.headless) for (uploads, claimed) |*u, c| if (!c) {
            if (u.vertex) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            if (u.index) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            if (u.skin) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            if (u.caster) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
            u.vertex = null;
            u.index = null;
            u.skin = null;
            u.caster = null;
        };
        const box: g3.Aabb = .{ .min = bounds_min, .max = bounds_max };
        const owned = try list.toOwnedSlice(s.a);
        const skin_extent = skin_max.sub(skin_min);
        const skin_edge = if (joints != 0) @max(skin_extent.x, @max(skin_extent.y, skin_extent.z)) else 0;
        var rec: MeshRec = .{
            .prims = owned,
            .aabb = box,
            .sphere = .{ .center = box.center(), .radius = box.halfExtent().length() },
            .hash = gk_mesh.vat.meshHash(bytes),
            .joints = joints,
            .static_aabb = .{ .min = static_min, .max = static_max },
            .skin_aabb = .{ .min = skin_min, .max = skin_max },
            .has_static = static_min.x <= static_max.x,
            .skin_margin = default_skin_margin * skin_edge,
            .gk_prims = mesh.primitive_count,
        };
        // After this, `releaseMesh` owns `owned` and `skin_joints` and frees them once, whichever step fails.
        errdefer s.releaseMesh(rec);
        rec.skin_joints = try s.a.alloc(u32, mesh.skin_count);
        for (rec.skin_joints, 0..) |*n, k| n.* = mesh.skin(@intCast(k)).joint_count;
        for (s.meshes.items, 0..) |*slot, n| if (slot.rec == null) {
            slot.rec = rec;
            return idOf(slot.gen, n);
        };
        if (s.meshes.items.len >= 0xFFFF) return error.TooManyMeshes;
        try s.meshes.append(s.a, .{ .rec = rec });
        return idOf(0, s.meshes.items.len - 1);
    }

    fn idOf(gen: u16, slot: usize) MeshId {
        return @fromBackingInt((@as(u32, gen) << 16) | @as(u32, @intCast(slot + 1)));
    }

    fn defaultMaterial() MaterialUniform {
        return .{ .base_color = .{ 1, 1, 1, 1 }, .emissive = .{ 0, 0, 0, 1 }, .params = .{ 1, 1, 1, 0.5 }, .flags = .{ 0, 0, 0, 0 } };
    }

    fn fillMaterial(s: *State, device: dev.Device, rec: *PrimRec, mesh: gk_mesh.Mesh, index: ?u32, resolver: ?TextureResolver) !void {
        const none: gk_mesh.TextureRef = .{ .image = null, .wrap_s = .repeat, .wrap_t = .repeat, .filter = .linear, .srgb = false };
        var refs: [5]gk_mesh.TextureRef = @splat(none);
        if (index) |i| {
            const m = mesh.material(i);
            refs = m.textures;
            rec.material = .{
                .base_color = m.base_color,
                .emissive = .{ m.emissive[0], m.emissive[1], m.emissive[2], m.occlusion_strength },
                .params = .{ m.metallic, m.roughness, m.normal_scale, m.alpha_cutoff },
                .flags = .{ 0, 0, 0, 0 },
            };
            rec.variant = @as(u8, @backingInt(m.alpha_mode)) * 2 + @intFromBool(m.double_sided);
        }
        for (0..5) |slot| {
            const ref = refs[slot];
            if (ref.image) |image| if (resolver) |r| {
                rec.textures[slot] = r.resolve(r.ctx, mesh.image(image).uri);
            };
            const mips = if (rec.textures[slot]) |t| t.mips else false;
            if (!s.headless) rec.samplers[slot] = try s.sampler(device, ref.wrap_s, ref.wrap_t, ref.filter, mips);
        }
        // Flags: a normal map exists only when its texture resolved (a white stand-in is no tangent-space normal). Bits 3 to 5 say
        // the metal-roughness, occlusion and emissive maps resolved; pbr.frag skips the tap of a missing one, where the white stand-in
        // would give the same values.
        const f = &rec.material.flags[0];
        if (rec.textures[2] != null) f.* |= 1;
        if (refs[0].srgb) f.* |= 2;
        if (refs[4].srgb) f.* |= 4;
        if (rec.textures[1] != null) f.* |= 8;
        if (rec.textures[3] != null) f.* |= 16;
        if (rec.textures[4] != null) f.* |= 32;
    }

    fn samplerKey(ws: gk_mesh.format.Wrap, wt: gk_mesh.format.Wrap, filter: gk_mesh.format.Filter, mips: bool) usize {
        return ((@as(usize, @backingInt(ws)) * 3 + @backingInt(wt)) * 2 + @backingInt(filter)) * 2 + @intFromBool(mips);
    }

    fn sampler(s: *State, device: dev.Device, ws: gk_mesh.format.Wrap, wt: gk_mesh.format.Wrap, filter: gk_mesh.format.Filter, mips: bool) !*sdl.SDL_GPUSampler {
        const key = samplerKey(ws, wt, filter, mips);
        if (s.samplers[key]) |h| return h;
        const linear = filter == .linear;
        const f: sdl.SDL_GPUFilter = if (linear) sdl.SDL_GPU_FILTER_LINEAR else sdl.SDL_GPU_FILTER_NEAREST;
        const h = sdl.SDL_CreateGPUSampler(device.handle, &.{
            .min_filter = f,
            .mag_filter = f,
            .mipmap_mode = if (linear) sdl.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR else sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST,
            .max_lod = if (mips) 32 else 0,
            .address_mode_u = address(ws),
            .address_mode_v = address(wt),
            .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_REPEAT,
        }) orelse return error.SamplerCreation;
        s.samplers[key] = h;
        return h;
    }

    fn address(w: gk_mesh.format.Wrap) sdl.SDL_GPUSamplerAddressMode {
        return switch (w) {
            .repeat => sdl.SDL_GPU_SAMPLERADDRESSMODE_REPEAT,
            .clamp => sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            .mirror => sdl.SDL_GPU_SAMPLERADDRESSMODE_MIRRORED_REPEAT,
        };
    }

    /// Whether two matrices are the same up to float noise (relative to their entries, at least 1e-4 absolute).
    fn nearMatrix(a: Mat4, b: Mat4) bool {
        for (a.m, b.m) |x, y| if (@abs(x - y) > 1e-4 * @max(1, @max(@abs(x), @abs(y)))) return false;
        return true;
    }

    fn releasePrim(s: *State, p: PrimRec) void {
        if (s.headless or !p.owner) return;
        const device = s.device orelse return;
        if (p.vertices) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
        if (p.indices) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
        if (p.skin_vertices) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
        if (p.caster_indices) |b| sdl.SDL_ReleaseGPUBuffer(device.handle, b);
    }

    /// How many of primitive `index`'s vertices its caster list uses (0 without one), for `Stats.shadow_vertices`.
    fn casterVertexCount(s: *State, mesh: gk_mesh.Mesh, index: u32) !u32 {
        const prim = mesh.primitive(index);
        if (prim.caster_index_count == 0) return 0;
        const seen = try s.a.alloc(bool, prim.vertex_count);
        defer s.a.free(seen);
        @memset(seen, false);
        const bytes = mesh.casterIndexBytes(index);
        var used: u32 = 0;
        for (0..prim.caster_index_count) |k| {
            const v: usize = if (prim.index32()) std.mem.readInt(u32, bytes[k * 4 ..][0..4], .little) else std.mem.readInt(u16, bytes[k * 2 ..][0..2], .little);
            used += @intFromBool(!seen[v]);
            seen[v] = true;
        }
        return used;
    }

    fn releaseMesh(s: *State, rec: MeshRec) void {
        for (rec.prims) |p| s.releasePrim(p);
        s.a.free(rec.prims);
        s.a.free(rec.skin_joints);
    }

    /// Unloads a model. The id is dead at once (`addScene` skips it, and so does a later model that reuses the slot), but
    /// the buffers are released by the next `reset`: draws a frame already built from it still finish, and the GPU keeps
    /// them until the frames in flight do.
    pub fn unloadMesh(s: *State, id: MeshId) void {
        if (s.meshRec(id) == null) return;
        const slot = &s.meshes.items[s.slotOf(id).?];
        slot.dead = true;
        slot.gen +%= 1;
        s.dead_meshes += 1;
    }

    /// Sets the metres added around a skinned model's bind-pose bound for culling (the default is `default_skin_margin` of its
    /// longest bind edge). A model whose animation reaches far outside its bind pose needs more. Not for a model without skin.
    pub fn setSkinMargin(s: *State, id: MeshId, metres: f32) void {
        const rec = s.meshRec(id) orelse return;
        const mutable: *MeshRec = @constCast(rec);
        mutable.skin_margin = if (std.math.isFinite(metres)) @max(metres, 0) else 0;
    }

    // -- VATs ---------------------------------------------------------------------------------------------------------

    fn vatSlotOf(s: *const State, id: VatId) ?usize {
        const low = @backingInt(id) & 0xFFFF;
        if (low == 0 or low > s.vats.items.len) return null;
        return low - 1;
    }

    fn vatRec(s: *const State, id: VatId) ?*const VatRec {
        const at = s.vatSlotOf(id) orelse return null;
        const slot = &s.vats.items[at];
        if (slot.dead or slot.gen != @as(u16, @truncate(@backingInt(id) >> 16))) return null;
        if (slot.rec) |*rec| return rec;
        return null;
    }

    pub fn vatClipCount(s: *const State, id: VatId) u32 {
        const rec = s.vatRec(id) orelse return 0;
        return @intCast(rec.clips.len);
    }

    /// Parses a GKVT blob (docs/formats/vat.md) baked for the model `mesh` and uploads its atlas as a storage buffer. Needs a
    /// frame boundary: creates a buffer and submits a copy. The blob's mesh hash must be the model's (`error.VatMismatch`,
    /// also when a primitive's vertex count differs); an atlas over 128 MiB is `error.VatTooLarge` (the Vulkan guaranteed
    /// storage buffer range; the reader itself refuses a side over 16384 texels). A dead mesh is `error.DeadMesh`.
    pub fn loadVat(s: *State, device: dev.Device, mesh: MeshId, bytes: []const u8) !VatId {
        const id = try s.parseVat(device, mesh, bytes);
        var bits: u32 = 0;
        const vat = s.vatRec(id).?;
        for (s.meshRec(mesh).?.prims) |p| {
            if (vat.bases[p.gk_index] != no_vat_base) bits |= litVatBit(p.variant);
        }
        s.noteModel(device, bits);
        return id;
    }

    fn parseVat(s: *State, device: dev.Device, mesh: MeshId, bytes: []const u8) !VatId {
        const vat = try gk_mesh.Vat.parse(bytes);
        const rec = s.meshRec(mesh) orelse return error.DeadMesh;
        if (vat.mesh_hash != rec.hash) return error.VatMismatch;
        const data = vat.texels();
        if (data.len > s.max_vat_bytes) return error.VatTooLarge;
        const size: [3]f32 = .{ vat.bound_max[0] - vat.bound_min[0], vat.bound_max[1] - vat.bound_min[1], vat.bound_max[2] - vat.bound_min[2] };
        // From here `made` owns everything (the slices and the buffer), and one errdefer releases what it holds at the time.
        var made: VatRec = .{
            .mesh = mesh,
            .atlas = null,
            .vertex_count = vat.vertex_count,
            .bound_min = .{ vat.bound_min[0], vat.bound_min[1], vat.bound_min[2], 0 },
            .bound_size = .{ size[0], size[1], size[2], 0 },
            .clips = &.{},
            .bases = &.{},
        };
        errdefer s.releaseVat(device, made);
        made.bases = try s.a.alloc(u32, rec.gk_prims);
        @memset(made.bases, no_vat_base);
        var i: u32 = 0;
        while (i < vat.prim_count) : (i += 1) {
            const p = vat.prim(i);
            if (p.mesh_primitive >= rec.gk_prims) return error.VatMismatch;
            for (rec.prims) |*prim| if (prim.gk_index == p.mesh_primitive and prim.vertex_count != p.vertex_count) return error.VatMismatch;
            made.bases[p.mesh_primitive] = p.vertex_base;
        }
        made.clips = try s.a.alloc(gk_mesh.vat.Clip, vat.clip_count);
        for (made.clips, 0..) |*c, k| {
            c.* = vat.clip(@intCast(k));
            c.name = "";
        }
        if (!s.headless) {
            const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, @intCast(data.len));
            defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
            const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, staging, false) orelse return error.TransferMap;
            @memcpy(@as([*]u8, @ptrCast(raw))[0..data.len], data);
            sdl.SDL_UnmapGPUTransferBuffer(device.handle, staging);
            made.atlas = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, .size = @intCast(data.len) }) orelse return error.BufferCreation;
            const cmd = try device.command();
            const copy = sdl.SDL_BeginGPUCopyPass(cmd);
            sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = staging }, &.{ .buffer = made.atlas, .size = @intCast(data.len) }, false);
            sdl.SDL_EndGPUCopyPass(copy);
            if (!device.submit(cmd)) return error.GpuSubmit;
        }
        for (s.vats.items, 0..) |*slot, n| if (slot.rec == null) {
            slot.rec = made;
            return vatIdOf(slot.gen, n);
        };
        if (s.vats.items.len >= 0xFFFF) return error.TooManyVats;
        try s.vats.append(s.a, .{ .rec = made });
        return vatIdOf(0, s.vats.items.len - 1);
    }

    fn vatIdOf(gen: u16, slot: usize) VatId {
        return @fromBackingInt((@as(u32, gen) << 16) | @as(u32, @intCast(slot + 1)));
    }

    fn releaseVat(s: *State, device: ?dev.Device, rec: VatRec) void {
        if (rec.atlas) |b| if (device) |d| sdl.SDL_ReleaseGPUBuffer(d.handle, b);
        s.a.free(rec.clips);
        s.a.free(rec.bases);
    }

    /// Unloads a VAT: dead at once, the texture released by the next `reset` (frames in flight keep it).
    pub fn unloadVat(s: *State, id: VatId) void {
        if (s.vatRec(id) == null) return;
        const slot = &s.vats.items[s.vatSlotOf(id).?];
        slot.dead = true;
        slot.gen +%= 1;
        s.dead_vats += 1;
    }

    // -- pipelines ----------------------------------------------------------------------------------------------------

    /// Builds the 3D pipelines for `format` (once per format). Never while composing: the drawer calls it at a frame
    /// boundary, and `Drawer.prepare3d` lets a loading screen pay for it.
    pub fn build(s: *State, device: dev.Device, format: sdl.SDL_GPUTextureFormat) !void {
        s.device = device;
        const index = pipeIndex(format);
        if (s.pipes[index].format == format) return;
        dev.Guard.pipelineCreation();
        if (!sdl.SDL_GPUTextureSupportsFormat(device.handle, depth_format, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET))
            return error.DepthFormatUnsupported;
        var made: Pipes = .{};
        errdefer made.deinit(device);
        const vs = try pipeline.shader(device, State.meshVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const bvs = try pipeline.shader(device, host.builtinShader("billboard_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, bvs);
        const fragments = [3][2][]const u8{ host.builtinShader("pbr"), host.builtinShader("pbr_mask"), host.builtinShader("pbr_blend") };
        for (fragments, 0..) |files, mode| {
            const fs = try pipeline.shader(device, files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 5, 2, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            for (0..2) |double| {
                made.mesh[mode * 2 + double] = try createMesh(device, vs, fs, format, mode == 2, double == 1);
            }
        }
        const sprite = [2][2][]const u8{ host.builtinShader("billboard"), host.builtinShader("billboard_blend") };
        for (sprite, 0..) |files, blend| {
            // The sprite; the classic fog's block is the only fragment uniform.
            const fs = try pipeline.shader(device, files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            made.billboard[blend] = try createBillboard(device, bvs, fs, format, blend == 1);
        }
        // The two billboard samplers exist before any frame, so encoding never creates one.
        for ([_]gk_mesh.format.Filter{ .nearest, .linear }) |f| _ = try s.sampler(device, .clamp, .clamp, f, false);
        s.pipes[index].pipes.deinit(device);
        s.pipes[index].fog.deinit(device);
        s.pipes[index].ao.deinit(device);
        s.pipes[index].ao_fog.deinit(device);
        s.pipes[index].deinitFx(device);
        for (s.pipes[index].slim) |list| for (list) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        s.pipes[index] = .{ .format = format, .pipes = made };
        s.ready = true;
        if (s.fog_state == .unknown) s.fog_state = if (fogSupported(device)) .ready else .unsupported;
    }

    /// Live shader reload: builds every pipeline again from `builtinShader`, in the formats, variants and masks the scenes asked for so far,
    /// and releases the old ones. All or nothing: on an error the old pipelines are still the scene's. Frame boundary only. The fog's
    /// compute pipelines are not rebuilt (docs/host.md "Live shaders").
    pub fn reloadShaders(s: *State, device: dev.Device) !void {
        if (comptime !builtin_shaders.live) @compileError("State.reloadShaders needs live control on a desktop target");
        if (s.headless or !s.ready) return;
        const Held = struct {
            sets: [pipe_sets]PipeSet,
            shadow: [8]?*sdl.SDL_GPUGraphicsPipeline,
            ao_depth: [16]?*sdl.SDL_GPUGraphicsPipeline,
            ao: [4]?*sdl.SDL_GPUGraphicsPipeline,

            fn release(h: @This(), d: dev.Device) void {
                for (h.sets) |set| {
                    set.pipes.deinit(d);
                    set.fog.deinit(d);
                    set.ao.deinit(d);
                    set.ao_fog.deinit(d);
                    set.deinitFx(d);
                    for (set.slim) |list| for (list) |p| if (p) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(d.handle, x);
                }
                for (h.shadow) |p| if (p) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(d.handle, x);
                for (h.ao_depth) |p| if (p) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(d.handle, x);
                for (h.ao) |p| if (p) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(d.handle, x);
            }
        };
        const old: Held = .{ .sets = s.pipes, .shadow = s.shadow_pipes, .ao_depth = s.ao_depth_pipes, .ao = .{ s.ao_view, s.ao_gen, s.ao_blur, s.ao_up } };
        s.pipes = @splat(.{});
        s.shadow_pipes = @splat(null);
        s.ao_depth_pipes = @splat(null);
        s.ao_view, s.ao_gen, s.ao_blur, s.ao_up = .{ null, null, null, null };
        const was_slim = s.slim;
        const was_fx_failed = s.fx_failed;
        const was_blob_failed = s.blob_failed;
        errdefer {
            s.slim = was_slim;
            s.blob_failed = was_blob_failed;
            s.fx_failed = was_fx_failed;
            s.fx_mask &= ~was_fx_failed;
            const partial: Held = .{ .sets = s.pipes, .shadow = s.shadow_pipes, .ao_depth = s.ao_depth_pipes, .ao = .{ s.ao_view, s.ao_gen, s.ao_blur, s.ao_up } };
            partial.release(device);
            s.pipes = old.sets;
            s.shadow_pipes = old.shadow;
            s.ao_depth_pipes = old.ao_depth;
            s.ao_view, s.ao_gen, s.ao_blur, s.ao_up = old.ao;
        }
        for (old.sets) |set| {
            if (set.format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) try s.build(device, set.format);
        }
        try s.ensureAnim(device);
        // A reload is a second chance for the kinds that failed: ask for them again, and keep a failing reload all or nothing.
        s.fx_mask |= s.fx_failed;
        s.fx_failed = 0;
        try s.ensureFx(device, false);
        // The same for the blobs: the sets the frames asked for (`blob_mask`) are built again, and a failure fails the reload.
        s.blob_failed = false;
        try s.buildBlob(device);
        try s.ensureLitSets(device, std.math.maxInt(u32));
        // `ensureSlim` turns the slim path off when a pipeline fails; a reload that fails keeps the old ones, slim path included.
        if (was_slim and !s.slim) return error.SlimBuildFailed;
        try s.ensureShadow(device);
        for (old.sets, &s.pipes) |was, *set| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) continue;
            if (was.fog.mesh[0] != null) try s.makeFogPipes(device, set);
            if (was.ao.mesh[0] != null) try s.makeAoSet(device, set, false);
            if (was.ao_fog.mesh[0] != null) try s.makeAoSet(device, set, true);
        }
        if (old.ao[3] != null) s.ao_view, s.ao_gen, s.ao_blur, s.ao_up = try makeAoPipes(device);
        if (s.ao_depth_mask != 0) try s.ensureAoDepth(device);
        old.release(device);
    }

    /// Notes that the primitive `pi` of instance `n` (static, skinned or VAT, by `geo`; `slot` the mesh slot, or the VAT slot) wants its outline,
    /// its silhouette or both. `buildFx` turns the sorted notes into draws once every list is built.
    fn addFxItems(s: *State, outline: ?Outline, silhouette: ?Silhouette, geo: FxGeo, slot: u64, pi: usize, n: usize, distance: f32) void {
        if (outline == null and silhouette == null) return;
        // Silhouettes sort before outlines (bit 31 of the group), then by geometry, mesh or VAT, and primitive; then front to back.
        const group = (@as(u64, @intFromEnum(geo)) << 29) | (slot << 13) | @as(u64, @intCast(pi));
        const depth = depthBits(distance);
        if (silhouetteFx(silhouette) != null) s.fx_items.appendAssumeCapacity(.{ .key = (group << 32) | depth, .a = @intCast(n), .b = @intCast(pi) });
        if (outlineFx(outline) != null) s.fx_items.appendAssumeCapacity(.{ .key = ((group | 1 << 31) << 32) | depth, .a = @intCast(n), .b = @intCast(pi) });
    }

    /// Makes the draws of `fx_items`: one record per item, in group order, so the items of one group become one instanced draw.
    /// Returns the index in `fx_draws` where the outlines begin (the silhouettes sort first).
    fn buildFx(s: *State, scene: *const Scene3d, clip_on: bool) u32 {
        if (s.fx_items.items.len == 0) return @intCast(s.fx_draws.items.len);
        sortItems(s.fx_items.items, s.sort_tmp.allocatedSlice());
        const begin = s.fx_draws.items.len;
        var last: u64 = std.math.maxInt(u64);
        for (s.fx_items.items) |item| {
            const group = item.key >> 32;
            const outline = group >> 31 != 0;
            const geo: FxGeo = @enumFromInt((group >> 29) & 3);
            var base: Record = undefined;
            var fx: Fx = undefined;
            var mesh: MeshId = undefined;
            var aux: u32 = 0;
            switch (geo) {
                .vat => {
                    const inst = &scene.vat_instances[item.a];
                    fx = if (outline) outlineFx(inst.outline).? else silhouetteFx(inst.silhouette).?;
                    base = s.vat_cache.items[item.a];
                    mesh = s.vatRec(inst.vat).?.mesh;
                    aux = @intCast(s.vatSlotOf(inst.vat).?);
                },
                .skin, .mesh => {
                    const inst = &scene.instances[item.a];
                    fx = if (outline) outlineFx(inst.outline).? else silhouetteFx(inst.silhouette).?;
                    const wade = clip_on and inst.wade;
                    base = if (geo == .skin) skinRecord(inst, s.skin_base.items[item.a], wade) else recordOf(inst, &s.meshRec(inst.mesh).?.prims[item.b], wade);
                    mesh = inst.mesh;
                },
            }
            const prim = &s.meshRec(mesh).?.prims[item.b];
            const bit = @as(u32, 1) << @intCast(fxIndex(geo, outline, prim.variant & 1 == 1, prim.skin_wide));
            if (s.fx_failed & bit == 0) s.fx_mask |= bit;
            if (outline) s.stats.outlines += 1 else s.stats.silhouettes += 1;
            const first: u32 = @intCast(s.records.items.len);
            s.records.appendAssumeCapacity(fxRecord(base, fx, geo == .vat));
            if (group == last and s.fx_draws.items.len > begin) {
                s.fx_draws.items[s.fx_draws.items.len - 1].count += 1;
            } else {
                s.fx_draws.appendAssumeCapacity(.{ .geo = geo, .outline = outline, .mesh = @intCast(s.slotOf(mesh).?), .prim = @intCast(item.b), .aux = aux, .first = first, .count = 1 });
            }
            last = group;
        }
        var first_outline = s.fx_draws.items.len;
        for (s.fx_draws.items[begin..], begin..) |d, i| if (d.outline) {
            first_outline = i;
            break;
        };
        return @intCast(first_outline);
    }

    /// The vertex stage of the outline and silhouette pass for a kind of geometry: the one that writes the clip distance where the device has it.
    fn fxVertex(device: dev.Device, geo: FxGeo) [2][]const u8 {
        const clip = device.clip_distance;
        return switch (geo) {
            .mesh => if (clip) host.builtinShader("outline_vertex_clip") else host.builtinShader("outline_vertex"),
            .skin => if (clip) host.builtinShader("outline_skin_vertex_clip") else host.builtinShader("outline_skin_vertex"),
            .vat => if (clip) host.builtinShader("outline_vat_vertex_clip") else host.builtinShader("outline_vat_vertex"),
        };
    }

    /// Builds the outline and silhouette pipelines a frame has asked for (`fx_mask`) and a target format lacks. Frame boundary only (`stage`).
    /// With `soft` a pipeline or shader that fails is logged once, its kind is remembered in `fx_failed` so nothing asks for it again, and the
    /// rest are still built (`encodeFx` skips a null pipeline, so the instance draws without its outline or silhouette). Without it the first
    /// error is returned and nothing is marked, for a reload that must keep the old pipelines and a prepare call that reports.
    fn ensureFx(s: *State, device: dev.Device, soft: bool) !void {
        if (s.fx_mask == 0) return;
        var failed: u32 = 0;
        var failure: anyerror = error.FxBuildFailed;
        for (&s.pipes) |*set| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) continue;
            var wanted: u32 = 0;
            for (set.fx, 0..) |p, k| {
                if (p == null and s.fx_mask & (@as(u32, 1) << @intCast(k)) != 0) wanted |= @as(u32, 1) << @intCast(k);
            }
            if (wanted == 0) continue;
            dev.Guard.pipelineCreation();
            const fs = pipeline.shader(device, host.builtinShader("outline"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 1, 0) catch |err| {
                if (!soft) return err;
                failed |= wanted;
                failure = err;
                continue;
            };
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            var vertex: [3]?*sdl.SDL_GPUShader = @splat(null);
            defer for (vertex) |h| if (h) |x| sdl.SDL_ReleaseGPUShader(device.handle, x);
            for (&set.fx, 0..) |*slot, k| {
                const bit = @as(u32, 1) << @intCast(k);
                if (wanted & bit == 0) continue;
                const key = fxKey(k);
                const g = @intFromEnum(key.geo);
                const made: anyerror!*sdl.SDL_GPUGraphicsPipeline = blk: {
                    if (s.fail_fx_build) break :blk error.FxBuildFailed;
                    if (vertex[g] == null) vertex[g] = pipeline.shader(device, fxVertex(device, key.geo), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, if (key.geo == .mesh) 1 else 2) catch |err| break :blk err;
                    break :blk createFx(device, vertex[g].?, fs, set.format, key.kind, if (key.geo == .skin) key.wide else null);
                };
                slot.* = made catch |err| {
                    if (!soft) return err;
                    failed |= bit;
                    failure = err;
                    continue;
                };
            }
        }
        if (failed != 0) {
            dev.Health.report("outline pipelines {x} could not be created ({s}); those instances draw without their outline or silhouette", .{ failed, hostlog.errorText(failure) });
            s.fx_failed |= failed;
            s.fx_mask &= ~failed;
        }
    }

    /// Builds the outline and silhouette pipelines `hint` names for every target format now, so a loading screen pays for them.
    /// Frame boundary only. A failure is returned, and nothing is marked failed.
    pub fn prepareFx(s: *State, device: dev.Device, hint: OutlineHint) !void {
        s.fx_mask |= hint.mask() & ~s.fx_failed;
        try s.ensureFx(device, false);
    }

    /// An outline (`kind` 2 and 3) or silhouette (0 and 1) pipeline for a single (even kinds) or double sided primitive. Both blend their colour's
    /// alpha. The silhouette draws where the depth test "less" passes, which in the reversed depth is behind what is stored, and writes no depth.
    /// The outline draws the hull's back faces (a single sided primitive; a double sided one, a thin sheet, has no back to show, so it draws both
    /// faces, pushed back by the vertex stage) where the depth test "greater" passes, in front of the background and the scene behind the instance,
    /// and writes depth, so what reads the depth after (depth of field, soft particles) sees the outline as part of the character.
    fn createFx(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, kind: u8, skin_wide: ?bool) !*sdl.SDL_GPUGraphicsPipeline {
        var streams: [2]sdl.SDL_GPUVertexBufferDescription = undefined;
        streams[0] = .{ .slot = 0, .pitch = gk_mesh.format.vertex_stride, .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX };
        var attrs: [4]sdl.SDL_GPUVertexAttribute = undefined;
        attrs[0..2].* = .{
            .{ .location = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = gk_mesh.format.vertex_position_offset },
            .{ .location = 1, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_SHORT4_NORM, .offset = gk_mesh.format.vertex_normal_offset },
        };
        var n_streams: usize = 1;
        var n_attrs: usize = 2;
        if (skin_wide) |wide| {
            streams[1] = .{ .slot = 1, .pitch = gk_mesh.format.skinVertexStride(wide), .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX };
            attrs[2..4].* = .{
                .{ .location = 5, .buffer_slot = 1, .format = if (wide) sdl.SDL_GPU_VERTEXELEMENTFORMAT_USHORT4 else sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4, .offset = 0 },
                .{ .location = 6, .buffer_slot = 1, .format = if (wide) sdl.SDL_GPU_VERTEXELEMENTFORMAT_USHORT4_NORM else sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = if (wide) 8 else 4 },
            };
            n_streams = 2;
            n_attrs = 4;
        }
        const outline = kind >= 2;
        const cull: sdl.SDL_GPUCullMode = if (kind == 2) sdl.SDL_GPU_CULLMODE_FRONT else if (kind & 1 == 1) sdl.SDL_GPU_CULLMODE_NONE else sdl.SDL_GPU_CULLMODE_BACK;
        const depth: sdl.SDL_GPUDepthStencilState = .{
            .compare_op = if (outline) sdl.SDL_GPU_COMPAREOP_GREATER else sdl.SDL_GPU_COMPAREOP_LESS,
            .enable_depth_test = true,
            .enable_depth_write = outline,
        };
        return createPipelineWith(device, vs, fs, format, true, cull, depth, streams[0..n_streams], attrs[0..n_attrs]);
    }

    fn skinBit(variant: u8, wide: bool) u32 {
        return @as(u32, 1) << @intCast(@as(u32, variant) * 2 + @intFromBool(wide));
    }

    fn vatBit(variant: u8) u32 {
        return @as(u32, 1) << @intCast(variant_count * 2 + variant);
    }

    /// Builds the skinned and VAT pipelines a frame has asked for (`anim_mask`) and a target format lacks. Frame boundary
    /// only (`stage` runs it): encoding never creates a pipeline. A frame without skinned or VAT draws does nothing here.
    fn ensureAnim(s: *State, device: dev.Device) !void {
        if (s.anim_mask == 0) return;
        for (&s.pipes) |*set| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) continue;
            var missing = false;
            for (set.pipes.skin, 0..) |p, k| missing = missing or (p == null and s.anim_mask & (@as(u32, 1) << @intCast(k)) != 0);
            for (set.pipes.vat, 0..) |p, k| missing = missing or (p == null and s.anim_mask & (@as(u32, 1) << @intCast(variant_count * 2 + k)) != 0);
            if (!missing) continue;
            dev.Guard.pipelineCreation();
            const fragments = [3][2][]const u8{ host.builtinShader("pbr"), host.builtinShader("pbr_mask"), host.builtinShader("pbr_blend") };
            const svs = try pipeline.shader(device, State.skinVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
            defer sdl.SDL_ReleaseGPUShader(device.handle, svs);
            const vvs = try pipeline.shader(device, State.vatVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
            defer sdl.SDL_ReleaseGPUShader(device.handle, vvs);
            for (fragments, 0..) |files, mode| {
                const fs = try pipeline.shader(device, files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 5, 2, 0);
                defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
                for (0..2) |double| {
                    const variant: u8 = @intCast(mode * 2 + double);
                    for (0..2) |wide| {
                        const k = variant * 2 + wide;
                        if (set.pipes.skin[k] == null and s.anim_mask & (@as(u32, 1) << @intCast(k)) != 0)
                            set.pipes.skin[k] = try createSkin(device, svs, fs, set.format, mode == 2, double == 1, wide == 1);
                    }
                    if (set.pipes.vat[variant] == null and s.anim_mask & vatBit(variant) != 0)
                        set.pipes.vat[variant] = try createMeshStream(device, vvs, fs, set.format, mode == 2, double == 1, null);
                }
            }
        }
    }

    fn litMeshBit(variant: u8) u32 {
        return @as(u32, 1) << @intCast(variant);
    }

    fn litSkinBit(variant: u8, wide: bool) u32 {
        return @as(u32, 1) << @intCast(variant_count + @as(u32, variant) * 2 + @intFromBool(wide));
    }

    fn litVatBit(variant: u8) u32 {
        return @as(u32, 1) << @intCast(variant_count * 3 + variant);
    }

    /// Builds the lit and shadow pipelines and the shadow atlas that scenes with these settings will need, now, at a frame
    /// boundary (`Drawer.prepareLights`). The masks only grow, so it is idempotent and a later frame that needs more builds the rest.
    pub fn prepareLights(s: *State, device: dev.Device, hint: LightsHint) !void {
        // The loaded models name the lit pipelines their scenes draw through; `hint.skinned` and `hint.vat` add every variant of those, for a game
        // that prepares before it loads (a model loaded later builds its own, below).
        var bits: u32 = s.model_bits;
        s.shadow_mask |= 0b11;
        if (hint.skinned) {
            bits |= ((@as(u32, 1) << (variant_count * 2)) - 1) << variant_count;
            s.shadow_mask |= 0b111100;
        }
        if (hint.vat) {
            bits |= ((@as(u32, 1) << variant_count) - 1) << (variant_count * 3);
            s.shadow_mask |= 0b11000000;
        }
        s.lit_mask |= bits;
        // A game that declares no shadows draws its lit scenes through the slim pipelines: warm them with the full ones, blended ones included.
        // A game that declares shadows gets none, and its lit scenes draw with the full ones.
        if (hint.shadows == null) {
            s.slim_warm[0] = true;
            s.slim_warm[1] = s.slim_warm[1] or hint.wet;
            s.slim_formats |= hint.formats;
            for (s.slim_warm, &s.slim_mask) |warm, *mask| if (warm) {
                mask.* |= bits;
            };
        }
        s.lit_prepared = true;
        const settings = hint.shadows orelse Shadows{};
        const cascades: u32 = if (hint.shadows != null and hint.sun) std.math.clamp(@as(u32, settings.cascades), 1, lights3d.max_cascades) else 0;
        const spots: u32 = if (hint.shadows != null) @min(settings.spots, lights3d.max_shadow_spots) else 0;
        const points: u32 = if (hint.shadows != null) @min(settings.points, lights3d.max_shadow_points) else 0;
        const cap = std.math.clamp(settings.max_atlas_side, lights3d.atlas_side_min, lights3d.atlas_side_max);
        const layout = lights3d.AtlasLayout.fit(cascades, clampRes(settings.sun_resolution, 64, 4096), spots, points, clampRes(settings.light_resolution, 64, 2048), cap).layout;
        s.atlas_need = .{ @max(s.atlas_need[0], layout.width), @max(s.atlas_need[1], layout.height) };
        s.lit_frame = true;
        defer {
            s.lit_frame = false;
            s.atlas_need = .{ 0, 0 };
        }
        try s.ensureLitSets(device, std.math.maxInt(u32));
        try s.ensureShadow(device);
        try s.ensureAtlas(device);
    }

    /// The lit pipelines a model needs (`litMeshBit` and friends), by what `loadMesh` made of its primitives.
    fn meshLitBits(rec: *const MeshRec) u32 {
        var bits: u32 = 0;
        for (rec.prims) |p| bits |= if (p.skin_vertices != null) litSkinBit(p.variant, p.skin_wide) else litMeshBit(p.variant);
        return bits;
    }

    /// Notes the lit pipelines a loaded model needs. Once `prepareLights` has run the model builds them now, at its own frame boundary, so
    /// that no scene creates one in play; before it, `prepareLights` builds them for every model loaded by then.
    fn noteModel(s: *State, device: dev.Device, bits: u32) void {
        s.model_bits |= bits;
        if (s.headless or !s.lit_prepared) return;
        s.lit_mask |= bits;
        for (s.slim_warm, &s.slim_mask) |warm, *mask| if (warm) {
            mask.* |= bits;
        };
        // A failure leaves the pipeline to the frame boundary's own try, which reports it and fails the frame as it did before.
        s.ensureLitSets(device, std.math.maxInt(u32)) catch {};
    }

    /// The full lit shader, or the dry or wet slim one, for lit pipelines of one set.
    const LitSet = enum { full, dry, wet };

    /// The shaders one round of lit pipeline building needs, made on first use and shared by the full, dry and wet pipelines and every format.
    const LitShaders = struct {
        device: dev.Device,
        vertex: [3]?*sdl.SDL_GPUShader = @splat(null),
        fragment: [3][3]?*sdl.SDL_GPUShader = @splat(@splat(null)),

        fn deinit(l: *LitShaders) void {
            for (l.vertex) |h| if (h) |x| sdl.SDL_ReleaseGPUShader(l.device.handle, x);
            for (l.fragment) |row| for (row) |h| if (h) |x| sdl.SDL_ReleaseGPUShader(l.device.handle, x);
        }

        fn vertexShader(l: *LitShaders, kind: usize) !*sdl.SDL_GPUShader {
            if (l.vertex[kind]) |h| return h;
            const d = l.device;
            const h = switch (kind) {
                0 => try pipeline.shader(d, State.meshVertex(d), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1),
                1 => try pipeline.shader(d, State.skinVertex(d), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2),
                else => try pipeline.shader(d, State.vatVertex(d), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2),
            };
            l.vertex[kind] = h;
            return h;
        }

        fn fragmentShader(l: *LitShaders, set: LitSet, mode: usize) !*sdl.SDL_GPUShader {
            if (l.fragment[@intFromEnum(set)][mode]) |h| return h;
            const files = switch (set) {
                .full => [3][2][]const u8{ host.builtinShader("pbr_lit"), host.builtinShader("pbr_lit_mask"), host.builtinShader("pbr_lit_blend") },
                .dry => [3][2][]const u8{ host.builtinShader("pbr_lit_slim"), host.builtinShader("pbr_lit_slim_mask"), host.builtinShader("pbr_lit_slim_blend") },
                .wet => [3][2][]const u8{ host.builtinShader("pbr_lit_slim_wet"), host.builtinShader("pbr_lit_slim_wet_mask"), host.builtinShader("pbr_lit_slim_wet_blend") },
            }[mode];
            // Seven samplers (the material's five, the shadow atlas and the occlusion map) and the light buffer (a shader leaves some unused).
            const h = try pipeline.shader(l.device, files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 7, 2, 1);
            l.fragment[@intFromEnum(set)][mode] = h;
            return h;
        }

        /// Lit pipeline `k` of `set` (the layout of `Pipes.lit`: static by variant, skinned by variant * 2 + wide, VAT by variant).
        fn build(l: *LitShaders, format: sdl.SDL_GPUTextureFormat, set: LitSet, k: usize) !*sdl.SDL_GPUGraphicsPipeline {
            const kind: usize = if (k < variant_count) 0 else if (k < variant_count * 3) 1 else 2;
            const variant: u8 = @intCast(switch (kind) {
                0 => k,
                1 => (k - variant_count) / 2,
                else => k - variant_count * 3,
            });
            const wide = kind == 1 and (k - variant_count) % 2 == 1;
            const vs = try l.vertexShader(kind);
            const fs = try l.fragmentShader(set, variant / 2);
            const blend = variant / 2 == 2;
            const dbl = variant % 2 == 1;
            return switch (kind) {
                0 => createMesh(l.device, vs, fs, format, blend, dbl),
                1 => createSkin(l.device, vs, fs, format, blend, dbl, wide),
                else => createMeshStream(l.device, vs, fs, format, blend, dbl, null),
            };
        }
    };

    /// `ensureLit` and `ensureSlim` with one set of shaders. Frame boundary only.
    fn ensureLitSets(s: *State, device: dev.Device, slim_budget: u32) !void {
        if (s.lit_mask == 0 and (s.slim_mask[0] | s.slim_mask[1]) == 0) return;
        var shaders: LitShaders = .{ .device = device };
        defer shaders.deinit();
        try s.ensureLit(&shaders);
        try s.ensureSlim(&shaders, slim_budget);
    }

    /// Builds the lit pipelines a frame has asked for (`lit_mask`) and a target format lacks. Frame boundary only.
    fn ensureLit(s: *State, shaders: *LitShaders) !void {
        for (&s.pipes) |*set| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) continue;
            for (&set.pipes.lit, 0..) |*slot, k| {
                if (slot.* != null or s.lit_mask & (@as(u32, 1) << @intCast(k)) == 0) continue;
                dev.Guard.pipelineCreation();
                slot.* = try shaders.build(set.format, .full, k);
            }
        }
    }

    /// Builds up to `budget` of the slim lit pipelines that scenes have asked for (`slim_mask`) in the target formats slim scenes draw to
    /// (`slim_formats`). Frame boundary only. A full lit pipeline of the same bit already exists (`ensureLit` ran first), so a scene draws through
    /// it until the slim one is made. A slim pipeline that cannot be made turns the slim path off (the full pipelines draw the same pixels).
    fn ensureSlim(s: *State, shaders: *LitShaders, budget: u32) !void {
        if ((s.slim_mask[0] | s.slim_mask[1]) == 0 or !s.slim) return;
        var left = budget;
        for (&s.pipes, 0..) |*set, f| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or s.slim_formats & (@as(u8, 1) << @intCast(f)) == 0) continue;
            for (&set.slim, s.slim_mask, [2]LitSet{ .dry, .wet }) |*list, mask, kind| {
                for (list, 0..) |*slot, k| {
                    if (left == 0) return;
                    if (slot.* != null or mask & (@as(u32, 1) << @intCast(k)) == 0) continue;
                    dev.Guard.pipelineCreation();
                    slot.* = (if (s.fail_slim_build) error.SlimBuildFailed else shaders.build(set.format, kind, k)) catch |err| {
                        dev.Health.failed("slim lit pipeline creation");
                        if (dev.Health.lost()) return error.DeviceLost;
                        dev.Health.report("slim lit pipeline {d} could not be created ({s}); scenes draw with the full lit pipelines", .{ k, hostlog.errorText(err) });
                        s.slim = false;
                        return;
                    };
                    left -= 1;
                }
            }
        }
    }

    /// Shadow caster pipelines by `kind * 2 + mask`: kind 0 static, 1 skinned narrow, 2 skinned wide, 3 VAT.
    fn shadowBit(kind: u32, mask: bool) u32 {
        return @as(u32, 1) << @intCast(kind * 2 + @intFromBool(mask));
    }

    fn ensureShadow(s: *State, device: dev.Device) !void {
        if (s.shadow_mask == 0) return;
        var missing = false;
        for (s.shadow_pipes, 0..) |p, k| missing = missing or (p == null and s.shadow_mask & (@as(u32, 1) << @intCast(k)) != 0);
        if (!missing) return;
        dev.Guard.pipelineCreation();
        const clip = device.clip_distance;
        const mvs = try pipeline.shader(device, if (clip) host.builtinShader("shadow_vertex_clip") else host.builtinShader("shadow_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, mvs);
        const svs = try pipeline.shader(device, if (clip) host.builtinShader("shadow_skin_vertex_clip") else host.builtinShader("shadow_skin_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, svs);
        const vvs = try pipeline.shader(device, if (clip) host.builtinShader("shadow_vat_vertex_clip") else host.builtinShader("shadow_vat_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vvs);
        const opaque_fs = try pipeline.shader(device, host.builtinShader("shadow"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, opaque_fs);
        const mask_fs = try pipeline.shader(device, host.builtinShader("shadow_mask"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, mask_fs);
        const vertex = [4]*sdl.SDL_GPUShader{ mvs, svs, svs, vvs };
        const stream: [4]?bool = .{ null, false, true, null };
        for (0..4) |kind| for (0..2) |m| {
            const bit = shadowBit(@intCast(kind), m == 1);
            if (s.shadow_pipes[@ctz(bit)] == null and s.shadow_mask & bit != 0)
                s.shadow_pipes[@ctz(bit)] = try createMeshStreamCull(device, vertex[kind], if (m == 1) mask_fs else opaque_fs, null, false, sdl.SDL_GPU_CULLMODE_NONE, stream[kind], true);
        };
    }

    /// Bit of the occlusion prepass pipeline for a primitive: kind (0 static, 1 skinned, 2 wide skinned, 3 VAT), alpha-tested, double-sided.
    fn aoDepthBit(kind: u32, mask: bool, double: bool) u32 {
        return @as(u32, 1) << @intCast(kind * 4 + @as(u32, @intFromBool(mask)) * 2 + @intFromBool(double));
    }

    fn ensureAoDepth(s: *State, device: dev.Device) !void {
        var missing = false;
        for (s.ao_depth_pipes, 0..) |p, k| missing = missing or (p == null and s.ao_depth_mask & (@as(u32, 1) << @intCast(k)) != 0);
        if (!missing) return;
        dev.Guard.pipelineCreation();
        const mvs = try pipeline.shader(device, State.meshVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, mvs);
        const svs = try pipeline.shader(device, State.skinVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, svs);
        const vvs = try pipeline.shader(device, State.vatVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vvs);
        const opaque_fs = try pipeline.shader(device, host.builtinShader("shadow"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, opaque_fs);
        const mask_fs = try pipeline.shader(device, host.builtinShader("shadow_mask"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, mask_fs);
        const vertex = [4]*sdl.SDL_GPUShader{ mvs, svs, svs, vvs };
        const stream: [4]?bool = .{ null, false, true, null };
        for (0..4) |kind| for (0..2) |m| for (0..2) |double| {
            const bit = aoDepthBit(@intCast(kind), m == 1, double == 1);
            if (s.ao_depth_pipes[@ctz(bit)] == null and s.ao_depth_mask & bit != 0) {
                const cull: sdl.SDL_GPUCullMode = if (double == 1) sdl.SDL_GPU_CULLMODE_NONE else sdl.SDL_GPU_CULLMODE_BACK;
                s.ao_depth_pipes[@ctz(bit)] = try createMeshStreamCull(device, vertex[kind], if (m == 1) mask_fs else opaque_fs, null, false, cull, stream[kind], false);
            }
        };
    }

    /// Creates the shadow atlas (and its comparison sampler) at the frame boundary, or grows it to what this frame's scenes
    /// need: depth only, one texture for every cascade, spot map and cube face of the frame.
    fn ensureAtlas(s: *State, device: dev.Device) !void {
        if (!s.lit_frame) return;
        const w = @max(@max(s.atlas_need[0], s.atlas_size[0]), 16);
        const h = @max(@max(s.atlas_need[1], s.atlas_size[1]), 16);
        if (s.atlas_sampler == null) {
            s.atlas_sampler = sdl.SDL_CreateGPUSampler(device.handle, &.{
                .min_filter = sdl.SDL_GPU_FILTER_LINEAR,
                .mag_filter = sdl.SDL_GPU_FILTER_LINEAR,
                .mipmap_mode = sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST,
                .address_mode_u = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_v = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                // Reversed-Z: the receiver is lit when it is at least as near the light (larger) as the stored occluder.
                .enable_compare = true,
                .compare_op = sdl.SDL_GPU_COMPAREOP_GREATER_OR_EQUAL,
            }) orelse return error.SamplerCreation;
        }
        if (s.atlas != null and w == s.atlas_size[0] and h == s.atlas_size[1]) return;
        const texture = try device.image(w, h, 1, depth_format, sdl.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        // The old atlas may still be read by a frame in flight; SDL frees it when those finish.
        if (s.atlas) |old| sdl.SDL_ReleaseGPUTexture(device.handle, old);
        s.atlas = texture;
        s.atlas_size = .{ w, h };
    }

    pub fn hasPipelines(s: *const State, format: sdl.SDL_GPUTextureFormat) bool {
        return s.pipesFor(format) != null;
    }

    fn pipeIndex(format: sdl.SDL_GPUTextureFormat) usize {
        return if (format == dev.rgba) 0 else if (format == hdr_format) 2 else 1;
    }

    /// `pipeIndex` as a bit of `AoHint.formats`.
    pub fn pipeBit(format: sdl.SDL_GPUTextureFormat) u8 {
        return @as(u8, 1) << @intCast(pipeIndex(format));
    }

    fn pipesFor(s: *const State, format: sdl.SDL_GPUTextureFormat) ?Pipes {
        const set = s.pipes[pipeIndex(format)];
        return if (set.format == format) set.pipes else null;
    }

    fn depthState(write: bool) sdl.SDL_GPUDepthStencilState {
        return .{ .compare_op = sdl.SDL_GPU_COMPAREOP_GREATER, .enable_depth_test = true, .enable_depth_write = write };
    }

    fn blendState(blend: bool) sdl.SDL_GPUColorTargetBlendState {
        if (!blend) return .{};
        const inv = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
        return .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_color_blendfactor = inv,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = inv,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        };
    }

    fn createMesh(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, blend: bool, double: bool) !*sdl.SDL_GPUGraphicsPipeline {
        return createMeshStream(device, vs, fs, format, blend, double, null);
    }

    /// The skinned pipeline: the model's vertex stream plus the skin stream (four joints, four weights) in slot 1.
    fn createSkin(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, blend: bool, double: bool, wide: bool) !*sdl.SDL_GPUGraphicsPipeline {
        return createMeshStream(device, vs, fs, format, blend, double, wide);
    }

    fn createMeshStream(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: ?sdl.SDL_GPUTextureFormat, blend: bool, double: bool, skin_wide: ?bool) !*sdl.SDL_GPUGraphicsPipeline {
        return createMeshStreamCull(device, vs, fs, format, blend, if (double) sdl.SDL_GPU_CULLMODE_NONE else sdl.SDL_GPU_CULLMODE_BACK, skin_wide, false);
    }

    fn createMeshStreamCull(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: ?sdl.SDL_GPUTextureFormat, blend: bool, cull: sdl.SDL_GPUCullMode, skin_wide: ?bool, pooled_casters: bool) !*sdl.SDL_GPUGraphicsPipeline {
        var streams: [3]sdl.SDL_GPUVertexBufferDescription = undefined;
        streams[0] = .{ .slot = 0, .pitch = gk_mesh.format.vertex_stride, .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX };
        var attrs: [8]sdl.SDL_GPUVertexAttribute = undefined;
        attrs[0..5].* = .{
            .{ .location = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = gk_mesh.format.vertex_position_offset },
            .{ .location = 1, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_SHORT4_NORM, .offset = gk_mesh.format.vertex_normal_offset },
            .{ .location = 2, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_SHORT4_NORM, .offset = gk_mesh.format.vertex_tangent_offset },
            .{ .location = 3, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = gk_mesh.format.vertex_uv_offset },
            .{ .location = 4, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = gk_mesh.format.vertex_color_offset },
        };
        var n_streams: u32 = 1;
        var n_attrs: usize = 5;
        if (skin_wide) |wide| {
            streams[1] = .{ .slot = 1, .pitch = gk_mesh.format.skinVertexStride(wide), .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX };
            attrs[5..7].* = .{
                .{ .location = 5, .buffer_slot = 1, .format = if (wide) sdl.SDL_GPU_VERTEXELEMENTFORMAT_USHORT4 else sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4, .offset = 0 },
                .{ .location = 6, .buffer_slot = 1, .format = if (wide) sdl.SDL_GPU_VERTEXELEMENTFORMAT_USHORT4_NORM else sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = if (wide) 8 else 4 },
            };
            n_streams += 1;
            n_attrs += 2;
        }
        if (pooled_casters) {
            streams[n_streams] = .{ .slot = n_streams, .pitch = @sizeOf(u32), .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_INSTANCE };
            attrs[n_attrs] = .{ .location = 7, .buffer_slot = n_streams, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UINT, .offset = 0 };
            n_streams += 1;
            n_attrs += 1;
        }
        return createPipeline(device, vs, fs, format, blend, cull, streams[0..n_streams], attrs[0..n_attrs]);
    }

    fn createBillboard(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, blend: bool) !*sdl.SDL_GPUGraphicsPipeline {
        const streams = [_]sdl.SDL_GPUVertexBufferDescription{.{ .slot = 0, .pitch = @sizeOf(BillboardVertex), .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX }};
        const attrs = [_]sdl.SDL_GPUVertexAttribute{
            .{ .location = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = @offsetOf(BillboardVertex, "pos") },
            .{ .location = 1, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(BillboardVertex, "uv") },
            .{ .location = 2, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = @offsetOf(BillboardVertex, "color") },
            .{ .location = 3, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = @offsetOf(BillboardVertex, "flash") },
        };
        return createPipeline(device, vs, fs, format, blend, sdl.SDL_GPU_CULLMODE_NONE, &streams, &attrs);
    }

    /// The blob shadow pipeline: the billboard vertex format without the flash, blended, depth tested, no depth write.
    fn createBlobPipeline(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
        const streams = [_]sdl.SDL_GPUVertexBufferDescription{.{ .slot = 0, .pitch = @sizeOf(BillboardVertex), .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX }};
        const attrs = [_]sdl.SDL_GPUVertexAttribute{
            .{ .location = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = @offsetOf(BillboardVertex, "pos") },
            .{ .location = 1, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(BillboardVertex, "uv") },
            .{ .location = 2, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = @offsetOf(BillboardVertex, "color") },
        };
        return createPipeline(device, vs, fs, format, true, sdl.SDL_GPU_CULLMODE_NONE, &streams, &attrs);
    }

    /// Builds the blob shadow pipelines the scenes asked for (`blob_mask`) in every target format that lacks them. Frame boundary only (`stage`). A
    /// failure is logged once and the blobs are skipped from then on (`blob_failed`; a live reload gives them another chance).
    fn ensureBlob(s: *State, device: dev.Device) void {
        if (s.blob_mask == 0 or s.blob_failed) return;
        s.buildBlob(device) catch |err| {
            dev.Health.report("blob shadow pipeline could not be created ({s}); blob shadows are not drawn", .{hostlog.errorText(err)});
            s.blob_failed = true;
        };
    }

    fn buildBlob(s: *State, device: dev.Device) !void {
        for (&s.pipes) |*set| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) continue;
            const plain = s.blob_mask & blob_plain != 0 and set.pipes.blob == null;
            const fogged = s.blob_mask & blob_fog != 0 and set.fog.blob == null;
            if (!plain and !fogged) continue;
            dev.Guard.pipelineCreation();
            if (s.fail_blob_build) return error.BlobBuildFailed;
            try makeBlobPipes(device, set, plain, fogged);
        }
    }

    fn makeBlobPipes(device: dev.Device, set: *PipeSet, plain: bool, fogged: bool) !void {
        const vs = try pipeline.shader(device, host.builtinShader("blob_shadow_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        if (plain) {
            // The classic fog's block is the only fragment uniform.
            const fs = try pipeline.shader(device, host.builtinShader("blob_shadow"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            set.pipes.blob = try createBlobPipeline(device, vs, fs, set.format);
        }
        if (fogged) {
            // The fog volume; the classic fog's block (binding 0) and FogApply (binding 1).
            const fs = try pipeline.shader(device, host.builtinShader("blob_shadow_fog"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 2, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            set.fog.blob = try createBlobPipeline(device, vs, fs, set.format);
        }
    }

    fn createPipeline(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: ?sdl.SDL_GPUTextureFormat, blend: bool, cull: sdl.SDL_GPUCullMode, streams: []const sdl.SDL_GPUVertexBufferDescription, attrs: []const sdl.SDL_GPUVertexAttribute) !*sdl.SDL_GPUGraphicsPipeline {
        return createPipelineWith(device, vs, fs, format, blend, cull, depthState(!blend), streams, attrs);
    }

    fn createPipelineWith(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: ?sdl.SDL_GPUTextureFormat, blend: bool, cull: sdl.SDL_GPUCullMode, depth: sdl.SDL_GPUDepthStencilState, streams: []const sdl.SDL_GPUVertexBufferDescription, attrs: []const sdl.SDL_GPUVertexAttribute) !*sdl.SDL_GPUGraphicsPipeline {
        const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format orelse sdl.SDL_GPU_TEXTUREFORMAT_INVALID, .blend_state = blendState(blend) }};
        return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
            .rasterizer_state = .{ .cull_mode = cull, .front_face = sdl.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE, .enable_depth_clip = true },
            .depth_stencil_state = depth,
            .vertex_input_state = .{
                .vertex_buffer_descriptions = streams.ptr,
                .num_vertex_buffers = @intCast(streams.len),
                .vertex_attributes = attrs.ptr,
                .num_vertex_attributes = @intCast(attrs.len),
            },
            .target_info = .{
                .color_target_descriptions = &color,
                .num_color_targets = if (format != null) color.len else 0,
                .depth_stencil_format = depth_format,
                .has_depth_stencil_target = true,
            },
        }) orelse error.PipelineCreation;
    }

    // -- the CPU draw list --------------------------------------------------------------------------------------------

    /// Reserves capacity for `n` instances' worth of items and records so `addScene` allocates nothing once warm.
    fn reserve(s: *State, instances: usize, vat_instances: usize, prims: usize, palette: usize, billboards: usize, fx: usize, blobs: usize) !void {
        if (palette != 0) {
            try s.palette.ensureUnusedCapacity(s.a, palette);
            try s.skin_base.ensureTotalCapacity(s.a, instances);
            try s.skin_items.ensureTotalCapacity(s.a, prims);
        }
        try s.vat_items.ensureTotalCapacity(s.a, prims);
        try s.vat_cache.ensureTotalCapacity(s.a, vat_instances);
        try s.vat_cached.ensureTotalCapacity(s.a, vat_instances);
        try s.items.ensureTotalCapacity(s.a, prims);
        try s.bb_items.ensureTotalCapacity(s.a, billboards);
        try s.blend_items.ensureTotalCapacity(s.a, prims + billboards);
        try s.sort_tmp.ensureTotalCapacity(s.a, @max(prims + billboards, fx));
        if (fx != 0) {
            try s.fx_items.ensureTotalCapacity(s.a, fx);
            try s.fx_draws.ensureUnusedCapacity(s.a, fx);
        }
        try s.bb_textures.ensureTotalCapacity(s.a, billboards);
        try s.records.ensureUnusedCapacity(s.a, prims + fx);
        try s.vertices.ensureUnusedCapacity(s.a, (billboards + blobs) * 4);
        try s.draws.ensureUnusedCapacity(s.a, prims + billboards);
        try s.scenes.ensureUnusedCapacity(s.a, 1);
    }

    /// Builds the draw list of one scene for a target of `w` x `h` logical pixels: frustum
    /// culling, then opaque and masked draws sorted by pipeline, mesh and primitive and, inside a group, front to back
    /// (consecutive instances of one primitive become one instanced draw), then alpha-tested billboards by texture, then
    /// every blended mesh and billboard back to front. Returns the scene's index.
    pub fn addScene(s: *State, scene_in: Scene3d, w: u32, h: u32) !u32 {
        const counted = profiler.stage(.@"scene3d.add");
        defer counted.end();
        // A billboard's quad indices are 6 per sprite from the drawer's shared index buffer: no array textures there.
        for (scene_in.billboards) |bb| if (bb.texture.layers != 0) return error.ArrayTextureBillboard;
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        const vp = scene_in.viewport orelse g3.Viewport{ .x = 0, .y = 0, .width = fw, .height = fh };
        // An empty, NaN or infinite viewport draws nothing (and builds no list for it).
        var scene = scene_in;
        if (!validViewport(vp.x, vp.y, vp.width, vp.height)) {
            scene.instances = &.{};
            scene.vat_instances = &.{};
            scene.billboards = &.{};
            scene.blob_shadows = &.{};
            scene.crowd_blobs = null;
            scene.lights = &.{};
            scene.fog = null;
        }
        // The frame's one fogged scene (the volume is shared); a second one, or any on a device without fog, draws unfogged.
        var fog_on = false;
        if (scene.fog != null) {
            if (s.fog_state == .unsupported) {
                s.stats.fog_unsupported += 1;
            } else if (s.fog_frame != null) {
                s.stats.fog_refused += 1;
            } else fog_on = true;
        }
        var prim_bound: usize = 0;
        var palette_bound: usize = 0;
        var fx_bound: usize = 0;
        var blob_bound: usize = scene.blob_shadows.len;
        for (scene.billboards) |*bb| blob_bound += @intFromBool(bb.blob != null);
        for (scene.instances) |*inst| {
            blob_bound += @intFromBool(inst.blob != null);
            const rec = s.meshRec(inst.mesh) orelse continue;
            prim_bound += rec.prims.len;
            fx_bound += rec.prims.len * fxPasses(inst.outline, inst.silhouette);
            if (rec.joints != 0 and inst.skin != null) palette_bound += rec.joints;
        }
        {
            // A crowd is mostly one VAT: look it up once per run of equal ids.
            var last_id: VatId = undefined;
            var have = false;
            var last_prims: usize = 0;
            for (scene.vat_instances) |*inst| {
                blob_bound += @intFromBool(inst.blob != null or scene.crowd_blobs != null);
                if (!have or last_id != inst.vat) {
                    have = true;
                    last_id = inst.vat;
                    last_prims = 0;
                    if (s.vatRec(inst.vat)) |vat| {
                        if (s.meshRec(vat.mesh)) |rec| last_prims = rec.prims.len;
                    }
                }
                prim_bound += last_prims;
                fx_bound += last_prims * fxPasses(inst.outline, inst.silhouette);
            }
        }
        try s.reserve(scene.instances.len, scene.vat_instances.len, prim_bound, palette_bound, scene.billboards.len, fx_bound, blob_bound);
        const cam = drawCamera(scene.camera, vp);
        const view = cam.viewMatrix();
        const vproj = cam.viewProjection();
        const frustum = g3.Frustum.fromViewProjection(vproj);
        // The wading clip: the water level when the scene has one and the device can clip. Instances that opt in are flagged in their records.
        const clip_asked = sanitizedClip(scene.clip_height);
        const clip_height = if (s.clipSupported()) clip_asked else null;
        const clip_on = clip_height != null;

        s.items.clearRetainingCapacity();
        s.skin_items.clearRetainingCapacity();
        s.vat_items.clearRetainingCapacity();
        s.blend_items.clearRetainingCapacity();
        s.fx_items.clearRetainingCapacity();
        s.skin_base.clearRetainingCapacity();
        if (palette_bound != 0) s.skin_base.appendNTimesAssumeCapacity(no_base, scene.instances.len);
        const draws_begin: u32 = @intCast(s.draws.items.len);
        const anim_before = s.anim_mask;
        // Culling: sphere first, then the box, then each primitive's box. An instance with a usable palette is bounded by its
        // skinned primitives' joint-placed boxes grown by the margin (plus its static primitives); any other is exactly as
        // before skinning existed, whatever its primitives.
        for (scene.instances, 0..) |*inst, n| {
            const rec = s.meshRec(inst.mesh) orelse continue;
            s.stats.instances += 1;
            const skin_joints: u32 = if (inst.skin_index < rec.skin_joints.len) rec.skin_joints[inst.skin_index] else 0;
            const skin_mode = inst.skin != null and skin_joints != 0 and inst.skin.?.len >= skin_joints and rec.skin_aabb.isValid();
            const margin: f32 = if (skin_mode) @max(inst.skin_margin orelse rec.skin_margin, 0) else 0;
            var box = rec.aabb;
            var bounding = rec.sphere;
            // In palette mode the static primitives ride on skin 0's instance (one instance per skin must not draw them again).
            const statics = !skin_mode or inst.skin_index == 0;
            if (skin_mode) {
                box = grown(rec.skin_aabb, margin);
                if (statics and rec.has_static) box = .{ .min = box.min.min(rec.static_aabb.min), .max = box.max.max(rec.static_aabb.max) };
                bounding = .{ .center = box.center(), .radius = box.halfExtent().length() };
            }
            const sphere = bounding.transform(inst.world);
            if (frustum.cullSphere(sphere) == .outside or frustum.cullAabb(box.transform(inst.world)) == .outside) {
                s.stats.culled += 1;
                continue;
            }
            const distance = -view.transformPoint(sphere.center).z;
            if (inst.wade and clip_asked != null) {
                if (clip_on) s.stats.wade += 1 else s.stats.wade_ignored += 1;
            }
            var palette_done = false;
            for (rec.prims, 0..) |*prim, pi| {
                const skinned = skin_mode and prim.joints != 0;
                if (skinned and prim.skin != inst.skin_index) continue;
                if (prim.joints == 0 and !statics) continue;
                if (rec.prims.len > 1) {
                    const pbox = if (skinned) grown(prim.skin_aabb, margin) else prim.aabb;
                    if (frustum.cullAabb(pbox.transform(inst.world)) == .outside) continue;
                }
                if (skinned and !palette_done) {
                    palette_done = true;
                    s.skin_base.items[n] = @intCast(s.palette.items.len);
                    s.palette.appendSliceAssumeCapacity(inst.skin.?[0..skin_joints]);
                    s.stats.skinned += 1;
                    s.stats.palette_bytes += skin_joints * 64;
                }
                if (prim.variant < 2) s.addFxItems(inst.outline, inst.silhouette, if (skinned) .skin else .mesh, @intCast(s.slotOf(inst.mesh).?), pi, n, distance);
                if (prim.variant >= 4) {
                    s.blend_items.appendAssumeCapacity(.{ .key = ~depthBits(distance) & 0xFFFF_FFFF, .a = @intCast(n), .b = @as(u32, @intCast(pi)) | if (skinned) skin_marker else 0 });
                } else {
                    // Group (variant 3 bits, mesh slot 16, primitive 13) in the high 32 bits, so equal ones sit together;
                    // then front to back. `loadMesh` keeps a model's primitives under `max_prims`.
                    const group: u64 = (@as(u64, prim.variant) << 29) | (@as(u64, @intFromBool(lateGroup(prim.variant, inst.silhouette))) << 31) | (@as(u64, @intCast(s.slotOf(inst.mesh).?)) << 13) | @as(u64, @intCast(pi));
                    const list = if (skinned) &s.skin_items else &s.items;
                    list.appendAssumeCapacity(.{ .key = (group << 32) | depthBits(distance), .a = @intCast(n), .b = @intCast(pi) });
                }
            }
        }
        // The crowd: culled by the clip's own bound (or the union of both clips when blending). Each drawn instance's record
        // is made here, in submission order, for the colour pass and the shadow views.
        const vat_counted = profiler.stage(.@"scene3d.vat");
        s.vat_cache.items.len = scene.vat_instances.len;
        s.vat_cached.items.len = scene.vat_instances.len;
        @memset(s.vat_cached.items, false);
        s.vat_cache_frame = s.frame;
        s.vat_cache_index = @intCast(s.scenes.items.len);
        s.vat_cache_clip_on = clip_on;
        var vat_id: VatId = undefined;
        var vat_have = false;
        var vat_found: ?*const VatRec = null;
        var vat_mesh: ?*const MeshRec = null;
        var vat_slot: u64 = 0;
        for (scene.vat_instances, 0..) |*inst, n| {
            if (!vat_have or vat_id != inst.vat) {
                vat_have = true;
                vat_id = inst.vat;
                vat_found = s.vatRec(inst.vat);
                vat_mesh = if (vat_found) |v| s.meshRec(v.mesh) else null;
                if (vat_found != null) vat_slot = @intCast(s.vatSlotOf(inst.vat).?);
            }
            const vat = vat_found orelse continue;
            const rec = vat_mesh orelse continue;
            const clip = inst.clip;
            if (clip >= vat.clips.len) continue;
            var box = clipBox(&vat.clips[clip]);
            if (inst.blend_clip) |b| {
                if (b >= vat.clips.len) continue;
                const other = clipBox(&vat.clips[b]);
                box = .{ .min = box.min.min(other.min), .max = box.max.max(other.max) };
            }
            s.stats.instances += 1;
            if (frustum.cullAabb(box.transform(inst.world)) == .outside) {
                s.stats.culled += 1;
                continue;
            }
            s.stats.vat += 1;
            if (inst.wade and clip_asked != null) {
                if (clip_on) s.stats.wade += 1 else s.stats.wade_ignored += 1;
            }
            const distance = -view.transformPoint(inst.world.transformPoint(box.center())).z;
            s.vat_cache.items[n] = vatRecord(inst, vat, clip_on and inst.wade);
            s.vat_cached.items[n] = true;
            for (rec.prims, 0..) |*prim, pi| {
                if (vat.bases[prim.gk_index] == no_vat_base) continue;
                if (prim.variant < 2) s.addFxItems(inst.outline, inst.silhouette, .vat, vat_slot, pi, n, distance);
                if (prim.variant >= 4) {
                    s.blend_items.appendAssumeCapacity(.{ .key = ~depthBits(distance) & 0xFFFF_FFFF, .a = @intCast(n), .b = vat_marker | @as(u32, @intCast(pi)) });
                } else {
                    const group: u64 = (@as(u64, prim.variant) << 29) | (@as(u64, @intFromBool(lateGroup(prim.variant, inst.silhouette))) << 31) | (vat_slot << 13) | @as(u64, @intCast(pi));
                    s.vat_items.appendAssumeCapacity(.{ .key = (group << 32) | depthBits(distance), .a = @intCast(n), .b = @intCast(pi) });
                }
            }
        }
        vat_counted.end();
        // Opaque and masked draws, the crowd first, then skinned ones, then the static meshes, each grouped.
        sortItems(s.vat_items.items, s.sort_tmp.allocatedSlice());
        sortItems(s.skin_items.items, s.sort_tmp.allocatedSlice());
        sortItems(s.items.items, s.sort_tmp.allocatedSlice());
        // The instances with a silhouette draw last (bit 31 of the group): the silhouette is drawn after everything else and before them, so
        // the depth it tests holds the scene and not the character's own parts. The billboards sit between the two passes.
        var draws_late: u32 = 0;
        const toward = BillboardBasis.of(&cam).withPixels(&cam, vp, s.pixel_grid);
        for (0..2) |late_pass| {
            var last_key: u64 = std.math.maxInt(u64);
            // The group (variant, VAT slot, primitive) is the key's high half: an item of the previous item's group only appends
            // its cached record, without touching the instance.
            for (s.vat_items.items) |item| {
                const group = item.key >> 32;
                if ((group >> 31) != late_pass) continue;
                const record_index: u32 = @intCast(s.records.items.len);
                s.records.appendAssumeCapacity(s.vat_cache.items[item.a]);
                if (group == last_key and s.draws.items.len > draws_begin and s.draws.items[s.draws.items.len - 1].kind == .vat) {
                    s.draws.items[s.draws.items.len - 1].count += 1;
                } else {
                    const inst = &scene.vat_instances[item.a];
                    const vat = s.vatRec(inst.vat).?;
                    const prim = &s.meshRec(vat.mesh).?.prims[item.b];
                    s.anim_mask |= vatBit(prim.variant);
                    s.draws.appendAssumeCapacity(.{ .kind = .vat, .mesh = @intCast(s.slotOf(vat.mesh).?), .prim = @intCast(item.b), .variant = prim.variant, .first = record_index, .count = 1, .aux = @intCast(s.vatSlotOf(inst.vat).?) });
                }
                last_key = group;
            }
            last_key = std.math.maxInt(u64);
            for (s.skin_items.items) |item| {
                const inst = &scene.instances[item.a];
                const rec = s.meshRec(inst.mesh).?;
                const prim = &rec.prims[item.b];
                const group = item.key >> 32;
                if ((group >> 31) != late_pass) continue;
                const record_index: u32 = @intCast(s.records.items.len);
                s.records.appendAssumeCapacity(skinRecord(inst, s.skin_base.items[item.a], clip_on and inst.wade));
                s.anim_mask |= skinBit(prim.variant, prim.skin_wide);
                if (group == last_key and s.draws.items.len > draws_begin and s.draws.items[s.draws.items.len - 1].kind == .skin) {
                    s.draws.items[s.draws.items.len - 1].count += 1;
                } else {
                    s.draws.appendAssumeCapacity(.{ .kind = .skin, .mesh = @intCast(s.slotOf(inst.mesh).?), .prim = @intCast(item.b), .variant = prim.variant, .first = record_index, .count = 1 });
                }
                last_key = group;
            }
            // The static meshes come last: they are mostly the ground and the walls behind the characters, and what the characters
            // already cover fails the depth test before it is shaded (a tiler shades what the early depth test lets through).
            last_key = std.math.maxInt(u64);
            for (s.items.items) |item| {
                const inst = &scene.instances[item.a];
                const rec = s.meshRec(inst.mesh).?;
                const prim = &rec.prims[item.b];
                const group = item.key >> 32;
                if ((group >> 31) != late_pass) continue;
                const record_index: u32 = @intCast(s.records.items.len);
                s.records.appendAssumeCapacity(recordOf(inst, prim, clip_on and inst.wade));
                if (group == last_key and s.draws.items.len > draws_begin and s.draws.items[s.draws.items.len - 1].kind == .mesh) {
                    s.draws.items[s.draws.items.len - 1].count += 1;
                } else {
                    s.draws.appendAssumeCapacity(.{ .kind = .mesh, .mesh = @intCast(s.slotOf(inst.mesh).?), .prim = @intCast(item.b), .variant = prim.variant, .first = record_index, .count = 1 });
                }
                last_key = group;
            }
            if (late_pass == 0) {
            // Billboards: alpha-tested ones now, blended ones with the blended meshes.
            s.bb_items.clearRetainingCapacity();
            s.bb_textures.clearRetainingCapacity();
            for (scene.billboards, 0..) |bb, n| {
                const p = Vec3.init(bb.position[0], bb.position[1], bb.position[2]);
                const distance = -view.transformPoint(p).z;
                var radius: f32 = undefined;
                if (bb.pixel_scale == null) {
                    radius = billboardRadius(bb);
                } else {
                    var placed = bb;
                    toward.resolvePixels(&placed);
                    radius = billboardRadius(placed);
                }
                if (!frustum.containsPoint(p) and frustum.cullSphere(.{ .center = p, .radius = radius }) == .outside) continue;
                s.stats.billboards += 1;
                if (bb.blend) {
                    s.blend_items.appendAssumeCapacity(.{ .key = ~depthBits(distance) & 0xFFFF_FFFF, .a = @intCast(n), .b = 0xFFFF_FFFF });
                } else {
                    const tex: u64 = for (s.bb_textures.items, 0..) |seen, i| {
                        if (seen == bb.texture.handle) break i;
                    } else blk: {
                        s.bb_textures.appendAssumeCapacity(bb.texture.handle);
                        break :blk s.bb_textures.items.len - 1;
                    };
                    s.bb_items.appendAssumeCapacity(.{ .key = (tex << 32) | (depthBits(distance) & 0xFFFF_FFFF), .a = @intCast(n), .b = 0 });
                }
            }
            sortItems(s.bb_items.items, s.sort_tmp.allocatedSlice());
            for (s.bb_items.items) |item| s.addBillboard(&scene.billboards[item.a], toward, draws_begin);
                draws_late = @intCast(s.draws.items.len);
            }
        }
        const blob_first: u32 = @intCast(s.vertices.items.len);
        const blob_count = s.addBlobs(&scene, &frustum);
        const draws_blended: u32 = @intCast(s.draws.items.len);
        sortItems(s.blend_items.items, s.sort_tmp.allocatedSlice());
        for (s.blend_items.items) |item| {
            if (item.b == 0xFFFF_FFFF) {
                s.addBillboard(&scene.billboards[item.a], toward, draws_begin);
            } else if (item.b & vat_marker != 0) {
                const inst = &scene.vat_instances[item.a];
                const vat = s.vatRec(inst.vat).?;
                const rec = s.meshRec(vat.mesh).?;
                const pi = item.b & ~vat_marker;
                const prim = &rec.prims[pi];
                const record_index: u32 = @intCast(s.records.items.len);
                s.records.appendAssumeCapacity(s.vat_cache.items[item.a]);
                s.anim_mask |= vatBit(prim.variant);
                const mesh_index: u32 = @intCast(s.slotOf(vat.mesh).?);
                const vat_index: u32 = @intCast(s.vatSlotOf(inst.vat).?);
                const tail = if (s.draws.items.len > draws_begin) &s.draws.items[s.draws.items.len - 1] else null;
                if (tail != null and tail.?.kind == .vat and tail.?.aux == vat_index and tail.?.prim == pi and tail.?.variant == prim.variant and tail.?.first + tail.?.count == record_index) {
                    tail.?.count += 1;
                } else {
                    s.draws.appendAssumeCapacity(.{ .kind = .vat, .mesh = mesh_index, .prim = @intCast(pi), .variant = prim.variant, .first = record_index, .count = 1, .aux = vat_index });
                }
            } else {
                const inst = &scene.instances[item.a];
                const rec = s.meshRec(inst.mesh).?;
                const pi = item.b & ~skin_marker;
                const prim = &rec.prims[pi];
                const skinned = item.b & skin_marker != 0;
                const kind: DrawKind = if (skinned) .skin else .mesh;
                const record_index: u32 = @intCast(s.records.items.len);
                s.records.appendAssumeCapacity(if (skinned) skinRecord(inst, s.skin_base.items[item.a], clip_on and inst.wade) else recordOf(inst, prim, clip_on and inst.wade));
                if (skinned) s.anim_mask |= skinBit(prim.variant, prim.skin_wide);
                const mesh_index: u32 = @intCast(s.slotOf(inst.mesh).?);
                const tail = if (s.draws.items.len > draws_begin) &s.draws.items[s.draws.items.len - 1] else null;
                if (tail != null and tail.?.kind == kind and tail.?.mesh == mesh_index and tail.?.prim == pi and tail.?.variant == prim.variant and tail.?.first + tail.?.count == record_index) {
                    tail.?.count += 1;
                } else {
                    s.draws.appendAssumeCapacity(.{ .kind = kind, .mesh = mesh_index, .prim = @intCast(pi), .variant = prim.variant, .first = record_index, .count = 1 });
                }
            }
        }

        const sun = scene.lighting.sun;
        var sun_dir: [4]f32 = .{ 0, 1, 0, 0 };
        var sun_color: [4]f32 = .{ 0, 0, 0, 0 };
        if (sun) |l| {
            const d = Vec3.init(l.direction[0], l.direction[1], l.direction[2]).normalize(Vec3.init(0, -1, 0)).neg();
            sun_dir = .{ d.x, d.y, d.z, 1 };
            sun_color = .{ l.color[0] * l.intensity, l.color[1] * l.intensity, l.color[2] * l.intensity, 0 };
        }
        var sky: [4]f32 = undefined;
        var ground: [4]f32 = undefined;
        switch (scene.lighting.ambient) {
            .flat => |c| {
                sky = .{ c[0], c[1], c[2], 0 };
                ground = sky;
            },
            .hemisphere => |hemi| {
                sky = .{ hemi.sky[0], hemi.sky[1], hemi.sky[2], 0 };
                ground = .{ hemi.ground[0], hemi.ground[1], hemi.ground[2], 0 };
            },
        }
        const ortho = cam.projection == .ortho;
        const eye = cam.position() orelse Vec3.zero;
        const back = Vec3.init(view.m[2], view.m[6], view.m[10]);
        const camera_vec = if (ortho) back else eye;
        // The classic distance fog: sanitised, and turned into the shaders' block (the target's encoding is filled at encode).
        var cfog: ClassicFogUniform = .{};
        var cfog_clear: ?[3]f32 = null;
        if (scene.distance_fog) |df| {
            const f = df.sanitized();
            s.stats.distance_fog_scenes += 1;
            cfog_clear = f.color;
            if (f.max_opacity > 0) {
                const k = f.density;
                const norm: f32 = switch (f.curve) {
                    .linear => 0,
                    .exp => 1 / (1 - @exp(-k)),
                    .exp2 => 1 / (1 - @exp(-k * k)),
                };
                cfog = .{
                    .color = .{ f.color[0], f.color[1], f.color[2], f.max_opacity },
                    .curve = .{ f.start, 1 / (f.end - f.start), @floatFromInt(@backingInt(f.curve)), k },
                    // An orthographic camera has no eye to measure from: radial takes the view depth. Around a point, `eye` holds the point.
                    .mode = .{ if (f.distance == .around_point) 2 else if (f.distance == .radial and !ortho) 1 else 0, if (f.per_vertex) 1 else 0, 0, norm },
                    .view_z = .{ -view.m[2], -view.m[6], -view.m[10], -view.m[14] },
                    .eye = if (f.distance == .around_point) .{ f.point[0], f.point[1], f.point[2], 0 } else .{ eye.x, eye.y, eye.z, 0 },
                };
            }
        }
        const draws_end: u32 = @intCast(s.draws.items.len);
        const fx_begin: u32 = @intCast(s.fx_draws.items.len);
        const fx_outline = s.buildFx(&scene, clip_on);
        const fx_end: u32 = @intCast(s.fx_draws.items.len);
        const caster_draws_begin: u32 = @intCast(s.shadow_draws.items.len);
        // Lights and shadows: the cluster grid, the shadow maps and their casters; null leaves the scene as it always was.
        const travel: ?Vec3 = if (sun) |l| Vec3.init(l.direction[0], l.direction[1], l.direction[2]).normalize(Vec3.init(0, -1, 0)) else null;
        const lit = try s.buildLighting(&scene, cam, view, frustum, vp, travel, prim_bound, fog_on);
        // The fog needs the light chunk the lit path builds; a camera it cannot invert has none.
        if (fog_on) fog_on = lit != null and s.buildFog(scene.fog.?, cam, view, vproj, vp, @intCast(s.scenes.items.len));
        const lit_surface = lit != null and lit.?.surface;
        // The shadow and wet code of the lit shader does nothing without shadow maps and without rain: the sun's shadow factor is 1, a light's
        // shadow slice is -1 and the wetness is 0. Fog and occlusion have their own variants, which the slim ones do not cover.
        const slim_kind: SlimKind = if (lit_surface and !fog_on and scene.ao == null and lit.?.shadow_end == lit.?.shadow_begin and lit.?.extra.sun_shadow[0] == 0)
            (if (scene.wet == null) .dry else .wet)
        else
            .none;
        if (lit_surface) {
            // A lit scene draws its skinned and VAT geometry through the lit pipelines: the unlit ones are not needed for it.
            s.anim_mask = anim_before;
            const mask = if (fog_on) &s.fog_lit_mask else &s.lit_mask;
            for (s.draws.items[draws_begin..draws_end]) |*d| {
                const bit: u32 = switch (d.kind) {
                    .mesh => litMeshBit(d.variant),
                    .skin => litSkinBit(d.variant, s.meshes.items[d.mesh].rec.?.prims[d.prim].skin_wide),
                    .vat => litVatBit(d.variant),
                    .billboard => 0,
                };
                mask.* |= bit;
                if (slim_kind != .none) s.slim_mask[@intFromEnum(slim_kind) - 1] |= bit;
            }
        } else if (fog_on) {
            // An unlit fogged scene draws them through the fog pipelines. The masks of the draws themselves: `anim_mask` only
            // holds what was new to it, and a crowd drawn unfogged before needs its fog pipelines all the same.
            s.anim_mask = anim_before;
            for (s.draws.items[draws_begin..draws_end]) |*d| switch (d.kind) {
                .skin => s.fog_anim_mask |= skinBit(d.variant, s.meshes.items[d.mesh].rec.?.prims[d.prim].skin_wide),
                .vat => s.fog_anim_mask |= vatBit(d.variant),
                .mesh, .billboard => {},
            };
        }
        s.stats.draws += draws_end - draws_begin + (fx_end - fx_begin);
        if (blob_count != 0) {
            const blob_draws = (blob_count + s.quad_cap - 1) / s.quad_cap;
            s.stats.blobs += blob_count;
            s.stats.blob_draws += blob_draws;
            s.stats.draws += blob_draws;
            if (!s.blob_failed) s.blob_mask |= if (fog_on) blob_plain | blob_fog else blob_plain;
        }
        s.stats.fx_draws += fx_end - fx_begin;
        // The environment effects: each module reads the scene's numbers and writes its record (CPU only).
        const proj_m = cam.projectionMatrix().m;
        const none: EffectRange = .{ .begin = @intCast(s.effects.items.len), .end = @intCast(s.effects.items.len), .depth = false };
        var local_shadows: [lights3d.max_slices]hooks.LocalLightShadow = undefined;
        var local_shadow_count: usize = 0;
        if (scene.effects.len != 0 and scene.shadows != null) if (lit) |l| {
            if (l.shadow_end - l.shadow_begin > @as(u32, @intFromFloat(l.extra.sun_shadow[0]))) {
                for (s.l_vis.items, s.l_first.items) |light_index, first| {
                    if (first < 0) continue;
                    std.debug.assert(local_shadow_count < local_shadows.len);
                    local_shadows[local_shadow_count] = .{ .light_index = light_index, .first_slice = @intFromFloat(first) };
                    local_shadow_count += 1;
                }
            }
        };
        const effects = if (scene.effects.len == 0) none else try s.acceptEffects(scene.effects, &.{
            .frame = s.frame,
            .index = @intCast(s.scenes.items.len),
            .scene = .{
                .sun_dir = sun_dir,
                .sun_color = sun_color,
                .sky = sky,
                .ground = ground,
                .camera = .{ camera_vec.x, camera_vec.y, camera_vec.z, if (ortho) 1 else 0 },
                .misc = .{ if (scene.lighting.output == .srgb) 1 else 0, 0, 0, 0 },
            },
            .ortho = ortho,
            .view_proj = vproj.m,
            .proj = proj_m,
            .proj_scale = .{ proj_m[0], proj_m[5] },
            .view_z = .{ -view.m[2], -view.m[6], -view.m[10], -view.m[14] },
            .clip_map = clipMap(vproj, view),
            .forward = .{ -view.m[2], -view.m[6], -view.m[10] },
            .eye = .{ camera_vec.x, camera_vec.y, camera_vec.z },
            .position = .{ eye.x, eye.y, eye.z },
            .viewport = .{ vp.x, vp.y, vp.width, vp.height },
            .target = .{ w, h },
            .cfog = cfog,
            .lit = lit_surface,
            .fog = fog_on,
            .lights = scene.lights,
            .local_light_shadows = local_shadows[0..local_shadow_count],
        });
        const index: u32 = @intCast(s.scenes.items.len);
        const ao_set = s.acceptAo(scene.ao, draws_end != draws_begin, index);
        const dof_set = s.acceptDof(scene.dof, draws_end != draws_begin, index);
        const soft_set = s.acceptSoft(scene.soft_particles, draws_end != draws_begin, index);
        const keep_set = s.acceptKeep(scene.keep_depth, draws_end != draws_begin, index);
        const wet_set: ?WetDraw = if (scene.wet) |wv| s.acceptWet(wv) else null;
        // One map for the scene: the wet settings' own request decides it, else the first effect's.
        const occ_request: ?wet3d.Request = if (wet_set) |wd| (if (wd.settings.occlusion) |o| wet3d.Request{
            .resolution = o.resolution,
            .centre = o.centre orelse wet3d.groundCentre(.{ eye.x, eye.y, eye.z }, .{ -back.x, -back.y, -back.z }, wd.settings.floor, o.reach, ortho),
            .reach = o.reach,
            .floor = wd.settings.floor,
            .range = o.range,
            .refresh = o.refresh,
            .refresh_now = o.refresh_now,
        } else effects.occlusion) else effects.occlusion;
        const occ_set: ?OccDraw = if (occ_request) |r| try s.acceptOcclusion(&scene, r, lit_surface, draws_end != draws_begin, index, prim_bound) else null;
        if (ao_set != null) {
            for (s.draws.items[draws_begin..draws_end]) |*d| {
                s.noteAoDraw(d, lit_surface, fog_on);
                if (fog_on) s.noteAoDraw(d, lit_surface, false);
            }
            if (fog_on) s.ao_fogged = true;
            s.ao_plain = true;
        }
        try s.scenes.append(s.a, .{
            .view_proj = vproj.m,
            .scene = .{
                .sun_dir = sun_dir,
                .sun_color = sun_color,
                .sky = sky,
                .ground = ground,
                .camera = .{ camera_vec.x, camera_vec.y, camera_vec.z, if (ortho) 1 else 0 },
                .misc = .{ if (scene.lighting.output == .srgb) 1 else 0, 0, 0, 0 },
            },
            .target = .{ w, h },
            .viewport = .{ vp.x, vp.y, vp.width, vp.height },
            .clear = scene.clear,
            .draws_begin = draws_begin,
            .draws_blended = draws_blended,
            .draws_end = draws_end,
            .draws_late = draws_late,
            .fx_begin = fx_begin,
            .fx_outline = fx_outline,
            .fx_end = fx_end,
            .blob_first = blob_first,
            .blob_count = blob_count,
            .lit = lit_surface,
            .slim = slim_kind,
            .lit_extra = if (lit) |l| l.extra else std.mem.zeroes(LitExtra),
            .shadow_begin = if (lit) |l| l.shadow_begin else 0,
            .shadow_end = if (lit) |l| l.shadow_end else 0,
            .caster_draws_begin = caster_draws_begin,
            .caster_draws_end = @intCast(s.shadow_draws.items.len),
            .fog = fog_on,
            .cfog = cfog,
            .cfog_per_vertex = scene.distance_fog != null and cfog.color[3] > 0 and cfog.mode[1] > 0.5,
            .cfog_clear = cfog_clear,
            .effects_begin = effects.begin,
            .effects_end = effects.end,
            .effects_depth = effects.depth,
            .ao = ao_set,
            .dof = dof_set,
            .proj = cam.projectionMatrix().m,
            .clip_map = clipMap(vproj, view),
            .ortho = ortho,
            .soft = soft_set,
            .keep = keep_set,
            .depth_sampled = ao_set != null or dof_set != null or soft_set or keep_set or effects.depth,
            .depth_kept = dof_set != null or soft_set or keep_set or effects.depth,
            .wet = wet_set,
            .occ = occ_set,
            .clip_bits = if (clip_height) |level| @bitCast(level) else 0,
        });
        return index;
    }

    /// Offers the scene to each of its environment effects (`Scene3d.effects`) and keeps the records of those that draw. A failure leaves none of this scene's.
    fn acceptEffects(s: *State, list: []const hooks.SceneEffect, params: *const hooks.SceneParams) !EffectRange {
        const begin: u32 = @intCast(s.effects.items.len);
        const bytes_begin = s.effect_bytes.items.len;
        const storage_begin = s.effect_storage.items.len;
        errdefer {
            s.effects.shrinkRetainingCapacity(begin);
            s.effect_bytes.shrinkRetainingCapacity(bytes_begin);
            s.effect_storage.shrinkRetainingCapacity(storage_begin);
        }
        var depth = false;
        var occlusion: ?wet3d.Request = null;
        for (list) |*e| {
            if (std.debug.runtime_safety) std.debug.assert(e.vtable.tag == e.tag);
            const at = s.effect_bytes.items.len;
            const storage_at = s.effect_storage.items.len;
            const needs = (try e.vtable.accept(e.owner, e.settings, params, .{ .list = &s.effect_bytes, .a = s.a, .storage = &s.effect_storage })) orelse {
                s.effect_bytes.shrinkRetainingCapacity(at);
                s.effect_storage.shrinkRetainingCapacity(storage_at);
                continue;
            };
            depth = depth or needs.depth;
            if (occlusion == null) occlusion = needs.occlusion;
            try s.effects.append(s.a, .{ .owner = e.owner, .vtable = e.vtable, .at = @intCast(at), .len = @intCast(s.effect_bytes.items.len - at) });
        }
        return .{ .begin = begin, .end = @intCast(s.effects.items.len), .depth = depth, .occlusion = occlusion };
    }

    /// Runs the `ensure` of each distinct module owner with an effect this frame (frame boundary only; `stage`, `Drawer.prepareSceneEffect`).
    fn ensureEffects(s: *State, device: dev.Device) !void {
        for (s.effects.items, 0..) |e, i| {
            var seen = false;
            for (s.effects.items[0..i]) |prev| seen = seen or prev.owner == e.owner;
            if (!seen) try s.ensureEffect(device, e.owner, e.vtable.ensure);
        }
    }

    /// One owner's `ensure`, given the formats of the pipeline sets built so far (RGBA8, the swapchain's, the HDR world's; invalid: not built).
    fn ensureEffect(s: *State, device: dev.Device, owner: *anyopaque, ensure: hooks.EnsureFn) !void {
        var formats: [3]sdl.SDL_GPUTextureFormat = undefined;
        for (&formats, s.pipes) |*f, set| f.* = set.format;
        try ensure(owner, &.{ .device = device, .formats = formats });
    }

    /// `Drawer.prepareSceneEffect`: builds what `ensure` makes now, and the readable depth for a viewport of `viewport` pixels.
    pub fn prepareEffect(s: *State, device: dev.Device, owner: *anyopaque, ensure: hooks.EnsureFn, viewport: [2]u32) !void {
        try s.effects.ensureTotalCapacity(s.a, effect_reserve);
        try s.effect_bytes.ensureTotalCapacity(s.a, effect_payload_reserve);
        try s.ensureEffect(device, owner, ensure);
        if (viewport[0] > 0 and viewport[1] > 0) _ = try s.depthFor(device, viewport[0], viewport[1], true);
    }

    // -- lights and shadows -------------------------------------------------------------------------------------------

    fn clampRes(v: u32, lo: u32, hi: u32) u32 {
        return std.math.ceilPowerOfTwoAssert(u32, std.math.clamp(v, lo, hi));
    }

    fn validLight(l: *const Light) bool {
        const p = Vec3.init(l.position[0], l.position[1], l.position[2]);
        const c = Vec3.init(l.color[0], l.color[1], l.color[2]);
        return p.isFinite() and c.isFinite() and std.math.isFinite(l.range) and l.range > 0 and std.math.isFinite(l.intensity) and l.intensity >= 0 and
            (l.kind == .point or Vec3.init(l.direction[0], l.direction[1], l.direction[2]).isFinite());
    }

    fn spotAngles(l: *const Light) [2]f32 {
        const outer = if (std.math.isFinite(l.outer_angle)) std.math.clamp(l.outer_angle, 0.02, lights3d.max_spot_angle) else 0.6;
        const inner = if (std.math.isFinite(l.inner_angle)) std.math.clamp(l.inner_angle, 0, outer - 0.005) else outer * 0.5;
        return .{ inner, outer };
    }

    /// Builds one scene's lighting: the light list, the cluster assignment, the shadow maps with their caster draws, and the
    /// scene's chunk of the frame's light buffer. Null when the scene has no lights and no sun shadow. Allocates only while a
    /// list grows past its largest size so far; creates no GPU object.
    fn buildLighting(s: *State, scene: *const Scene3d, cam: Camera, view: Mat4, frustum: g3.Frustum, vp: g3.Viewport, travel: ?Vec3, prim_bound: usize, fog: bool) !?LitOut {
        const sun_on = travel != null and scene.shadows != null;
        s.stats.lights_submitted +|= @intCast(@min(scene.lights.len, std.math.maxInt(u32)));
        // A fog-only scene builds the chunk too (no lights, no shadow maps): the fog's light pass reads the sun and the clusters.
        if (scene.lights.len == 0 and !sun_on and !fog and scene.wet == null) return null;
        const settings = scene.shadows orelse Shadows{};
        const have_shadows = scene.shadows != null;
        const cascades: u32 = if (sun_on) std.math.clamp(@as(u32, settings.cascades), 1, lights3d.max_cascades) else 0;
        const budget_spots: u32 = if (have_shadows) @min(settings.spots, lights3d.max_shadow_spots) else 0;
        const budget_points: u32 = if (have_shadows) @min(settings.points, lights3d.max_shadow_points) else 0;
        const atlas_cap = std.math.clamp(settings.max_atlas_side, lights3d.atlas_side_min, lights3d.atlas_side_max);
        const fitted = lights3d.AtlasLayout.fit(cascades, clampRes(settings.sun_resolution, 64, 4096), budget_spots, budget_points, clampRes(settings.light_resolution, 64, 2048), atlas_cap);
        const layout = fitted.layout;
        const sun_res = layout.sun_res;
        const light_res = layout.light_res;
        if (fitted.clamped) s.stats.shadow_resolution_clamped += 1;
        s.atlas_need[0] = @max(s.atlas_need[0], layout.width);
        s.atlas_need[1] = @max(s.atlas_need[1], layout.height);
        s.lit_frame = true;

        const ortho = cam.projection == .ortho;
        const near: f32, const far: f32 = switch (cam.projection) {
            .perspective => |p| .{ p.near, p.far },
            .ortho => |p| .{ p.near, p.far },
        };
        const proj = cam.projectionMatrix();
        const inv_proj = proj.inverse() orelse return null;
        const grid = lights3d.Grid.init(vp.width / vp.height, ortho, near, far);

        // The lights that count: valid ones whose reach touches the view, at most `max_lights` of those submitted.
        const take = @min(scene.lights.len, lights3d.max_lights);
        s.stats.lights_dropped += @intCast(scene.lights.len - take);
        s.l_vis.clearRetainingCapacity();
        s.l_spheres.clearRetainingCapacity();
        s.l_lamps.clearRetainingCapacity();
        s.l_first.clearRetainingCapacity();
        try s.l_vis.ensureTotalCapacity(s.a, take);
        try s.l_spheres.ensureTotalCapacity(s.a, take);
        try s.l_lamps.ensureTotalCapacity(s.a, take);
        try s.l_first.ensureTotalCapacity(s.a, take);
        for (scene.lights[0..take], 0..) |*l, i| {
            if (!validLight(l)) continue;
            const pos = Vec3.init(l.position[0], l.position[1], l.position[2]);
            var sphere: g3.Sphere = .{ .center = pos, .radius = l.range };
            if (l.kind == .spot) {
                const d = Vec3.init(l.direction[0], l.direction[1], l.direction[2]).normalize(Vec3.init(0, -1, 0));
                sphere = lights3d.spotSphere(pos, d, spotAngles(l)[1], l.range);
            }
            if (frustum.cullSphere(sphere) == .outside) continue;
            s.l_vis.appendAssumeCapacity(@intCast(i));
            s.l_spheres.appendAssumeCapacity(.{ .center = view.transformPoint(sphere.center), .radius = sphere.radius });
            const weight = l.intensity * (0.2126 * l.color[0] + 0.7152 * l.color[1] + 0.0722 * l.color[2]);
            s.l_lamps.appendAssumeCapacity(.{
                .position = view.transformPoint(pos),
                .range = l.range,
                .weight = if (std.math.isNan(weight)) 0 else std.math.clamp(weight, 0, 1e30),
                .point = l.kind != .spot,
            });
            s.l_first.appendAssumeCapacity(-1);
        }
        s.stats.lights_visible += @intCast(s.l_vis.items.len);

        // Shadow slices: the cascades first, then one per shadowed spot and six per shadowed point light.
        var slices: [lights3d.max_slices]Slice = undefined;
        // Per local light's first slice, the reach its maps share (a point light's six faces follow its first).
        var reaches: [lights3d.max_slices]?LightReach = @splat(null);
        var slice_count: u32 = cascades;
        var spots_used: u32 = 0;
        var points_used: u32 = 0;
        for (s.l_vis.items, 0..) |li, n| {
            const l = &scene.lights[li];
            if (!l.shadow) continue;
            const pos = Vec3.init(l.position[0], l.position[1], l.position[2]);
            if (l.kind == .spot) {
                if (spots_used >= budget_spots) {
                    s.stats.shadow_lights_over_budget += 1;
                    continue;
                }
                const d = Vec3.init(l.direction[0], l.direction[1], l.direction[2]).normalize(Vec3.init(0, -1, 0));
                const sh = lights3d.spotShadow(pos, d, spotAngles(l)[1], l.range, light_res);
                s.l_first.items[n] = @floatFromInt(slice_count);
                reaches[slice_count] = LightReach.init(pos, d, l.range, lights3d.spotTanHalf(spotAngles(l)[1], light_res), true);
                slices[slice_count] = .{ .matrix = sh.matrix.m, .rect = layout.lightRect(spots_used), .params = .{ 0, sh.texel_per_metre, 0, 0 } };
                slice_count += 1;
                spots_used += 1;
            } else {
                if (points_used >= budget_points) {
                    s.stats.shadow_lights_over_budget += 1;
                    continue;
                }
                var mats: [6]Mat4 = undefined;
                const tpm = lights3d.cubeShadow(pos, l.range, light_res, &mats);
                s.l_first.items[n] = @floatFromInt(slice_count);
                reaches[slice_count] = LightReach.init(pos, Vec3.zero, l.range, lights3d.cubeTanHalf(light_res), false);
                for (mats, 0..) |m, face| {
                    slices[slice_count] = .{ .matrix = m.m, .rect = layout.lightRect(budget_spots + points_used * 6 + @as(u32, @intCast(face))), .params = .{ 0, tpm, 0, 0 } };
                    slice_count += 1;
                }
                points_used += 1;
            }
        }

        // The sun's cascades over the view volume down to the distance the settings allow.
        const cap: f32 = if (settings.max_distance > 0) settings.max_distance else if (ortho) far else @min(far, 80);
        const max_depth = std.math.clamp(cap, near + 0.01, far);
        var casc: [lights3d.max_cascades]lights3d.Cascade = undefined;
        if (sun_on) lights3d.fitCascades(&casc, .{
            .view = view,
            .inv_proj = inv_proj,
            .ortho = ortho,
            .near = near,
            .far = far,
            .max_depth = max_depth,
            .lambda = settings.split_lambda,
            .count = cascades,
            .resolution = sun_res,
            .travel = travel.?,
        });

        // Shadow maps: cull and gather each one's casters (cascades first), then publish the views.
        const shadow_begin: u32 = @intCast(s.shadow_views.items.len);
        if (slice_count != 0) {
            try s.buildCasterBounds(scene, @intCast(s.scenes.items.len), prim_bound);
            try s.shadow_views.ensureUnusedCapacity(s.a, slice_count);
            const prefilter = s.cascade_prefilter and cascades != 0;
            if (slice_count > cascades or prefilter) {
                try s.sh_reach_mesh.ensureTotalCapacity(s.a, s.sh_mesh.items.len);
                try s.sh_reach_vat.ensureTotalCapacity(s.a, s.sh_vat.items.len);
            }
            var subset: CasterSubset = undefined;
            // One counted stage for the cascade views and one for the lights' views, not one per view.
            var views_counted: profiler.StageScope = .{};
            defer views_counted.end();
            for (0..slice_count) |k| {
                if (k == 0 or k == cascades) {
                    views_counted.end();
                    views_counted = if (k < cascades) profiler.stage(.@"scene3d.shadow_cascade") else profiler.stage(.@"scene3d.shadow_local");
                }
                if (reaches[k]) |*reach| {
                    // A light's masked instances count once for all its maps, with or without the reach filter.
                    if (s.reach_filter) subset = s.reachSubset(reach) else s.stats.shadow_casters_masked += s.sh_masked_local;
                }
                if (prefilter and k < cascades) {
                    if (k == 0) try s.fillSunSpace(scene, &casc, cascades);
                    subset = s.cascadeSubset(&casc[k], CastMask.cascadeBit(@intCast(k)));
                }
                const casters = if (k < cascades)
                    (if (prefilter)
                        try s.addShadowViewOf(scene, .{ .cascade = &casc[k] }, prim_bound, CastMask.cascadeBit(@intCast(k)), true, true, true, subset)
                    else
                        try s.addShadowView(scene, .{ .cascade = &casc[k] }, prim_bound, CastMask.cascadeBit(@intCast(k)), null))
                else
                    try s.addShadowView(scene, .{ .frustum = g3.Frustum.fromViewProjection(.{ .m = slices[k].matrix }) }, prim_bound, CastMask.local_bit, if (s.reach_filter) subset else null);
                if (k < cascades) {
                    const r = layout.cascadeRect(@intCast(k));
                    slices[k] = .{ .matrix = casc[k].matrix, .rect = r, .params = .{ casc[k].texel, 0, 0, 0 } };
                    s.stats.shadow_casters_cascade[k] += casters.count;
                } else s.stats.shadow_casters_lights += casters.count;
                const r = slices[k].rect;
                s.shadow_views.appendAssumeCapacity(.{ .matrix = slices[k].matrix, .rect = .{ r.x, r.y, r.w, r.h }, .draws_begin = casters.begin, .draws_end = casters.end });
            }
            s.stats.shadow_views += slice_count;
        }
        const shadow_end: u32 = @intCast(s.shadow_views.items.len);

        // The cluster grid and each light's cells.
        const n_cells = grid.cells();
        try s.froxels.ensureTotalCapacity(s.a, n_cells);
        const key: FroxelKey = .{ .grid = grid, .proj = proj.m };
        if (s.froxel_key == null or s.froxels.items.len != n_cells or !std.meta.eql(s.froxel_key.?, key)) {
            s.froxels.items.len = n_cells;
            lights3d.froxels(grid, inv_proj, s.froxels.items);
            s.froxel_key = key;
        }
        try s.l_counts.ensureTotalCapacity(s.a, n_cells);
        try s.l_cells.ensureTotalCapacity(s.a, n_cells);
        s.l_counts.items.len = n_cells;
        s.l_cells.items.len = n_cells;
        s.l_indices.clearRetainingCapacity();
        // A cell can only overflow when more lights than the cap are in the view: reserve the ranking scratch when the light list first
        // gets that long, so the frame that first overflows allocates nothing.
        if (s.l_vis.items.len > lights3d.max_per_cluster) {
            try s.l_scores.ensureTotalCapacity(s.a, n_cells * lights3d.max_per_cluster);
            s.l_scores.items.len = n_cells * lights3d.max_per_cluster;
        }
        s.stats.cluster_overflows += try lights3d.assignLights(.{ .grid = grid, .proj = proj, .bounds = s.froxels.items, .spheres = s.l_spheres.items, .lamps = s.l_lamps.items, .counts = s.l_counts.items, .cells = s.l_cells.items, .indices = &s.l_indices, .scores = s.l_scores.items, .allocator = s.a });

        // The scene's chunk of the light buffer, in vec4s: lights, shadow slices, cluster cells, light indices.
        const n_lights: u32 = @intCast(s.l_vis.items.len);
        const base: u32 = @intCast(s.lit.items.len);
        const off_slices = base + n_lights * 4;
        const off_cells = off_slices + slice_count * 6;
        const off_indices = off_cells + @as(u32, @intCast((n_cells + 3) / 4));
        const total: u32 = off_indices + @as(u32, @intCast((s.l_indices.items.len + 3) / 4)) - base;
        try s.lit.ensureUnusedCapacity(s.a, total);
        const chunk = s.lit.addManyAsSliceAssumeCapacity(total);
        const words = @as([*]u32, @ptrCast(chunk.ptr))[0 .. @as(usize, total) * 4];
        @memset(words, 0);
        for (s.l_vis.items, s.l_first.items, 0..) |li, first, n| {
            const l = &scene.lights[li];
            const w = words[n * 16 ..][0..16];
            const spot = l.kind == .spot;
            const angles = spotAngles(l);
            const cos_o = @cos(angles[1]);
            const scale = 1 / @max(@cos(angles[0]) - cos_o, 1e-4);
            const dir = Vec3.init(l.direction[0], l.direction[1], l.direction[2]).normalize(Vec3.init(0, -1, 0));
            const vals = [16]f32{
                l.position[0],                   l.position[1],            l.position[2],            1 / l.range,
                l.color[0] * l.intensity,        l.color[1] * l.intensity, l.color[2] * l.intensity, if (spot) 1 else 0,
                dir.x,                           dir.y,                    dir.z,                    if (spot) scale else 0,
                if (spot) -cos_o * scale else 0, first,                    shadowLift(l.shadow_strength), 0,
            };
            for (&vals, w) |v, *o| o.* = @bitCast(v);
        }
        for (slices[0..slice_count], 0..) |*sl, k| {
            const w = words[(@as(usize, off_slices - base) + k * 6) * 4 ..][0..24];
            for (sl.matrix, w[0..16]) |v, *o| o.* = @bitCast(v);
            const r = sl.rect;
            const rect = [4]f32{ @floatFromInt(r.x), @floatFromInt(r.y), @floatFromInt(r.w), @floatFromInt(r.h) };
            for (rect, w[16..20]) |v, *o| o.* = @bitCast(v);
            for (sl.params, w[20..24]) |v, *o| o.* = @bitCast(v);
        }
        @memcpy(words[@as(usize, off_cells - base) * 4 ..][0..n_cells], s.l_cells.items);
        @memcpy(words[@as(usize, off_indices - base) * 4 ..][0..s.l_indices.items.len], s.l_indices.items);

        var splits: [4]f32 = @splat(max_depth);
        if (sun_on) for (0..cascades) |k| {
            splits[k] = casc[k].split;
        };
        return .{
            .extra = .{
                .lit_info = .{ base, off_slices, off_cells, off_indices },
                .grid = .{ @floatFromInt(grid.nx), @floatFromInt(grid.ny), @floatFromInt(grid.nz), if (ortho) 1 else 0 },
                .depth_map = .{ near, far, grid.scale(), @floatFromInt(n_lights) },
                .view_z = .{ -view.m[2], -view.m[6], -view.m[10], -view.m[14] },
                .screen = .{ 0, 0, 0, 0 },
                .sun_shadow = .{ if (sun_on) @floatFromInt(cascades) else 0, max_depth - 0.1 * (max_depth - near), max_depth, if (scene.lighting.sun) |sun| shadowLift(sun.shadow_strength) else 0 },
                .splits = splits,
                .shadow_bias = .{ settings.normal_bias, settings.depth_bias, 0, 0 },
            },
            .shadow_begin = shadow_begin,
            .shadow_end = shadow_end,
            .surface = scene.lights.len != 0 or sun_on or scene.wet != null,
        };
    }

    // -- volumetric fog -----------------------------------------------------------------------------------------------

    // -- ambient occlusion and depth of field -------------------------------------------------------------------------

    fn aoSupported(device: dev.Device) bool {
        return sdl.SDL_GPUTextureSupportsFormat(device.handle, depth_format, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER) and
            sdl.SDL_GPUTextureSupportsFormat(device.handle, ao_format, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER) and
            sdl.SDL_GPUTextureSupportsFormat(device.handle, ao_mid_format, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER) and
            sdl.SDL_GPUTextureSupportsFormat(device.handle, ao_view_format, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    }

    fn sanitizeAo(in: Ao3d) Ao3d {
        var a = in;
        a.radius = std.math.clamp(finiteOr(a.radius, 0.5), 0.01, 1000);
        a.intensity = std.math.clamp(finiteOr(a.intensity, 1), 0, 4);
        a.falloff = std.math.clamp(finiteOr(a.falloff, 0.5), 0.05, 1);
        return a;
    }

    /// Clamps every number of the depth of field to a range its shader is defined on; null when there is nothing to blur.
    fn sanitizeDof(in: Dof3d) ?Dof3d {
        var d = in;
        d.max_radius = std.math.clamp(finiteOr(d.max_radius, 6), 0, 32);
        if (d.max_radius < 0.5) return null;
        switch (d.focus) {
            .lens => |*l| {
                l.focal_length = std.math.clamp(finiteOr(l.focal_length, 0.05), 1e-4, 100);
                l.focus_distance = std.math.clamp(finiteOr(l.focus_distance, 10), l.focal_length * 1.01, 1e6);
                l.f_number = std.math.clamp(finiteOr(l.f_number, 2.8), 0.5, 64);
                l.sensor_height = std.math.clamp(finiteOr(l.sensor_height, 0.024), 1e-4, 100);
            },
            .band => |*b| {
                b.center = std.math.clamp(finiteOr(b.center, 0.5), 0, 1);
                b.half_width = std.math.clamp(finiteOr(b.half_width, 0.15), 0, 1);
                b.falloff = std.math.clamp(finiteOr(b.falloff, 0.25), 0.001, 1);
            },
            .plane => |*p| {
                const n = Vec3.init(finiteOr(p.normal[0], 0), finiteOr(p.normal[1], 1), finiteOr(p.normal[2], 0)).normalize(Vec3.unit_y);
                p.normal = .{ n.x, n.y, n.z };
                for (&p.point) |*c| c.* = std.math.clamp(finiteOr(c.*, 0), -1e6, 1e6);
                p.half_width = std.math.clamp(finiteOr(p.half_width, 1), 0, 1e6);
                p.falloff = std.math.clamp(finiteOr(p.falloff, 4), 1e-3, 1e6);
            },
        }
        return d;
    }

    /// Takes the frame's one scene with occlusion: the sanitised settings, or null when the scene has none, nothing to draw, a
    /// device that cannot run it, or another scene got there first.
    fn acceptAo(s: *State, in: ?Ao3d, draws: bool, index: u32) ?Ao3d {
        const a = sanitizeAo(in orelse return null);
        if (a.intensity <= 0 or !draws) return null;
        if (s.ao_state == .unsupported) {
            s.stats.ao_unsupported += 1;
            return null;
        }
        if (s.ao_frame != null) {
            s.stats.ao_refused += 1;
            return null;
        }
        s.ao_frame = index;
        s.stats.ao_scenes += 1;
        return a;
    }

    fn acceptDof(s: *State, in: ?Dof3d, draws: bool, index: u32) ?Dof3d {
        const d = sanitizeDof(in orelse return null) orelse return null;
        if (!draws) return null;
        if (s.dof_state == .unsupported) return null;
        // One kept depth texture: another scene that keeps its depth for soft particles or `keep_depth` has it.
        if (s.dof_frame != null or s.keptElsewhere(index)) {
            s.stats.dof_refused += 1;
            return null;
        }
        s.dof_frame = index;
        s.stats.dof_scenes += 1;
        return d;
    }

    fn acceptSoft(s: *State, on: bool, draws: bool, index: u32) bool {
        if (!on or !draws) return false;
        if (s.soft_claim != null or s.keptElsewhere(index)) {
            if (!s.headless) s.stats.soft_refused += 1;
            return false;
        }
        // Headless claims the kept depth too, for the sharing rule only, so `dof` and `keep_depth` are refused as on the GPU.
        s.soft_claim = index;
        if (s.headless) return false;
        s.soft_frame = index;
        s.stats.soft_scenes += 1;
        return true;
    }

    fn acceptKeep(s: *State, on: bool, draws: bool, index: u32) bool {
        if (!on or !draws) return false;
        if (s.keep_frame != null or s.keptElsewhere(index)) {
            s.stats.keep_depth_refused += 1;
            return false;
        }
        s.keep_frame = index;
        s.stats.keep_depth_scenes += 1;
        return true;
    }

    /// A scene other than `index` holds the frame's one kept depth texture.
    fn keptElsewhere(s: *const State, index: u32) bool {
        for ([_]?u32{ s.dof_frame, s.soft_claim, s.keep_frame }) |frame| {
            if (frame) |other| if (other != index) return true;
        }
        return false;
    }

    /// The depth of the frame's scene with soft particles, for the effects layers drawn after it; null without one.
    pub fn softDepth(s: *const State) ?*sdl.SDL_GPUTexture {
        if (!s.soft_written) return null;
        const index = s.soft_frame orelse return null;
        return s.scenes.items[index].depth;
    }

    /// Builds the kept depth texture for a target of the hint's size, now (`Drawer.prepareSoftParticles`). Frame boundary only.
    pub fn prepareSoft(s: *State, device: dev.Device, hint: SoftHint) !void {
        _ = try s.keptDepth(device, if (hint.viewport[0] != 0) hint.viewport[0] else 1280, if (hint.viewport[1] != 0) hint.viewport[1] else 720);
        s.stats.dof_bytes = s.dofBytes();
    }

    /// Records which pipelines a drawn primitive needs of the occlusion variants and of the depth-only prepass.
    fn noteAoDraw(s: *State, d: *const Draw, lit: bool, fogged: bool) void {
        if (d.kind == .billboard or d.variant >= 4) return;
        const wide = d.kind == .skin and s.meshes.items[d.mesh].rec.?.prims[d.prim].skin_wide;
        const bit: u32 = switch (d.kind) {
            .mesh => if (lit) litMeshBit(d.variant) else 0,
            .skin => if (lit) litSkinBit(d.variant, wide) else skinBit(d.variant, wide),
            .vat => if (lit) litVatBit(d.variant) else vatBit(d.variant),
            .billboard => 0,
        };
        const m = &s.ao_masks;
        if (fogged) {
            if (lit) m.fog_lit |= bit else m.fog_anim |= bit;
        } else {
            if (lit) m.lit |= bit else m.anim |= bit;
        }
        const kind: u32 = switch (d.kind) {
            .mesh => 0,
            .skin => if (wide) 2 else 1,
            .vat => 3,
            .billboard => unreachable,
        };
        s.ao_depth_mask |= aoDepthBit(kind, d.variant >> 1 == 1, d.variant & 1 == 1);
    }

    /// Sizes the frame's occlusion textures from the physical pixels its scene renders into (`bindDepth` has set them).
    fn sizeAo(s: *State) void {
        const index = s.ao_frame orelse return;
        const sc = &s.scenes.items[index];
        if (sc.depth_size[0] == 0) return;
        s.ao_need = sc.depth_size;
        s.ao_need_half = sc.ao.?.half_resolution;
    }

    fn aoPipesFor(s: *const State, format: sdl.SDL_GPUTextureFormat, fog: bool) ?Pipes {
        const set = s.pipes[pipeIndex(format)];
        if (set.format != format) return null;
        const p = if (fog) set.ao_fog else set.ao;
        // A set built without occlusion variants (its format was not in `ao_formats`) draws the scene the plain way.
        for (p.mesh) |h| if (h != null) return p;
        for (p.lit) |h| if (h != null) return p;
        return null;
    }

    pub const AoInfo = struct { state: FogState, size: [2]u32, half: bool, bytes: u64, pipelines: u32 };

    pub fn aoInfo(s: *const State) AoInfo {
        var n: u32 = @as(u32, @intFromBool(s.ao_view != null)) + @intFromBool(s.ao_gen != null) + @intFromBool(s.ao_blur != null) + @intFromBool(s.ao_up != null);
        for (s.pipes) |set| for ([2]Pipes{ set.ao, set.ao_fog }) |p| {
            for (p.mesh) |h| n += @intFromBool(h != null);
            for (p.skin) |h| n += @intFromBool(h != null);
            for (p.vat) |h| n += @intFromBool(h != null);
            for (p.lit) |h| n += @intFromBool(h != null);
        };
        for (s.ao_depth_pipes) |h| n += @intFromBool(h != null);
        return .{ .state = s.ao_state, .size = s.ao_size, .half = s.ao_half, .bytes = s.ao_bytes, .pipelines = n };
    }

    /// Builds what a scene with occlusion needs, now (`Drawer.prepareAo`): the textures for the hint's viewport, the occlusion
    /// and blur pipelines, the variants of the scene shapes the hint names and the depth-only prepass pipelines, and a
    /// readable depth texture of the viewport's size. Frame boundary only; the masks only grow.
    pub fn prepareAo(s: *State, device: dev.Device, hint: AoHint) !void {
        if (s.ao_state == .unknown) s.ao_state = if (aoSupported(device)) .ready else .unsupported;
        if (s.ao_state == .unsupported) return;
        const w = if (hint.viewport[0] != 0) hint.viewport[0] else 1280;
        const h = if (hint.viewport[1] != 0) hint.viewport[1] else 720;
        s.ao_need = .{ w, h };
        s.ao_need_half = hint.half_resolution;
        defer s.ao_need = .{ 0, 0 };
        s.ao_plain = true;
        s.ao_fogged = s.ao_fogged or hint.fog;
        s.ao_depth_mask |= 0xF;
        s.ao_formats |= hint.formats;
        const m = &s.ao_masks;
        if (hint.lit) {
            m.lit |= ao_lit_mesh_mask;
            if (hint.fog) m.fog_lit |= ao_lit_mesh_mask;
        }
        if (hint.skinned) {
            m.anim |= ao_skin_mask;
            m.lit |= if (hint.lit) ao_lit_skin_mask else 0;
            if (hint.fog) {
                m.fog_anim |= ao_skin_mask;
                m.fog_lit |= if (hint.lit) ao_lit_skin_mask else 0;
            }
            s.ao_depth_mask |= 0xFF0;
        }
        if (hint.vat) {
            m.anim |= ao_vat_mask;
            m.lit |= if (hint.lit) ao_lit_vat_mask else 0;
            if (hint.fog) {
                m.fog_anim |= ao_vat_mask;
                m.fog_lit |= if (hint.lit) ao_lit_vat_mask else 0;
            }
            s.ao_depth_mask |= 0xF000;
        }
        // With depth of field or soft particles the scene's depth is the kept texture; a pooled readable one would go unused.
        _ = if (hint.dof or hint.soft_particles) try s.keptDepth(device, w, h) else try s.depthFor(device, w, h, true);
        try s.ensureAo(device);
    }

    /// Creates the occlusion textures, pipelines and pipeline variants the frame needs, at the frame boundary. A failure turns
    /// the occlusion off for good and gives the scenes the pipelines they would have used without it.
    fn ensureAo(s: *State, device: dev.Device) !void {
        if (s.ao_state == .unknown and (s.ao_need[0] != 0 or s.ao_frame != null)) s.ao_state = if (aoSupported(device)) .ready else .unsupported;
        if (s.ao_state == .unsupported) {
            if (s.ao_frame != null) {
                s.stats.ao_unsupported += 1;
                s.stats.ao_scenes = 0;
            }
            return;
        }
        if (s.ao_need[0] == 0 and !s.ao_plain) return;
        // A fog that failed already drew its scenes unfogged.
        if (s.fog_state == .unsupported) {
            s.ao_masks.anim |= s.ao_masks.fog_anim;
            s.ao_masks.lit |= s.ao_masks.fog_lit;
            s.ao_plain = true;
        }
        s.makeAo(device) catch |err| switch (err) {
            error.TextureCreation, error.PipelineCreation, error.ShaderCreation => {
                hostlog.line(.warn, "GabKit ambient occlusion off: creating its resources failed: %s", .{sdl.SDL_GetError()});
                s.ao_state = .unsupported;
                for (&s.ao_tex) |*t| {
                    if (t.*) |x| sdl.SDL_ReleaseGPUTexture(device.handle, x);
                    t.* = null;
                }
                s.ao_size = .{ 0, 0 };
                s.ao_bytes = 0;
                s.stats.ao_unsupported += s.stats.ao_scenes;
                s.stats.ao_scenes = 0;
            },
            else => return err,
        };
        s.stats.ao_bytes = s.ao_bytes;
    }

    fn aoTextureSize(size: [2]u32, half: bool) [2]u32 {
        return if (half) .{ (size[0] + 1) / 2, (size[1] + 1) / 2 } else size;
    }

    fn makeAo(s: *State, device: dev.Device) !void {
        const need = s.ao_need;
        if (need[0] != 0 and (s.ao_tex[0] == null or !std.mem.eql(u32, &s.ao_size, &need) or s.ao_half != s.ao_need_half)) {
            const small = aoTextureSize(need, s.ao_need_half);
            const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
            var made: [4]?*sdl.SDL_GPUTexture = @splat(null);
            errdefer for (made) |t| if (t) |x| sdl.SDL_ReleaseGPUTexture(device.handle, x);
            made[0] = try device.image(small[0], small[1], 1, ao_mid_format, usage, false);
            made[1] = try device.image(small[0], small[1], 1, ao_mid_format, usage, false);
            made[2] = try device.image(need[0], need[1], 1, ao_format, usage, false);
            made[3] = try device.image(small[0], small[1], 1, ao_view_format, usage, false);
            // Frames in flight may still read the old ones; SDL frees them when those finish.
            for (s.ao_tex) |t| if (t) |x| sdl.SDL_ReleaseGPUTexture(device.handle, x);
            s.ao_tex = made;
            s.ao_size = need;
            s.ao_half = s.ao_need_half;
            s.ao_bytes = 2 * dev.textureBytes(small[0], small[1], 1, 1, ao_mid_format) + dev.textureBytes(small[0], small[1], 1, 1, ao_view_format) + dev.textureBytes(need[0], need[1], 1, 1, ao_format);
        }
        if (s.ao_up == null) {
            const made = try makeAoPipes(device);
            s.ao_view, s.ao_gen, s.ao_blur, s.ao_up = made;
        }
        for (&s.pipes, 0..) |*set, k| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or s.ao_formats & (@as(u8, 1) << @intCast(k)) == 0) continue;
            if (s.ao_plain) try s.makeAoSet(device, set, false);
            if (s.ao_fogged and s.fog_state != .unsupported) try s.makeAoSet(device, set, true);
        }
        try s.ensureAoDepth(device);
    }

    /// The occlusion's four fullscreen pipelines: the view depth, the horizon search, the denoise and the upsample. Atomic.
    fn makeAoPipes(device: dev.Device) ![4]?*sdl.SDL_GPUGraphicsPipeline {
        dev.Guard.pipelineCreation();
        const vs = try pipeline.shader(device, host.builtinShader("post_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const view = try pipeline.shader(device, host.builtinShader("ao_depth"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, view);
        const gen = try pipeline.shader(device, host.builtinShader("ao"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, gen);
        const blur = try pipeline.shader(device, host.builtinShader("ao_blur"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, blur);
        const up = try pipeline.shader(device, host.builtinShader("ao_up"), sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, up);
        var made: [4]?*sdl.SDL_GPUGraphicsPipeline = @splat(null);
        errdefer for (made) |h| if (h) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        made[0] = try createFullscreen(device, vs, view, ao_view_format);
        made[1] = try createFullscreen(device, vs, gen, ao_mid_format);
        made[2] = try createFullscreen(device, vs, blur, ao_mid_format);
        made[3] = try createFullscreen(device, vs, up, ao_format);
        return made;
    }

    /// A fullscreen-triangle pipeline (post.vert, no vertex input, no depth) into one colour target, opaque.
    fn createFullscreen(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
        const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format }};
        return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
            .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
            .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
        }) orelse error.PipelineCreation;
    }

    /// The occlusion variants of `set`'s opaque and alpha-tested pipelines (plain or fogged): the static ones always, the lit,
    /// skinned and VAT ones the scenes asked for (`ao_masks`).
    fn makeAoSet(s: *State, device: dev.Device, set: *PipeSet, fog: bool) !void {
        const out = if (fog) &set.ao_fog else &set.ao;
        const anim = if (fog) s.ao_masks.fog_anim else s.ao_masks.anim;
        const litm = if (fog) s.ao_masks.fog_lit else s.ao_masks.lit;
        var missing = false;
        for (out.mesh[0..4]) |p| missing = missing or p == null;
        for (out.lit, 0..) |p, k| missing = missing or (p == null and litm & (@as(u32, 1) << @intCast(k)) != 0);
        for (out.skin, 0..) |p, k| missing = missing or (p == null and anim & (@as(u32, 1) << @intCast(k)) != 0);
        for (out.vat, 0..) |p, k| missing = missing or (p == null and anim & (@as(u32, 1) << @intCast(variant_count * 2 + k)) != 0);
        if (!missing) return;
        dev.Guard.pipelineCreation();
        const mvs = try pipeline.shader(device, State.meshVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, mvs);
        const svs = try pipeline.shader(device, State.skinVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, svs);
        const vvs = try pipeline.shader(device, State.vatVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vvs);
        const unlit = if (fog) [2][2][]const u8{ host.builtinShader("pbr_fog_ao"), host.builtinShader("pbr_fog_ao_mask") } else [2][2][]const u8{ host.builtinShader("pbr_ao"), host.builtinShader("pbr_ao_mask") };
        const lit = if (fog) [2][2][]const u8{ host.builtinShader("pbr_lit_fog_ao"), host.builtinShader("pbr_lit_fog_ao_mask") } else [2][2][]const u8{ host.builtinShader("pbr_lit_ao"), host.builtinShader("pbr_lit_ao_mask") };
        const extra: u32 = @intFromBool(fog);
        for (0..2) |mode| {
            // The material's five textures, the fog volume, the occlusion; Scene, Material and, fogged, FogApply.
            const ufs = try pipeline.shader(device, unlit[mode], sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 6 + extra, 2 + extra, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, ufs);
            // Plus the shadow atlas and the occlusion map, and the light buffer.
            const lfs = try pipeline.shader(device, lit[mode], sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 8 + extra, 2 + extra, 1);
            defer sdl.SDL_ReleaseGPUShader(device.handle, lfs);
            for (0..2) |double| {
                const variant: u8 = @intCast(mode * 2 + double);
                const dbl = double == 1;
                if (out.mesh[variant] == null) out.mesh[variant] = try createMesh(device, mvs, ufs, set.format, false, dbl);
                for (0..2) |wide| {
                    const k = variant * 2 + wide;
                    if (out.skin[k] == null and anim & (@as(u32, 1) << @intCast(k)) != 0)
                        out.skin[k] = try createSkin(device, svs, ufs, set.format, false, dbl, wide == 1);
                    const bit = litSkinBit(variant, wide == 1);
                    if (out.lit[@ctz(bit)] == null and litm & bit != 0)
                        out.lit[@ctz(bit)] = try createSkin(device, svs, lfs, set.format, false, dbl, wide == 1);
                }
                if (out.vat[variant] == null and anim & vatBit(variant) != 0)
                    out.vat[variant] = try createMeshStream(device, vvs, ufs, set.format, false, dbl, null);
                const mbit = litMeshBit(variant);
                if (out.lit[@ctz(mbit)] == null and litm & mbit != 0)
                    out.lit[@ctz(mbit)] = try createMesh(device, mvs, lfs, set.format, false, dbl);
                const vbit = litVatBit(variant);
                if (out.lit[@ctz(vbit)] == null and litm & vbit != 0)
                    out.lit[@ctz(vbit)] = try createMeshStream(device, vvs, lfs, set.format, false, dbl, null);
            }
        }
    }

    /// The occlusion of the scene this frame can be drawn: its textures and pipelines exist at the target's size.
    fn aoReady(s: *const State, scene: *const SceneDraw, pw: u32, ph: u32) bool {
        return scene.ao != null and s.ao_state == .ready and s.ao_view != null and s.ao_gen != null and s.ao_blur != null and s.ao_up != null and s.ao_tex[2] != null and s.ao_tex[3] != null and
            s.ao_size[0] == pw and s.ao_size[1] == ph and s.ao_half == scene.ao.?.half_resolution and scene.depth != null;
    }

    /// The horizon slices and steps of a quality.
    fn aoSamples(q: AoQuality) [2]f32 {
        return switch (q) {
            .low => .{ 2, 3 },
            .medium => .{ 3, 4 },
            .high => .{ 4, 6 },
            .ultra => .{ 6, 8 },
        };
    }

    /// The occlusion of the scene: a depth-only prepass of its opaque and alpha-tested draws into the scene's depth texture, the
    /// view depths at the occlusion's size, the horizon search, the bilateral blur along x and along y at the occlusion's size, then the upsample into the full-size
    /// texture the lit shaders read. Six passes before the scene's colour pass; `vp` and `box` are its viewport and clipped rectangle.
    fn encodeAo(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, slot: usize, scene: *const SceneDraw, vp: [4]f32, box: [4]i32, solid: *sdl.SDL_GPUTexture, resolver: Resolver) void {
        const a = scene.ao.?;
        const depth = scene.depth.?;
        {
            const timing = gpu_timing.scope(cmd, .ao_depth);
            defer timing.end();
            const depth_info: sdl.SDL_GPUDepthStencilTargetInfo = .{
                .texture = depth,
                .clear_depth = 0,
                .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
                .store_op = sdl.SDL_GPU_STOREOP_STORE,
                .stencil_load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
                .stencil_store_op = sdl.SDL_GPU_STOREOP_DONT_CARE,
            };
            const pass = sdl.SDL_BeginGPURenderPass(cmd, null, 0, &depth_info);
            defer sdl.SDL_EndGPURenderPass(pass);
            sdl.SDL_SetGPUViewport(pass, &.{ .x = @floatFromInt(box[0]), .y = @floatFromInt(box[1]), .w = @floatFromInt(box[2]), .h = @floatFromInt(box[3]), .min_depth = 0, .max_depth = 1 });
            sdl.SDL_SetGPUScissor(pass, &.{ .x = box[0], .y = box[1], .w = box[2], .h = box[3] });
            const view_proj = cropped(scene.view_proj, vp, box);
            const bufs = s.bufs[slot];
            var active: ?*sdl.SDL_GPUGraphicsPipeline = null;
            for (s.draws.items[scene.draws_begin..scene.draws_end]) |*d| {
                if (d.kind == .billboard or d.variant >= 4) continue;
                s.depthOnly(cmd, pass, &bufs, d, &view_proj, scene.clip_bits, solid, resolver, &active, true);
                s.stats.ao_prepass_draws += 1;
            }
        }
        const half: f32 = if (s.ao_half) 2 else 1;
        const nearest = s.billboardSampler(sdl.SDL_GPU_FILTER_NEAREST);
        const proj = cropped(scene.proj, vp, box);
        // The projection is a scale, a shear by the view z and a translation per axis (perspective or orthographic, see
        // `Camera.projectionMatrix`; the crop only moves the shear and translation), so a view position is rebuilt from a few scalars.
        const range = a.falloff * a.radius;
        const samples = aoSamples(a.quality);
        const px_per_unit = @abs(scene.proj[5]) * 0.5 * vp[3];
        const uniform: AoUniform = .{
            .zmap = .{ proj[14], -proj[15], -proj[10], proj[11] },
            .xmap = .{ 1 / proj[0], proj[8] / proj[0], proj[12] / proj[0], proj[11] },
            .ymap = .{ 1 / proj[5], proj[9] / proj[5], proj[13] / proj[5], proj[15] },
            .box = .{ @floatFromInt(box[0]), @floatFromInt(box[1]), @floatFromInt(box[2]), @floatFromInt(box[3]) },
            .radius = .{ a.radius, a.intensity, -1 / range, (a.radius - range) / range + 1 },
            .setup = .{ if (scene.ortho) 1 else 0, samples[0], samples[1], half },
            .scale = .{ px_per_unit, @min(vp[3] * 0.25, 192), 0, 0 },
        };
        const blur_rel: f32 = if (scene.ortho) 0 else 0.02;
        const blur_tol = a.radius * 0.5;
        // The view depths the horizon search's taps read (one texel of the occlusion's size each).
        {
            const timing = gpu_timing.scope(cmd, .ao_view);
            defer timing.end();
            const view: AoViewUniform = .{ .zmap = uniform.zmap, .setup = .{ half, 0, 0, 0 } };
            s.fullscreenPass(cmd, s.ao_tex[3].?, s.ao_view.?, &.{.{ .texture = depth, .sampler = nearest }}, &view, @sizeOf(AoViewUniform));
        }
        // The raw occlusion and the pixel's view depth.
        {
            const timing = gpu_timing.scope(cmd, .ao_horizon);
            defer timing.end();
            s.fullscreenPass(cmd, s.ao_tex[0].?, s.ao_gen.?, &.{ .{ .texture = depth, .sampler = nearest }, .{ .texture = s.ao_tex[3].?, .sampler = nearest } }, &uniform, @sizeOf(AoUniform));
        }
        // The blur along x, then along y, at the occlusion's size (texelFetch only: the unfilterable format takes the nearest sampler).
        {
            const timing = gpu_timing.scope(cmd, .ao_blur_x);
            defer timing.end();
            const hx: AoBlurUniform = .{ .setup = .{ 1, 0, blur_tol, blur_rel } };
            s.fullscreenPass(cmd, s.ao_tex[1].?, s.ao_blur.?, &.{.{ .texture = s.ao_tex[0].?, .sampler = nearest }}, &hx, @sizeOf(AoBlurUniform));
        }
        {
            const timing = gpu_timing.scope(cmd, .ao_blur_y);
            defer timing.end();
            const vy: AoBlurUniform = .{ .setup = .{ 0, 1, blur_tol, blur_rel } };
            s.fullscreenPass(cmd, s.ao_tex[0].?, s.ao_blur.?, &.{.{ .texture = s.ao_tex[1].?, .sampler = nearest }}, &vy, @sizeOf(AoBlurUniform));
        }
        // The full-size texture: a bilateral 2 x 2 upsample (a copy at full resolution), the full-resolution depth deciding the weights.
        {
            const timing = gpu_timing.scope(cmd, .ao_up);
            defer timing.end();
            const up: AoUpUniform = .{ .setup = .{ half, 0, blur_tol, blur_rel }, .clip_map = scene.clip_map };
            s.fullscreenPass(cmd, s.ao_tex[2].?, s.ao_up.?, &.{ .{ .texture = s.ao_tex[0].?, .sampler = nearest }, .{ .texture = depth, .sampler = nearest } }, &up, @sizeOf(AoUpUniform));
        }
        s.stats.ao_passes += 6;
    }

    /// One fullscreen triangle into `target` (nothing loaded), reading `inputs` and the fragment uniform `data`.
    fn fullscreenPass(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, target: *sdl.SDL_GPUTexture, p: *sdl.SDL_GPUGraphicsPipeline, inputs: []const sdl.SDL_GPUTextureSamplerBinding, data: *const anyopaque, size: u32) void {
        _ = s;
        const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = target,
            .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
        }, 1, null) orelse return;
        defer sdl.SDL_EndGPURenderPass(pass);
        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, inputs.ptr, @intCast(inputs.len));
        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, data, size);
        sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
    }

    // Depth of field.

    /// Builds the depth texture the scene keeps for depth of field, for a world target of the hint's size, now (`Drawer.prepareDof`; the blur's
    /// pipelines are the built-in effect's). Frame boundary only.
    pub fn prepareDof(s: *State, device: dev.Device, hint: DofHint) !void {
        _ = try s.keptDepth(device, if (hint.viewport[0] != 0) hint.viewport[0] else 1280, if (hint.viewport[1] != 0) hint.viewport[1] else 720);
        s.stats.dof_bytes = s.dofBytes();
    }

    fn dofBytes(s: *const State) u64 {
        var total: u64 = 0;
        if (s.kept_depth.texture != null) total += dev.textureBytes(s.kept_depth.w, s.kept_depth.h, 1, 1, depth_format);
        return total;
    }

    /// Scene `index` of the frame keeps its depth for depth of field, soft particles or `keep_depth` (accepted by `addScene`).
    pub fn keepsDepth(s: *const State, index: u32) bool {
        return s.dof_frame == index or s.soft_frame == index or s.keep_frame == index;
    }

    /// The depth a post effect of the bracket whose scene is `index` may sample: that scene's depth when it keeps it (depth of field, or soft
    /// particles or `keep_depth` once its pass was encoded: `soft_written`, `keep_written`) and it is a depth at `size`, the world target's.
    /// Null otherwise.
    pub fn postDepth(s: *const State, index: u32, size: [2]u32) ?*sdl.SDL_GPUTexture {
        const kept = s.dof_frame == index or (s.soft_frame == index and s.soft_written) or (s.keep_frame == index and s.keep_written);
        if (!kept or index >= s.scenes.items.len) return null;
        const scene = &s.scenes.items[index];
        if (scene.dof == null and !scene.soft and !scene.keep) return null;
        if (scene.depth_size[0] != size[0] or scene.depth_size[1] != size[1]) return null;
        return scene.depth;
    }

    /// The numbers of the frame's depth of field for a world target of `size`, from its scene's camera; null when there is none or the scene's
    /// viewport misses the target. The built-in effect (`defaults/dof.zig`) records them.
    pub fn dofUniform(s: *const State, size: [2]u32) ?DofUniform {
        if (s.dof_state == .unsupported) return null;
        const scene = &s.scenes.items[s.dof_frame orelse return null];
        const d = scene.dof orelse return null;
        return dofUniformOf(d, scene.clip_map, scene.view_proj, scene.viewport, scene.target, size);
    }

    /// `Dof3d.uniform` with the scene's numbers as `addScene` derives them from its camera (`drawCamera`): the one path of the built-in
    /// effect's settings and a game's. `d` is sanitised.
    fn dofUniformOf(d: Dof3d, clip_map: [4]f32, scene_view_proj: [16]f32, scene_vp: [4]f32, target: [2]u32, size: [2]u32) ?DofUniform {
        if (target[0] == 0 or target[1] == 0) return null;
        const pw = size[0];
        const ph = size[1];
        const sx = @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(target[0]));
        const sy = @as(f32, @floatFromInt(ph)) / @as(f32, @floatFromInt(target[1]));
        const vp: [4]f32 = .{ scene_vp[0] * sx, scene_vp[1] * sy, scene_vp[2] * sx, scene_vp[3] * sy };
        const box = scissorOf(vp, pw, ph) orelse return null;
        var u: DofUniform = std.mem.zeroes(DofUniform);
        u.clip_map = clip_map;
        u.box = .{ @floatFromInt(box[0]), @floatFromInt(box[1]), @floatFromInt(box[2]), @floatFromInt(box[3]) };
        u.view = vp;
        u.mode = .{ 0, d.max_radius, 24, if (d.near_spread) 1 else 0 };
        switch (d.focus) {
            .lens => |l| {
                // radius px = 0.5 * (sensor px per unit) * A * f * S / (S - f) * (1 / S - 1 / depth), with the aperture A = f / N.
                const aperture = l.focal_length / l.f_number;
                const k = 0.5 * (vp[3] / l.sensor_height) * aperture * l.focal_length * l.focus_distance / (l.focus_distance - l.focal_length);
                u.mode[0] = 0;
                u.a = .{ l.focus_distance, k, 0, 0 };
            },
            .band => |b| {
                u.mode[0] = 1;
                u.a = .{ b.center, b.half_width, b.falloff, 0 };
            },
            .plane => |p| {
                u.mode[0] = 2;
                const view_proj = cropped(scene_view_proj, vp, box);
                const inv = ((Mat4{ .m = view_proj }).inverse() orelse Mat4.identity).m;
                const offset = -(p.normal[0] * p.point[0] + p.normal[1] * p.point[1] + p.normal[2] * p.point[2]);
                const rows = DofEffect.planeRows(inv, p.normal, offset, u.box);
                u.plane_num = rows.num;
                u.plane_den = rows.den;
                u.b = .{ p.half_width, p.falloff, 0, 0 };
            },
        }
        u.a[3] = @floatFromInt(@intFromEnum(d.quality));
        return u;
    }

    fn fogSupported(device: dev.Device) bool {
        // The 8 x 8 workgroups need 64 threads (Vulkan guarantees 128); 0 means the probe could not read the limit.
        if (device.max_compute_threads != 0 and device.max_compute_threads < 64) return false;
        return sdl.SDL_GPUTextureSupportsFormat(device.handle, fog_format, sdl.SDL_GPU_TEXTURETYPE_3D, fog_usage);
    }

    fn finiteOr(v: f32, fallback: f32) f32 {
        return if (std.math.isFinite(v)) v else fallback;
    }

    fn sanitizeFog(in: Fog3d) Fog3d {
        var f = in;
        f.density = std.math.clamp(finiteOr(f.density, 0), 0, fog_max_density);
        f.height = finiteOr(f.height, 0);
        f.height_falloff = std.math.clamp(finiteOr(f.height_falloff, 0), 0, 100);
        for (&f.albedo) |*c| c.* = std.math.clamp(finiteOr(c.*, 1), 0, 16);
        f.anisotropy = std.math.clamp(finiteOr(f.anisotropy, 0), -0.95, 0.95);
        f.noise.scale = std.math.clamp(finiteOr(f.noise.scale, 0.15), 0, 100);
        f.noise.speed = std.math.clamp(finiteOr(f.noise.speed, 0), -1000, 1000);
        f.noise.strength = std.math.clamp(finiteOr(f.noise.strength, 0), 0, 1);
        f.max_distance = @max(finiteOr(f.max_distance, 0), 0);
        f.ambient = std.math.clamp(finiteOr(f.ambient, 1), 0, fog_max_scale);
        f.sun_scale = std.math.clamp(finiteOr(f.sun_scale, 1), 0, fog_max_scale);
        f.lights_scale = std.math.clamp(finiteOr(f.lights_scale, 1), 0, fog_max_scale);
        f.time = finiteOr(f.time, 0);
        f.history_weight = std.math.clamp(finiteOr(f.history_weight, 0), 0, 0.98);
        return f;
    }

    /// The grid of a viewport of `w` x `h` logical pixels: its footprint per froxel from the quality, rounded up to a multiple
    /// of 8 (the workgroup) so a view that tweens its size keeps its volumes.
    fn fogDims(q: FogQuality, w: f32, h: f32) [3]u32 {
        const cell = q.cellPixels();
        var out: [3]u32 = undefined;
        for ([2]f32{ w, h }, 0..) |side, i| {
            const n: u32 = @intFromFloat(std.math.clamp(@ceil(side / cell), 1, fog_max_side));
            out[i] = @min((n + 7) / 8 * 8, fog_max_side);
        }
        out[2] = q.sliceCount();
        return out;
    }

    /// The camera a scene draws with: the drawer's clip space and the viewport's aspect.
    fn drawCamera(camera: Camera, vp: g3.Viewport) Camera {
        var cam = camera;
        cam.clip = .metal;
        if (vp.width > 0 and vp.height > 0) cam.setAspect(vp.width / vp.height);
        return cam;
    }

    /// The coefficients of `clip z = a * d + b` and `clip w = c * d + e` for a point at view depth `d` on the view axis: z and w
    /// depend on the depth only, for an orthographic and a perspective camera alike. Two samples give both lines.
    fn clipMap(vproj: Mat4, view: Mat4) [4]f32 {
        const fwd = Vec3.init(-view.m[2], -view.m[6], -view.m[10]);
        var z: [2]f32 = undefined;
        var w: [2]f32 = undefined;
        for ([2]f32{ 1, 2 }, 0..) |d, i| {
            const clip = vproj.mulVec4(g3.Vec4.fromVec3(fwd.scale(d + view.m[14]), 1));
            z[i] = clip.z;
            w[i] = clip.w;
        }
        const a = z[1] - z[0];
        const c = w[1] - w[0];
        return .{ a, z[0] - a, c, w[0] - c };
    }

    /// Builds the frame's fog for the scene about to be added as `scene_index`: its grid, the part of the compute uniform that
    /// the camera and settings fix, and the grid it asks the volumes for. False when the camera cannot carry a fog volume.
    fn buildFog(s: *State, fog_in: Fog3d, cam: Camera, view: Mat4, vproj: Mat4, vp: g3.Viewport, scene_index: u32) bool {
        var f = sanitizeFog(fog_in);
        // The modulation is a 2D texture: an array texture cannot be bound to it.
        if (f.modulation) |m| if (m.texture.layers != 0) {
            f.modulation = null;
            s.stats.fog_modulation_ignored += 1;
        };
        const ortho = cam.projection == .ortho;
        const near0: f32, const far0: f32 = switch (cam.projection) {
            .perspective => |p| .{ p.near, p.far },
            .ortho => |p| .{ p.near, p.far },
        };
        const near = if (ortho) near0 else @max(near0, 1e-3);
        const cap: f32 = if (f.max_distance > 0) f.max_distance else if (ortho) far0 else @min(far0, 100);
        const far = std.math.clamp(cap, near + 0.01, @max(far0, near + 0.01));
        const inv = vproj.inverse() orelse return false;
        if (!std.math.isFinite(near) or !std.math.isFinite(far) or !(far > near)) return false;
        const dims = fogDims(f.quality, vp.width, vp.height);
        const grid: lights3d.Grid = .{ .nx = dims[0], .ny = dims[1], .nz = dims[2], .ortho = ortho, .near = near, .far = far };
        const map = clipMap(vproj, view);
        var rect: [4]f32 = .{ 0, 0, 0, 0 };
        var mod_on: f32 = 0;
        if (f.modulation) |m| {
            const w = m.rect[2] - m.rect[0];
            const h = m.rect[3] - m.rect[1];
            if (std.math.isFinite(w) and std.math.isFinite(h) and std.math.isFinite(m.rect[0]) and std.math.isFinite(m.rect[1]) and w > 0 and h > 0) {
                mod_on = if (m.carved) 2 else 1;
                rect = .{ m.rect[0], m.rect[1], 1 / w, 1 / h };
            }
        }
        const outside = if (f.modulation) |m| std.math.clamp(finiteOr(m.outside, 1), 0, fog_max_scale) else 1;
        s.fog_frame = .{
            .scene = scene_index,
            .settings = f,
            .grid = grid,
            .uniform = .{
                .inv_view_proj = inv.m,
                .prev_view_proj = vproj.m,
                .dims = .{ @floatFromInt(dims[0]), @floatFromInt(dims[1]), @floatFromInt(dims[2]), 0 },
                .map = .{ if (ortho) 1 else 0, near, far, grid.scale() },
                .clip_map = map,
                .prev_map = @splat(0),
                .prev_clip_map = @splat(0),
                .jitter = .{ 0.5, 0.5, 0.5, 0 },
                .f0 = .{ f.density, f.height, f.height_falloff, f.anisotropy },
                .f1 = .{ f.albedo[0], f.albedo[1], f.albedo[2], f.ambient },
                .f2 = .{ f.sun_scale, f.lights_scale, f.noise.scale, f.noise.speed },
                .f3 = .{ f.noise.strength, f.time, mod_on, outside },
                .rect = rect,
            },
            .depth = .{ map[1], map[3], map[2], map[0] },
            .view_proj = vproj.m,
        };
        s.fog_need = dims;
        s.stats.fog_scenes += 1;
        s.stats.fog_grid = dims;
        s.stats.fog_bytes = 3 * @as(u64, dims[0]) * dims[1] * dims[2] * 8;
        return true;
    }

    /// Sizes the frame's fog grid from the physical pixels its scene renders into (`bindDepth` has set them): the viewport scaled
    /// by the target's physical to logical ratio, so a pixel-art world target or a scaled tier gets the grid of the pixels it
    /// really has. Frame boundary, before `ensureFog`. Without a bound depth (a headless drawer) the logical grid of `buildFog`
    /// stays.
    fn sizeFog(s: *State) void {
        const frame = &(s.fog_frame orelse return);
        const sc = &s.scenes.items[frame.scene];
        if (sc.depth_size[0] == 0 or sc.target[0] == 0 or sc.target[1] == 0) return;
        const sx = @as(f32, @floatFromInt(sc.depth_size[0])) / @as(f32, @floatFromInt(sc.target[0]));
        const sy = @as(f32, @floatFromInt(sc.depth_size[1])) / @as(f32, @floatFromInt(sc.target[1]));
        const dims = fogDims(frame.settings.quality, @min(sc.viewport[2], @as(f32, @floatFromInt(sc.target[0]))) * sx, @min(sc.viewport[3], @as(f32, @floatFromInt(sc.target[1]))) * sy);
        frame.grid.nx = dims[0];
        frame.grid.ny = dims[1];
        frame.uniform.dims[0] = @floatFromInt(dims[0]);
        frame.uniform.dims[1] = @floatFromInt(dims[1]);
        s.fog_need = dims;
        s.stats.fog_grid = dims;
        s.stats.fog_bytes = 3 * @as(u64, dims[0]) * dims[1] * dims[2] * 8;
    }

    /// What the fog uses right now: its state, the volumes' grid and their total bytes (0 until created).
    pub const FogInfo = struct { state: FogState, grid: [3]u32, bytes: u64 };

    pub fn fogInfo(s: *const State) FogInfo {
        return .{ .state = s.fog_state, .grid = s.fog_volumes.dims, .bytes = s.fog_volumes.bytes };
    }

    /// Builds what fogged scenes need, now (`Drawer.prepareFog`): the volumes for the hint's viewport, the compute pipelines and
    /// the fog variants of the pipelines. Frame boundary only.
    pub fn prepareFog(s: *State, device: dev.Device, hint: FogHint) !void {
        if (s.fog_state == .unknown) s.fog_state = if (fogSupported(device)) .ready else .unsupported;
        if (s.fog_state == .unsupported) return;
        const w: f32 = @floatFromInt(if (hint.viewport[0] != 0) hint.viewport[0] else 1280);
        const h: f32 = @floatFromInt(if (hint.viewport[1] != 0) hint.viewport[1] else 720);
        s.fog_need = fogDims(hint.quality, w, h);
        // A fog-only scene builds the lit chunk too: its shadow atlas (the least size) and the atlas sampler.
        s.lit_frame = true;
        s.atlas_need = .{ @max(s.atlas_need[0], 16), @max(s.atlas_need[1], 16) };
        defer {
            s.fog_need = .{ 0, 0, 0 };
            s.lit_frame = false;
            s.atlas_need = .{ 0, 0 };
        }
        if (hint.lit) s.fog_lit_mask |= (1 << 6) - 1;
        if (hint.skinned) {
            s.fog_anim_mask |= (@as(u32, 1) << (variant_count * 2)) - 1;
            s.fog_lit_mask |= ((@as(u32, 1) << (variant_count * 2)) - 1) << variant_count;
        }
        if (hint.vat) {
            s.fog_anim_mask |= ((@as(u32, 1) << variant_count) - 1) << (variant_count * 2);
            s.fog_lit_mask |= ((@as(u32, 1) << variant_count) - 1) << (variant_count * 3);
        }
        try s.ensureFog(device);
        try s.ensureAtlas(device);
    }

    /// Creates the fog volumes, compute pipelines and fog pipelines the frame needs (`fog_need`), at the frame boundary. A
    /// failure turns fog off for good (`fog_state`), counts the scene in `Stats.fog_unsupported` and gives the scenes back
    /// the pipelines they would have used without fog.
    fn ensureFog(s: *State, device: dev.Device) !void {
        if (s.fog_need[0] == 0 or s.fog_state == .unsupported) return;
        s.makeFog(device) catch |err| switch (err) {
            error.TextureCreation, error.PipelineCreation, error.ShaderCreation, error.SamplerCreation => {
                hostlog.line(.warn, "GabKit fog off: creating its resources failed: %s", .{sdl.SDL_GetError()});
                s.fog_state = .unsupported;
                // Nothing will draw with them: give the volumes back (frames in flight keep theirs until they finish).
                s.fog_volumes.release(device);
                s.fog_volumes = .{};
                s.fog_hist = false;
                s.stats.fog_unsupported += s.stats.fog_scenes;
                s.stats.fog_scenes = 0;
                s.anim_mask |= s.fog_anim_mask;
                s.lit_mask |= s.fog_lit_mask;
            },
            else => return err,
        };
    }

    fn makeFog(s: *State, device: dev.Device) !void {
        const dims = s.fog_need;
        if (s.fog_sampler == null) {
            s.fog_sampler = sdl.SDL_CreateGPUSampler(device.handle, &.{
                .min_filter = sdl.SDL_GPU_FILTER_LINEAR,
                .mag_filter = sdl.SDL_GPU_FILTER_LINEAR,
                .mipmap_mode = sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST,
                .address_mode_u = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_v = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            }) orelse return error.SamplerCreation;
        }
        if (!std.mem.eql(u32, &s.fog_volumes.dims, &dims)) {
            var made: FogVolumes = .{ .dims = dims, .bytes = 3 * @as(u64, dims[0]) * dims[1] * dims[2] * 8 };
            errdefer made.release(device);
            const info: sdl.SDL_GPUTextureCreateInfo = .{
                .type = sdl.SDL_GPU_TEXTURETYPE_3D,
                .format = fog_format,
                .usage = fog_usage,
                .width = dims[0],
                .height = dims[1],
                .layer_count_or_depth = dims[2],
                .num_levels = 1,
            };
            for (&made.scatter) |*t| t.* = try device.texture(info);
            made.integrated = try device.texture(info);
            // Frames in flight may still read the old volumes; SDL frees them when those finish.
            s.fog_volumes.release(device);
            s.fog_volumes = made;
            s.fog_hist = false;
        }
        if (s.fog_compute[0] == null) {
            dev.Guard.pipelineCreation();
            const specs = [2]struct { files: [2][]const u8, samplers: u32, buffers: u32, uniforms: u32 }{
                .{ .files = host.shaders.fog_inject, .samplers = 3, .buffers = 1, .uniforms = 2 },
                .{ .files = host.shaders.fog_integrate, .samplers = 1, .buffers = 0, .uniforms = 1 },
            };
            for (specs, &s.fog_compute) |spec, *out| {
                const bytes = spec.files[@intFromBool(device.metal)];
                out.* = sdl.SDL_CreateGPUComputePipeline(device.handle, &.{
                    .code_size = bytes.len,
                    .code = bytes.ptr,
                    .entrypoint = if (device.metal) "main0" else "main",
                    .format = if (device.metal) sdl.SDL_GPU_SHADERFORMAT_MSL else sdl.SDL_GPU_SHADERFORMAT_SPIRV,
                    .num_samplers = spec.samplers,
                    .num_readonly_storage_buffers = spec.buffers,
                    .num_readwrite_storage_textures = 1,
                    .num_uniform_buffers = spec.uniforms,
                    .threadcount_x = 8,
                    .threadcount_y = 8,
                    .threadcount_z = 1,
                }) orelse return error.PipelineCreation;
            }
        }
        for (&s.pipes) |*set| {
            if (set.format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) continue;
            try s.makeFogPipes(device, set);
        }
    }

    /// The fog variants of `set`'s pipelines: the static and billboard ones always, the lit, skinned and VAT ones the fogged
    /// scenes asked for (`fog_lit_mask`, `fog_anim_mask`).
    fn makeFogPipes(s: *State, device: dev.Device, set: *PipeSet) !void {
        const f = &set.fog;
        var missing = false;
        for (f.mesh) |p| missing = missing or p == null;
        for (f.billboard) |p| missing = missing or p == null;
        for (f.lit, 0..) |p, k| missing = missing or (p == null and s.fog_lit_mask & (@as(u32, 1) << @intCast(k)) != 0);
        for (f.skin, 0..) |p, k| missing = missing or (p == null and s.fog_anim_mask & (@as(u32, 1) << @intCast(k)) != 0);
        for (f.vat, 0..) |p, k| missing = missing or (p == null and s.fog_anim_mask & (@as(u32, 1) << @intCast(variant_count * 2 + k)) != 0);
        if (!missing) return;
        dev.Guard.pipelineCreation();
        const mvs = try pipeline.shader(device, State.meshVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, mvs);
        const svs = try pipeline.shader(device, State.skinVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, svs);
        const vvs = try pipeline.shader(device, State.vatVertex(device), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vvs);
        const bvs = try pipeline.shader(device, host.builtinShader("billboard_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, bvs);
        const sprite = [2][2][]const u8{ host.builtinShader("billboard_fog"), host.builtinShader("billboard_fog_blend") };
        for (sprite, 0..) |files, blend| {
            if (f.billboard[blend] != null) continue;
            // The sprite and the fog volume; the classic fog's block (binding 0) and FogApply (binding 1).
            const fs = try pipeline.shader(device, files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 2, 2, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            f.billboard[blend] = try createBillboard(device, bvs, fs, set.format, blend == 1);
        }
        const unlit = [3][2][]const u8{ host.builtinShader("pbr_fog"), host.builtinShader("pbr_fog_mask"), host.builtinShader("pbr_fog_blend") };
        const lit = [3][2][]const u8{ host.builtinShader("pbr_lit_fog"), host.builtinShader("pbr_lit_fog_mask"), host.builtinShader("pbr_lit_fog_blend") };
        for (0..3) |mode| {
            const blend = mode == 2;
            // The material's five textures and the fog volume, three uniforms (Scene, Material, FogApply).
            const ufs = try pipeline.shader(device, unlit[mode], sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 6, 3, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, ufs);
            // Plus the shadow atlas and the occlusion map, and the light buffer.
            const lfs = try pipeline.shader(device, lit[mode], sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 8, 3, 1);
            defer sdl.SDL_ReleaseGPUShader(device.handle, lfs);
            for (0..2) |double| {
                const variant: u8 = @intCast(mode * 2 + double);
                const dbl = double == 1;
                if (f.mesh[variant] == null) f.mesh[variant] = try createMesh(device, mvs, ufs, set.format, blend, dbl);
                for (0..2) |wide| {
                    const k = variant * 2 + wide;
                    if (f.skin[k] == null and s.fog_anim_mask & (@as(u32, 1) << @intCast(k)) != 0)
                        f.skin[k] = try createSkin(device, svs, ufs, set.format, blend, dbl, wide == 1);
                    const bit = litSkinBit(variant, wide == 1);
                    if (f.lit[@ctz(bit)] == null and s.fog_lit_mask & bit != 0)
                        f.lit[@ctz(bit)] = try createSkin(device, svs, lfs, set.format, blend, dbl, wide == 1);
                }
                if (f.vat[variant] == null and s.fog_anim_mask & vatBit(variant) != 0)
                    f.vat[variant] = try createMeshStream(device, vvs, ufs, set.format, blend, dbl, null);
                const mbit = litMeshBit(variant);
                if (f.lit[@ctz(mbit)] == null and s.fog_lit_mask & mbit != 0)
                    f.lit[@ctz(mbit)] = try createMesh(device, mvs, lfs, set.format, blend, dbl);
                const vbit = litVatBit(variant);
                if (f.lit[@ctz(vbit)] == null and s.fog_lit_mask & vbit != 0)
                    f.lit[@ctz(vbit)] = try createMeshStream(device, vvs, lfs, set.format, blend, dbl, null);
            }
        }
    }

    fn fogPipesFor(s: *const State, format: sdl.SDL_GPUTextureFormat) ?Pipes {
        const set = s.pipes[pipeIndex(format)];
        return if (set.format == format) set.fog else null;
    }

    /// The i-th element of the Halton sequence of `base`, in [0, 1).
    fn halton(index: u32, base: u32) f32 {
        var f: f32 = 1;
        var r: f32 = 0;
        var i = index;
        const b: f32 = @floatFromInt(base);
        while (i > 0) {
            f /= b;
            r += f * @as(f32, @floatFromInt(i % base));
            i /= base;
        }
        return r;
    }

    /// Records the two compute passes that build the fog volume of the frame's fogged scene: inject and light every froxel
    /// (blended with the reprojected last frame), then integrate each column. Runs after the shadow atlas pass and before the
    /// scene's colour pass; once a frame.
    fn encodeFog(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, slot: usize, scene: *const SceneDraw, solid: *sdl.SDL_GPUTexture, resolver: Resolver) void {
        const frame = &(s.fog_frame orelse return);
        if (frame.encoded) return;
        frame.encoded = true;
        const f = &frame.settings;
        const dims = s.fog_volumes.dims;
        const hist = s.fog_hist and s.fog_last + 1 == s.frame and !f.history_reset and f.history_weight > 0;
        if (!hist) s.fog_counter = 0;
        var u = frame.uniform;
        u.prev_view_proj = s.fog_prev.view_proj;
        u.prev_map = s.fog_prev.map;
        u.prev_clip_map = s.fog_prev.clip_map;
        u.dims[3] = if (hist) 1 else 0;
        // A fixed low-discrepancy sequence of the fog frame count moves the sample inside each froxel; with no temporal
        // filter the sample stays in the middle.
        if (f.history_weight > 0) {
            const n = s.fog_counter % 16 + 1;
            u.jitter = .{ halton(n, 2), halton(n, 3), halton(n, 5), f.history_weight };
        }
        s.fog_counter +%= 1;
        const cur: usize = s.fog_cur;
        const prev = 1 - cur;
        const bufs = s.bufs[slot];
        var lit_uniform: LitUniform = .{ .base = scene.scene, .extra = scene.lit_extra };
        lit_uniform.extra.shadow_bias[2] = 1 / @as(f32, @floatFromInt(s.atlas_size[0]));
        lit_uniform.extra.shadow_bias[3] = 1 / @as(f32, @floatFromInt(s.atlas_size[1]));
        const linear = s.billboardSampler(sdl.SDL_GPU_FILTER_LINEAR);
        {
            const target = [1]sdl.SDL_GPUStorageTextureReadWriteBinding{.{ .texture = s.fog_volumes.scatter[cur], .cycle = false }};
            const timing = gpu_timing.scope(cmd, .fog_inject);
            defer timing.end();
            const pass = sdl.SDL_BeginGPUComputePass(cmd, &target, 1, null, 0);
            defer sdl.SDL_EndGPUComputePass(pass);
            sdl.SDL_BindGPUComputePipeline(pass, s.fog_compute[0]);
            const mod_texture = if (f.modulation) |m| resolver.resolve(resolver.ctx, m.texture.handle) else solid;
            const samplers = [3]sdl.SDL_GPUTextureSamplerBinding{
                .{ .texture = s.atlas, .sampler = s.atlas_sampler },
                .{ .texture = s.fog_volumes.scatter[prev], .sampler = s.fog_sampler },
                .{ .texture = mod_texture, .sampler = linear },
            };
            sdl.SDL_BindGPUComputeSamplers(pass, 0, &samplers, 3);
            sdl.SDL_BindGPUComputeStorageBuffers(pass, 0, &bufs.lit.buffer, 1);
            sdl.SDL_PushGPUComputeUniformData(cmd, 0, &lit_uniform, @sizeOf(LitUniform));
            sdl.SDL_PushGPUComputeUniformData(cmd, 1, &u, @sizeOf(FogUniform));
            sdl.SDL_DispatchGPUCompute(pass, (dims[0] + 7) / 8, (dims[1] + 7) / 8, dims[2]);
        }
        {
            const target = [1]sdl.SDL_GPUStorageTextureReadWriteBinding{.{ .texture = s.fog_volumes.integrated, .cycle = false }};
            const timing = gpu_timing.scope(cmd, .fog_integrate);
            defer timing.end();
            const pass = sdl.SDL_BeginGPUComputePass(cmd, &target, 1, null, 0);
            defer sdl.SDL_EndGPUComputePass(pass);
            sdl.SDL_BindGPUComputePipeline(pass, s.fog_compute[1]);
            sdl.SDL_BindGPUComputeSamplers(pass, 0, &.{ .texture = s.fog_volumes.scatter[cur], .sampler = s.fog_sampler }, 1);
            sdl.SDL_PushGPUComputeUniformData(cmd, 0, &u, @sizeOf(FogUniform));
            sdl.SDL_DispatchGPUCompute(pass, (dims[0] + 7) / 8, (dims[1] + 7) / 8, 1);
        }
        s.fog_cur = ~s.fog_cur;
        s.fog_hist = true;
        s.fog_last = s.frame;
        s.fog_prev = .{ .view_proj = frame.view_proj, .map = u.map, .clip_map = u.clip_map };
    }

    /// World bounds of every instance as a shadow caster, ignoring the camera: a caster outside the view still shadows it.
    fn buildCasterBounds(s: *State, scene: *const Scene3d, index: u32, prim_bound: usize) !void {
        // The sun's shadows and the occlusion map of one scene take the same bounds: built once a frame for a scene.
        if (s.sh_bounds_frame == s.frame and s.sh_bounds_index == index) return;
        try s.sh_mesh.ensureTotalCapacity(s.a, scene.instances.len);
        try s.sh_vat.ensureTotalCapacity(s.a, scene.vat_instances.len);
        try s.sh_static_records.ensureTotalCapacity(s.a, prim_bound);
        try s.records.ensureUnusedCapacity(s.a, prim_bound);
        s.sh_mesh.clearRetainingCapacity();
        s.sh_vat.clearRetainingCapacity();
        s.sh_static_records.clearRetainingCapacity();
        var no_local: u32 = 0;
        const none: CasterBound = .{ .box = .{ .min = Vec3.zero, .max = Vec3.zero }, .center = Vec3.zero, .radius = 0, .ok = false, .skin_mode = false, .statics = true, .cast = .none };
        for (scene.instances) |*inst| {
            const rec = s.meshRec(inst.mesh) orelse {
                s.sh_mesh.appendAssumeCapacity(none);
                continue;
            };
            const skin_joints: u32 = if (inst.skin_index < rec.skin_joints.len) rec.skin_joints[inst.skin_index] else 0;
            const skin_mode = inst.skin != null and skin_joints != 0 and inst.skin.?.len >= skin_joints and rec.skin_aabb.isValid();
            const statics = !skin_mode or inst.skin_index == 0;
            var box = rec.aabb;
            var bounding = rec.sphere;
            if (skin_mode) {
                box = grown(rec.skin_aabb, @max(inst.skin_margin orelse rec.skin_margin, 0));
                if (statics and rec.has_static) box = .{ .min = box.min.min(rec.static_aabb.min), .max = box.max.max(rec.static_aabb.max) };
                bounding = .{ .center = box.center(), .radius = box.halfExtent().length() };
            }
            const sphere = bounding.transform(inst.world);
            const static_base = s.sh_static_records.items.len;
            s.sh_static_records.appendNTimesAssumeCapacity(no_base, rec.prims.len);
            no_local += @intFromBool(!inst.cast.local);
            s.sh_mesh.appendAssumeCapacity(.{ .box = box.transform(inst.world), .center = sphere.center, .radius = sphere.radius, .ok = true, .skin_mode = skin_mode, .statics = statics, .cast = inst.cast, .static_base = static_base });
        }
        var vat_id: VatId = undefined;
        var vat_have = false;
        var vat_found: ?*const VatRec = null;
        var vat_mesh = false;
        for (scene.vat_instances) |*inst| {
            if (!vat_have or vat_id != inst.vat) {
                vat_have = true;
                vat_id = inst.vat;
                vat_found = s.vatRec(inst.vat);
                vat_mesh = if (vat_found) |v| s.meshRec(v.mesh) != null else false;
            }
            const vat = vat_found orelse {
                s.sh_vat.appendAssumeCapacity(none);
                continue;
            };
            if (!vat_mesh or inst.clip >= vat.clips.len) {
                s.sh_vat.appendAssumeCapacity(none);
                continue;
            }
            var box = clipBox(&vat.clips[inst.clip]);
            if (inst.blend_clip) |b| {
                if (b >= vat.clips.len) {
                    s.sh_vat.appendAssumeCapacity(none);
                    continue;
                }
                const other = clipBox(&vat.clips[b]);
                box = .{ .min = box.min.min(other.min), .max = box.max.max(other.max) };
            }
            const wbox = box.transform(inst.world);
            no_local += @intFromBool(!inst.cast.local);
            s.sh_vat.appendAssumeCapacity(.{ .box = wbox, .center = wbox.center(), .radius = wbox.halfExtent().length(), .ok = true, .skin_mode = false, .statics = true, .cast = inst.cast });
        }
        s.sh_masked_local = no_local;
        s.sh_bounds_frame = s.frame;
        s.sh_bounds_index = index;
    }

    /// Whether a shadow view takes the caster bound `b` (null: culled), for a view kind known at compile time, so no
    /// switch per instance: a cascade gives the bound's entry depth, a frustum 0.
    inline fn casterTestAs(comptime cascade: bool, cull: CullKind, b: *const CasterBound) ?f32 {
        if (cascade) {
            const c = cull.cascade;
            if (c.cullSphere(b.center, b.radius)) return null;
            const r = c.cullBox(b.box);
            if (r.outside or r.t_lo > c.t_max) return null;
            return r.t_lo;
        }
        const f = &cull.frustum;
        if (f.cullSphere(.{ .center = b.center, .radius = b.radius }) == .outside or f.cullAabb(b.box) == .outside) return null;
        return 0;
    }

    /// The group of `g`'s (kind, mesh, primitive, aux) in this view, appended on its first sight. A hash index keeps it O(1)
    /// per primitive however many groups the view has.
    fn casterGroup(s: *State, last: *usize, g: CasterGroup) u32 {
        const groups = &s.sh_groups;
        if (last.* < groups.items.len) {
            const l = &groups.items[last.*];
            if (l.kind == g.kind and l.mesh == g.mesh and l.prim == g.prim and l.aux == g.aux) return @intCast(last.*);
        }
        const mask = s.sh_table.len - 1;
        var h: u64 = (@as(u64, g.mesh) << 32 | g.aux) *% 0x9E3779B97F4A7C15;
        h ^= (@as(u64, g.prim) << 2 | @backingInt(g.kind)) *% 0xC2B2AE3D27D4EB4F;
        var i: usize = @intCast((h ^ (h >> 29)) & mask);
        while (true) : (i = (i + 1) & mask) {
            const slot = &s.sh_table[i];
            if (slot.stamp != s.sh_stamp) {
                groups.appendAssumeCapacity(g);
                slot.* = .{ .stamp = s.sh_stamp, .group = @intCast(groups.items.len - 1) };
                last.* = groups.items.len - 1;
                return slot.group;
            }
            const x = &groups.items[slot.group];
            if (x.kind == g.kind and x.mesh == g.mesh and x.prim == g.prim and x.aux == g.aux) {
                last.* = slot.group;
                return slot.group;
            }
        }
    }

    /// Sizes the group index for a view of at most `n` groups (a power of two over twice that) and starts a new stamp. Grows
    /// only when the instance count does, never while warm.
    fn beginGroups(s: *State, n: usize) !void {
        const want = std.math.ceilPowerOfTwo(usize, @max(n * 2, 16)) catch return error.OutOfMemory;
        if (s.sh_table.len < want) {
            const table = try s.a.alloc(GroupSlot, want);
            if (s.sh_table.len != 0) s.a.free(s.sh_table);
            s.sh_table = table;
            @memset(s.sh_table, .{});
            s.sh_stamp = 0;
        }
        s.sh_stamp +%= 1;
        if (s.sh_stamp == 0) {
            @memset(s.sh_table, .{});
            s.sh_stamp = 1;
        }
    }

    /// The instances of `sh_mesh` and `sh_vat` within a local light's reach, in order, for every shadow map of the light.
    /// An instance whose `cast` mask leaves out local lights is not in it.
    fn reachSubset(s: *State, reach: *const LightReach) CasterSubset {
        s.sh_reach_mesh.clearRetainingCapacity();
        s.sh_reach_vat.clearRetainingCapacity();
        // `cast.local` stands for `ok` too (an unusable bound casts nowhere); an explicit `ok` test measured +0.3% of prepare.
        for (s.sh_mesh.items, 0..) |*b, n| {
            std.debug.assert(b.ok or @as(u8, @bitCast(b.cast)) == 0);
            if (b.cast.local and reach.accepts(b)) s.sh_reach_mesh.appendAssumeCapacity(@intCast(n));
        }
        for (s.sh_vat.items, 0..) |*b, n| {
            std.debug.assert(b.ok or @as(u8, @bitCast(b.cast)) == 0);
            if (b.cast.local and reach.accepts(b)) s.sh_reach_vat.appendAssumeCapacity(@intCast(n));
        }
        s.stats.shadow_casters_masked += s.sh_masked_local;
        return .{ .mesh = s.sh_reach_mesh.items, .vat = s.sh_reach_vat.items };
    }

    /// The sun's light space table of the scene's casters (`LightSpace`), for its `cascades` cascades; counts the views the
    /// masks leave instances out of.
    fn fillSunSpace(s: *State, scene: *const Scene3d, casc: []const lights3d.Cascade, cascades: u32) !void {
        for (casc[1..cascades]) |*c| std.debug.assert(std.meta.eql(c.basis, casc[0].basis));
        const clip = if (s.clipSupported()) sanitizedClip(scene.clip_height) else null;
        const bits: u8 = @intCast((@as(u32, 1) << @intCast(cascades)) - 1);
        s.stats.shadow_casters_masked += try s.sh_sun_mesh.fill(s.a, s.sh_mesh.items, scene.instances, casc[0].basis, clip, bits);
        s.stats.shadow_casters_masked += try s.sh_sun_vat.fill(s.a, s.sh_vat.items, scene.vat_instances, casc[0].basis, clip, bits);
    }

    /// The instances cascade `c` takes (`LightSpace.accept`), ascending, in `sh_reach_mesh` and `sh_reach_vat`.
    fn cascadeSubset(s: *State, c: *const lights3d.Cascade, bit: u8) CasterSubset {
        s.sh_reach_mesh.clearRetainingCapacity();
        s.sh_reach_vat.clearRetainingCapacity();
        s.sh_sun_mesh.accept(c, bit, &s.sh_reach_mesh);
        s.sh_sun_vat.accept(c, bit, &s.sh_reach_vat);
        return .{ .mesh = s.sh_reach_mesh.items, .vat = s.sh_reach_vat.items };
    }

    const ShadowViewOut = struct { begin: u32, end: u32, count: u32 };

    /// Culls the scene's instances against one shadow map and appends their pooled record indices and draws (one per mesh
    /// primitive, the indices of a primitive consecutive). A cascade's depth range grows to its nearest caster and its matrix is final on
    /// return. Blended materials do not cast. Returns the draws' range and the casters (instances) drawn.
    /// `want`: the `CastMask` bit of the map (an instance without it is skipped first); 0 for the occlusion map, which takes
    /// the scene's occluders whatever their mask.
    /// `subset`: only those instances are tested (a local light's reach, ascending, so the draws come out as for all of them;
    /// `reachSubset` has applied the masks); null tests all of them.
    fn addShadowView(s: *State, scene: *const Scene3d, cull: CullKind, prim_bound: usize, want: u8, subset: ?CasterSubset) !ShadowViewOut {
        if (subset) |sub| return s.addShadowViewOf(scene, cull, prim_bound, want, false, true, false, sub);
        return switch (cull) {
            .cascade => s.addShadowViewOf(scene, cull, prim_bound, want, true, false, false, undefined),
            .frustum => s.addShadowViewOf(scene, cull, prim_bound, want, false, false, false, undefined),
        };
    }

    /// `pre`: `subset` holds the casters a cascade takes (`cascadeSubset`), already tested: their entry depth is the table's.
    fn addShadowViewOf(s: *State, scene: *const Scene3d, cull: CullKind, prim_bound: usize, want: u8, comptime cascade: bool, comptime filtered: bool, comptime pre: bool, subset: CasterSubset) !ShadowViewOut {
        const occluders_only = want == 0;
        // A filtered view's subset has no masked instance in it.
        const check_mask = !filtered and !occluders_only;
        var masked: u32 = 0;
        std.debug.assert((cull == .cascade) == cascade and (pre == (cascade and filtered)) and !(pre and occluders_only));
        std.debug.assert(s.sh_mesh.items.len == scene.instances.len and s.sh_vat.items.len == scene.vat_instances.len);
        s.sh_items.clearRetainingCapacity();
        s.sh_groups.clearRetainingCapacity();
        try s.sh_items.ensureTotalCapacity(s.a, prim_bound);
        try s.sh_groups.ensureTotalCapacity(s.a, prim_bound);
        try s.beginGroups(prim_bound);
        var min_t: f32 = std.math.inf(f32);
        var last: usize = std.math.maxInt(usize);
        var casters: u32 = 0;
        // The wading clip: a wading caster entirely under the water level casts nothing, so it is left out of the view.
        const clip_height = if (s.clipSupported()) sanitizedClip(scene.clip_height) else null;
        const clip_on = clip_height != null;
        // The slices, read once before the loops.
        const mesh_instances = scene.instances;
        const mesh_bounds = s.sh_mesh.items;
        const mesh_t_lo = if (pre) s.sh_sun_mesh.col(.t_lo) else undefined;
        const vat_t_lo = if (pre) s.sh_sun_vat.col(.t_lo) else undefined;
        const mesh_count = if (filtered) subset.mesh.len else mesh_instances.len;
        for (0..mesh_count) |k| {
            const n: usize = if (filtered) subset.mesh[k] else k;
            const inst = &mesh_instances[n];
            const b = &mesh_bounds[n];
            const t = if (pre) mesh_t_lo[n] else blk: {
                if (!b.ok) continue;
                if (occluders_only and !inst.occluder) continue;
                if (check_mask and @as(u8, @bitCast(b.cast)) & want == 0) {
                    masked += 1;
                    continue;
                }
                if (clip_on and inst.wade and b.box.max.y <= clip_height.?) continue;
                break :blk casterTestAs(cascade, cull, b) orelse continue;
            };
            const rec = s.meshRec(inst.mesh).?;
            const slot: u32 = @intCast(s.slotOf(inst.mesh).?);
            var drew = false;
            for (rec.prims, 0..) |*prim, pi| {
                if (prim.variant >= 4) continue;
                const skinned = b.skin_mode and prim.joints != 0;
                if (skinned and prim.skin != inst.skin_index) continue;
                if (prim.joints == 0 and !b.statics) continue;
                if (skinned and s.skin_base.items[n] == no_base) {
                    const joints = rec.skin_joints[inst.skin_index];
                    s.skin_base.items[n] = @intCast(s.palette.items.len);
                    s.palette.appendSliceAssumeCapacity(inst.skin.?[0..joints]);
                    s.stats.palette_bytes += joints * 64;
                }
                const g = casterGroup(s, &last, .{ .kind = if (skinned) .skin else .mesh, .mesh = slot, .prim = @intCast(pi), .variant = prim.variant, .wide = skinned and prim.skin_wide, .aux = 0 });
                s.sh_groups.items[g].count += 1;
                const record = if (skinned) &b.animated_record else &s.sh_static_records.items[b.static_base + pi];
                if (record.* == no_base) {
                    record.* = @intCast(s.records.items.len);
                    const wade = clip_on and inst.wade;
                    s.records.appendAssumeCapacity(if (skinned) skinRecord(inst, s.skin_base.items[n], wade) else recordOf(inst, prim, wade));
                    s.stats.shadow_record_bytes += @sizeOf(Record);
                }
                s.sh_items.appendAssumeCapacity(.{ .record = record.*, .group = g });
                drew = true;
            }
            if (drew) {
                casters += 1;
                min_t = @min(min_t, t);
            }
        }
        // The VAT lookups are made once per run of equal ids (a crowd is mostly one VAT).
        var vat_id: VatId = undefined;
        var vat_have = false;
        var vat: *const VatRec = undefined;
        var vat_mesh: *const MeshRec = undefined;
        var vat_mesh_slot: u32 = 0;
        var vat_slot: u32 = 0;
        // The view's group of each of the run's first primitives, found on their first sight: the same groups, in the same
        // order, without a lookup per caster and primitive.
        var vat_groups: [16]u32 = undefined;
        var vat_groups_known: u16 = 0;
        const use_cache = s.vat_cache_frame == s.frame and s.vat_cache_index == s.scenes.items.len and
            s.vat_cache_clip_on == clip_on and s.vat_cached.items.len == scene.vat_instances.len;
        // Every view that draws VAT casters is made inside the `addScene` whose cull filled the cache.
        std.debug.assert(occluders_only or scene.vat_instances.len == 0 or use_cache);
        const vat_instances = scene.vat_instances;
        const vat_bounds = s.sh_vat.items;
        const vat_count = if (filtered) subset.vat.len else vat_instances.len;
        for (0..vat_count) |k| {
            const n: usize = if (filtered) subset.vat[k] else k;
            const inst = &vat_instances[n];
            const b = &vat_bounds[n];
            const t = if (pre) vat_t_lo[n] else blk: {
                if (!b.ok or occluders_only) continue;
                if (check_mask and @as(u8, @bitCast(b.cast)) & want == 0) {
                    masked += 1;
                    continue;
                }
                if (clip_on and inst.wade and b.box.max.y <= clip_height.?) continue;
                break :blk casterTestAs(cascade, cull, b) orelse continue;
            };
            if (!vat_have or vat_id != inst.vat) {
                vat_have = true;
                vat_id = inst.vat;
                vat = s.vatRec(inst.vat).?;
                vat_mesh = s.meshRec(vat.mesh).?;
                vat_mesh_slot = @intCast(s.slotOf(vat.mesh).?);
                vat_slot = @intCast(s.vatSlotOf(inst.vat).?);
                vat_groups_known = 0;
            }
            var drew = false;
            for (vat_mesh.prims, 0..) |*prim, pi| {
                if (prim.variant >= 4 or vat.bases[prim.gk_index] == no_vat_base) continue;
                const known = pi < vat_groups.len and (vat_groups_known >> @intCast(pi)) & 1 != 0;
                const g = if (known) vat_groups[pi] else blk: {
                    const found = casterGroup(s, &last, .{ .kind = .vat, .mesh = vat_mesh_slot, .prim = @intCast(pi), .variant = prim.variant, .wide = false, .aux = vat_slot });
                    if (pi < vat_groups.len) {
                        vat_groups[pi] = found;
                        vat_groups_known |= @as(u16, 1) << @intCast(pi);
                    }
                    break :blk found;
                };
                s.sh_groups.items[g].count += 1;
                if (b.animated_record == no_base) {
                    b.animated_record = @intCast(s.records.items.len);
                    s.records.appendAssumeCapacity(if (use_cache and s.vat_cached.items[n]) s.vat_cache.items[n] else vatRecord(inst, vat, clip_on and inst.wade));
                    s.stats.shadow_record_bytes += @sizeOf(Record);
                }
                s.sh_items.appendAssumeCapacity(.{ .record = b.animated_record, .group = g });
                drew = true;
            }
            if (drew) {
                casters += 1;
                min_t = @min(min_t, t);
            }
        }
        // A local light's masked instances are counted once per light, by the caller.
        if (cascade) s.stats.shadow_casters_masked += masked;
        if (cascade) {
            const c = cull.cascade;
            // The map reaches the nearest caster toward the light, a texel past the receivers on both ends.
            c.t_min = @min(c.t_min, min_t) - c.texel;
            c.t_max += c.texel;
            c.finalize();
        }
        var total: u32 = 0;
        for (s.sh_groups.items) |*g| {
            g.base = total;
            total += g.count;
        }
        try s.caster_indices.ensureUnusedCapacity(s.a, total);
        try s.shadow_draws.ensureUnusedCapacity(s.a, s.sh_groups.items.len);
        const first: u32 = @intCast(s.caster_indices.items.len);
        const out = s.caster_indices.addManyAsSliceAssumeCapacity(total);
        s.stats.shadow_index_bytes += @as(u64, total) * @sizeOf(u32);
        for (s.sh_items.items) |it| {
            const g = &s.sh_groups.items[it.group];
            out[g.base + g.fill] = it.record;
            g.fill += 1;
        }
        const begin: u32 = @intCast(s.shadow_draws.items.len);
        const simple = !occluders_only and if (scene.shadows) |sh| sh.simple_casters else false;
        for (s.sh_groups.items) |*g| {
            const mask = g.variant >> 1 == 1;
            const kind: u32 = switch (g.kind) {
                .mesh => 0,
                .skin => if (g.wide) 2 else 1,
                .vat => 3,
                .billboard => unreachable,
            };
            s.shadow_mask |= shadowBit(kind, mask);
            const prim = &s.meshes.items[g.mesh].rec.?.prims[g.prim];
            const caster = simple and prim.caster_index_count != 0;
            s.shadow_draws.appendAssumeCapacity(.{ .kind = g.kind, .mesh = g.mesh, .prim = g.prim, .variant = g.variant, .first = first + g.base, .count = g.count, .aux = g.aux, .caster = caster });
            if (!occluders_only) {
                const tris: u64 = (if (caster) prim.caster_index_count else prim.index_count) / 3;
                s.stats.shadow_triangles += tris * g.count;
                s.stats.shadow_vertices += @as(u64, if (caster) prim.caster_vertex_count else prim.vertex_count) * g.count;
                if (caster) s.stats.shadow_triangles_simple += tris * g.count;
            }
        }
        // The occlusion map's groups are counted as `occlusion_draws` when drawn, not as shadow draws.
        if (!occluders_only) s.stats.shadow_draws += @intCast(s.sh_groups.items.len);
        return .{ .begin = begin, .end = @intCast(s.shadow_draws.items.len), .count = casters };
    }

    /// Appends the ground quads of the scene's blob shadows (the list, then the instances, the crowd and the billboards that have one) to the vertex list,
    /// the ones inside the frustum, and returns how many. Each quad is the blob's bounding square: the fragment shader cuts the ellipse out of it from
    /// `uv` (-1 to 1 across the quad) and reads the opacity and softness from `color`.
    fn addBlobs(s: *State, scene: *const Scene3d, frustum: *const g3.Frustum) u32 {
        const before = s.vertices.items.len;
        const ground = if (std.math.isFinite(scene.blob_ground)) scene.blob_ground else 0;
        for (scene.blob_shadows) |b| s.addBlob(frustum, b.position, b.radius, b.yaw, b.opacity, b.softness);
        for (scene.instances) |*inst| {
            const b = inst.blob orelse continue;
            s.addInstanceBlob(frustum, &inst.world, b, ground);
        }
        const crowd = scene.crowd_blobs;
        var last_id: VatId = undefined;
        var live = false;
        var have = false;
        for (scene.vat_instances) |*inst| {
            const b = inst.blob orelse (if (inst.cast == CastMask.none) null else crowd) orelse continue;
            if (!have or last_id != inst.vat) {
                have = true;
                last_id = inst.vat;
                live = s.vatRec(inst.vat) != null;
            }
            if (live) s.addInstanceBlob(frustum, &inst.world, b, ground);
        }
        for (scene.billboards) |*bb| {
            const b = bb.blob orelse continue;
            s.addBlob(frustum, .{ bb.position[0], ground, bb.position[2] }, b.radius, b.yaw, b.opacity, b.softness);
        }
        return @intCast((s.vertices.items.len - before) / 4);
    }

    /// A blob under an instance's origin, its radius grown with the instance's horizontal scale and turned with the instance's heading.
    fn addInstanceBlob(s: *State, frustum: *const g3.Frustum, world: *const Mat4, b: Blob, ground: f32) void {
        const origin = world.transformPoint(Vec3.zero);
        const sx = Vec3.init(world.m[0], world.m[1], world.m[2]).length();
        const sz = Vec3.init(world.m[8], world.m[9], world.m[10]).length();
        // The blob turns with the instance: its heading is the world direction of the instance's x axis.
        const heading = std.math.atan2(-world.m[2], world.m[0]);
        s.addBlob(frustum, .{ origin.x, ground, origin.z }, .{ b.radius[0] * sx, b.radius[1] * sz }, heading + b.yaw, b.opacity, b.softness);
    }

    /// One blob quad, lifted off the ground by `blob_lift` so it passes the depth test against the ground it covers. A blob with a radius that is
    /// not above zero or a number that is not finite is left out, and so is one outside the view.
    fn addBlob(s: *State, frustum: *const g3.Frustum, position: [3]f32, radius: [2]f32, yaw: f32, opacity: f32, softness: f32) void {
        const rx = radius[0];
        const rz = radius[1];
        if (!(rx > 0 and rz > 0 and std.math.isFinite(rx) and std.math.isFinite(rz))) return;
        for (position) |c| if (!std.math.isFinite(c)) return;
        const p = Vec3.init(position[0], position[1] + blob_lift, position[2]);
        if (frustum.cullSphere(.{ .center = p, .radius = @max(rx, rz) * 1.4143 }) == .outside) return;
        const turn = if (std.math.isFinite(yaw)) yaw else 0;
        const c = @cos(turn);
        const n = -@sin(turn);
        const color = [4]u8{ unorm8(opacity), unorm8(softness), 0, 0 };
        const corners = [4][2]f32{ .{ -1, 1 }, .{ 1, 1 }, .{ -1, -1 }, .{ 1, -1 } };
        for (corners) |k| {
            const x = k[0] * rx;
            const z = k[1] * rz;
            s.vertices.appendAssumeCapacity(.{
                .pos = .{ p.x + x * c - z * n, p.y, p.z + x * n + z * c },
                .uv = k,
                .color = color,
                .flash = .{ 0, 0, 0, 0 },
            });
        }
    }

    /// The farthest a billboard's corner can be from its position, whatever way it turns: the larger side on each axis
    /// (the pivot decides which), as the hypotenuse.
    fn billboardRadius(bb: Billboard) f32 {
        const x = @max(@abs(bb.pivot[0]), @abs(1 - bb.pivot[0])) * @abs(bb.size[0]);
        const y = @max(@abs(bb.pivot[1]), @abs(1 - bb.pivot[1])) * @abs(bb.size[1]);
        return std.math.hypot(x, y);
    }

    fn addBillboard(s: *State, bb_in: *const Billboard, basis: BillboardBasis, draws_begin: u32) void {
        var placed: Billboard = undefined;
        const bb = if (bb_in.pixel_scale == null) bb_in else blk: {
            placed = bb_in.*;
            basis.resolvePixels(&placed);
            break :blk &placed;
        };
        const p = Vec3.init(bb.position[0], bb.position[1], bb.position[2]);
        const axes = basis.axes(bb);
        const right = axes.right;
        const up = axes.up;
        const x0 = -bb.pivot[0] * bb.size[0];
        const x1 = (1 - bb.pivot[0]) * bb.size[0];
        const y0 = -bb.pivot[1] * bb.size[1];
        const y1 = (1 - bb.pivot[1]) * bb.size[1];
        const tw: f32 = @floatFromInt(bb.texture.width);
        const th: f32 = @floatFromInt(bb.texture.height);
        var ua = bb.src.x / tw;
        var ub = (bb.src.x + bb.src.w) / tw;
        const va = bb.src.y / th;
        const vb = (bb.src.y + bb.src.h) / th;
        if (bb.flip_x) std.mem.swap(f32, &ua, &ub);
        const color = [4]u8{ bb.tint.r, bb.tint.g, bb.tint.b, bb.tint.a };
        const flash = flashBytes(bb.flash);
        const corner = [4]struct { x: f32, y: f32, u: f32, v: f32 }{
            .{ .x = x0, .y = y1, .u = ua, .v = va },
            .{ .x = x1, .y = y1, .u = ub, .v = va },
            .{ .x = x0, .y = y0, .u = ua, .v = vb },
            .{ .x = x1, .y = y0, .u = ub, .v = vb },
        };
        const first: u32 = @intCast(s.vertices.items.len);
        for (corner) |c| {
            const w = p.add(right.scale(c.x)).add(up.scale(c.y));
            s.vertices.appendAssumeCapacity(.{ .pos = .{ w.x, w.y, w.z }, .uv = .{ c.u, c.v }, .color = color, .flash = flash });
        }
        const variant: u8 = @intFromBool(bb.blend);
        const tex: ?*sdl.SDL_GPUTexture = bb.texture.handle;
        if (s.draws.items.len > draws_begin) {
            const tail = &s.draws.items[s.draws.items.len - 1];
            if (tail.kind == .billboard and tail.texture == tex and tail.variant == variant and tail.filter == bb.filter and tail.count < s.quad_cap and tail.first + tail.count * 4 == first) {
                tail.count += 1;
                return;
            }
        }
        s.draws.appendAssumeCapacity(.{ .kind = .billboard, .variant = variant, .filter = bb.filter, .texture = tex, .first = first, .count = 1 });
    }

    /// `recordOf` for a skinned primitive: the instance's own world matrix (the palette carries the skeleton's pose, the node
    /// transform is ignored) and the palette's first matrix in float 21.
    fn skinRecord(inst: *const Instance, base: u32, wade: bool) Record {
        var r = recordFrom(inst, inst.world, wade);
        r.v[21] = @floatFromInt(base);
        return r;
    }

    /// The VAT record: world, tint, clip frames/fractions and blend weight (pbr-vat.vert).
    /// The first clip's 20-bit frame indices leave 12 bits each for red and green. Float 23 holds blue/amount
    /// with the wading flag in its sign bit, including -0.0 for a wader without a flash.
    fn vatRecord(inst: *const VatInstance, vat: *const VatRec, wade: bool) Record {
        comptime std.debug.assert(gk_mesh.vat.max_frames <= 1 << 20);
        const m = inst.world.m;
        const a = vat.clips[inst.clip].locate(inst.time);
        const flash = flashFloats(inst.flash);
        const rg: u32 = @intFromFloat(flash[0]);
        var b: gk_mesh.vat.FrameBlend = .{ .frame0 = 0, .frame1 = 0, .t = 0 };
        var weight: f32 = 0;
        if (inst.blend_clip) |c| {
            b = vat.clips[c].locate(inst.blend_time);
            weight = if (inst.blend > 0) @min(inst.blend, 1) else 0;
        }
        return .{ .v = .{
            m[0],         m[1],                                    m[2],
            m[4],         m[5],                                    m[6],
            m[8],         m[9],                                    m[10],
            m[12],        m[13],                                   m[14],
            inst.tint[0], inst.tint[1],                            inst.tint[2],
            inst.tint[3], @bitCast(a.frame0 | ((rg >> 12) << 20)), @bitCast(a.frame1 | ((rg & 4095) << 20)),
            a.t,          @floatFromInt(b.frame0),                 @floatFromInt(b.frame1),
            b.t,          weight,                                  if (wade) -flash[1] else flash[1],
        } };
    }

    fn grown(box: g3.Aabb, margin: f32) g3.Aabb {
        const m = Vec3.splat(margin);
        return .{ .min = box.min.sub(m), .max = box.max.add(m) };
    }

    fn clipBox(c: *const gk_mesh.vat.Clip) g3.Aabb {
        return .{ .min = Vec3.init(c.aabb_min[0], c.aabb_min[1], c.aabb_min[2]), .max = Vec3.init(c.aabb_max[0], c.aabb_max[1], c.aabb_max[2]) };
    }

    fn recordOf(inst: *const Instance, prim: *const PrimRec, wade: bool) Record {
        return recordFrom(inst, if (prim.identity) inst.world else inst.world.mul(prim.local), wade);
    }

    /// `wade` rides in the sign of float 22, the first flash float (non-negative otherwise): -0.0 when there is no flash.
    fn recordFrom(inst: *const Instance, world: Mat4, wade: bool) Record {
        const m = world.m;
        var flash = flashFloats(inst.flash);
        if (wade) flash[0] = -flash[0];
        return .{ .v = .{
            m[0],             m[1],                    m[2],
            m[4],             m[5],                    m[6],
            m[8],             m[9],                    m[10],
            m[12],            m[13],                   m[14],
            inst.tint[0],     inst.tint[1],            inst.tint[2],
            inst.tint[3],     inst.metallic orelse -1, inst.roughness orelse -1,
            halfClamp(inst.emissive[0]), halfClamp(inst.emissive[1]), halfClamp(inst.emissive[2]),
            0,                flash[0],                flash[1],
        } };
    }

    // -- GPU: depth targets, views, staging, encoding -----------------------------------------------------------------

    /// A depth texture of this size (a small pool; one used this frame is never replaced). Frame boundary only.
    pub fn depthFor(s: *State, device: dev.Device, w: u32, h: u32, readable: bool) !?*sdl.SDL_GPUTexture {
        if (s.headless) return null;
        var free: ?usize = null;
        for (&s.depth, 0..) |*d, i| {
            if (d.texture != null and d.w == w and d.h == h and d.readable == readable) {
                d.used = s.frame;
                return d.texture;
            }
            if (d.used != s.frame and (free == null or d.used < s.depth[free.?].used)) free = i;
        }
        const at = free orelse return error.TooManyDepthTargets;
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET | if (readable) sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER else 0;
        const texture = try device.image(w, h, 1, depth_format, usage, false);
        const slot = &s.depth[at];
        if (slot.texture) |old| sdl.SDL_ReleaseGPUTexture(device.handle, old);
        slot.* = .{ .w = w, .h = h, .texture = texture, .used = s.frame, .readable = readable };
        return texture;
    }

    /// The depth texture of the frame's scene with depth of field: readable, kept after the scene's pass for the blur, and
    /// never shared with another scene. Recreated when the size changes.
    fn keptDepth(s: *State, device: dev.Device, w: u32, h: u32) !?*sdl.SDL_GPUTexture {
        if (s.headless) return null;
        const k = &s.kept_depth;
        if (k.texture != null and k.w == w and k.h == h) return k.texture;
        const texture = try device.image(w, h, 1, depth_format, sdl.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        if (k.texture) |old| sdl.SDL_ReleaseGPUTexture(device.handle, old);
        k.* = .{ .w = w, .h = h, .texture = texture, .readable = true };
        return texture;
    }

    /// Gives scene `index` the depth texture for a target of `pw` x `ph` physical pixels (a scene that keeps its depth, for depth of field or
    /// soft particles, the kept one) and notes `format`, the target's, for the occlusion variants it needs.
    pub fn bindDepth(s: *State, device: dev.Device, index: u32, pw: u32, ph: u32, format: sdl.SDL_GPUTextureFormat) !void {
        const scene = &s.scenes.items[index];
        scene.depth = if (scene.dof != null or scene.soft or scene.keep) try s.keptDepth(device, pw, ph) else try s.depthFor(device, pw, ph, scene.depth_sampled);
        scene.depth_size = .{ pw, ph };
        if (scene.ao != null) s.ao_formats |= pipeBit(format);
        if (scene.slim != .none) s.slim_formats |= pipeBit(format);
    }

    /// The colour target of UI view `id` for a view of `w` x `h` pixels, created on demand. The texture is the size
    /// rounded up to `view_bucket` and the view renders into its corner, so a view that tweens its size keeps its texture
    /// until it outgrows it (or shrinks to under half of it). Null when every slot belongs to a registered view.
    pub fn viewTarget(s: *State, device: dev.Device, id: u16, w: u32, h: u32) !?*ViewTarget {
        for (&s.views) |*v| if (v.id == id) return try s.fitView(device, v, w, h);
        // A slot of a view that is no longer registered is free for this one.
        s.sweepViews(device);
        for (&s.views) |*v| if (v.id == 0) {
            v.* = .{ .id = id };
            return try s.fitView(device, v, w, h);
        };
        return null;
    }

    fn bucket(x: u32) u32 {
        return (x + view_bucket - 1) / view_bucket * view_bucket;
    }

    fn fitView(s: *State, device: dev.Device, v: *ViewTarget, w: u32, h: u32) !*ViewTarget {
        v.used = s.frame;
        v.w = w;
        v.h = h;
        if (v.tw != 0 and w <= v.tw and h <= v.th and v.tw <= 2 * bucket(w) and v.th <= 2 * bucket(h)) return v;
        // A view that outgrows its texture gets about 1.5 times the size it asks for, so one that keeps growing reallocates
        // a few times rather than at every bucket.
        const grow = v.tw != 0;
        // Regrowth headroom stays within the 4096 a side that view sizes are capped at.
        const bw = @min(bucket(if (grow) w + w / 2 else w), 4096);
        const bh = @min(bucket(if (grow) h + h / 2 else h), 4096);
        const texture = if (s.headless) null else try device.image(bw, bh, 1, dev.rgba, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        if (v.texture) |old| sdl.SDL_ReleaseGPUTexture(device.handle, old);
        v.texture = texture;
        v.tw = bw;
        v.th = bh;
        s.view_creates += 1;
        return v;
    }

    /// Frees the slot of every view that is no longer registered.
    fn sweepViews(s: *State, device: dev.Device) void {
        for (&s.views) |*v| {
            // A pass recorded this frame may still name the slot's texture (a view callback can unregister a view after
            // its pass was recorded): only the next frame boundary frees it.
            if (v.id == 0 or v.used == s.frame or s.viewFor(v.id) != null) continue;
            if (v.texture) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            v.* = .{};
        }
    }

    pub fn viewTexture(s: *const State, id: u16) ?*const ViewTarget {
        for (&s.views) |*v| if (v.id == id) return v;
        return null;
    }

    // -- wet surfaces and the occlusion map ---------------------------------------------------------------------------

    /// Accepts the scene's wet settings: sanitises them and keeps the stamps and pools. CPU only.
    fn acceptWet(s: *State, in: Wet3d) WetDraw {
        var w: WetDraw = .{
            .settings = wet3d.sanitized(in),
            .stamps = std.mem.zeroes([wet3d.max_stamps][4]f32),
            .stamp_count = 0,
            .pools = std.mem.zeroes([wet3d.max_pools][4]f32),
            .pool_count = 0,
        };
        w.settings.stamps = &.{};
        w.settings.pools = &.{};
        for (in.stamps) |st| {
            if (w.stamp_count == wet3d.max_stamps) break;
            if (!std.math.isFinite(st.position[0]) or !std.math.isFinite(st.position[1]) or !std.math.isFinite(st.age) or !std.math.isFinite(st.strength)) continue;
            w.stamps[w.stamp_count] = .{ st.position[0], st.position[1], @max(st.age, 0), std.math.clamp(st.strength, 0, 4) };
            w.stamp_count += 1;
        }
        for (in.pools) |pl| {
            if (w.pool_count == wet3d.max_pools) break;
            if (!std.math.isFinite(pl.position[0]) or !std.math.isFinite(pl.position[1]) or !std.math.isFinite(pl.radius) or pl.radius <= 0) continue;
            w.pools[w.pool_count] = .{ pl.position[0], pl.position[1], @min(pl.radius, 100), 0 };
            w.pool_count += 1;
        }
        s.stats.wet_scenes += 1;
        return w;
    }

    /// Accepts the scene's request for the occlusion map: the first scene of the frame to ask owns it (the later ones, and a scene that is not lit,
    /// are refused: `OccDraw.granted` false, `Stats.occlusion_refused`; a scene that draws nothing is not granted either, but takes nothing
    /// and is not counted). Decides whether the map is drawn this frame and builds its casters (the
    /// `Instance.occluder` instances, culled against the map's window). Creates no GPU object.
    fn acceptOcclusion(s: *State, scene: *const Scene3d, in: wet3d.Request, lit_surface: bool, draws: bool, index: u32, prim_bound: usize) !OccDraw {
        const r = wet3d.sanitizedRequest(in);
        if (!draws) return .{ .request = r, .granted = false };
        if (!lit_surface or s.occ_frame != null) {
            s.stats.occlusion_refused += 1;
            return .{ .request = r, .granted = false };
        }
        const res = r.resolution;
        const half = wet3d.mapHalf(r.reach);
        const have = s.occ_valid and s.occ_size == res and s.occ_seen != null and s.occ_seen.? +% 1 == s.frame and s.occ_owner == index;
        // A changed height range invalidates what the map holds.
        const level: ?u32 = if (s.clipSupported()) if (sanitizedClip(scene.clip_height)) |l| @as(u32, @bitCast(l)) else null else null;
        const moved = have and (s.occ_top != r.floor + r.range or s.occ_range != r.range or s.occ_clip != level);
        const stale = have and wet3d.mapStale(s.occ_win, r.centre, r.reach);
        const due = wet3d.refreshDue(r.refresh, s.frame, s.occ_last, have, r.refresh_now or stale or moved);
        const window = if (due) wet3d.mapWindow(r.centre, half, res) else s.occ_win;
        var od: OccDraw = .{
            .request = r,
            .granted = true,
            .window = window,
            .refresh = due,
            .matrix = wet3d.mapMatrix(window, r.floor, r.range),
            .clip = level,
        };
        if (due) {
            try s.buildCasterBounds(scene, index, prim_bound);
            const v = try s.addShadowView(scene, .{ .frustum = g3.Frustum.fromViewProjection(.{ .m = od.matrix }) }, prim_bound, 0, null);
            od.map_begin = v.begin;
            od.map_end = v.end;
            s.stats.occlusion_casters += v.count;
        }
        s.occ_frame = index;
        s.occ_seen = s.frame;
        s.occ_owner = index;
        s.occ_need = res;
        s.stats.occlusion_scenes += 1;
        s.stats.occlusion_bytes = @as(u64, res) * res * 4;
        return od;
    }

    /// Creates the occlusion map at its size. Frame boundary only.
    fn ensureOcclusion(s: *State, device: dev.Device) !void {
        if (s.occ_need == 0 or (s.occ_tex != null and s.occ_size == s.occ_need)) return;
        const n = s.occ_need;
        const texture = try device.image(n, n, 1, depth_format, sdl.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        // A frame in flight may still read the old one; SDL frees it when those finish.
        if (s.occ_tex) |old| sdl.SDL_ReleaseGPUTexture(device.handle, old);
        s.occ_tex = texture;
        s.occ_size = n;
        s.occ_valid = false;
        s.occ_last = null;
    }

    /// Builds the occlusion map at `resolution` now (`Drawer.prepareOcclusion`). Frame boundary only; idempotent.
    pub fn prepareOcclusion(s: *State, device: dev.Device, resolution: u32) !void {
        s.occ_need = std.math.clamp(resolution, wet3d.map_min, wet3d.map_max);
        defer s.occ_need = 0;
        try s.ensureOcclusion(device);
    }

    /// Sets how much of the rain's darkening a model takes (0 to 1; 1 is the default): a metal or a sealed surface takes less, a bare
    /// stone or cloth takes all. It sets every primitive of the model. Read by the lit shaders only.
    pub fn setPorosity(s: *State, id: MeshId, porosity: f32) void {
        const rec = s.meshRec(id) orelse return;
        const mutable: *MeshRec = @constCast(rec);
        const v = if (std.math.isFinite(porosity)) std.math.clamp(porosity, 0, 1) else 1;
        for (mutable.prims) |*p| p.material.wet[0] = v;
    }

    /// Whether the scene sees the occlusion map this frame: it owns it and the map exists at its size and holds a frame.
    fn occActive(s: *const State, occ: ?OccDraw) bool {
        const od = occ orelse return false;
        return od.granted and s.occ_tex != null and s.occ_size == od.request.resolution and s.occ_valid;
    }

    /// The lit shaders' wet fields, after this frame's map refresh.
    pub fn wetUniform(s: *const State, wd: *const WetDraw, occ: ?OccDraw) WetUniform {
        const r = &wd.settings;
        const have = s.occActive(occ);
        return .{
            .wet = .{ r.wetness, r.puddles.cover, r.puddles.scale, r.ripples },
            .wet2 = .{ r.puddles.reflect, r.light_size, r.time, r.intensity },
            .map = if (have) .{ s.occ_win.x, s.occ_win.z, 1 / (2 * s.occ_win.half), 1 } else @splat(0),
            .map2 = .{ if (have) s.occ_top else r.floor + 1, if (have) s.occ_range else 1, @floatFromInt(wd.stamp_count), @floatFromInt(wd.pool_count) },
            .stamps = wd.stamps,
            .pools = wd.pools,
            .cheap = .{ if (r.quality == .cheap) 1 else 0, 0, 0, 0 },
        };
    }

    /// The occlusion map as an effect's pass parameters see it (`hooks.OcclusionPass`).
    fn occlusionPass(s: *const State, occ: ?OccDraw, solid: *sdl.SDL_GPUTexture) ?hooks.OcclusionPass {
        const od = occ orelse return null;
        const have = s.occActive(occ);
        return .{
            .texture = if (have) s.occ_tex.? else solid,
            .window = if (have) s.occ_win else od.window,
            .matrix = if (have) wet3d.mapMatrix(s.occ_win, od.request.floor, od.request.range) else od.matrix,
            .centre = od.request.centre,
            .valid = have,
            .top = if (have) s.occ_top else od.request.floor + od.request.range,
            .range = if (have) s.occ_range else od.request.range,
        };
    }

    /// One depth-only pass over the occlusion map: clears it and draws the occluders from above.
    fn encodeOcclusion(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, slot: usize, od: *const OccDraw, clip_bits: u32, solid: *sdl.SDL_GPUTexture, resolver: Resolver) void {
        const timing = gpu_timing.scope(cmd, .occlusion);
        defer timing.end();
        const depth_info: sdl.SDL_GPUDepthStencilTargetInfo = .{
            .texture = s.occ_tex,
            .clear_depth = 0,
            .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
            .stencil_load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .stencil_store_op = sdl.SDL_GPU_STOREOP_DONT_CARE,
        };
        const pass = sdl.SDL_BeginGPURenderPass(cmd, null, 0, &depth_info);
        defer sdl.SDL_EndGPURenderPass(pass);
        const bufs = s.bufs[slot];
        var active: ?*sdl.SDL_GPUGraphicsPipeline = null;
        for (s.shadow_draws.items[od.map_begin..od.map_end]) |*d| s.depthOnly(cmd, pass, &bufs, d, &od.matrix, clip_bits, solid, resolver, &active, false);
        s.stats.occlusion_draws += od.map_end - od.map_begin;
        s.occ_valid = true;
        s.occ_last = s.frame;
        s.occ_win = od.window;
        s.occ_top = od.request.floor + od.request.range;
        s.occ_range = od.request.range;
        s.occ_clip = od.clip;
    }

    /// Stages the frame's records and billboard vertices into `slot`'s buffers (the slot's fence has been waited on).
    pub fn stage(s: *State, device: dev.Device, slot: usize) !void {
        s.sizeFog();
        try s.ensureFog(device);
        try s.ensureAnim(device);
        try s.ensureFx(device, true);
        s.ensureBlob(device);
        // After `prepareLights` nothing slim is built in play: the full pipelines draw until a slim one exists.
        try s.ensureLitSets(device, if (s.lit_prepared) 0 else slim_per_frame);
        try s.ensureShadow(device);
        try s.ensureAtlas(device);
        try s.ensureEffects(device);
        try s.ensureOcclusion(device);
        s.sizeAo();
        try s.ensureAo(device);
        s.stats.dof_bytes = s.dofBytes();
        const lit = std.mem.sliceAsBytes(s.lit.items);
        const records = std.mem.sliceAsBytes(s.records.items);
        const vertices = std.mem.sliceAsBytes(s.vertices.items);
        const palette = std.mem.sliceAsBytes(s.palette.items);
        const caster_indices = std.mem.sliceAsBytes(s.caster_indices.items);
        const effect_storage = s.effect_storage.items;
        const bufs = &s.bufs[slot];
        if (effect_storage.len != 0) {
            try bufs.effect_storage.reserve(device, sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, effect_storage.len);
            try bufs.effect_storage.write(device, effect_storage);
        }
        if (palette.len != 0) {
            try bufs.palette.reserve(device, sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, palette.len);
            try bufs.palette.write(device, palette);
        }
        if (records.len != 0) {
            try bufs.records.reserve(device, sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, records.len);
            try bufs.records.write(device, records);
        }
        if (vertices.len != 0) {
            try bufs.vertices.reserve(device, sdl.SDL_GPU_BUFFERUSAGE_VERTEX, vertices.len);
            try bufs.vertices.write(device, vertices);
        }
        if (lit.len != 0) {
            // The fog's light pass reads it too.
            try bufs.lit.reserve(device, sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ | sdl.SDL_GPU_BUFFERUSAGE_COMPUTE_STORAGE_READ, lit.len);
            try bufs.lit.write(device, lit);
        }
        if (caster_indices.len != 0) {
            try bufs.caster_indices.reserve(device, sdl.SDL_GPU_BUFFERUSAGE_VERTEX, caster_indices.len);
            try bufs.caster_indices.write(device, caster_indices);
        }
        s.staged = .{ .records = records.len, .vertices = vertices.len, .palette = palette.len, .lit = lit.len, .caster_indices = caster_indices.len, .effect_storage = effect_storage.len };
    }

    pub fn upload(s: *State, copy: ?*sdl.SDL_GPUCopyPass, slot: usize) void {
        const bufs = s.bufs[slot];
        const bytes = s.staged;
        if (bytes.records != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = bufs.records.staging }, &.{ .buffer = bufs.records.buffer, .size = @intCast(bytes.records) }, false);
        if (bytes.vertices != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = bufs.vertices.staging }, &.{ .buffer = bufs.vertices.buffer, .size = @intCast(bytes.vertices) }, false);
        if (bytes.palette != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = bufs.palette.staging }, &.{ .buffer = bufs.palette.buffer, .size = @intCast(bytes.palette) }, false);
        if (bytes.lit != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = bufs.lit.staging }, &.{ .buffer = bufs.lit.buffer, .size = @intCast(bytes.lit) }, false);
        if (bytes.caster_indices != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = bufs.caster_indices.staging }, &.{ .buffer = bufs.caster_indices.buffer, .size = @intCast(bytes.caster_indices) }, false);
        if (bytes.effect_storage != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = bufs.effect_storage.staging }, &.{ .buffer = bufs.effect_storage.buffer, .size = @intCast(bytes.effect_storage) }, false);
    }

    /// Records one scene pass into `cmd`: the target is loaded (or cleared to `clear`), depth cleared to 0, and the draw
    /// list drawn inside the scene's viewport. Returns the draw calls issued.
    pub fn encode(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, slot: usize, target: *sdl.SDL_GPUTexture, pw: u32, ph: u32, format: sdl.SDL_GPUTextureFormat, clear: ?draw.Color, scene_index: u32, quad_indices: ?*sdl.SDL_GPUBuffer, solid: *sdl.SDL_GPUTexture, resolver: Resolver) usize {
        const scene = s.scenes.items[scene_index];
        const float_target = format == sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
        var clear_color: [4]f32 = if (clear) |c| .{
            @as(f32, @floatFromInt(c.r)) / 255, @as(f32, @floatFromInt(c.g)) / 255,
            @as(f32, @floatFromInt(c.b)) / 255, @as(f32, @floatFromInt(c.a)) / 255,
        } else .{ 0, 0, 0, 1 };
        // `Clear.fog`: the fog colour encoded as the shaders encode a fully fogged fragment (`scene.scene.misc[0]` is the output).
        if (clear != null and scene.clear == .fog) if (scene.cfog_clear) |c| {
            const out: DistanceFog3d = .{ .color = c };
            const e = out.encoded(float_target, if (scene.scene.misc[0] == 0) .linear else .srgb);
            clear_color = .{ e[0], e[1], e[2], 1 };
        };
        const color_info: sdl.SDL_GPUColorTargetInfo = .{
            .texture = target,
            .load_op = if (clear != null) sdl.SDL_GPU_LOADOP_CLEAR else sdl.SDL_GPU_LOADOP_LOAD,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
            .clear_color = .{ .r = clear_color[0], .g = clear_color[1], .b = clear_color[2], .a = clear_color[3] },
        };
        // The depth texture was sized for the target at the frame boundary; a swapchain that resized since cannot draw.
        const fits = scene.depth != null and scene.depth_size[0] == pw and scene.depth_size[1] == ph;
        const base_pipes = s.pipesFor(format);
        const sx = @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(scene.target[0]));
        const sy = @as(f32, @floatFromInt(ph)) / @as(f32, @floatFromInt(scene.target[1]));
        const vp: [4]f32 = .{ scene.viewport[0] * sx, scene.viewport[1] * sy, scene.viewport[2] * sx, scene.viewport[3] * sy };
        // The scissor is the viewport clamped to the target (a viewport may hang over its edge); nothing to draw when
        // that is empty or the numbers are not finite.
        const scissor = scissorOf(vp, pw, ph);
        const lit = scene.lit and s.atlas != null and s.bufs[slot].lit.buffer != null;
        const drawable = fits and base_pipes != null and scene.draws_begin != scene.draws_end and scissor != null;
        // The fog draws only where its volumes, compute pipelines and fog pipelines exist and the light chunk and atlas are
        // there; otherwise the scene draws as if it had no fog.
        const fog_pipes: ?Pipes = if (scene.fog and drawable and s.fog_state != .unsupported and s.fog_volumes.integrated != null and s.fog_compute[1] != null and
            s.atlas != null and s.bufs[slot].lit.buffer != null) s.fogPipesFor(format) else null;
        const fog_on = fog_pipes != null;
        const pipes = if (fog_pipes) |f| f else base_pipes;
        // The shadow maps first: a depth-only pass over the atlas, before the colour pass that samples it.
        if (lit and drawable and scene.shadow_end != scene.shadow_begin) {
            const zone = profiler.zone("host.scene3d.shadows");
            defer zone.end();
            const counted = profiler.stage(.@"scene3d.encode_shadow");
            defer counted.end();
            s.encodeShadow(cmd, slot, &scene, solid, resolver);
        }
        // The occlusion map, drawn again when it is due, before the colour pass that samples it.
        var occ = scene.occ;
        if (occ) |*od| {
            if (!(lit and drawable and od.granted and s.occ_tex != null and s.occ_size == od.request.resolution)) {
                od.granted = false;
            } else if (od.refresh) {
                const zone = profiler.zone("host.scene3d.occlusion");
                defer zone.end();
                s.encodeOcclusion(cmd, slot, od, scene.clip_bits, solid, resolver);
            }
        }
        const occ_texture: ?*sdl.SDL_GPUTexture = if (s.occActive(occ)) s.occ_tex else null;
        if (fog_on) {
            const zone = profiler.zone("host.scene3d.fog_compute");
            defer zone.end();
            s.encodeFog(cmd, slot, &scene, solid, resolver);
        }
        // The occlusion: the depth prepass, the horizon search and the blur, before the colour pass that samples the result.
        const ao_pipes: ?Pipes = if (drawable and s.aoReady(&scene, pw, ph)) s.aoPipesFor(format, fog_on) else null;
        if (ao_pipes != null) {
            const zone = profiler.zone("host.scene3d.ao");
            defer zone.end();
            const counted = profiler.stage(.@"scene3d.encode_ao");
            defer counted.end();
            s.encodeAo(cmd, slot, &scene, vp, scissor.?, solid, resolver);
        }
        const ao_texture: ?*sdl.SDL_GPUTexture = if (ao_pipes != null) s.ao_tex[2] else null;
        // The debug split (`gpu_timing.scene_split`) ends the pass between the opaque and the blended draws, which needs the depth stored.
        const split_pass = gpu_timing.scene_split and gpu_timing.timed(cmd);
        const depth_info: sdl.SDL_GPUDepthStencilTargetInfo = .{
            .texture = scene.depth,
            .clear_depth = 0,
            .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
            .store_op = if (scene.depth_kept or split_pass) sdl.SDL_GPU_STOREOP_STORE else sdl.SDL_GPU_STOREOP_DONT_CARE,
            .stencil_load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .stencil_store_op = sdl.SDL_GPU_STOREOP_DONT_CARE,
        };
        const timing = gpu_timing.scope(cmd, if (split_pass) .scene3d_opaque else .scene3d);
        defer timing.end();
        var pass = sdl.SDL_BeginGPURenderPass(cmd, &color_info, 1, if (drawable) &depth_info else null);
        var pass_open = true;
        defer if (pass_open) sdl.SDL_EndGPURenderPass(pass);
        if (!drawable) return 0;
        if (s.soft_frame == scene_index) s.soft_written = true;
        if (s.keep_frame == scene_index) s.keep_written = true;
        // SDL (debug mode) rejects a viewport that leaves the target, so the viewport is the clipped rectangle and the
        // crop is folded into clip space: the image lands where the full viewport would put it.
        const colour_counted = profiler.stage(.@"scene3d.encode_colour");
        const box = scissor.?;
        const view_proj = cropped(scene.view_proj, vp, box);
        sdl.SDL_SetGPUViewport(pass, &.{ .x = @floatFromInt(box[0]), .y = @floatFromInt(box[1]), .w = @floatFromInt(box[2]), .h = @floatFromInt(box[3]), .min_depth = 0, .max_depth = 1 });
        sdl.SDL_SetGPUScissor(pass, &.{ .x = box[0], .y = box[1], .w = box[2], .h = box[3] });
        // A float target is the HDR world: its composite decodes gamma 2.2 and tonemaps, so the sRGB output encodes as
        // unclamped gamma 2.2 there (misc.x 2), and 3D highlights above 1 reach the tonemap.
        var scene_uniform = scene.scene;
        if (float_target and scene_uniform.misc[0] == 1) scene_uniform.misc[0] = 2;
        // The classic fog's block knows the target's encoding (billboards decode and encode their display colours with it); the
        // vertex stage gets it only for a per-vertex fog.
        var cfog = scene.cfog;
        cfog.mode[2] = scene_uniform.misc[0];
        const vertex_cfog: ClassicFogUniform = if (scene.cfog_per_vertex) cfog else .{};
        // The clusters tile the whole (unclipped) viewport; the shader finds its cell from gl_FragCoord.
        var lit_uniform: LitUniform = .{ .base = scene_uniform, .extra = scene.lit_extra };
        if (lit) {
            lit_uniform.extra.screen = .{ vp[0], vp[1], lit_uniform.extra.grid[0] / vp[2], lit_uniform.extra.grid[1] / vp[3] };
            lit_uniform.extra.shadow_bias[2] = 1 / @as(f32, @floatFromInt(s.atlas_size[0]));
            lit_uniform.extra.shadow_bias[3] = 1 / @as(f32, @floatFromInt(s.atlas_size[1]));
        }
        const lit_full: LitFull = .{ .base = lit_uniform, .wet = if (scene.wet) |*wd| s.wetUniform(wd, occ) else .{}, .cfog = cfog };
        const scene_full: SceneFull = .{ .base = scene_uniform, .cfog = cfog };
        const pushScene = struct {
            fn run(c: *sdl.SDL_GPUCommandBuffer, is_lit: bool, lu: *const LitFull, su: *const SceneFull) void {
                if (is_lit) sdl.SDL_PushGPUFragmentUniformData(c, 0, lu, @sizeOf(LitFull)) else sdl.SDL_PushGPUFragmentUniformData(c, 0, su, @sizeOf(SceneFull));
            }
        }.run;
        pushScene(cmd, lit, &lit_full, &scene_full);
        // The fog's fragment uniform: the viewport and the depth and slice mapping of the volume. The surface shaders take it
        // in slot 2; the billboard shader in slot 1, behind its classic fog block in slot 0 (`slot0_billboard` tracks that slot 0
        // holds the billboards' block, not the scene's).
        var fog_apply: FogApply = undefined;
        var fog_texture: ?*sdl.SDL_GPUTexture = null;
        var slot0_billboard = false;
        if (fog_on) {
            const frame = s.fog_frame.?;
            fog_apply = .{
                .screen = .{ vp[0], vp[1], 1 / vp[2], 1 / vp[3] },
                .depth = frame.depth,
                .slice = .{ if (frame.grid.ortho) 1 else 0, frame.grid.near, frame.grid.scale(), @floatFromInt(frame.grid.nz) },
            };
            fog_texture = s.fog_volumes.integrated;
            sdl.SDL_PushGPUFragmentUniformData(cmd, 2, &fog_apply, @sizeOf(FogApply));
        }
        const bufs = s.bufs[slot];
        const fx_pipes = &s.pipes[pipeIndex(format)].fx;
        // One logical pixel in clip space, and the box in target pixels: the outline's width unit.
        const fx_pixel: [4]f32 = .{ 2 * sx / @as(f32, @floatFromInt(box[2])), 2 * sy / @as(f32, @floatFromInt(box[3])), @floatFromInt(box[2]), @floatFromInt(box[3]) };
        const pipe_set = pipes.?;
        // A scene with no shadow maps draws its lit geometry through the slim twin of each full pipeline once that exists.
        const slim_set: ?*const SlimPipes = if (s.slim and scene.slim != .none and lit) blk: {
            const set = &s.pipes[pipeIndex(format)];
            break :blk if (set.format == format) &set.slim[@intFromEnum(scene.slim) - 1] else null;
        } else null;
        var draws: usize = 0;
        var active: ?*sdl.SDL_GPUGraphicsPipeline = null;
        const effects = s.effects.items[scene.effects_begin..scene.effects_end];
        var effect_params: ?hooks.PassParams = null;
        if (effects.len != 0) {
            const fog_pass: ?hooks.FogPass = if (fog_texture) |volume| .{ .volume = volume, .sampler = s.fog_sampler.?, .apply = fog_apply } else null;
            effect_params = s.passParams(cmd, slot, &scene, occ, target, format, pw, ph, box, vp, view_proj, lit, cfog, fog_pass, solid, resolver);
        }
        const has_opaque = for (effects) |e| {
            if (e.vtable.draw_in_pass_opaque != null) break true;
        } else false;
        const split = scene.draws_blended;
        // Opaque draws, then the silhouettes, then the opaque draws of the instances that have one, then the outlines; then the blended draws.
        const phases = [_][]const Draw{ s.draws.items[scene.draws_begin..scene.draws_late], s.draws.items[scene.draws_late..split], s.draws.items[split..scene.draws_end] };
        for (phases, 0..) |phase, phase_index| {
            if (phase_index == 2 and has_opaque) {
                if (pass) |rp| {
                    const zone = profiler.zone("host.scene3d.hooks.opaque");
                    defer zone.end();
                    for (effects) |e| if (e.vtable.draw_in_pass_opaque) |f| f(e.owner, @alignCast(s.effect_bytes.items[e.at..][0..e.len]), &effect_params.?, rp);
                }
                if (phase.len != 0) {
                    // Effects own their bindings. Reestablish the scene uniforms and force the next draw to bind its pipeline.
                    active = null;
                    slot0_billboard = false;
                    pushScene(cmd, lit, &lit_full, &scene_full);
                    if (fog_on) sdl.SDL_PushGPUFragmentUniformData(cmd, 2, &fog_apply, @sizeOf(FogApply));
                }
            }
            // The blob shadows: one draw after every opaque draw, the outlines and the opaque hooks (so water and terrain drawn by a hook get blobs on top),
            // before the blended draws, depth tested against all of them.
            if (phase_index == 2 and scene.blob_count != 0) blobs: {
                const p = (if (fog_on) pipe_set.blob else base_pipes.?.blob) orelse break :blobs;
                sdl.SDL_BindGPUGraphicsPipeline(pass, p);
                sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &cfog, @sizeOf(ClassicFogUniform));
                if (fog_on) sdl.SDL_PushGPUFragmentUniformData(cmd, 1, &fog_apply, @sizeOf(FogApply));
                const uniform: VertexUniform = .{ .view_proj = view_proj, .draw = .{ 0, 0, 0, 0 }, .cfog = vertex_cfog };
                sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(VertexUniform));
                if (fog_texture) |volume| {
                    const volume_binding: sdl.SDL_GPUTextureSamplerBinding = .{ .texture = volume, .sampler = s.fog_sampler };
                    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &volume_binding, 1);
                }
                sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = bufs.vertices.buffer }, 1);
                sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = quad_indices }, sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT);
                var done: u32 = 0;
                while (done < scene.blob_count) {
                    const n = @min(scene.blob_count - done, s.quad_cap);
                    sdl.SDL_DrawGPUIndexedPrimitives(pass, n * 6, 1, 0, @intCast(scene.blob_first + done * 4), 0);
                    done += n;
                    draws += 1;
                }
                active = null;
                slot0_billboard = true;
            }
            if (phase_index == 2 and split_pass and phase.len != 0) {
                // Debug split: the second pass loads what the first stored, so a tiler times the two groups apart (at the cost of that store and load).
                sdl.SDL_EndGPURenderPass(pass);
                _ = gpu_timing.label(cmd, .scene3d_blended);
                const resume_color: sdl.SDL_GPUColorTargetInfo = .{ .texture = target, .load_op = sdl.SDL_GPU_LOADOP_LOAD, .store_op = sdl.SDL_GPU_STOREOP_STORE };
                const resume_depth: sdl.SDL_GPUDepthStencilTargetInfo = .{
                    .texture = scene.depth,
                    .load_op = sdl.SDL_GPU_LOADOP_LOAD,
                    .store_op = if (scene.depth_kept) sdl.SDL_GPU_STOREOP_STORE else sdl.SDL_GPU_STOREOP_DONT_CARE,
                    .stencil_load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
                    .stencil_store_op = sdl.SDL_GPU_STOREOP_DONT_CARE,
                };
                pass = sdl.SDL_BeginGPURenderPass(cmd, &resume_color, 1, &resume_depth);
                if (pass == null) {
                    pass_open = false;
                    colour_counted.end();
                    return draws;
                }
                sdl.SDL_SetGPUViewport(pass, &.{ .x = @floatFromInt(box[0]), .y = @floatFromInt(box[1]), .w = @floatFromInt(box[2]), .h = @floatFromInt(box[3]), .min_depth = 0, .max_depth = 1 });
                sdl.SDL_SetGPUScissor(pass, &.{ .x = box[0], .y = box[1], .w = box[2], .h = box[3] });
                active = null;
                slot0_billboard = false;
                pushScene(cmd, lit, &lit_full, &scene_full);
                if (fog_on) sdl.SDL_PushGPUFragmentUniformData(cmd, 2, &fog_apply, @sizeOf(FogApply));
            }
            if (phase_index == 1 and scene.fx_begin != scene.fx_outline) {
                // The silhouettes: against the opaque scene without the instances that have one, so they never show through their own parts.
                draws += s.encodeFx(cmd, pass, &bufs, scene_full, fx_pipes, &scene, scene.fx_begin, scene.fx_outline, view_proj, fx_pixel, &slot0_billboard);
                active = null;
            }
            const phase_zone = if (phase_index != 2) profiler.zone("host.scene3d.opaque") else profiler.zone("host.scene3d.blended");
            defer phase_zone.end();
            for (phase) |*d| switch (d.kind) {
                .mesh => {
                    const rec = s.meshes.items[d.mesh].rec.?;
                    const prim = rec.prims[d.prim];
                    const ps = if (ao_pipes != null and d.variant < 4) ao_pipes.? else pipe_set;
                    var p = if (lit) ps.lit[@ctz(litMeshBit(d.variant))] orelse continue else ps.mesh[d.variant] orelse continue;
                    if (slim_set) |sl| if (sl[@ctz(litMeshBit(d.variant))]) |q| {
                        p = q;
                        s.stats.slim_draws += 1;
                    };
                    if (active != p) {
                        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
                        active = p;
                        if (slot0_billboard) {
                            pushScene(cmd, lit, &lit_full, &scene_full);
                            slot0_billboard = false;
                        }
                        sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &bufs.records.buffer, 1);
                        if (lit) sdl.SDL_BindGPUFragmentStorageBuffers(pass, 0, &bufs.lit.buffer, 1);
                    }
                    const uniform: VertexUniform = .{ .view_proj = view_proj, .draw = .{ d.first, scene.clip_bits, 0, 0 }, .cfog = vertex_cfog };
                    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(VertexUniform));
                    sdl.SDL_PushGPUFragmentUniformData(cmd, 1, &prim.material, @sizeOf(MaterialUniform));
                    s.bindMaterial(pass, &prim, solid, resolver, lit, fog_texture, if (d.variant < 4) ao_texture else null, occ_texture);
                    sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = prim.vertices }, 1);
                    sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = prim.indices }, if (prim.wide) sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT else sdl.SDL_GPU_INDEXELEMENTSIZE_16BIT);
                    sdl.SDL_DrawGPUIndexedPrimitives(pass, prim.index_count, d.count, 0, 0, 0);
                    draws += 1;
                },
                .skin => {
                    const rec = &s.meshes.items[d.mesh].rec.?;
                    const prim = &rec.prims[d.prim];
                    const ps = if (ao_pipes != null and d.variant < 4) ao_pipes.? else pipe_set;
                    var p = (if (lit) ps.lit[@ctz(litSkinBit(d.variant, prim.skin_wide))] else ps.skin[@as(usize, d.variant) * 2 + @intFromBool(prim.skin_wide)]) orelse continue;
                    if (slim_set) |sl| if (sl[@ctz(litSkinBit(d.variant, prim.skin_wide))]) |q| {
                        p = q;
                        s.stats.slim_draws += 1;
                    };
                    if (active != p) {
                        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
                        active = p;
                        if (slot0_billboard) {
                            pushScene(cmd, lit, &lit_full, &scene_full);
                            slot0_billboard = false;
                        }
                        if (lit) sdl.SDL_BindGPUFragmentStorageBuffers(pass, 0, &bufs.lit.buffer, 1);
                        const storage = [2]?*sdl.SDL_GPUBuffer{ bufs.records.buffer, bufs.palette.buffer };
                        sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &storage, 2);
                    }
                    const uniform: VertexUniform = .{ .view_proj = view_proj, .draw = .{ d.first, scene.clip_bits, 0, 0 }, .cfog = vertex_cfog };
                    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(VertexUniform));
                    sdl.SDL_PushGPUFragmentUniformData(cmd, 1, &prim.material, @sizeOf(MaterialUniform));
                    s.bindMaterial(pass, prim, solid, resolver, lit, fog_texture, if (d.variant < 4) ao_texture else null, occ_texture);
                    const streams = [2]sdl.SDL_GPUBufferBinding{ .{ .buffer = prim.vertices }, .{ .buffer = prim.skin_vertices } };
                    sdl.SDL_BindGPUVertexBuffers(pass, 0, &streams, 2);
                    sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = prim.indices }, if (prim.wide) sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT else sdl.SDL_GPU_INDEXELEMENTSIZE_16BIT);
                    sdl.SDL_DrawGPUIndexedPrimitives(pass, prim.index_count, d.count, 0, 0, 0);
                    draws += 1;
                },
                .vat => {
                    const rec = &s.meshes.items[d.mesh].rec.?;
                    const prim = &rec.prims[d.prim];
                    const vat = &s.vats.items[d.aux].rec.?;
                    const ps = if (ao_pipes != null and d.variant < 4) ao_pipes.? else pipe_set;
                    var p = (if (lit) ps.lit[@ctz(litVatBit(d.variant))] else ps.vat[d.variant]) orelse continue;
                    if (slim_set) |sl| if (sl[@ctz(litVatBit(d.variant))]) |q| {
                        p = q;
                        s.stats.slim_draws += 1;
                    };
                    if (active != p) {
                        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
                        active = p;
                        if (slot0_billboard) {
                            pushScene(cmd, lit, &lit_full, &scene_full);
                            slot0_billboard = false;
                        }
                        if (lit) sdl.SDL_BindGPUFragmentStorageBuffers(pass, 0, &bufs.lit.buffer, 1);
                    }
                    // The atlas differs per VAT: bound with the records for every draw (the pipeline is shared).
                    const storage = [2]?*sdl.SDL_GPUBuffer{ bufs.records.buffer, vat.atlas };
                    sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &storage, 2);
                    const uniform: VatUniform = .{
                        .view_proj = view_proj,
                        .draw = .{ d.first, scene.clip_bits, vat.vertex_count, vat.bases[prim.gk_index] },
                        .bound_min = .{ vat.bound_min[0], vat.bound_min[1], vat.bound_min[2], @floatFromInt(@intFromBool(prim.material.flags[0] & flat_flag != 0)) },
                        .bound_size = vat.bound_size,
                        .cfog = vertex_cfog,
                    };
                    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(VatUniform));
                    sdl.SDL_PushGPUFragmentUniformData(cmd, 1, &prim.material, @sizeOf(MaterialUniform));
                    s.bindMaterial(pass, prim, solid, resolver, lit, fog_texture, if (d.variant < 4) ao_texture else null, occ_texture);
                    sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = prim.vertices }, 1);
                    sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = prim.indices }, if (prim.wide) sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT else sdl.SDL_GPU_INDEXELEMENTSIZE_16BIT);
                    sdl.SDL_DrawGPUIndexedPrimitives(pass, prim.index_count, d.count, 0, 0, 0);
                    draws += 1;
                },
                .billboard => {
                    const p = (if (fog_on) pipe_set.billboard[d.variant] else base_pipes.?.billboard[d.variant]) orelse continue;
                    if (active != p) {
                        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
                        active = p;
                        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &cfog, @sizeOf(ClassicFogUniform));
                        if (fog_on) sdl.SDL_PushGPUFragmentUniformData(cmd, 1, &fog_apply, @sizeOf(FogApply));
                        slot0_billboard = true;
                    }
                    const uniform: VertexUniform = .{ .view_proj = view_proj, .draw = .{ 0, 0, 0, 0 }, .cfog = vertex_cfog };
                    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(VertexUniform));
                    const filter: sdl.SDL_GPUFilter = if (d.filter == .linear) sdl.SDL_GPU_FILTER_LINEAR else sdl.SDL_GPU_FILTER_NEAREST;
                    const smp = s.billboardSampler(filter);
                    const sprite_binding: sdl.SDL_GPUTextureSamplerBinding = .{ .texture = resolver.resolve(resolver.ctx, d.texture.?), .sampler = smp };
                    if (fog_texture) |volume| {
                        const bindings = [2]sdl.SDL_GPUTextureSamplerBinding{ sprite_binding, .{ .texture = volume, .sampler = s.fog_sampler } };
                        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, 2);
                    } else sdl.SDL_BindGPUFragmentSamplers(pass, 0, &sprite_binding, 1);
                    sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = bufs.vertices.buffer }, 1);
                    sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = quad_indices }, sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT);
                    sdl.SDL_DrawGPUIndexedPrimitives(pass, d.count * 6, 1, 0, @intCast(d.first), 0);
                    draws += 1;
                },
            };
            if (phase_index == 1 and scene.fx_end != scene.fx_outline) {
                // The outlines come after every opaque draw, so they test the depth of the scene and the characters.
                draws += s.encodeFx(cmd, pass, &bufs, scene_full, fx_pipes, &scene, scene.fx_outline, scene.fx_end, view_proj, fx_pixel, &slot0_billboard);
                active = null;
            }
        }
        colour_counted.end();
        // The late in-pass hooks draw over the blended draws. The post-scene hooks can read the stored depth.
        if (effect_params) |*params| {
            {
                const zone = profiler.zone("host.scene3d.hooks.in_pass");
                defer zone.end();
                if (pass) |rp| for (effects) |e| if (e.vtable.draw_in_pass) |f| f(e.owner, @alignCast(s.effect_bytes.items[e.at..][0..e.len]), params, rp);
            }
            sdl.SDL_EndGPURenderPass(pass);
            pass_open = false;
            // The depth is stored and sampleable only when an effect asked for it (`Needs.depth`); one that did cannot draw without it.
            if (scene.effects_depth) params.depth = scene.depth orelse return draws;
            const fx_timing = gpu_timing.scope(cmd, .scene_fx);
            defer fx_timing.end();
            const zone = profiler.zone("host.scene3d.hooks.post_scene");
            defer zone.end();
            for (effects) |e| e.vtable.draw(e.owner, @alignCast(s.effect_bytes.items[e.at..][0..e.len]), params);
        }
        return draws;
    }

    /// The scene's silhouette and outline draws (docs/3d.md "Outline and see-through silhouette"), into the colour pass. Returns the draw calls made.
    fn encodeFx(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, pass: ?*sdl.SDL_GPURenderPass, bufs: *const SlotBuffers, scene_full: SceneFull, pipes: *const [fx_count]?*sdl.SDL_GPUGraphicsPipeline, scene: *const SceneDraw, from: u32, to: u32, view_proj: [16]f32, pixel: [4]f32, slot0_billboard: *bool) usize {
        const zone = profiler.zone("host.scene3d.fx");
        defer zone.end();
        var made: usize = 0;
        var active: ?*sdl.SDL_GPUGraphicsPipeline = null;
        // The fragment stage reads the unlit scene block (the encoding and the classic fog). A lit scene's draws push theirs again when they bind.
        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &scene_full, @sizeOf(SceneFull));
        slot0_billboard.* = true;
        for (s.fx_draws.items[from..to]) |*d| {
            const rec = &s.meshes.items[d.mesh].rec.?;
            const prim = &rec.prims[d.prim];
            const p = pipes[fxIndex(d.geo, d.outline, prim.variant & 1 == 1, prim.skin_wide)] orelse continue;
            if (active != p) {
                sdl.SDL_BindGPUGraphicsPipeline(pass, p);
                active = p;
                switch (d.geo) {
                    .mesh => sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &bufs.records.buffer, 1),
                    .skin => {
                        const storage = [2]?*sdl.SDL_GPUBuffer{ bufs.records.buffer, bufs.palette.buffer };
                        sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &storage, 2);
                    },
                    .vat => {},
                }
            }
            switch (d.geo) {
                .mesh, .skin => {
                    const uniform: FxUniform = .{ .view_proj = view_proj, .draw = .{ d.first, scene.clip_bits, 0, 0 }, .pixel = pixel };
                    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(FxUniform));
                    if (d.geo == .skin) {
                        const streams = [2]sdl.SDL_GPUBufferBinding{ .{ .buffer = prim.vertices }, .{ .buffer = prim.skin_vertices } };
                        sdl.SDL_BindGPUVertexBuffers(pass, 0, &streams, 2);
                    } else sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = prim.vertices }, 1);
                },
                .vat => {
                    // The atlas differs per VAT: bound with the records for every draw (the pipeline is shared).
                    const vat = &s.vats.items[d.aux].rec.?;
                    const storage = [2]?*sdl.SDL_GPUBuffer{ bufs.records.buffer, vat.atlas };
                    sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &storage, 2);
                    const uniform: FxVatUniform = .{
                        .view_proj = view_proj,
                        .draw = .{ d.first, scene.clip_bits, vat.vertex_count, vat.bases[prim.gk_index] },
                        .bound_min = .{ vat.bound_min[0], vat.bound_min[1], vat.bound_min[2], @floatFromInt(@intFromBool(prim.material.flags[0] & flat_flag != 0)) },
                        .bound_size = vat.bound_size,
                        .pixel = pixel,
                    };
                    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(FxVatUniform));
                    sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = prim.vertices }, 1);
                },
            }
            sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = prim.indices }, if (prim.wide) sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT else sdl.SDL_GPU_INDEXELEMENTSIZE_16BIT);
            sdl.SDL_DrawGPUIndexedPrimitives(pass, prim.index_count, d.count, 0, 0, 0);
            made += 1;
        }
        return made;
    }

    /// The pass parameters (`hooks.PassParams`) of a scene's effects, without the scene's depth (it is set once the main pass has ended).
    fn passParams(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, slot: usize, scene: *const SceneDraw, occ: ?OccDraw, target: *sdl.SDL_GPUTexture, format: sdl.SDL_GPUTextureFormat, pw: u32, ph: u32, box: [4]i32, viewport: [4]f32, view_proj: [16]f32, lit: bool, cfog: ClassicFogUniform, fog: ?hooks.FogPass, solid: *sdl.SDL_GPUTexture, resolver: Resolver) hooks.PassParams {
        var params: hooks.PassParams = .{
            .cmd = cmd,
            .frame_slot = slot,
            .frame = s.frame,
            .target = target,
            .format = format,
            .format_slot = pipeIndex(format),
            .size = .{ pw, ph },
            .box = box,
            .viewport = viewport,
            .view_proj = view_proj,
            .depth = null,
            .occlusion = s.occlusionPass(occ, solid),
            .encoding = cfog.mode[2],
            .cfog = cfog,
            .lit = null,
            .fog = fog,
            .effect_storage = if (s.staged.effect_storage != 0) s.bufs[slot].effect_storage.buffer else null,
            .solid = solid,
            .nearest = s.billboardSampler(sdl.SDL_GPU_FILTER_NEAREST),
            .resolver = resolver,
        };
        if (lit) if (s.atlas) |atlas| if (s.atlas_sampler) |atlas_sampler| if (s.bufs[slot].lit.buffer) |lights| {
            const e = scene.lit_extra;
            params.lit = .{
                .info = e.lit_info,
                .grid = e.grid,
                .depth_map = e.depth_map,
                .sun_shadow = e.sun_shadow,
                .splits = e.splits,
                .shadow_bias = .{ e.shadow_bias[0], e.shadow_bias[1], 1 / @as(f32, @floatFromInt(s.atlas_size[0])), 1 / @as(f32, @floatFromInt(s.atlas_size[1])) },
                .atlas = atlas,
                .atlas_sampler = atlas_sampler,
                .lights = lights,
            };
        };
        return params;
    }

    /// The material's five textures, for a lit scene the shadow atlas with its comparison sampler as the sixth, for a fogged
    /// one the fog volume after those, for one with occlusion the occlusion texture, and for a lit scene the occlusion map last.
    fn bindMaterial(s: *State, pass: ?*sdl.SDL_GPURenderPass, prim: *const PrimRec, solid: *sdl.SDL_GPUTexture, resolver: Resolver, lit: bool, fog: ?*sdl.SDL_GPUTexture, ao: ?*sdl.SDL_GPUTexture, occ: ?*sdl.SDL_GPUTexture) void {
        var bindings: [9]sdl.SDL_GPUTextureSamplerBinding = undefined;
        for (bindings[0..5], prim.textures, prim.samplers) |*b, t, smp| b.* = .{
            .texture = if (t) |tex| resolver.resolve(resolver.ctx, tex.handle) else solid,
            .sampler = smp,
        };
        var count: u32 = 5;
        if (lit) {
            bindings[count] = .{ .texture = s.atlas, .sampler = s.atlas_sampler };
            count += 1;
        }
        if (fog) |volume| {
            bindings[count] = .{ .texture = volume, .sampler = s.fog_sampler };
            count += 1;
        }
        if (ao) |texture| {
            bindings[count] = .{ .texture = texture, .sampler = s.billboardSampler(sdl.SDL_GPU_FILTER_LINEAR) };
            count += 1;
        }
        // Every lit variant ends with the occlusion map (the dummy texture when the scene has none: its fields are zero).
        if (lit) {
            bindings[count] = .{ .texture = occ orelse solid, .sampler = s.billboardSampler(sdl.SDL_GPU_FILTER_NEAREST) };
            count += 1;
        }
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, count);
    }

    /// One depth-only pass over the shadow atlas: clears it, then draws each shadow map's casters into its tile.
    fn encodeShadow(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, slot: usize, scene: *const SceneDraw, solid: *sdl.SDL_GPUTexture, resolver: Resolver) void {
        const timing = gpu_timing.scope(cmd, .shadow);
        defer timing.end();
        const depth_info: sdl.SDL_GPUDepthStencilTargetInfo = .{
            .texture = s.atlas,
            .clear_depth = 0,
            .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
            .stencil_load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .stencil_store_op = sdl.SDL_GPU_STOREOP_DONT_CARE,
        };
        const pass = sdl.SDL_BeginGPURenderPass(cmd, null, 0, &depth_info);
        defer sdl.SDL_EndGPURenderPass(pass);
        const bufs = s.bufs[slot];
        var active: ?*sdl.SDL_GPUGraphicsPipeline = null;
        for (s.shadow_views.items[scene.shadow_begin..scene.shadow_end]) |*v| {
            const r = v.rect;
            sdl.SDL_SetGPUViewport(pass, &.{ .x = @floatFromInt(r[0]), .y = @floatFromInt(r[1]), .w = @floatFromInt(r[2]), .h = @floatFromInt(r[3]), .min_depth = 0, .max_depth = 1 });
            sdl.SDL_SetGPUScissor(pass, &.{ .x = @intCast(r[0]), .y = @intCast(r[1]), .w = @intCast(r[2]), .h = @intCast(r[3]) });
            for (s.shadow_draws.items[v.draws_begin..v.draws_end]) |*d| s.depthOnly(cmd, pass, &bufs, d, &v.matrix, scene.clip_bits, solid, resolver, &active, false);
        }
    }

    /// One depth-only draw with `matrix` as the view-projection, the alpha-tested ones sampling the base colour's alpha: a shadow
    /// caster's (never culled) or, with `ao`, the occlusion prepass's (culled like the colour pass's variant).
    fn depthOnly(s: *State, cmd: *sdl.SDL_GPUCommandBuffer, pass: ?*sdl.SDL_GPURenderPass, bufs: *const SlotBuffers, d: *const Draw, matrix: *const [16]f32, clip_bits: u32, solid: *sdl.SDL_GPUTexture, resolver: Resolver, active: *?*sdl.SDL_GPUGraphicsPipeline, ao: bool) void {
        const rec = &s.meshes.items[d.mesh].rec.?;
        const prim = &rec.prims[d.prim];
        const mask = d.variant >> 1 == 1;
        const kind: u32 = switch (d.kind) {
            .mesh => 0,
            .skin => if (prim.skin_wide) 2 else 1,
            .vat => 3,
            .billboard => unreachable,
        };
        const p = (if (ao) s.ao_depth_pipes[@ctz(aoDepthBit(kind, mask, d.variant & 1 == 1))] else s.shadow_pipes[@ctz(shadowBit(kind, mask))]) orelse return;
        if (active.* != p) {
            sdl.SDL_BindGPUGraphicsPipeline(pass, p);
            active.* = p;
        }
        switch (d.kind) {
            .mesh => sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &bufs.records.buffer, 1),
            .skin => {
                const storage = [2]?*sdl.SDL_GPUBuffer{ bufs.records.buffer, bufs.palette.buffer };
                sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &storage, 2);
            },
            .vat => {
                const storage = [2]?*sdl.SDL_GPUBuffer{ bufs.records.buffer, s.vats.items[d.aux].rec.?.atlas };
                sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &storage, 2);
            },
            .billboard => unreachable,
        }
        if (d.kind == .vat) {
            const vat = &s.vats.items[d.aux].rec.?;
            const uniform: VatUniform = .{ .view_proj = matrix.*, .draw = .{ d.first, clip_bits, vat.vertex_count, vat.bases[prim.gk_index] }, .bound_min = .{ vat.bound_min[0], vat.bound_min[1], vat.bound_min[2], 1 }, .bound_size = vat.bound_size };
            sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(VatUniform));
        } else {
            const uniform: VertexUniform = .{ .view_proj = matrix.*, .draw = .{ d.first, clip_bits, 0, 0 } };
            sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(VertexUniform));
        }
        if (mask) {
            sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &prim.material, @sizeOf(MaterialUniform));
            const texture = if (prim.textures[0]) |tex| resolver.resolve(resolver.ctx, tex.handle) else solid;
            sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = texture, .sampler = prim.samplers[0] }, 1);
        }
        if (d.kind == .skin) {
            const streams = [2]sdl.SDL_GPUBufferBinding{ .{ .buffer = prim.vertices }, .{ .buffer = prim.skin_vertices } };
            sdl.SDL_BindGPUVertexBuffers(pass, 0, &streams, 2);
        } else sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = prim.vertices }, 1);
        if (!ao) {
            const casters: sdl.SDL_GPUBufferBinding = .{ .buffer = bufs.caster_indices.buffer, .offset = d.first * @sizeOf(u32) };
            sdl.SDL_BindGPUVertexBuffers(pass, if (d.kind == .skin) 2 else 1, &casters, 1);
        }
        const index_buffer = if (d.caster) prim.caster_indices else prim.indices;
        sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = index_buffer }, if (prim.wide) sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT else sdl.SDL_GPU_INDEXELEMENTSIZE_16BIT);
        sdl.SDL_DrawGPUIndexedPrimitives(pass, if (d.caster) prim.caster_index_count else prim.index_count, d.count, 0, 0, 0);
    }

    /// `m` (column-major view-projection) followed by the clip-space map that takes the full viewport `vp` (x, y, w, h)
    /// onto its clipped rectangle `box`: ndc' = ndc * (w/cw, h/ch) + ((2(x-cx) + w - cw)/cw, -(2(y-cy) + h - ch)/ch), with
    /// y up in clip space. The identity when nothing is clipped.
    fn cropped(m: [16]f32, vp: [4]f32, box: [4]i32) [16]f32 {
        const cx: f32 = @floatFromInt(box[0]);
        const cy: f32 = @floatFromInt(box[1]);
        const cw: f32 = @floatFromInt(box[2]);
        const ch: f32 = @floatFromInt(box[3]);
        const sx = vp[2] / cw;
        const sy = vp[3] / ch;
        const ox = (2 * (vp[0] - cx) + vp[2] - cw) / cw;
        const oy = -(2 * (vp[1] - cy) + vp[3] - ch) / ch;
        var out = m;
        for (0..4) |col| {
            out[col * 4] = sx * m[col * 4] + ox * m[col * 4 + 3];
            out[col * 4 + 1] = sy * m[col * 4 + 1] + oy * m[col * 4 + 3];
        }
        return out;
    }

    /// The viewport `vp` (x, y, w, h in physical pixels) clamped to a `pw` x `ph` target, as a scissor rectangle; null when
    /// it is not finite or covers none of the target.
    fn scissorOf(vp: [4]f32, pw: u32, ph: u32) ?[4]i32 {
        if (!validViewport(vp[0], vp[1], vp[2], vp[3])) return null;
        const x0 = @max(vp[0], 0);
        const y0 = @max(vp[1], 0);
        const x1 = @min(vp[0] + vp[2], @as(f32, @floatFromInt(pw)));
        const y1 = @min(vp[1] + vp[3], @as(f32, @floatFromInt(ph)));
        if (!(x1 > x0 and y1 > y0)) return null;
        const left: i32 = @intFromFloat(@floor(x0));
        const top: i32 = @intFromFloat(@floor(y0));
        const right: i32 = @intFromFloat(@ceil(x1));
        const bottom: i32 = @intFromFloat(@ceil(y1));
        return .{ left, top, right - left, bottom - top };
    }

    fn billboardSampler(s: *State, filter: sdl.SDL_GPUFilter) *sdl.SDL_GPUSampler {
        const wrap = gk_mesh.format.Wrap.clamp;
        const f: gk_mesh.format.Filter = if (filter == sdl.SDL_GPU_FILTER_NEAREST) .nearest else .linear;
        return s.samplers[samplerKey(wrap, wrap, f, false)].?;
    }

    pub fn drawCount(s: *const State, scene_index: u32) usize {
        const scene = s.scenes.items[scene_index];
        return scene.draws_end - scene.draws_begin;
    }
};

test "sortItems gives the order of pdq by lessItem" {
    const a = std.testing.allocator;
    var rng = gk_rng.Rng.init(0x5EED_50A7);
    for (0..600) |round| {
        const n = rng.below(3001);
        const x = try a.alloc(SortItem, n);
        defer a.free(x);
        const y = try a.alloc(SortItem, n);
        defer a.free(y);
        const tmp = try a.alloc(SortItem, n + rng.below(5));
        defer a.free(tmp);
        const distinct: u64 = rng.below(64) + 1;
        for (x) |*it| {
            var key: u64 = switch (round % 6) {
                0 => rng.next(),
                // All equal: every byte pass is skipped, only the (a, b) order is left.
                1 => 0x1234_5678_9abc_def0,
                // Few distinct keys in non-adjacent bytes, with ties.
                2 => (rng.next() % distinct) << 40 | (rng.next() % distinct) << 8,
                3 => (rng.next() % distinct) * 0x0100_0000_0001_0000,
                // Zero upper bytes, like the blended items' keys.
                4 => ~@as(u64, @as(u32, @truncate(rng.next()))) & 0xFFFF_FFFF,
                else => rng.next() % 4,
            };
            if (round % 6 == 0 and rng.below(2) == 0) key &= 0xFF00_00FF_0000_FF00;
            // Small ranges, so whole (key, a, b) triples repeat.
            it.* = .{ .key = key, .a = rng.below(50), .b = rng.below(4) };
        }
        @memcpy(y, x);
        sortItems(x, tmp);
        std.sort.pdq(SortItem, y, {}, lessItem);
        for (x, y) |p, q| try std.testing.expect(p.key == q.key and p.a == q.a and p.b == q.b);
    }
}

test "pooled static caster records retain each node transform across shadow views" {
    const testing = std.testing;
    const a = testing.allocator;
    var drawer = try host.gpu.HeadlessDrawer.initWith(a, .{ .max_quads = 16 }, .{ .wading_clip = true });
    defer drawer.deinit();
    const positions = [3][3]f32{ .{ -0.5, -0.5, 0 }, .{ 0.5, -0.5, 0 }, .{ 0, 0.5, 0 } };
    const stride = gk_mesh.format.vertex_stride;
    var vertices: [positions.len * stride]u8 = @splat(0);
    for (positions, 0..) |position, i| {
        for (position, 0..) |coord, axis| std.mem.writeInt(u32, vertices[i * stride + axis * 4 ..][0..4], @bitCast(coord), .little);
    }
    const nodes = [_]gk_mesh.write.NodeIn{
        .{ .mesh = 0, .translation = .{ -1, 0, 0 } },
        .{ .mesh = 0, .translation = .{ 0, 0.5, 0 } },
        .{ .mesh = 0, .translation = .{ 1, 0, 0.5 } },
    };
    const bytes = try gk_mesh.write.build(a, .{
        .nodes = &nodes,
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .vertices = &vertices, .indices = .{ .u16 = &.{ 0, 1, 2 } } }},
    });
    defer a.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    const inst: Instance = .{ .mesh = mesh, .world = Mat4.translation(Vec3.unit_y), .wade = true };
    var camera = Camera.perspective(0.9, 1, 0.1, 30, .metal);
    camera.lookAt(Vec3.init(0, 8, 10), Vec3.zero, Vec3.unit_y);
    const lights = [_]Light{
        .{ .kind = .spot, .position = .{ -0.5, 5, 0 }, .range = 10, .shadow = true },
        .{ .kind = .spot, .position = .{ 0.5, 5, 0 }, .range = 10, .shadow = true },
    };
    _ = try drawer.prepare(256, 256, .{ .layers = &.{.{ .scene3d = .{
        .camera = camera,
        .instances = &.{inst},
        .lighting = .{ .sun = null },
        .lights = &lights,
        .shadows = .{ .spots = lights.len, .points = 0, .light_resolution = 64 },
        .clip_height = 0.75,
    } }} });

    const state = &drawer.inner.scene;
    const prims = state.meshRec(mesh).?.prims;
    try testing.expectEqual(nodes.len, prims.len);
    try testing.expectEqual(lights.len, state.shadow_views.items.len);
    for (state.shadow_views.items) |view| {
        const draws = state.shadow_draws.items[view.draws_begin..view.draws_end];
        try testing.expectEqual(prims.len, draws.len);
        for (draws, prims, 0..) |d, *prim, i| {
            try testing.expectEqual(i, d.prim);
            try testing.expectEqual(@as(u32, 1), d.count);
            const record = &state.records.items[state.caster_indices.items[d.first]];
            const expected = State.recordOf(&inst, prim, true);
            try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(record));
        }
    }
    try testing.expectEqual(prims.len * @sizeOf(Record), state.stats.shadow_record_bytes);
}

test "material flags name the maps that resolved, not the ones referenced (GKIT-90)" {
    const testing = std.testing;
    const a = testing.allocator;
    var drawer = try host.gpu.HeadlessDrawer.initWith(a, .{ .max_quads = 16 }, .{});
    defer drawer.deinit();
    const stride = gk_mesh.format.vertex_stride;
    const vertices: [3 * stride]u8 = @splat(0);
    const prim: gk_mesh.write.PrimitiveIn = .{ .vertices = &vertices, .indices = .{ .u16 = &.{ 0, 1, 2 } } };
    var textures: [gk_mesh.format.slot_count]gk_mesh.write.TextureIn = @splat(.{});
    textures[@intFromEnum(gk_mesh.format.Slot.base_color)] = .{ .image = 0, .srgb = true };
    textures[@intFromEnum(gk_mesh.format.Slot.metallic_roughness)] = .{ .image = 0 };
    textures[@intFromEnum(gk_mesh.format.Slot.occlusion)] = .{ .image = 2 };
    textures[@intFromEnum(gk_mesh.format.Slot.emissive)] = .{ .image = 1, .srgb = true };
    const bytes = try gk_mesh.write.build(a, .{
        .nodes = &.{.{ .mesh = 0 }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 2 }},
        .primitives = &.{ .{ .material = 0, .vertices = prim.vertices, .indices = prim.indices }, prim },
        .materials = &.{.{ .textures = textures }},
        .images = &.{ .{ .uri = "mr.png" }, .{ .uri = "glow.png" }, .{ .uri = "ao.png" } },
    });
    defer a.free(bytes);
    const Resolve = struct {
        fn run(ctx: ?*anyopaque, uri: []const u8) ?Texture {
            const ao_resolves: *const bool = @ptrCast(@alignCast(ctx.?));
            if (!ao_resolves.* and std.mem.eql(u8, uri, "ao.png")) return null;
            return .{ .handle = @ptrFromInt(8), .width = 1, .height = 1 };
        }
    };
    // Base colour sRGB (2), emissive sRGB (4), metal-roughness map (8), emissive map (32); no normal map. The occlusion map (16) is
    // referenced in both loads and set only when its texture resolved.
    var ao_resolves = false;
    const missing = try drawer.loadMesh(bytes, .{ .ctx = &ao_resolves, .resolve = Resolve.run });
    const missing_prims = drawer.inner.scene.meshRec(missing).?.prims;
    try testing.expectEqual(@as(u32, 2 | 4 | 8 | 32), missing_prims[0].material.flags[0]);
    // A primitive without a material has no maps and no flags: pbr.frag takes the white stand-in's values.
    try testing.expectEqual(@as(u32, 0), missing_prims[1].material.flags[0]);
    ao_resolves = true;
    const found = try drawer.loadMesh(bytes, .{ .ctx = &ao_resolves, .resolve = Resolve.run });
    try testing.expectEqual(@as(u32, 2 | 4 | 8 | 16 | 32), drawer.inner.scene.meshRec(found).?.prims[0].material.flags[0]);
}

test "the record's emissive stays inside the half float range (GKIT-89)" {
    const inst: Instance = .{ .mesh = @fromBackingInt(1), .emissive = .{ 1e6, -1e6, 3 } };
    const record = State.recordFrom(&inst, Mat4.identity, false);
    try std.testing.expectEqual(@as(f32, half_max), record.v[18]);
    try std.testing.expectEqual(@as(f32, -half_max), record.v[19]);
    try std.testing.expectEqual(@as(f32, 3), record.v[20]);
}

test "local light reach rejects only casters that every shadow map of the light rejects (GKIT-51)" {
    const testing = std.testing;
    var rng = gk_rng.Rng.init(0x6B17_0051);
    const unit = struct {
        fn f(r: *gk_rng.Rng) f32 {
            return @as(f32, @floatFromInt(r.next() >> 40)) * (1.0 / 16777216.0);
        }
    }.f;
    const positions = [_]Vec3{ Vec3.zero, Vec3.init(3.25, 1.5, -7.75), Vec3.init(-1800.5, 40.25, 2600.125) };
    // 0.03 is inside the near plane: the maps' far plane is then twice the near distance (`lights3d.shadowFar`).
    const ranges = [_]f32{ 0.03, 0.5, 6, 40 };
    const resolutions = [_]u32{ 64, 512, 2048 };
    const outers = [_]f32{ 0.02, 0.45, 1.0, lights3d.max_spot_angle };
    const dirs = [_]Vec3{ Vec3.init(0, -1, 0), Vec3.init(0.3, -0.9, 0.2), Vec3.unit_x, Vec3.init(0, 0.995, 0.1), Vec3.init(-0.6, 0.1, 0.8) };
    var rejected: u32 = 0;
    var tested: u32 = 0;
    // Bounds within a part in a thousand of a map's extreme corner that some map takes: the reach must keep each of them.
    var borderline_taken: u32 = 0;
    // Bounds just past the reach (one and a half to three times its margins): every map must reject each of them.
    var outside: u32 = 0;
    for (positions) |pos| for (ranges) |range| for (resolutions) |res| {
        const far = lights3d.shadowFar(range);
        var mats: [6]Mat4 = undefined;
        _ = lights3d.cubeShadow(pos, range, res, &mats);
        var cube: [6]g3.Frustum = undefined;
        for (&cube, mats) |*f, m| f.* = g3.Frustum.fromViewProjection(m);
        const ct = lights3d.cubeTanHalf(res);
        const cube_reach = LightReach.init(pos, Vec3.zero, range, ct, false);
        var spots: [outers.len * dirs.len]struct { f: g3.Frustum, reach: LightReach, u: Vec3, v: Vec3, t: f32 } = undefined;
        for (outers, 0..) |outer, oi| for (dirs, 0..) |dir_raw, di| {
            const dir = dir_raw.normalize(Vec3.unit_y);
            const sh = lights3d.spotShadow(pos, dir, outer, range, res);
            const t = lights3d.spotTanHalf(outer, res);
            // The map's side and up axes: the first two rows of its view.
            const view = lights3d.shadowView(pos, dir);
            const u = Vec3.init(view.m[0], view.m[4], view.m[8]);
            const v = Vec3.init(view.m[1], view.m[5], view.m[9]);
            spots[oi * dirs.len + di] = .{ .f = g3.Frustum.fromViewProjection(sh.matrix), .reach = LightReach.init(pos, dir, range, t, true), .u = u, .v = v, .t = t };
        };
        for (0..400) |_| {
            const r = switch (rng.next() % 4) {
                0 => 0,
                1 => range * 1e-3,
                2 => range * 0.5 * unit(&rng),
                else => range * 2 * unit(&rng),
            };
            const jitter = struct {
                fn f(g: *gk_rng.Rng) f32 {
                    // Mostly inside: a part in a thousand in, a part in four thousand out.
                    return 1 + (0.25 - unit(g) * 1.25) * 1e-3;
                }
            }.f;
            const sign = struct {
                fn f(g: *gk_rng.Rng) f32 {
                    return if (g.next() & 1 == 0) 1 else -1;
                }
            }.f;
            const border = rng.next() % 2 == 0;
            // The point light: anywhere in a cube twice the reach, or at a face's far corner.
            const side = ct * (far + r) + r * @sqrt(1 + ct * ct);
            var d: [3]f32 = .{ (unit(&rng) - 0.5) * 4 * side, (unit(&rng) - 0.5) * 4 * side, (unit(&rng) - 0.5) * 4 * side };
            if (border) {
                const axis: usize = @intCast(rng.next() % 3);
                const along = (far + r) * jitter(&rng);
                d[axis] = sign(&rng) * along;
                d[(axis + 1) % 3] = sign(&rng) * (ct * along + r * @sqrt(1 + ct * ct)) * jitter(&rng);
                d[(axis + 2) % 3] = sign(&rng) * (ct * along + r * @sqrt(1 + ct * ct)) * jitter(&rng);
            }
            const c = pos.add(Vec3.init(d[0], d[1], d[2]));
            const half = Vec3.init(r, r, r);
            const b: CasterBound = .{ .box = .{ .min = c.sub(half), .max = c.add(half) }, .center = c, .radius = r, .ok = true, .skin_mode = false, .statics = true, .cast = .all };
            var taken = false;
            for (cube) |f| taken = taken or State.casterTestAs(false, .{ .frustum = f }, &b) != null;
            tested += 1;
            if (!cube_reach.accepts(&b)) {
                try testing.expect(!taken);
                rejected += 1;
            } else if (border and taken) borderline_taken += 1;

            // Past the reach: one axis beyond the cube's side (with its margins), the others at a face's far corner.
            const past = struct {
                fn f(g: *gk_rng.Rng, exact: f32, reach: *const LightReach) f32 {
                    const over = (exact * LightReach.rel + reach.margin) * (1.5 + 1.5 * unit(g));
                    return exact + over;
                }
            }.f;
            {
                const axis: usize = @intCast(rng.next() % 3);
                var o: [3]f32 = undefined;
                const along = (far + r) * jitter(&rng);
                o[axis] = sign(&rng) * along;
                o[(axis + 1) % 3] = sign(&rng) * (ct * along + r * @sqrt(1 + ct * ct)) * jitter(&rng);
                o[(axis + 2) % 3] = sign(&rng) * (ct * along + r * @sqrt(1 + ct * ct)) * jitter(&rng);
                const out_axis: usize = @intCast(rng.next() % 3);
                o[out_axis] = sign(&rng) * past(&rng, side, &cube_reach);
                const oc = pos.add(Vec3.init(o[0], o[1], o[2]));
                const ob: CasterBound = .{ .box = .{ .min = oc.sub(half), .max = oc.add(half) }, .center = oc, .radius = r, .ok = true, .skin_mode = false, .statics = true, .cast = .all };
                try testing.expect(!cube_reach.accepts(&ob));
                for (cube) |f| try testing.expect(State.casterTestAs(false, .{ .frustum = f }, &ob) == null);
                outside += 1;
            }

            // A spot: anywhere in a ball twice its range, or at its map's far corner.
            const spot = &spots[@intCast(rng.next() % spots.len)];
            var p = Vec3.init(d[0], d[1], d[2]).scale((far + r) / side);
            if (border) {
                const along = (far + r) * jitter(&rng);
                const lat = spot.t * along + r * @sqrt(1 + spot.t * spot.t);
                p = spot.reach.dir.scale(along).add(spot.u.scale(sign(&rng) * lat * jitter(&rng))).add(spot.v.scale(sign(&rng) * lat * jitter(&rng)));
            }
            const sc = pos.add(p);
            const sb: CasterBound = .{ .box = .{ .min = sc.sub(half), .max = sc.add(half) }, .center = sc, .radius = r, .ok = true, .skin_mode = false, .statics = true, .cast = .all };
            const spot_taken = State.casterTestAs(false, .{ .frustum = spot.f }, &sb) != null;
            tested += 1;
            if (!spot.reach.accepts(&sb)) {
                try testing.expect(!spot_taken);
                rejected += 1;
            } else if (border and spot_taken) borderline_taken += 1;

            // Past the spot's reach: beyond the far plane at a lateral corner, or at a corner beyond the square cone.
            {
                const sec = @sqrt(1 + spot.t * spot.t);
                var along = (far + r) * jitter(&rng);
                var lat = spot.t * along + r * sec;
                if (rng.next() % 2 == 0) {
                    along = past(&rng, far + r, &spot.reach);
                    lat = spot.t * (far + r) + r * sec;
                } else {
                    // The reach's lateral bound at `along`, with its margins, then past it.
                    const k = spot.t * along + r * sec + LightReach.rel * (spot.t * along + r * sec) + spot.reach.margin;
                    lat = past(&rng, k, &spot.reach);
                }
                const op = spot.reach.dir.scale(along).add(spot.u.scale(sign(&rng) * lat)).add(spot.v.scale(sign(&rng) * lat));
                const oc = pos.add(op);
                const ob: CasterBound = .{ .box = .{ .min = oc.sub(half), .max = oc.add(half) }, .center = oc, .radius = r, .ok = true, .skin_mode = false, .statics = true, .cast = .all };
                try testing.expect(!spot.reach.accepts(&ob));
                try testing.expect(State.casterTestAs(false, .{ .frustum = spot.f }, &ob) == null);
                outside += 1;
            }
        }
    };
    try testing.expect(outside > 0);
    // The reach does reject, and the borderline bounds the maps take are many: the test is not vacuous.
    try testing.expect(rejected > tested / 4);
    if (rejected <= tested / 4 or borderline_taken <= tested / 20) std.debug.print("reach test: {d} tested, {d} rejected, {d} borderline taken\n", .{ tested, rejected, borderline_taken });
    try testing.expect(borderline_taken > tested / 20);
    // NaN and negative radii are always accepted (each map takes a NaN).
    const reach = LightReach.init(Vec3.zero, Vec3.zero, 4, 1.01, false);
    const nan = std.math.nan(f32);
    const away = Vec3.init(100, 0, 0);
    try testing.expect(reach.accepts(&.{ .box = .{ .min = away, .max = away }, .center = away, .radius = nan, .ok = true, .skin_mode = false, .statics = true, .cast = .all }));
    try testing.expect(reach.accepts(&.{ .box = .{ .min = away, .max = away }, .center = away, .radius = -1, .ok = true, .skin_mode = false, .statics = true, .cast = .all }));
    try testing.expect(reach.accepts(&.{ .box = .{ .min = away, .max = away }, .center = Vec3.init(nan, 0, 0), .radius = 1, .ok = true, .skin_mode = false, .statics = true, .cast = .all }));
    try testing.expect(!reach.accepts(&.{ .box = .{ .min = away, .max = away }, .center = away, .radius = 1, .ok = true, .skin_mode = false, .statics = true, .cast = .all }));
}

test "light reach keeps every local shadow view's casters, draws and records (GKIT-51)" {
    const testing = std.testing;
    const a = testing.allocator;
    const positions = [3][3]f32{ .{ -0.5, 0, -0.5 }, .{ 0.5, 0, -0.5 }, .{ 0, 0.8, 0.5 } };
    const stride = gk_mesh.format.vertex_stride;
    var vertices: [positions.len * stride]u8 = @splat(0);
    for (positions, 0..) |position, i| {
        for (position, 0..) |coord, axis| std.mem.writeInt(u32, vertices[i * stride + axis * 4 ..][0..4], @bitCast(coord), .little);
    }
    const bytes = try gk_mesh.write.build(a, .{
        .nodes = &.{.{ .mesh = 0 }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .vertices = &vertices, .indices = .{ .u16 = &.{ 0, 1, 2 } } }},
    });
    defer a.free(bytes);
    var camera = Camera.perspective(1.0, 1, 0.1, 80, .metal);
    camera.lookAt(Vec3.init(0, 25, 30), Vec3.zero, Vec3.unit_y);
    const lights = [_]Light{
        .{ .kind = .spot, .position = .{ 0, 5, 0 }, .range = 8, .shadow = true },
        .{ .kind = .spot, .position = .{ 10, 4, -6 }, .direction = .{ 0.3, -1, 0.2 }, .range = 6, .outer_angle = 0.9, .shadow = true },
        .{ .kind = .point, .position = .{ -8, 2, 8 }, .range = 5, .shadow = true },
        .{ .kind = .point, .position = .{ 12, 1, 12 }, .range = 3, .shadow = true },
    };
    var drawers: [2]host.gpu.HeadlessDrawer = undefined;
    for (&drawers, 0..) |*drawer, n| {
        drawer.* = try host.gpu.HeadlessDrawer.initWith(a, .{ .max_quads = 16 }, .{ .wading_clip = true });
        errdefer drawer.deinit();
        const mesh = try drawer.loadMesh(bytes, null);
        var instances: [144]Instance = undefined;
        for (&instances, 0..) |*inst, i| {
            const x: f32 = @floatFromInt(i % 12);
            const z: f32 = @floatFromInt(i / 12);
            inst.* = .{ .mesh = mesh, .world = Mat4.translation(Vec3.init(x * 3 - 18, @mod(x * z, 3) * 0.5, z * 3 - 18)) };
        }
        drawer.inner.scene.reach_filter = n == 0;
        _ = try drawer.prepare(256, 256, .{ .layers = &.{.{ .scene3d = .{
            .camera = camera,
            .instances = &instances,
            .lighting = .{ .sun = null },
            .lights = &lights,
            .shadows = .{ .spots = 2, .points = 2, .light_resolution = 64 },
        } }} });
    }
    defer for (&drawers) |*drawer| drawer.deinit();
    const on = &drawers[0].inner.scene;
    const off = &drawers[1].inner.scene;
    // The filter did leave casters out of the last light's maps, and those maps still drew some.
    try testing.expect(on.sh_reach_mesh.items.len < on.sh_mesh.items.len);
    try testing.expectEqual(2 + 2 * 6, on.shadow_views.items.len);
    try testing.expect(on.stats.shadow_casters_lights > 0);
    try testing.expectEqual(off.stats.shadow_casters_lights, on.stats.shadow_casters_lights);
    try testing.expectEqualDeep(off.shadow_views.items, on.shadow_views.items);
    try testing.expectEqualDeep(off.shadow_draws.items, on.shadow_draws.items);
    try testing.expectEqualSlices(u32, off.caster_indices.items, on.caster_indices.items);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(off.records.items), std.mem.sliceAsBytes(on.records.items));
}
