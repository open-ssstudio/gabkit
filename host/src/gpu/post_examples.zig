//! Example consumers of the post-processing hook (docs/host.md "Post-processing hooks"), written against `hookpost` only: a shockwave
//! distortion at `hdr_scene`, a scanline and tint at `ldr`, and a Reinhard composite that replaces the renderer's. A game copies one as the pattern of its own effect: `Settings` the game fills
//! each frame, `accept` (CPU: sanitize, write the record), `ensure` (pipelines, from `Drawer.preparePostEffect`) and `draw` (one pass).
const std = @import("std");
const host = @import("../../root.zig");
const hp = @import("hookpost.zig");
const sdl = host.sdl;

/// A ring that bends the world colour outward as it grows: `hdr_scene` (before the bloom, so the bloom follows the distortion).
pub const Shockwave = struct {
    pipes: hp.FullscreenPipes = .{},

    pub const Settings = struct {
        /// The ring's centre in uv (0 to 1, from the top left).
        center: [2]f32 = .{ 0.5, 0.5 },
        /// The ring's radius and half-width in screen heights (0 to 4; 0.0001 to 1).
        radius: f32 = 0.2,
        width: f32 = 0.05,
        /// How far the picture bends at the ring, in screen heights (-0.5 to 0.5). 0 (or a non-finite value) draws nothing.
        strength: f32 = 0.03,
    };

    const Record = extern struct { ring: [4]f32, shape: [4]f32 };

    /// The effect as the list entry of a frame.
    pub fn effect(owner: *Shockwave, settings: *const Settings, order: i16) hp.PostEffect {
        return hp.effect(Shockwave, owner, settings, .hdr_scene, order);
    }

    pub fn accept(self: *Shockwave, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        const strength = hp.clampFinite(s.strength, -0.5, 0.5, 0);
        if (strength == 0 or p.size[0] == 0 or p.size[1] == 0) return false;
        const aspect = @as(f32, @floatFromInt(p.size[0])) / @as(f32, @floatFromInt(p.size[1]));
        try out.put(Record{
            .ring = .{ hp.clampFinite(s.center[0], -4, 5, 0.5), hp.clampFinite(s.center[1], -4, 5, 0.5), hp.clampFinite(s.radius, 0, 4, 0), hp.clampFinite(s.width, 0.0001, 1, 0.05) },
            .shape = .{ strength, @max(aspect, 0.0001), 0, 0 },
        });
        return true;
    }

    pub fn ensure(self: *Shockwave, p: *const hp.EnsureParams) hp.Error!void {
        try self.pipes.ensure(p, host.builtinShader("post_shockwave"), 1, 1, &.{ hp.slot_rgba8, hp.slot_hdr });
    }

    pub fn draw(self: *Shockwave, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        const record = hp.payloadAs(Record, payload);
        return hp.drawFullscreen(p, &self.pipes, std.mem.asBytes(record));
    }

    pub fn deinit(self: *Shockwave, device: hp.Device) void {
        self.pipes.deinit(device);
    }
};

/// A tint and scanlines on the tonemapped picture: `ldr`.
pub const Scanline = struct {
    pipes: hp.FullscreenPipes = .{},

    pub const Settings = struct {
        tint: [3]f32 = .{ 0.2, 0.9, 0.5 },
        /// Mix toward the tint, 0 to 1.
        amount: f32 = 0.15,
        /// How much a scanline row darkens, 0 to 1, and the rows between lines (1 to 64).
        dim: f32 = 0.25,
        period: f32 = 3,
    };

    const Record = extern struct { tint: [4]f32, scan: [4]f32 };

    pub fn effect(owner: *Scanline, settings: *const Settings, order: i16) hp.PostEffect {
        return hp.effect(Scanline, owner, settings, .ldr, order);
    }

    pub fn accept(self: *Scanline, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        const amount = hp.clampFinite(s.amount, 0, 1, 0);
        const dim = hp.clampFinite(s.dim, 0, 1, 0);
        if ((amount == 0 and dim == 0) or p.size[1] == 0) return false;
        try out.put(Record{
            .tint = .{ hp.clampFinite(s.tint[0], 0, 1, 0), hp.clampFinite(s.tint[1], 0, 1, 0), hp.clampFinite(s.tint[2], 0, 1, 0), amount },
            .scan = .{ dim, hp.clampFinite(s.period, 1, 64, 3), @floatFromInt(p.size[1]), 0 },
        });
        return true;
    }

    pub fn ensure(self: *Scanline, p: *const hp.EnsureParams) hp.Error!void {
        try self.pipes.ensure(p, host.builtinShader("post_scanline"), 1, 1, &.{hp.slot_rgba8});
    }

    pub fn draw(self: *Scanline, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        const record = hp.payloadAs(Record, payload);
        return hp.drawFullscreen(p, &self.pipes, std.mem.asBytes(record));
    }

    pub fn deinit(self: *Scanline, device: hp.Device) void {
        self.pipes.deinit(device);
    }
};

/// A one-level bloom that replaces the built-in one: set `PostParams.bloom.intensity` to 0 (the renderer then adds no bloom of its own) and put
/// this in `effects`. It keeps one half-size target of its own (`resize`, at the frame boundary), draws the prefilter into it and claims the
/// bloom slot, which the composite adds: the pattern for a bloom of a different shape (a cheaper or a tinted one) and what the replacement test
/// proves. It never writes the chain's picture (`passthrough`).
pub const QuickBloom = struct {
    pipes: hp.FullscreenPipes = .{},
    glow: ?*sdl.SDL_GPUTexture = null,
    size: [2]u32 = .{ 0, 0 },
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,

    pub const Settings = struct {
        /// Brightest-channel level above which a pixel feeds the glow, and the soft knee below it.
        threshold: f32 = 0.8,
        knee: f32 = 0.3,
        /// How strongly the composite adds the glow: 0 (or a non-finite value) draws nothing.
        intensity: f32 = 0.5,
    };

    pub const passthrough = true;

    const Record = extern struct { threshold: [4]f32, shape: [4]f32 };
    const Uniform = extern struct { texel: [4]f32, threshold: [4]f32 };

    /// After the effects of `hdr_scene` that come before it in the list.
    pub fn effect(owner: *QuickBloom, settings: *const Settings, order: i16) hp.PostEffect {
        return hp.effect(QuickBloom, owner, settings, .hdr_scene, order);
    }

    pub fn accept(self: *QuickBloom, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        const intensity = hp.clampFinite(s.intensity, 0, 1e6, 0);
        if (intensity <= 0 or p.size[0] < 2 or p.size[1] < 2) return false;
        try out.put(Record{
            .threshold = .{ hp.clampFinite(s.threshold, -1e4, 1e4, 0.8), @max(hp.clampFinite(s.knee, 0, 1e4, 0.3), 0.0001), 0, 0 },
            .shape = .{ intensity, 0, 0, 0 },
        });
        return true;
    }

    pub fn ensure(self: *QuickBloom, p: *const hp.EnsureParams) hp.Error!void {
        try self.pipes.ensure(p, host.builtinShader("post_down_first"), 1, 1, &.{hp.slot_rgba8});
        try self.pipes.ensure(p, host.builtinShader("post_down_first_hdr"), 1, 1, &.{hp.slot_hdr});
    }

    /// The glow target follows the world target's size and format.
    pub fn resize(self: *QuickBloom, p: *const hp.ResizeParams) hp.Error!void {
        // A size of 0 asks every effect to release what it holds (the post targets are gone).
        if (p.size[0] == 0 or p.size[1] == 0) {
            if (self.glow) |old| sdl.SDL_ReleaseGPUTexture(p.device.handle, old);
            self.glow = null;
            self.size = .{ 0, 0 };
            return;
        }
        const half: [2]u32 = .{ @max(1, (p.size[0] + 1) / 2), @max(1, (p.size[1] + 1) / 2) };
        if (self.glow != null and std.mem.eql(u32, &self.size, &half) and self.format == p.format) return;
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        const next = try p.device.image(half[0], half[1], 1, p.format, usage, false);
        if (self.glow) |old| sdl.SDL_ReleaseGPUTexture(p.device.handle, old);
        self.glow = next;
        self.size = half;
        self.format = p.format;
    }

    pub fn draw(self: *QuickBloom, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        const record = hp.payloadAs(Record, payload);
        const glow = self.glow orelse return false;
        const half: [2]u32 = .{ @max(1, (p.size[0] + 1) / 2), @max(1, (p.size[1] + 1) / 2) };
        if (!std.mem.eql(u32, &self.size, &half) or self.format != p.format) return false;
        const pipe = self.pipes.pipeline(p.format_slot) orelse return false;
        const uniform: Uniform = .{
            .texel = .{ 1 / @as(f32, @floatFromInt(p.size[0])), 1 / @as(f32, @floatFromInt(p.size[1])), 0, 0 },
            .threshold = .{ record.threshold[0], record.threshold[1], 0, 0 },
        };
        const render = hp.beginOn(p, glow, .dont_care) orelse return false;
        defer sdl.SDL_EndGPURenderPass(render);
        sdl.SDL_BindGPUGraphicsPipeline(render, pipe);
        sdl.SDL_BindGPUFragmentSamplers(render, 0, &.{ .texture = p.input, .sampler = p.linear }, 1);
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &uniform, @sizeOf(Uniform));
        sdl.SDL_DrawGPUPrimitives(render, 3, 1, 0, 0);
        hp.publishBloom(p, glow, record.shape[0]);
        return true;
    }

    pub fn deinit(self: *QuickBloom, device: hp.Device) void {
        if (self.glow) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        self.glow = null;
        self.pipes.deinit(device);
    }
};

/// A composite override (`PostParams.composite`, docs/host.md "Replace the composite"): an extended Reinhard tonemap with a white point of the
/// game's choosing instead of the renderer's tonemaps, multiplied by the renderer's exposure, adding the bloom slot and reusing the renderer's
/// vignette and flash. It draws no grade, grain or posterize (an override drops what it does not draw) and tonemaps an RGBA8 world too. The pattern
/// for a custom tonemap: `Settings` (sanitized in `accept`), `ensure` for the RGBA8 and swapchain slots, and one draw in the pass the renderer opened.
pub const ReinhardComposite = struct {
    pipes: hp.FullscreenPipes = .{},

    pub const Settings = struct {
        /// The linear value that maps to white, 0.1 to 64 (4 when non-finite).
        white_point: f32 = 4,
    };

    const Record = extern struct { white_sq: [4]f32 };
    const Uniform = extern struct { look: [4]f32, vignette: [4]f32, shape: [4]f32, flash: [4]f32 };

    /// The override as `PostParams.composite`.
    pub fn composite(owner: *ReinhardComposite, settings: *const Settings) hp.Composite {
        return hp.Composite.of(ReinhardComposite, owner, settings);
    }

    pub fn accept(self: *ReinhardComposite, s: *const Settings, p: *const hp.CompositeAccept, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        if (p.size[0] == 0 or p.size[1] == 0) return false;
        const white = hp.clampFinite(s.white_point, 0.1, 64, 4);
        try out.put(Record{ .white_sq = .{ white * white, 0, 0, 0 } });
        return true;
    }

    pub fn ensure(self: *ReinhardComposite, p: *const hp.EnsureParams) hp.Error!void {
        try self.pipes.ensure(p, host.builtinShader("post_composite_reinhard"), 2, 1, &.{ hp.slot_rgba8, hp.slot_swapchain });
    }

    pub fn draw(self: *ReinhardComposite, payload: []align(16) const u8, p: *const hp.CompositeParams) bool {
        const record = hp.payloadAs(Record, payload);
        const b = p.builtin;
        const uniform: Uniform = .{
            .look = .{ b.exposure, record.white_sq[0], b.bloom_intensity, 0 },
            .vignette = .{ b.vignette.color[0], b.vignette.color[1], b.vignette.color[2], b.vignette.intensity },
            .shape = .{ b.vignette.radius, b.vignette.end, 0, 0 },
            .flash = .{ b.flash.color[0], b.flash.color[1], b.flash.color[2], b.flash.amount },
        };
        return hp.drawFullscreenComposite(p, &self.pipes, std.mem.asBytes(&uniform));
    }

    pub fn deinit(self: *ReinhardComposite, device: hp.Device) void {
        self.pipes.deinit(device);
    }
};
