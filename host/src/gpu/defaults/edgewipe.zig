//! The edge wipe, the renderer's built-in screen transition (docs/host.md "Frame transitions", docs/ui-motion-standard.md): a frame effect that
//! reveals the live frame over a frame snapshot behind a moving edge (or the snapshot over the live frame). The edge is straight, angled or a
//! procedural sine wave; the revealing layer carries an optional band (a solid colour or a game's strip texture) and casts a soft drop shadow onto
//! the layer below. Written against the public hook files only (`hookpost.zig`, `hook.zig`), like the built-in bloom.
//!
//! The effect draws what the settings say for this frame and nothing else: easing is the game's job. Drive `progress` from a GabKit motion
//! (`motion.ease` names, ui-motion-standard.md), for example "Wipe out 0.15 in_out_quad" then "Band open 0.30 out_cubic", and pass the eased value.
const std = @import("std");
const host = @import("../../../root.zig");
const sdl = host.sdl;
const hp = @import("../hookpost.zig");

pub const EdgeWipe = struct {
    pipes: hp.FullscreenPipes = .{},
    /// The strip texture of the band when `Settings.band_strip` is set (a game's texture, kept by the game; this module never releases it). The strip
    /// runs along the edge: its width repeats, its height spans the band; one repeat is `band_px * width / height` px long. Not part of the
    /// digest (a texture is a handle): change `Settings.band_color` or the progress with it, or leave it fixed.
    strip: ?*sdl.SDL_GPUTexture = null,

    pub const Settings = struct {
        /// 0 to 1 (a NaN is 0). 0 shows only the layer below the edge, 1 only the revealing layer. Ease it in the game.
        progress: f32 = 0,
        /// Which snapshot slot (`Drawer.prepareSnapshot`) is the other picture; out of range is the last slot.
        snapshot: u8 = 0,
        /// False: the live frame is revealed over the snapshot (progress 0 is the snapshot, 1 the live frame). True: the snapshot is revealed over
        /// the live frame (progress 0 is the live frame, 1 the snapshot).
        reverse: bool = false,
        /// The direction the edge moves in, degrees clockwise from "left to right" (the screen's y is down): 0 sweeps left to right, 90 top to
        /// bottom, 180 right to left. The edge is perpendicular to it. Finite values only, in -3600 to 3600.
        angle_deg: f32 = 0,
        /// A sine wave on the edge: its amplitude in px (0, the default, is a straight edge, 0 to 4096), its wavelength in px (4 to 100000) and
        /// its phase in radians. Animate the phase for a travelling wave.
        amplitude_px: f32 = 0,
        wavelength_px: f32 = 240,
        phase: f32 = 0,
        /// A band on the edge of the revealing layer, `band_px` thick (0, the default, is none; 0 to 4096): a solid `band_color` (rgba, each 0 to 1),
        /// or, with `band_strip` and a strip set on the owner, the strip texture with `band_color`'s alpha as its opacity.
        band_px: f32 = 0,
        band_color: [4]f32 = .{ 1, 1, 1, 1 },
        band_strip: bool = false,
        /// A soft drop shadow of the revealing layer onto the layer below: it reaches `shadow_px` (0, the default, is none; 0 to 4096) and is
        /// `shadow_alpha` dark (0 to 1) at the edge, fading quadratically.
        shadow_px: f32 = 0,
        shadow_alpha: f32 = 0.5,
    };

    /// The block of edgewipe.frag's `Params`.
    pub const Uniform = extern struct {
        geo0: [4]f32,
        geo1: [4]f32,
        band: [4]f32,
        misc: [4]f32,
        opts: [4]f32,
    };

    /// What `accept` writes: the uniform and the snapshot slot.
    const Record = extern struct {
        uniform: Uniform,
        slot: u32,
        pad: [3]u32 = .{ 0, 0, 0 },
    };

    /// Where the wipe sits among the frame effects: 0. A lower `order` runs before it (its output is what the wipe reveals over the snapshot), a
    /// higher one after (a vignette or flash over the transition).
    pub const order: i16 = 0;

    pub fn effect(owner: *EdgeWipe, settings: *const Settings) hp.FrameEffect {
        return hp.frameEffect(EdgeWipe, owner, settings, order);
    }

    /// `effect` at another `order`.
    pub fn effectAt(owner: *EdgeWipe, settings: *const Settings, at: i16) hp.FrameEffect {
        return hp.frameEffect(EdgeWipe, owner, settings, at);
    }

    /// The uniform for `s` at a `w` x `h` px frame, sanitized: every number finite and in range, the margins that keep the band and the shadow off
    /// screen at progress 0 and 1 included. Pure; the tests call it.
    pub fn uniform(s: *const Settings, w: f32, h: f32, strip: bool) Uniform {
        const progress = hp.clampFinite(s.progress, 0, 1, 0);
        const radians = hp.clampFinite(s.angle_deg, -3600, 3600, 0) * (std.math.pi / 180.0);
        const dx = @cos(radians);
        const dy = @sin(radians);
        const amplitude = hp.clampFinite(s.amplitude_px, 0, 4096, 0);
        const wavelength = hp.clampFinite(s.wavelength_px, 4, 100000, 240);
        const phase = @mod(hp.clampFinite(s.phase, -1e6, 1e6, 0), 2 * std.math.pi);
        const band = hp.clampFinite(s.band_px, 0, 4096, 0);
        const shadow = hp.clampFinite(s.shadow_px, 0, 4096, 0);
        // The edge's position along the direction runs from past the frame's first corner to past its last, by the room the wave, the band and
        // the shadow need to be off screen: progress 0 and 1 are then exactly the layer below and the revealing layer.
        const lo = @min(0, dx * w) + @min(0, dy * h);
        const hi = @max(0, dx * w) + @max(0, dy * h);
        const margin = band + shadow + amplitude + 1;
        const edge = lo - margin + progress * (hi - lo + 2 * margin);
        const alpha = hp.clampFinite(s.band_color[3], 0, 1, 1);
        return .{
            .geo0 = .{ dx, dy, edge, amplitude },
            .geo1 = .{ -dy, dx, 2 * std.math.pi / wavelength, phase },
            .band = .{ hp.clampFinite(s.band_color[0], 0, 1, 1), hp.clampFinite(s.band_color[1], 0, 1, 1), hp.clampFinite(s.band_color[2], 0, 1, 1), alpha },
            .misc = .{ band, shadow, hp.clampFinite(s.shadow_alpha, 0, 1, 0.5), if (s.reverse) 1 else 0 },
            .opts = .{ if (s.band_strip and strip) 1 else 0, 0, 0, 0 },
        };
    }

    pub fn accept(self: *EdgeWipe, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        if (p.size[0] == 0 or p.size[1] == 0) return false;
        const record: Record = .{
            .uniform = uniform(s, @floatFromInt(p.size[0]), @floatFromInt(p.size[1]), self.strip != null),
            .slot = @min(s.snapshot, hp.snapshot_slots - 1),
        };
        try out.put(record);
        return true;
    }

    pub fn ensure(self: *EdgeWipe, p: *const hp.EnsureParams) hp.Error!void {
        try self.pipes.ensure(p, host.builtinShader("post_edgewipe"), 3, 1, &.{ hp.slot_rgba8, hp.slot_swapchain });
    }

    /// Draws the wipe: false (counted as skipped, the chain unchanged) when its snapshot slot has nothing to offer (never captured, released, or at
    /// another size than the frame), or the pipeline of the target's format was not prepared.
    pub fn draw(self: *EdgeWipe, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        if (payload.len < @sizeOf(Record)) return false;
        const record = hp.payloadAs(Record, payload);
        const snapshot = p.snapshots[record.slot] orelse return false;
        const pipe = self.pipes.pipeline(p.format_slot) orelse return false;
        // Built for another format than the target's (a swapchain format that changed and has not been rebuilt): skipped and counted.
        if (self.pipes.built[p.format_slot] != p.format) return false;
        const render = hp.begin(p) orelse return false;
        defer sdl.SDL_EndGPURenderPass(render);
        sdl.SDL_BindGPUGraphicsPipeline(render, pipe);
        const strip = if (record.uniform.opts[0] > 0.5) self.strip orelse snapshot else snapshot;
        const bindings = [3]sdl.SDL_GPUTextureSamplerBinding{
            .{ .texture = p.input, .sampler = p.nearest },
            .{ .texture = snapshot, .sampler = p.nearest },
            .{ .texture = strip, .sampler = p.linear },
        };
        sdl.SDL_BindGPUFragmentSamplers(render, 0, &bindings, 3);
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &record.uniform, @sizeOf(Uniform));
        sdl.SDL_DrawGPUPrimitives(render, 3, 1, 0, 0);
        return true;
    }

    pub fn deinit(self: *EdgeWipe, device: hp.Device) void {
        self.pipes.deinit(device);
    }
};
