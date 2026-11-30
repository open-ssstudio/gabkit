//! The renderer's depth of field as a post effect (docs/3d.md "Depth of field", docs/host.md "The built-in bloom and depth of field"), written
//! against the public hook files only: what `Scene3d.dof` appends. It runs at `hdr_scene` before every other effect there (`order`), reads the
//! chain's picture and the bracket's scene depth (`PassParams.depth`) and writes the blurred picture to the chain's other world-format target,
//! so the bloom and the composite read it. The numbers of the blur (a circle of confusion per pixel from the lens, band or plane) are the
//! scene's: `uniformFor` computes the `Uniform` from the scene's camera, for the sugar while composing and for a game that owns a `Dof`.
const std = @import("std");
const host = @import("../../../root.zig");
const sdl = host.sdl;
const hp = @import("../hookpost.zig");

/// Layout of the `Params` block in dof.frag.
pub const Uniform = extern struct {
    inv_view_proj: [16]f32,
    clip_map: [4]f32,
    box: [4]f32,
    mode: [4]f32,
    a: [4]f32,
    plane: [4]f32,
    b: [4]f32,
    view: [4]f32,
};

/// Where the scene sits: `target` is the size the `scene3d` layer draws in, in layer units (a post bracket's logical size: the drawable's, plus
/// the overscan texel in pixel-art mode: `Drawer.worldLayerPixels`), `viewport` its `Scene3d.viewport` (null: the whole target).
pub const SceneView = struct {
    target: [2]u32,
    viewport: ?host.scene3d.Viewport = null,
};

/// The blur's numbers for a scene drawn with `camera` (`Scene3d.camera`) and `settings` (sanitised as `Scene3d.dof` is), for a world target of
/// `size` physical pixels (`AcceptParams.size`, `Drawer.worldPixels`): what `Settings.uniform` takes. The same function `Scene3d.dof` uses, so a
/// game-owned `Dof` with this uniform draws what the sugar draws. Null when the settings blur nothing (`max_radius` below 0.5) or the viewport
/// misses the target. The depth it reads is the bracket's kept depth: give the scene `keep_depth` (or `dof`). It depends on the camera and the
/// drawable size: compute it every frame, before composing, from that frame's camera and size.
pub fn uniformFor(camera: host.scene3d.Camera, settings: host.gpu.Dof3d, size: [2]u32, view: SceneView) ?Uniform {
    return settings.uniform(camera, size, view.target, view.viewport);
}

pub const Dof = struct {
    pipes: hp.FullscreenPipes = .{},

    pub const Settings = struct {
        /// The blur's numbers for the frame (`uniformFor`); null when the scene's viewport misses the target: the effect is listed and
        /// counted as a pass (as the fixed chain counted it) and draws nothing.
        uniform: ?Uniform,
    };

    /// Where the depth of field sits among the effects of `hdr_scene`: before all of them.
    pub const order: i16 = std.math.minInt(i16);

    pub fn effect(owner: *Dof, settings: *const Settings) hp.PostEffect {
        return hp.effect(Dof, owner, settings, .hdr_scene, order);
    }

    pub fn accept(self: *Dof, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        if (p.size[0] == 0 or p.size[1] == 0) return false;
        if (s.uniform) |u| try out.put(u);
        return true;
    }

    pub fn ensure(self: *Dof, p: *const hp.EnsureParams) hp.Error!void {
        try self.pipes.ensure(p, host.shaders.dof, 2, 1, &.{ hp.slot_rgba8, hp.slot_hdr });
    }

    pub fn draw(self: *Dof, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        if (payload.len < @sizeOf(Uniform)) return false;
        const depth = p.depth orelse return false;
        const pipe = self.pipes.pipeline(p.format_slot) orelse return false;
        const uniform = hp.payloadAs(Uniform, payload);
        const render = hp.begin(p) orelse return false;
        defer sdl.SDL_EndGPURenderPass(render);
        sdl.SDL_BindGPUGraphicsPipeline(render, pipe);
        const bindings = [2]sdl.SDL_GPUTextureSamplerBinding{
            .{ .texture = p.input, .sampler = p.nearest },
            .{ .texture = depth, .sampler = p.nearest },
        };
        sdl.SDL_BindGPUFragmentSamplers(render, 0, &bindings, 2);
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, uniform, @sizeOf(Uniform));
        sdl.SDL_DrawGPUPrimitives(render, 3, 1, 0, 0);
        return true;
    }

    /// Binds the pipelines of `slot` so SDL tracks them (`Drawer.warm`).
    pub fn bindAll(self: *const Dof, pass: *sdl.SDL_GPURenderPass, slot: usize) void {
        self.pipes.bindAll(pass, slot);
    }

    /// `VTable.warm`: `Drawer.warm` binds this effect's pipelines of the pass's format slot, so a game-owned `Dof` (prepared with
    /// `preparePostEffect`) is warmed like the built-in one. The pipelines are the ones `ensure` built; after a swapchain format change
    /// prepare the effect again before `Drawer.warm` (`hookpost.WarmParams`).
    pub fn warm(self: *Dof, p: hp.WarmParams) hp.Error!void {
        self.bindAll(p.pass, p.format_slot);
    }

    pub fn deinit(self: *Dof, device: hp.Device) void {
        self.pipes.deinit(device);
    }
};
