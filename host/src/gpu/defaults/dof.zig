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
    plane_num: [4]f32,
    plane_den: [4]f32,
    clip_map: [4]f32,
    box: [4]f32,
    mode: [4]f32,
    a: [4]f32,
    b: [4]f32,
    view: [4]f32,
};

/// The two rows of the plane mode: the signed distance of the world point under pixel (x, y) with stored depth z to the plane
/// `normal . p + offset` is `dot(num, (x, y, z, 1)) / dot(den, (x, y, z, 1))`. They fold the pixel to clip mapping (the viewport `box` in
/// target pixels) and the inverse view projection `inv` (column-major) into two vectors, so the shader needs no matrix per tap.
pub fn planeRows(inv: [16]f32, normal: [3]f32, offset: f32, box: [4]f32) struct { num: [4]f32, den: [4]f32 } {
    var num: [4]f64 = undefined;
    var den: [4]f64 = undefined;
    for (0..4) |j| {
        const col = inv[j * 4 ..][0..4]; // the coefficients of clip x, y, z and 1 in the world x, y, z and w
        den[j] = col[3];
        num[j] = @as(f64, offset) * col[3];
        for (0..3) |i| num[j] += @as(f64, normal[i]) * col[i];
    }
    // clip x = x * kx + cx and clip y = y * ky + cy for a pixel index (the shader's `p + 0.5` in the box, y flipped).
    const kx = 2.0 / @as(f64, box[2]);
    const ky = -2.0 / @as(f64, box[3]);
    const cx = (0.5 - @as(f64, box[0])) * kx - 1.0;
    const cy = 1.0 - (0.5 - @as(f64, box[1])) * 2.0 / @as(f64, box[3]);
    const fold = struct {
        fn f(v: [4]f64, kx_: f64, ky_: f64, cx_: f64, cy_: f64) [4]f32 {
            return .{ @floatCast(v[0] * kx_), @floatCast(v[1] * ky_), @floatCast(v[2]), @floatCast(v[0] * cx_ + v[1] * cy_ + v[3]) };
        }
    }.f;
    return .{ .num = fold(num, kx, ky, cx, cy), .den = fold(den, kx, ky, cx, cy) };
}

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

test "planeRows equals the signed distance through the inverse view projection" {
    // A perspective-like inverse (the last row varies with x, y and z), a box that does not start at the origin and an oblique plane.
    const inv: [16]f32 = .{ 0.9, 0.1, 0.0, 0.02, -0.2, 1.1, 0.0, -0.03, 0.0, 0.0, 0.0, -1.5, 0.3, -0.4, 5.0, 2.0 };
    const normal: [3]f32 = .{ 0.3, 0.9, -0.3 };
    const offset: f32 = -2.5;
    const box: [4]f32 = .{ 17, 9, 600, 340 };
    const rows = planeRows(inv, normal, offset, box);
    for ([_][3]f32{ .{ 17, 9, 0.2 }, .{ 300, 120, 0.05 }, .{ 616, 348, 0.9 } }) |px| {
        const ndc_x = (px[0] + 0.5 - box[0]) / box[2] * 2 - 1;
        const ndc_y = -((px[1] + 0.5 - box[1]) / box[3] * 2 - 1);
        const v = [4]f32{ ndc_x, ndc_y, px[2], 1 };
        var h: [4]f32 = @splat(0);
        for (0..4) |i| for (0..4) |j| {
            h[i] += inv[j * 4 + i] * v[j];
        };
        const expected = (normal[0] * h[0] + normal[1] * h[1] + normal[2] * h[2]) / h[3] + offset;
        const w = [4]f32{ px[0], px[1], px[2], 1 };
        var num: f32 = 0;
        var den: f32 = 0;
        for (0..4) |j| {
            num += rows.num[j] * w[j];
            den += rows.den[j] * w[j];
        }
        try std.testing.expectApproxEqRel(expected, num / den, 1e-4);
    }
}
