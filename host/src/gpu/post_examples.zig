//! Example consumers of the post-processing hook (docs/host.md "Post-processing hooks"), written against `hookpost` only: a shockwave
//! distortion at `hdr_scene` and a scanline and tint at `ldr`. A game copies one as the pattern of its own effect: `Settings` the game fills
//! each frame, `accept` (CPU: sanitize, write the record), `ensure` (pipelines, from `Drawer.preparePostEffect`) and `draw` (one pass).
const std = @import("std");
const host = @import("../../root.zig");
const hp = @import("hookpost.zig");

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

    pub fn accept(self: *Shockwave, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) anyerror!bool {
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

    pub fn ensure(self: *Shockwave, p: *const hp.EnsureParams) anyerror!void {
        try self.pipes.ensure(p, host.shaders.post_shockwave, 1, 1, &.{ hp.slot_rgba8, hp.slot_hdr });
    }

    pub fn draw(self: *Shockwave, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        const pipe = self.pipes.pipeline(p.format_slot) orelse return false;
        const record = hp.payloadAs(Record, payload);
        return hp.drawFullscreen(p, pipe, std.mem.asBytes(record));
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

    pub fn accept(self: *Scanline, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) anyerror!bool {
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

    pub fn ensure(self: *Scanline, p: *const hp.EnsureParams) anyerror!void {
        try self.pipes.ensure(p, host.shaders.post_scanline, 1, 1, &.{hp.slot_rgba8});
    }

    pub fn draw(self: *Scanline, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        const pipe = self.pipes.pipeline(p.format_slot) orelse return false;
        const record = hp.payloadAs(Record, payload);
        return hp.drawFullscreen(p, pipe, std.mem.asBytes(record));
    }

    pub fn deinit(self: *Scanline, device: hp.Device) void {
        self.pipes.deinit(device);
    }
};
