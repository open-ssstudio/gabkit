//! The renderer's depth of field as a post effect (docs/3d.md "Depth of field", docs/host.md "The built-in bloom and depth of field"), written
//! against the public hook files only: what `Scene3d.dof` appends. It runs at `hdr_scene` before every other effect there (`order`), reads the
//! chain's picture and the bracket's scene depth (`PassParams.depth`) and writes the blurred picture to the chain's other world-format target,
//! so the bloom and the composite read it. The numbers of the blur (a circle of confusion per pixel from the lens, band or plane) are the
//! scene's: `uniformFor` computes the `Uniform` from the scene's camera, for the sugar while composing and for a game that owns a `Dof`.
const std = @import("std");
const host = @import("../../../root.zig");
const sdl = host.sdl;
const hp = @import("../hookpost.zig");
const builtin_shaders = @import("../builtin_shaders.zig");
const live = builtin_shaders.live;

/// Layout of the `Params` block in dof.frag.
pub const Uniform = extern struct {
    plane_num: [4]f32,
    plane_den: [4]f32,
    clip_map: [4]f32,
    box: [4]f32,
    mode: [4]f32,
    /// `a.w` is the level (`gpu.DofQuality3d`: 0 `low`, 1 `medium`, 2 `high`).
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

/// The half-size targets of the `low` and `medium` levels: RGBA16F whatever the world's format (the passes mix colour with a weight or a radius
/// that need a float's range).
const half_format = hp.hdr_format;

/// What a uniform draws: the level, with `near_spread` taking the full-size gather (the half-size levels do not spread a foreground).
fn levelOf(u: Uniform) u32 {
    if (u.mode[3] > 0.5) return 2;
    return @intFromFloat(@max(u.a[3], 0));
}

/// The built-in blur: the pipelines of the three levels and, for `low` and `medium` only, the two half-size targets.
pub const Dof = struct {
    /// The full-size gather (`high`): dof.frag.
    pipes: hp.FullscreenPipes = .{},
    /// `low`: the half-size Gaussian (dof-low.frag): its combine pass at the chain's target format, its two half-size passes in RGBA16F.
    low: hp.FullscreenPipes = .{},
    low_down: ?*sdl.SDL_GPUGraphicsPipeline = null,
    low_blur: ?*sdl.SDL_GPUGraphicsPipeline = null,
    /// `medium`: the half-size gather (dof-mid.frag), the same layout.
    mid: hp.FullscreenPipes = .{},
    mid_down: ?*sdl.SDL_GPUGraphicsPipeline = null,
    mid_gather: ?*sdl.SDL_GPUGraphicsPipeline = null,
    /// The two half-size targets (a pair the passes ping-pong), for the levels that need them and only then.
    half: [2]?*sdl.SDL_GPUTexture = .{ null, null },
    half_size: [2]u32 = .{ 0, 0 },
    /// The built-in shader table's epoch the four half-size pipelines were built at (live shader reload only).
    half_epoch: if (live) u32 else void = if (live) 0 else {},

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
        if (s.uniform) |u| {
            try out.put(u);
            out.declarePasses(passesOf(u));
        }
        return true;
    }

    fn passesOf(u: Uniform) u32 {
        return switch (levelOf(u)) {
            0 => 4,
            1 => 3,
            else => 1,
        };
    }

    fn halfSizeOf(size: [2]u32) [2]u32 {
        return .{ (size[0] + 1) / 2, (size[1] + 1) / 2 };
    }

    /// Makes the half-size targets for the world target's size when the level needs them, and releases them for the full-size level (the level can
    /// change every frame) and for a size of 0. A settings record with no uniform (the blur fades out, the viewport misses the target) keeps
    /// what is held, so a fade does not free and make textures. **One level per owner per frame**: an owner listed in two post brackets with different
    /// levels makes and frees the targets twice a frame.
    pub fn resize(self: *Dof, p: *const hp.ResizeParams) hp.Error!void {
        if (p.size[0] == 0 or p.size[1] == 0) return self.setHalf(p.device, .{ 0, 0 });
        const s: *const Settings = @ptrCast(@alignCast(p.settings));
        const u = s.uniform orelse return;
        try self.setHalf(p.device, if (levelOf(u) < 2) halfSizeOf(p.size) else .{ 0, 0 });
    }

    /// Makes the half-size targets for a world target of `size` physical pixels and the level `quality` now (`Drawer.prepareDof`), so the first
    /// frame creates nothing; `.high` releases them.
    pub fn prepare(self: *Dof, device: hp.Device, size: [2]u32, quality: host.gpu.DofQuality3d) hp.Error!void {
        try self.setHalf(device, if (quality == .high or size[0] == 0 or size[1] == 0) .{ 0, 0 } else halfSizeOf(size));
    }

    fn setHalf(self: *Dof, device: hp.Device, wanted: [2]u32) hp.Error!void {
        if (std.mem.eql(u32, &wanted, &self.half_size)) return;
        self.releaseHalf(device);
        if (wanted[0] == 0) return;
        errdefer self.releaseHalf(device);
        for (&self.half) |*t| t.* = try device.image(wanted[0], wanted[1], 1, half_format, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        self.half_size = wanted;
    }

    /// GPU memory of the half-size targets now.
    pub fn bytes(self: *const Dof) u64 {
        return if (self.half_size[0] == 0) 0 else 2 * hp.textureBytes(self.half_size[0], self.half_size[1], 1, 1, half_format);
    }

    pub fn releaseHalf(self: *Dof, device: hp.Device) void {
        for (&self.half) |*t| {
            if (t.*) |tex| sdl.SDL_ReleaseGPUTexture(device.handle, tex);
            t.* = null;
        }
        self.half_size = .{ 0, 0 };
    }

    /// Builds every level's pipelines, so a level can change while the game runs with nothing to compile. All or nothing: the seven sets (the
    /// three full-size passes and the four half-size ones) are built first and installed together, so a failed live reload leaves the whole
    /// effect on its old shaders, and is not tried again until the next reload.
    pub fn ensure(self: *Dof, p: *const hp.EnsureParams) hp.Error!void {
        const wanted = [_]usize{ hp.slot_rgba8, hp.slot_hdr };
        const targets = [_]*hp.FullscreenPipes{ &self.pipes, &self.low, &self.mid };
        const codes = [_][2][]const u8{ host.builtinShader("dof"), host.builtinShader("dof_low"), host.builtinShader("dof_mid") };
        const samplers = [_]u32{ 2, 3, 3 };
        var pending: [3]hp.FullscreenPipes.Pending = undefined;
        var built: usize = 0;
        errdefer for (targets[0..built], pending[0..built]) |target, one| target.abandon(p.device, one);
        while (built < targets.len) : (built += 1) pending[built] = try targets[built].build(p, codes[built], samplers[built], 1, &wanted);
        const half = try self.buildHalf(p);
        for (targets, pending) |target, one| target.commit(p.device, one);
        if (half) |made| self.commitHalf(p.device, made);
    }

    /// The four half-size pipelines (null: nothing to build), once, or again after a live reload changed a built-in shader.
    fn buildHalf(self: *Dof, p: *const hp.EnsureParams) hp.Error!?[4]*sdl.SDL_GPUGraphicsPipeline {
        const current = if (comptime live) builtin_shaders.overrides.epoch else {};
        if (self.low_down != null) {
            if (comptime !live) return null;
            if (self.half_epoch == current) return null;
        }
        // A failure keeps the old four and does not try again for this epoch.
        errdefer if (comptime live) {
            if (self.low_down != null) self.half_epoch = current;
        };
        var made: [4]?*sdl.SDL_GPUGraphicsPipeline = @splat(null);
        errdefer for (made) |pipe| if (pipe) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(p.device.handle, x);
        made[0] = try halfPipeline(p, host.builtinShader("dof_low_down"), 2);
        made[1] = try halfPipeline(p, host.builtinShader("dof_low_blur"), 1);
        made[2] = try halfPipeline(p, host.builtinShader("dof_mid_down"), 2);
        made[3] = try halfPipeline(p, host.builtinShader("dof_mid_gather"), 1);
        return .{ made[0].?, made[1].?, made[2].?, made[3].? };
    }

    fn commitHalf(self: *Dof, device: hp.Device, made: [4]*sdl.SDL_GPUGraphicsPipeline) void {
        for ([_]*?*sdl.SDL_GPUGraphicsPipeline{ &self.low_down, &self.low_blur, &self.mid_down, &self.mid_gather }, made) |slot, pipe| {
            if (slot.*) |old| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, old);
            slot.* = pipe;
        }
        if (comptime live) self.half_epoch = builtin_shaders.overrides.epoch;
    }

    fn halfPipeline(p: *const hp.EnsureParams, fragment: [2][]const u8, samplers: u32) !*sdl.SDL_GPUGraphicsPipeline {
        const vs = try hp.fullscreenVertex(p.device);
        defer sdl.SDL_ReleaseGPUShader(p.device.handle, vs);
        const fs = try hp.shader(p.device, fragment, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, samplers, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(p.device.handle, fs);
        return hp.fullscreenPipeline(p.device, vs, fs, half_format);
    }

    pub fn draw(self: *Dof, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        if (payload.len < @sizeOf(Uniform)) return false;
        const depth = p.depth orelse return false;
        const uniform = hp.payloadAs(Uniform, payload);
        return switch (levelOf(uniform.*)) {
            0 => self.drawLow(uniform, p, depth),
            1 => self.drawMid(uniform, p, depth),
            else => self.drawFull(uniform, p, depth),
        };
    }

    fn drawFull(self: *Dof, uniform: *const Uniform, p: *const hp.PassParams, depth: *sdl.SDL_GPUTexture) bool {
        const pipe = self.pipes.pipeline(p.format_slot) orelse return false;
        return pass(p, pipe, p.target, &.{ p.input, depth }, &.{}, uniform);
    }

    /// One fullscreen pass over `target` with `pipe`, reading `nearest` then `linear` textures (the sampler each is read with); `u` is the uniform it sees.
    fn pass(p: *const hp.PassParams, pipe: *sdl.SDL_GPUGraphicsPipeline, target: *sdl.SDL_GPUTexture, nearest: []const *sdl.SDL_GPUTexture, linear: []const *sdl.SDL_GPUTexture, u: *const Uniform) bool {
        const render = hp.beginOn(p, target, .dont_care) orelse return false;
        defer sdl.SDL_EndGPURenderPass(render);
        sdl.SDL_BindGPUGraphicsPipeline(render, pipe);
        bind(render, p, nearest, linear);
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, u, @sizeOf(Uniform));
        sdl.SDL_DrawGPUPrimitives(render, 3, 1, 0, 0);
        return true;
    }

    fn bind(render: *sdl.SDL_GPURenderPass, p: *const hp.PassParams, nearest: []const *sdl.SDL_GPUTexture, linear: []const *sdl.SDL_GPUTexture) void {
        var bindings: [3]sdl.SDL_GPUTextureSamplerBinding = undefined;
        for (nearest, 0..) |t, i| bindings[i] = .{ .texture = t, .sampler = p.nearest };
        for (linear, nearest.len..) |t, i| bindings[i] = .{ .texture = t, .sampler = p.linear };
        sdl.SDL_BindGPUFragmentSamplers(render, 0, &bindings, @intCast(nearest.len + linear.len));
    }

    /// The half-size gather: down (colour and radius), the gather over the half-size texels, then the radius-aware mix with the sharp picture.
    fn drawMid(self: *Dof, uniform: *const Uniform, p: *const hp.PassParams, depth: *sdl.SDL_GPUTexture) bool {
        const a = self.half[0] orelse return false;
        const b = self.half[1] orelse return false;
        const down = self.mid_down orelse return false;
        const gather = self.mid_gather orelse return false;
        const combine = self.mid.pipeline(p.format_slot) orelse return false;
        if (!pass(p, down, a, &.{ p.input, depth }, &.{}, uniform)) return false;
        if (!pass(p, gather, b, &.{a}, &.{}, uniform)) return false;
        return pass(p, combine, p.target, &.{ p.input, depth, b }, &.{}, uniform);
    }

    /// The half-size Gaussian: down (weighted colour and weight), the blur along x and along y, then the mix with the sharp picture.
    fn drawLow(self: *Dof, uniform: *const Uniform, p: *const hp.PassParams, depth: *sdl.SDL_GPUTexture) bool {
        const a = self.half[0] orelse return false;
        const b = self.half[1] orelse return false;
        const down = self.low_down orelse return false;
        const blur = self.low_blur orelse return false;
        const combine = self.low.pipeline(p.format_slot) orelse return false;
        var u = uniform.*;
        if (!pass(p, down, a, &.{ p.input, depth }, &.{}, &u)) return false;
        u.b[2] = 1;
        u.b[3] = 0;
        if (!pass(p, blur, b, &.{}, &.{a}, &u)) return false;
        u.b[2] = 0;
        u.b[3] = 1;
        if (!pass(p, blur, a, &.{}, &.{b}, &u)) return false;
        return pass(p, combine, p.target, &.{ p.input, depth }, &.{a}, uniform);
    }

    /// Binds the pipelines of `slot` so SDL tracks them (`Drawer.warm`).
    pub fn bindAll(self: *const Dof, render: *sdl.SDL_GPURenderPass, slot: usize) void {
        self.pipes.bindAll(render, slot);
        self.low.bindAll(render, slot);
        self.mid.bindAll(render, slot);
        if (slot == hp.slot_hdr) for ([_]?*sdl.SDL_GPUGraphicsPipeline{ self.low_down, self.low_blur, self.mid_down, self.mid_gather }) |pipe| {
            if (pipe) |x| sdl.SDL_BindGPUGraphicsPipeline(render, x);
        };
    }

    /// `VTable.warm`: `Drawer.warm` binds this effect's pipelines of the pass's format slot, so a game-owned `Dof` (prepared with
    /// `preparePostEffect`) is warmed like the built-in one. The pipelines are the ones `ensure` built; after a swapchain format change
    /// prepare the effect again before `Drawer.warm` (`hookpost.WarmParams`).
    pub fn warm(self: *Dof, p: hp.WarmParams) hp.Error!void {
        self.bindAll(p.pass, p.format_slot);
    }

    pub fn deinit(self: *Dof, device: hp.Device) void {
        self.releaseHalf(device);
        for ([_]?*sdl.SDL_GPUGraphicsPipeline{ self.low_down, self.low_blur, self.mid_down, self.mid_gather }) |pipe| {
            if (pipe) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        }
        self.low_down = null;
        self.low_blur = null;
        self.mid_down = null;
        self.mid_gather = null;
        self.low.deinit(device);
        self.mid.deinit(device);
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
