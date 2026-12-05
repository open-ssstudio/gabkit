//! The renderer's bloom as a post effect (docs/host.md "Post-processing hooks", "The built-in bloom and depth of field"), written against the
//! public hook files only (`hook.zig`, `hookpost.zig`): what `PostParams.bloom` appends, and what a game can use directly to retune it or
//! replace it with its own effect. It runs at `hdr_scene` after every other effect there (`order`), builds its levels in `resize`, draws the
//! prefilter and the downsamples, then the additive upsamples (the pass list of the fixed bloom chain, pass for pass), and fills the bloom slot
//! the composite adds. It never writes the chain's picture (`passthrough`).
const std = @import("std");
const host = @import("../../../root.zig");
const sdl = host.sdl;
const hp = @import("../hookpost.zig");

/// Levels the chain can have at most.
pub const max_mips = 6;

/// Size of level `i` for a world target of `w` x `h`: half per level, rounded up, at least 1.
pub fn mipSize(w: u32, h: u32, i: usize) [2]u32 {
    const shift: u5 = @intCast(i + 1);
    const round: u32 = (@as(u32, 1) << shift) - 1;
    return .{ @max(1, (w + round) >> shift), @max(1, (h + round) >> shift) };
}

/// Layout of the `Params` blocks in post-down.frag (texel, threshold) and post-up.frag (texel, with the scatter in z).
const Uniform = extern struct {
    texel: [4]f32,
    threshold: [4]f32,
};

pub const Bloom = struct {
    down_first: hp.FullscreenPipes = .{},
    down: hp.FullscreenPipes = .{},
    up: hp.FullscreenPipes = .{ .blend = hp.additive_blend },
    mips: [max_mips]?*sdl.SDL_GPUTexture = @splat(null),
    /// The levels made, and the world target's size and format they were made for.
    mip_count: u8 = 0,
    size: [2]u32 = .{ 0, 0 },
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    /// The most levels any entry of the frame asked for (`accept`; `AcceptParams.frame` says when a new frame starts), so two entries or brackets with
    /// different `levels` all draw. `resize` makes `@max(wanted, floor)` levels.
    wanted: u8 = 0,
    last_frame: u64 = std.math.maxInt(u64),
    /// Levels kept whether or not a bracket asks for them this frame: the tier's (`Drawer` sets it for the built-in bloom, so a bloom that
    /// fades in later finds its levels made, and `warm` covers it). 0 for a game-owned `Bloom`, which is not tier-gated: it makes what it is
    /// asked for (a later frame with fewer levels remakes them) and releases them for a size of 0.
    floor: u8 = 0,
    /// Textures made over the owner's life (a resize shows here).
    created: u32 = 0,

    pub const Settings = struct {
        /// Brightest-channel level (0 to 1 and up) above which a pixel feeds the bloom.
        threshold: f32 = 0.8,
        /// Width of the soft knee below the threshold (0 to 1).
        knee: f32 = 0.3,
        /// How strongly the composite adds the blurred highlights: 0 draws nothing, 1 is full strength.
        intensity: f32 = 0,
        /// Weight of each smaller level when it is added into the next larger one.
        scatter: f32 = 0.7,
        /// Levels, 1 to `max_mips` (fewer when the world target is too small for them); 0 draws nothing.
        levels: u8 = 3,
    };

    /// Where the bloom sits among the effects of `hdr_scene`: after all of them, so it sees their output.
    pub const order: i16 = std.math.maxInt(i16);

    const Record = extern struct { threshold: [4]f32, shape: [4]f32, levels: u32, pad: [3]u32 = @splat(0) };

    pub const passthrough = true;

    pub fn effect(owner: *Bloom, settings: *const Settings) hp.PostEffect {
        return hp.effect(Bloom, owner, settings, .hdr_scene, order);
    }

    pub fn accept(self: *Bloom, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        const intensity = hp.clampFinite(s.intensity, 0, 1e6, 0);
        if (intensity <= 0 or p.size[0] == 0 or p.size[1] == 0) return false;
        const limit = std.math.log2_int(u32, @max(1, @min(p.size[0], p.size[1])));
        const levels: u32 = @min(@min(s.levels, max_mips), limit);
        if (levels == 0) return false;
        if (p.frame != self.last_frame) self.wanted = 0;
        self.last_frame = p.frame;
        self.wanted = @max(self.wanted, @as(u8, @intCast(levels)));
        try out.put(Record{
            .threshold = .{ hp.clampFinite(s.threshold, -1e4, 1e4, 0.8), @max(hp.clampFinite(s.knee, 0, 1e4, 0.3), 0.0001), 0, 0 },
            .shape = .{ hp.clampFinite(s.scatter, 0, 1e4, 0.7), intensity, 0, 0 },
            .levels = levels,
        });
        out.declarePasses(2 * levels - 1);
        return true;
    }

    pub fn ensure(self: *Bloom, p: *const hp.EnsureParams) hp.Error!void {
        try self.down_first.ensure(p, host.builtinShader("post_down_first"), 1, 1, &.{hp.slot_rgba8});
        try self.down_first.ensure(p, host.builtinShader("post_down_first_hdr"), 1, 1, &.{hp.slot_hdr});
        try self.down.ensure(p, host.builtinShader("post_down"), 1, 1, &.{ hp.slot_rgba8, hp.slot_hdr });
        try self.up.ensure(p, host.builtinShader("post_up"), 1, 1, &.{ hp.slot_rgba8, hp.slot_hdr });
    }

    /// Makes the levels for the world target's size and format when they are not there already (every level in the world target's format), and
    /// releases them for a size of 0 (`ResizeParams`). The count is `@max(wanted, floor)`, never more than the size allows.
    pub fn resize(self: *Bloom, p: *const hp.ResizeParams) hp.Error!void {
        if (p.size[0] == 0 or p.size[1] == 0) {
            self.releaseLevels(p.device);
            self.wanted = 0;
            return;
        }
        const limit: u8 = @intCast(std.math.log2_int(u32, @max(1, @min(p.size[0], p.size[1]))));
        const count: u8 = @min(@max(self.wanted, self.floor), @min(limit, max_mips));
        if (self.mip_count == count and self.format == p.format and std.mem.eql(u32, &self.size, &p.size)) return;
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        var next: [max_mips]?*sdl.SDL_GPUTexture = @splat(null);
        errdefer for (next) |t| if (t) |texture| sdl.SDL_ReleaseGPUTexture(p.device.handle, texture);
        for (0..count) |i| {
            const s = mipSize(p.size[0], p.size[1], i);
            next[i] = try p.device.image(s[0], s[1], 1, p.format, usage, false);
        }
        self.releaseLevels(p.device);
        self.mips = next;
        self.mip_count = count;
        self.size = p.size;
        self.format = p.format;
        self.created += count;
    }

    pub fn draw(self: *Bloom, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        const record = hp.payloadAs(Record, payload);
        // An effect before this one (a game's, at an earlier `order`) filled the bloom slot: its bloom stands, and this draws nothing.
        if (p.ctx.bloom != null) return false;
        const levels: usize = record.levels;
        if (levels == 0 or levels > self.mip_count or !std.mem.eql(u32, &self.size, &p.size) or self.format != p.format) return false;
        const down_first = self.down_first.pipeline(p.format_slot) orelse return false;
        const down = self.down.pipeline(p.format_slot) orelse return false;
        const up = self.up.pipeline(p.format_slot) orelse return false;
        const w = p.size[0];
        const h = p.size[1];
        for (0..levels) |i| {
            const source = if (i == 0) p.input else self.mips[i - 1].?;
            const s = if (i == 0) [2]u32{ w, h } else mipSize(w, h, i - 1);
            const uniform: Uniform = .{
                .texel = .{ 1 / @as(f32, @floatFromInt(s[0])), 1 / @as(f32, @floatFromInt(s[1])), 0, 0 },
                .threshold = .{ record.threshold[0], record.threshold[1], 0, 0 },
            };
            if (!pass(p, self.mips[i].?, .dont_care, if (i == 0) down_first else down, source, &uniform)) return false;
        }
        var i: usize = levels;
        while (i > 1) {
            i -= 1;
            const s = mipSize(w, h, i);
            const uniform: Uniform = .{
                .texel = .{ 0.5 / @as(f32, @floatFromInt(s[0])), 0.5 / @as(f32, @floatFromInt(s[1])), record.shape[0], 0 },
                .threshold = .{ 0, 0, 0, 0 },
            };
            if (!pass(p, self.mips[i - 1].?, .load, up, self.mips[i].?, &uniform)) return false;
        }
        hp.publishBloom(p, self.mips[0].?, record.shape[1]);
        return true;
    }

    fn pass(p: *const hp.PassParams, target: *sdl.SDL_GPUTexture, load: hp.Load, pipe: *sdl.SDL_GPUGraphicsPipeline, source: *sdl.SDL_GPUTexture, uniform: *const Uniform) bool {
        const render = hp.beginOn(p, target, load) orelse return false;
        defer sdl.SDL_EndGPURenderPass(render);
        sdl.SDL_BindGPUGraphicsPipeline(render, pipe);
        sdl.SDL_BindGPUFragmentSamplers(render, 0, &.{ .texture = source, .sampler = p.linear }, 1);
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, uniform, @sizeOf(Uniform));
        sdl.SDL_DrawGPUPrimitives(render, 3, 1, 0, 0);
        return true;
    }

    /// GPU memory of the levels now.
    pub fn bytes(self: *const Bloom) u64 {
        var total: u64 = 0;
        for (0..self.mip_count) |i| {
            const s = mipSize(self.size[0], self.size[1], i);
            total += hp.textureBytes(s[0], s[1], 1, 1, self.format);
        }
        return total;
    }

    /// Binds the pipelines of `slot` so SDL tracks them (`Drawer.warm`).
    pub fn bindAll(self: *const Bloom, render: *sdl.SDL_GPURenderPass, slot: usize) void {
        self.down_first.bindAll(render, slot);
        self.down.bindAll(render, slot);
        self.up.bindAll(render, slot);
    }

    /// `VTable.warm`: `Drawer.warm` binds the pipelines of the pass's format slot for a game-owned `Bloom` (prepared with
    /// `preparePostEffect`), as it does for the built-in one. After a swapchain format change prepare the effect again first
    /// (`hookpost.WarmParams`).
    pub fn warm(self: *Bloom, p: hp.WarmParams) hp.Error!void {
        self.bindAll(p.pass, p.format_slot);
    }

    /// Releases the levels (the pipelines stay); `resize` makes them again.
    pub fn releaseLevels(self: *Bloom, device: hp.Device) void {
        for (&self.mips) |*m| {
            if (m.*) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            m.* = null;
        }
        self.mip_count = 0;
        self.size = .{ 0, 0 };
        self.format = sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
    }

    pub fn deinit(self: *Bloom, device: hp.Device) void {
        self.releaseLevels(device);
        self.down_first.deinit(device);
        self.down.deinit(device);
        self.up.deinit(device);
    }
};
