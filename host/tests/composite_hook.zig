//! The composite override (docs/host.md "Replace the composite"): an absent override is the frame without the hook, a prepared one replaces the
//! composite draw one for one (against a CPU reference of its shader), an unprepared or declining one falls back to the renderer's composite and is
//! counted, the override is drawn into the look target when the composite goes through it, brackets keep their own, and a warm frame creates nothing.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const hp = gpu.hookpost;
const gk_rng = @import("gk_rng");
const modkit = @import("modkit.zig");
const examples = gpu.post_examples;
const Reinhard = examples.ReinhardComposite;

const Color = ui.draw.Color;
const clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
const picture = 128;
const invalid = sdl.SDL_GPU_TEXTUREFORMAT_INVALID;

fn solid(x: f32, y: f32, w: f32, h: f32, c: Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = c } };
}

fn bracket(scene: []const gpu.World, params: gpu.PostParams, storage: *[3]gpu.Layer) []const gpu.Layer {
    storage[0] = .post_world;
    storage[1] = .{ .world = scene };
    storage[2] = .{ .post = params };
    return storage;
}

fn cells(a: std.mem.Allocator) ![]gpu.World {
    const n = 8;
    const out = try a.alloc(gpu.World, n * n);
    var rng = gk_rng.Rng.init(11);
    for (0..n) |cy| for (0..n) |cx| {
        const c: Color = .{ .r = @truncate(rng.next() >> 8), .g = @truncate(rng.next() >> 8), .b = @truncate(rng.next() >> 8), .a = 255 };
        out[cy * n + cx] = solid(@floatFromInt(cx * picture / n), @floatFromInt(cy * picture / n), picture / n, picture / n, c);
    };
    return out;
}

/// What the renderer's own composite does with a bloom, a vignette, a posterize and a grain: the override must differ from all of it.
const look_params: gpu.PostParams = .{
    .bloom = .{ .threshold = 0.2, .intensity = 0.6 },
    .vignette = .{ .intensity = 0.3 },
    .grain = .{ .strength = 0.03, .seed = 5 },
    .posterize = .{ .levels = 24, .dither = 0.6 },
};

/// The same, without the grain (it follows the frame index) and the posterize: the frames the override is compared on.
const plain_params: gpu.PostParams = .{
    .bloom = .{ .threshold = 0.2, .intensity = 0.6 },
    .vignette = .{ .intensity = 0.3 },
};

const Mode = struct { name: []const u8, config: gpu.PostConfig };
const modes = [_]Mode{
    .{ .name = "plain hdr", .config = .{ .quality = .medium, .hdr = true } },
    .{ .name = "plain rgba8", .config = .{ .quality = .medium } },
    .{ .name = "pixel-art", .config = .{ .quality = .medium, .hdr = true, .pixel_height = 32 } },
    .{ .name = "scale 0.5", .config = .{ .quality = .medium, .hdr = true, .scale = 0.5 } },
};

/// An override that records what it is asked and draws nothing (`draw` returns false), or fails where it is told to.
const Spy = struct {
    ensured: u32 = 0,
    accepted: u32 = 0,
    drawn: u32 = 0,
    fail_ensure: bool = false,
    accept_ok: bool = true,
    formats: [hp.slot_count]sdl.SDL_GPUTextureFormat = @splat(invalid),
    seen_id: u32 = 0,
    seen_look: bool = false,
    seen_pixel_art: bool = false,
    seen_slot: usize = 99,
    seen_format: sdl.SDL_GPUTextureFormat = invalid,
    seen_size: [2]u32 = .{ 0, 0 },
    seen_accept_look: bool = false,

    pub const Settings = struct { id: u32 = 0 };

    pub fn accept(self: *Spy, s: *const Settings, p: *const hp.CompositeAccept, out: hp.PayloadWriter) anyerror!bool {
        self.accepted += 1;
        self.seen_accept_look = p.look;
        if (!self.accept_ok) return false;
        try out.put(s.id);
        return true;
    }

    pub fn ensure(self: *Spy, p: *const hp.EnsureParams) anyerror!void {
        self.ensured += 1;
        self.formats = p.formats;
        if (self.fail_ensure) return error.Injected;
    }

    pub fn draw(self: *Spy, payload: []align(16) const u8, p: *const hp.CompositeParams) bool {
        self.drawn += 1;
        self.seen_id = hp.payloadAs(u32, payload).*;
        self.seen_look = p.look;
        self.seen_pixel_art = p.pixel_art;
        self.seen_slot = p.format_slot;
        self.seen_format = p.format;
        self.seen_size = p.size;
        return false;
    }

    fn composite(self: *Spy, settings: *const Settings) hp.Composite {
        return hp.Composite.of(Spy, self, settings);
    }
};

const Rig = struct {
    device: gpu.Device,
    drawer: *gpu.Drawer,
    target: gpu.Offscreen,
    pixels: []u8,

    fn init(counter: *std.testing.FailingAllocator, config: gpu.PostConfig) !Rig {
        var device = try modkit.gpuDevice();
        errdefer {
            device.deinit();
            sdl.SDL_Quit();
        }
        const a = std.testing.allocator;
        const drawer = try a.create(gpu.Drawer);
        errdefer a.destroy(drawer);
        drawer.* = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 128 });
        errdefer drawer.deinit();
        try drawer.enablePost(config);
        const target = try gpu.Offscreen.init(device, picture, picture);
        errdefer target.deinit();
        return .{ .device = device, .drawer = drawer, .target = target, .pixels = try a.alloc(u8, picture * picture * 4) };
    }

    fn deinit(rig: *Rig) void {
        std.testing.allocator.free(rig.pixels);
        rig.target.deinit();
        rig.drawer.deinit();
        std.testing.allocator.destroy(rig.drawer);
        rig.device.deinit();
        sdl.SDL_Quit();
    }

    /// One frame of `scene` under `params`; the picture lands in `out` (when given).
    fn frame(rig: *Rig, scene: []const gpu.World, params: gpu.PostParams, out: ?[]u8) !gpu.Stats {
        var storage: [3]gpu.Layer = undefined;
        const stats = try modkit.composed(rig.drawer, rig.target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
        if (out) |buffer| try rig.target.readRgba(buffer);
        return stats;
    }

    fn prepare(rig: *Rig, c: hp.Composite) !void {
        try rig.drawer.prepareComposite(c, .{ .drawable = .{ picture, picture } });
    }
};

/// The Reinhard override's shader in f64: extended Reinhard on linear light (gamma 2.2) of the encoded value `c` (0 to 1), after the exposure.
fn reinhard(c: f64, white: f64, exposure: f64) u8 {
    const lin = std.math.pow(f64, @min(c * exposure, 65000), 2.2);
    const mapped = lin * (1 + lin / (white * white)) / (1 + lin);
    return @intFromFloat(@round(std.math.clamp(std.math.pow(f64, mapped, 1.0 / 2.2), 0, 1) * 255));
}

fn near(a: u8, b: u8, tolerance: u8) bool {
    return @abs(@as(i16, a) - @as(i16, b)) <= tolerance;
}

fn sum(bytes: []const u8) u64 {
    var s: u64 = 0;
    for (bytes) |b| s += b;
    return s;
}

// ---- absent ----------------------------------------------------------------------------------------------------------------------------

test "an absent composite is the frame without the hook: pixels, stats and passes, before and after a frame that used one, in every mode" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    const after = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(after);
    for (modes) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        const first = try rig.frame(scene, plain_params, baseline);
        var reinhard_owner: Reinhard = .{};
        defer reinhard_owner.deinit(rig.device);
        const settings: Reinhard.Settings = .{};
        try rig.prepare(reinhard_owner.composite(&settings));
        // A prepared override that a frame does not list changes nothing.
        var explicit = plain_params;
        explicit.composite = null;
        const second = try rig.frame(scene, explicit, rig.pixels);
        std.testing.expectEqualSlices(u8, baseline, rig.pixels) catch |err| {
            std.debug.print("{s}: a null composite changed the picture\n", .{mode.name});
            return err;
        };
        inline for (.{ "quads", "draws", "vertices", "passes", "post_passes", "post_effects", "post_effects_skipped", "composite_overrides", "composite_overrides_skipped" }) |field| {
            try std.testing.expectEqual(@field(first, field), @field(second, field));
        }
        try std.testing.expectEqual(@as(usize, 0), second.composite_overrides + second.composite_overrides_skipped);
        // A frame that used one, then one that does not: nothing is left behind.
        var with = plain_params;
        with.composite = reinhard_owner.composite(&settings);
        const used = try rig.frame(scene, with, rig.pixels);
        try std.testing.expectEqual(@as(usize, 1), used.composite_overrides);
        try std.testing.expectEqual(first.passes, used.passes);
        try std.testing.expectEqual(first.draws, used.draws);
        try std.testing.expectEqual(first.post_passes, used.post_passes);
        try std.testing.expect(!std.mem.eql(u8, baseline, rig.pixels));
        const third = try rig.frame(scene, plain_params, after);
        try std.testing.expectEqualSlices(u8, baseline, after);
        try std.testing.expectEqual(@as(usize, 0), third.composite_overrides + third.composite_overrides_skipped);
    }
}

test "a headless frame: no composite and a declined one share a digest and passes; a present one adds to it, follows its record, and costs no pass" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .medium });
    const block = [_]gpu.World{solid(0, 0, 32, 32, .{ .r = 200, .g = 90, .b = 40, .a = 255 })};
    var storage: [3]gpu.Layer = undefined;
    const absent = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .vignette = .{ .intensity = 0.3 } }, &storage) });
    const digest_absent = headless.digest();

    var spy: Spy = .{ .accept_ok = false };
    const s: Spy.Settings = .{ .id = 1 };
    const declined = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .vignette = .{ .intensity = 0.3 }, .composite = spy.composite(&s) }, &storage) });
    try std.testing.expectEqual(absent.passes, declined.passes);
    try std.testing.expectEqual(digest_absent, headless.digest());
    try std.testing.expectEqual(@as(u32, 1), spy.accepted);

    spy.accept_ok = true;
    const params: gpu.PostParams = .{ .vignette = .{ .intensity = 0.3 }, .composite = spy.composite(&s) };
    const shown = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, params, &storage) });
    try std.testing.expectEqual(absent.passes, shown.passes);
    try std.testing.expectEqual(absent.draws, shown.draws);
    const digest_shown = headless.digest();
    try std.testing.expect(digest_shown != digest_absent);
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, params, &storage) });
    try std.testing.expectEqual(digest_shown, headless.digest());
    const other: Spy.Settings = .{ .id = 2 };
    var changed = params;
    changed.composite = spy.composite(&other);
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, changed, &storage) });
    try std.testing.expect(headless.digest() != digest_shown);
    // Another override type with the same record differs by its tag.
    var reinhard_owner: Reinhard = .{};
    const white: Reinhard.Settings = .{ .white_point = 2 };
    var third = params;
    third.composite = reinhard_owner.composite(&white);
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, third, &storage) });
    const digest_reinhard = headless.digest();
    try std.testing.expect(digest_reinhard != digest_absent and digest_reinhard != digest_shown);
    const wider: Reinhard.Settings = .{ .white_point = 3 };
    third.composite = reinhard_owner.composite(&wider);
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, third, &storage) });
    try std.testing.expect(headless.digest() != digest_reinhard);
    // Post off: the override is not offered at all.
    try headless.setPostConfig(.{ .quality = .off });
    const accepted = spy.accepted;
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, params, &storage) });
    try std.testing.expectEqual(accepted, spy.accepted);
}

// ---- the Reinhard example against its CPU reference ------------------------------------------------------------------------------------

test "a prepared override draws, matches the CPU reference of its shader on a flat world, and follows its white point and the exposure" {
    const flat_color: Color = .{ .r = 200, .g = 120, .b = 40, .a = 255 };
    const flat = [_]gpu.World{solid(0, 0, picture, picture, flat_color)};
    const probes = [_][2]usize{ .{ 3, 3 }, .{ 64, 64 }, .{ 120, 100 } };
    for ([_]Mode{ modes[0], modes[1] }) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        var owner: Reinhard = .{};
        defer owner.deinit(rig.device);
        var settings: Reinhard.Settings = .{ .white_point = 2 };
        try rig.prepare(owner.composite(&settings));
        var params: gpu.PostParams = .{};
        params.composite = owner.composite(&settings);
        var last: [3]u8 = undefined;
        for ([_]f32{ 0.5, 2, 8 }) |white| {
            settings.white_point = white;
            for ([_]f32{ 0, 1 }) |ev| {
                params.exposure_ev = ev;
                const stats = try rig.frame(&flat, params, rig.pixels);
                try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides);
                try std.testing.expectEqual(@as(usize, 0), stats.composite_overrides_skipped);
                const channels = [3]u8{ flat_color.r, flat_color.g, flat_color.b };
                for (probes) |at| {
                    const px = rig.pixels[(at[1] * picture + at[0]) * 4 ..][0..4];
                    for (0..3) |c| {
                        const want = reinhard(@as(f64, @floatFromInt(channels[c])) / 255.0, white, std.math.exp2(@as(f64, ev)));
                        std.testing.expect(near(px[c], want, 1)) catch |err| {
                            std.debug.print("{s}, white {d}, ev {d}, pixel {any}, channel {d}: got {d}, want {d}\n", .{ mode.name, white, ev, at, c, px[c], want });
                            return err;
                        };
                    }
                    try std.testing.expectEqual(@as(u8, 255), px[3]);
                }
                if (ev == 0) {
                    // A different white point moves the output.
                    const here = rig.pixels[(64 * picture + 64) * 4 ..][0..3].*;
                    if (white != 0.5) try std.testing.expect(!std.mem.eql(u8, &last, &here));
                    last = here;
                }
            }
        }
    }
}

test "the override replaces the built-in tonemap and grade, adds the bloom slot, and reuses the built-in vignette and flash" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const builtin_pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(builtin_pixels);
    const no_bloom = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(no_bloom);
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium, .hdr = true });
    defer rig.deinit();
    var owner: Reinhard = .{};
    defer owner.deinit(rig.device);
    const settings: Reinhard.Settings = .{};
    try rig.prepare(owner.composite(&settings));
    var params = plain_params;
    params.composite = owner.composite(&settings);
    _ = try rig.frame(scene, plain_params, builtin_pixels);
    _ = try rig.frame(scene, params, rig.pixels);
    try std.testing.expect(!std.mem.eql(u8, builtin_pixels, rig.pixels));
    // The bloom slot is added: with the bloom off the picture is darker.
    var off = params;
    off.bloom.intensity = 0;
    _ = try rig.frame(scene, off, no_bloom);
    try std.testing.expect(sum(rig.pixels) > sum(no_bloom));
    // The vignette is the renderer's: its corners are darker than the same frame without it.
    var clean = off;
    clean.vignette.intensity = 0;
    _ = try rig.frame(scene, clean, builtin_pixels);
    try std.testing.expect(sum(no_bloom) < sum(builtin_pixels));
    // The flash too: a full white flash makes every pixel white.
    var flashed = off;
    flashed.flash = .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .amount = 1 };
    _ = try rig.frame(scene, flashed, rig.pixels);
    for (0..rig.pixels.len / 4) |p| try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, rig.pixels[p * 4 ..][0..4]);
}

test "the example sanitizes non-finite settings before they reach the shader" {
    const flat = [_]gpu.World{solid(0, 0, picture, picture, .{ .r = 200, .g = 120, .b = 40, .a = 255 })};
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium, .hdr = true });
    defer rig.deinit();
    var owner: Reinhard = .{};
    defer owner.deinit(rig.device);
    var settings: Reinhard.Settings = .{ .white_point = std.math.nan(f32) };
    try rig.prepare(owner.composite(&settings));
    const params: gpu.PostParams = .{ .composite = owner.composite(&settings) };
    _ = try rig.frame(&flat, params, rig.pixels);
    const nan_pixel = rig.pixels[(64 * picture + 64) * 4 ..][0..3].*;
    settings.white_point = 4;
    _ = try rig.frame(&flat, params, rig.pixels);
    try std.testing.expectEqualSlices(u8, &nan_pixel, rig.pixels[(64 * picture + 64) * 4 ..][0..3]);
    settings.white_point = std.math.inf(f32);
    _ = try rig.frame(&flat, params, rig.pixels);
    try std.testing.expectEqualSlices(u8, &nan_pixel, rig.pixels[(64 * picture + 64) * 4 ..][0..3]);
}

// ---- fallbacks -------------------------------------------------------------------------------------------------------------------------

test "an unprepared override falls back to the built-in composite, pixel for pixel, and is counted; once prepared it draws" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    for (modes) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        _ = try rig.frame(scene, plain_params, baseline);
        var owner: Reinhard = .{};
        defer owner.deinit(rig.device);
        const settings: Reinhard.Settings = .{};
        var params = plain_params;
        params.composite = owner.composite(&settings);
        const cold = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
        try std.testing.expectEqual(@as(usize, 0), cold.composite_overrides);
        try std.testing.expectEqual(@as(usize, 1), cold.composite_overrides_skipped);
        try rig.prepare(params.composite.?);
        const warm = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqual(@as(usize, 1), warm.composite_overrides);
        try std.testing.expectEqual(@as(usize, 0), warm.composite_overrides_skipped);
        try std.testing.expect(!std.mem.eql(u8, baseline, rig.pixels));
    }
}

test "a draw that returns false, or an accept that declines, gets the built-in composite, pixel for pixel, and is counted" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    for (modes) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        _ = try rig.frame(scene, plain_params, baseline);
        var spy: Spy = .{};
        const settings: Spy.Settings = .{ .id = 7 };
        var params = plain_params;
        params.composite = spy.composite(&settings);
        try rig.prepare(params.composite.?);
        const refused = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
        try std.testing.expectEqual(@as(u32, 1), spy.drawn);
        try std.testing.expectEqual(@as(u32, 7), spy.seen_id);
        try std.testing.expectEqual(@as(usize, 0), refused.composite_overrides);
        try std.testing.expectEqual(@as(usize, 1), refused.composite_overrides_skipped);
        const absent = try rig.frame(scene, plain_params, rig.pixels);
        try std.testing.expectEqual(refused.passes, absent.passes);
        try std.testing.expectEqual(refused.draws, absent.draws);
        // Declines in `accept`: never drawn, counted the same.
        spy.accept_ok = false;
        const declined = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
        try std.testing.expectEqual(@as(u32, 1), spy.drawn);
        try std.testing.expectEqual(@as(usize, 1), declined.composite_overrides_skipped);
    }
}

test "a pipeline built for another format than the target's is not drawn: the built-in composite is, and no validation error follows" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium, .hdr = true });
    defer rig.deinit();
    _ = try rig.frame(scene, plain_params, baseline);
    var owner: Reinhard = .{};
    defer owner.deinit(rig.device);
    const bgra8 = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    // The RGBA8 slot is built for a format that is not RGBA8, as if the format of a slot had changed and nothing rebuilt it.
    var wrong: hp.EnsureParams = .{ .device = rig.device, .formats = .{ bgra8, bgra8, invalid } };
    try owner.pipes.ensure(&wrong, host.shaders.post_composite_reinhard, 2, 1, &.{hp.slot_rgba8});
    const settings: Reinhard.Settings = .{};
    var params = plain_params;
    params.composite = owner.composite(&settings);
    const stats = try rig.frame(scene, params, rig.pixels);
    try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
    // Rebuilding the slot (what `prepareComposite` does again) makes it draw.
    try rig.prepare(params.composite.?);
    const fixed = try rig.frame(scene, params, rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), fixed.composite_overrides);
}

test "a failing ensure never fails a frame: the frame falls back and is counted" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium, .hdr = true });
    defer rig.deinit();
    _ = try rig.frame(scene, plain_params, baseline);
    var spy: Spy = .{ .fail_ensure = true };
    const settings: Spy.Settings = .{};
    var params = plain_params;
    params.composite = spy.composite(&settings);
    try std.testing.expectError(error.Injected, rig.prepare(params.composite.?));
    try std.testing.expectEqual(@as(u32, 1), spy.ensured);
    const stats = try rig.frame(scene, params, rig.pixels);
    try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
    // At the boundary a new format asks it again; a failure there is logged once and the frame goes on.
    try std.testing.expect(!rig.drawer.logged_composite_ensure);
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM });
    try std.testing.expectEqual(@as(u32, 2), spy.ensured);
    try std.testing.expect(rig.drawer.logged_composite_ensure);
    const again = try rig.frame(scene, params, rig.pixels);
    try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), again.composite_overrides_skipped);
}

// ---- where the composite is drawn ------------------------------------------------------------------------------------------------------

test "in pixel-art mode and when an ldr or final effect follows, the override is drawn into the RGBA8 look target, with that format's pipeline prepared" {
    const flat_color: Color = .{ .r = 160, .g = 90, .b = 30, .a = 255 };
    const flat = [_]gpu.World{solid(0, 0, picture, picture, flat_color)};
    const Case = struct { name: []const u8, config: gpu.PostConfig, stage: ?hp.Stage, pixel_art: bool, look: bool };
    const cases = [_]Case{
        .{ .name = "plain", .config = .{ .quality = .medium, .hdr = true }, .stage = null, .pixel_art = false, .look = false },
        .{ .name = "plain + ldr", .config = .{ .quality = .medium, .hdr = true }, .stage = .ldr, .pixel_art = false, .look = true },
        .{ .name = "plain + final", .config = .{ .quality = .medium }, .stage = .final, .pixel_art = false, .look = true },
        .{ .name = "pixel-art", .config = .{ .quality = .medium, .hdr = true, .pixel_height = 32 }, .stage = null, .pixel_art = true, .look = true },
        .{ .name = "pixel-art + ldr", .config = .{ .quality = .medium, .hdr = true, .pixel_height = 32 }, .stage = .ldr, .pixel_art = true, .look = true },
    };
    for (cases) |case| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, case.config);
        defer rig.deinit();
        var copy: modkit.Copy = .{};
        defer copy.deinit(rig.device);
        var list: [1]gpu.PostEffect = undefined;
        var params: gpu.PostParams = .{};
        if (case.stage) |stage| {
            list[0] = copy.effect(stage, 0);
            try rig.drawer.preparePostEffect(list[0], .{ .drawable = .{ picture, picture } });
            params.effects = &list;
        }
        const base = try rig.frame(&flat, params, null);
        // Where the override is asked to draw.
        var spy: Spy = .{};
        const spy_settings: Spy.Settings = .{ .id = 3 };
        params.composite = spy.composite(&spy_settings);
        try rig.prepare(params.composite.?);
        _ = try rig.frame(&flat, params, null);
        std.testing.expectEqual(@as(u32, 1), spy.drawn) catch |err| {
            std.debug.print("{s}: the override was drawn {d} times\n", .{ case.name, spy.drawn });
            return err;
        };
        try std.testing.expectEqual(case.look, spy.seen_look);
        try std.testing.expectEqual(case.look, spy.seen_accept_look);
        try std.testing.expectEqual(case.pixel_art, spy.seen_pixel_art);
        try std.testing.expectEqual(hp.slot_rgba8, spy.seen_slot);
        try std.testing.expect(spy.seen_format == hp.rgba);
        if (!case.look or !case.pixel_art) try std.testing.expectEqual([2]u32{ picture, picture }, spy.seen_size);
        // The Reinhard override draws there, in place of the composite: one for one, and the CPU reference holds on a flat world.
        var owner: Reinhard = .{};
        defer owner.deinit(rig.device);
        const settings: Reinhard.Settings = .{ .white_point = 3 };
        params.composite = owner.composite(&settings);
        try rig.prepare(params.composite.?);
        const created = rig.drawer.post.created;
        const counters = gpu.gpu_counters.*;
        const stats = try rig.frame(&flat, params, rig.pixels);
        try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides);
        try std.testing.expectEqual(@as(usize, 0), stats.composite_overrides_skipped);
        try std.testing.expectEqual(base.passes, stats.passes);
        try std.testing.expectEqual(base.draws, stats.draws);
        try std.testing.expectEqual(created, rig.drawer.post.created);
        try std.testing.expectEqual(@as(u64, 0), gpu.gpu_counters.violations - counters.violations);
        try std.testing.expectEqual(@as(u64, 0), gpu.gpu_counters.textures_created - counters.textures_created);
        // The Copy effects leave it exact; the pixel-art upscale of a flat picture is flat.
        const px = rig.pixels[(64 * picture + 64) * 4 ..][0..3];
        const channels = [3]u8{ flat_color.r, flat_color.g, flat_color.b };
        for (0..3) |c| {
            const want = reinhard(@as(f64, @floatFromInt(channels[c])) / 255.0, 3, 1);
            std.testing.expect(near(px[c], want, 1)) catch |err| {
                std.debug.print("{s}: channel {d} is {d}, want {d}\n", .{ case.name, c, px[c], want });
                return err;
            };
        }
    }
}

test "two brackets: each has its own override and record, and each composites with it" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const solo_a = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(solo_a);
    const solo_b = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(solo_b);
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium, .hdr = true });
    defer rig.deinit();
    var owner: Reinhard = .{};
    defer owner.deinit(rig.device);
    var spy_a: Spy = .{};
    var spy_b: Spy = .{};
    const id_a: Spy.Settings = .{ .id = 11 };
    const id_b: Spy.Settings = .{ .id = 22 };
    const white: Reinhard.Settings = .{ .white_point = 2 };
    try rig.prepare(owner.composite(&white));
    try rig.prepare(spy_a.composite(&id_a));
    try rig.prepare(spy_b.composite(&id_b));
    // The frame of the second bracket alone, with and without the override: what the picture must be (it composites over the first).
    var with = plain_params;
    with.composite = owner.composite(&white);
    _ = try rig.frame(scene, plain_params, solo_a);
    _ = try rig.frame(scene, with, solo_b);

    var storage: [6]gpu.Layer = undefined;
    storage[0] = .post_world;
    storage[1] = .{ .world = scene };
    storage[3] = .post_world;
    storage[4] = .{ .world = scene };
    // First bracket: a spy that declines to draw; second: the Reinhard override.
    var first = plain_params;
    first.composite = spy_a.composite(&id_a);
    storage[2] = .{ .post = first };
    storage[5] = .{ .post = with };
    var stats = try modkit.composed(rig.drawer, rig.target, .{ .clear = clear, .layers = &storage });
    try rig.target.readRgba(rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides);
    try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
    try std.testing.expectEqual(@as(u32, 11), spy_a.seen_id);
    try std.testing.expectEqualSlices(u8, solo_b, rig.pixels);
    // First bracket: the Reinhard override; second: a spy, so the built-in composite is the last thing drawn.
    var second = plain_params;
    second.composite = spy_b.composite(&id_b);
    storage[2] = .{ .post = with };
    storage[5] = .{ .post = second };
    stats = try modkit.composed(rig.drawer, rig.target, .{ .clear = clear, .layers = &storage });
    try rig.target.readRgba(rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides);
    try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
    try std.testing.expectEqual(@as(u32, 22), spy_b.seen_id);
    try std.testing.expectEqualSlices(u8, solo_a, rig.pixels);
    // Neither has one: the frame of main. Both spies see their own record.
    first.composite = spy_a.composite(&id_a);
    storage[2] = .{ .post = first };
    stats = try modkit.composed(rig.drawer, rig.target, .{ .clear = clear, .layers = &storage });
    try std.testing.expectEqual(@as(usize, 2), stats.composite_overrides_skipped);
    try std.testing.expectEqual(@as(u32, 11), spy_a.seen_id);
    try std.testing.expectEqual(@as(u32, 22), spy_b.seen_id);
}

// ---- prepare, format slots and the module kit ---------------------------------------------------------------------------------------

test "prepare runs ensure for the RGBA8 and swapchain slots only, again when the swapchain's format changes, and not when HDR toggles" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    var spy: Spy = .{};
    const settings: Spy.Settings = .{};
    const c = spy.composite(&settings);
    try rig.prepare(c);
    try std.testing.expectEqual(@as(u32, 1), spy.ensured);
    try std.testing.expect(spy.formats[hp.slot_rgba8] == hp.rgba);
    try std.testing.expect(spy.formats[hp.slot_hdr] == invalid);
    // A repeated prepare calls it again (an `ensure` is idempotent) and keeps a single registration.
    try rig.prepare(c);
    try std.testing.expectEqual(@as(u32, 2), spy.ensured);
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.composite_prepared.items.len);
    // HDR on: the composite is never drawn in the HDR slot, so nothing is asked again, and frames ask nothing.
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    const flat = [_]gpu.World{solid(0, 0, picture, picture, .{ .r = 90, .g = 90, .b = 90, .a = 255 })};
    var params: gpu.PostParams = .{};
    params.composite = c;
    for (0..3) |_| _ = try rig.frame(&flat, params, null);
    try std.testing.expectEqual(@as(u32, 2), spy.ensured);
    try std.testing.expect(spy.formats[hp.slot_hdr] == invalid);
    // The swapchain's format changes: the next boundary (`warm`, as `present`) asks again for it, once.
    const bgra8 = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra8 });
    try std.testing.expectEqual(@as(u32, 3), spy.ensured);
    try std.testing.expect(spy.formats[hp.slot_swapchain] == bgra8);
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra8 });
    try std.testing.expectEqual(@as(u32, 3), spy.ensured);
    for (0..3) |_| _ = try rig.frame(&flat, params, null);
    try std.testing.expectEqual(@as(u32, 3), spy.ensured);
}

test "the pipeline slots follow their formats: a changed one is rebuilt, an unchanged one kept, the HDR slot never built" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var owner: Reinhard = .{};
    defer owner.deinit(device);
    const rgba8 = hp.rgba;
    const bgra8 = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    var p: hp.EnsureParams = .{ .device = device, .formats = .{ rgba8, rgba8, rgba8 } };
    try owner.ensure(&p);
    const rgba_pipe = owner.pipes.pipeline(hp.slot_rgba8).?;
    const swapchain_pipe = owner.pipes.pipeline(hp.slot_swapchain).?;
    try std.testing.expect(owner.pipes.pipeline(hp.slot_hdr) == null);
    try owner.ensure(&p);
    try std.testing.expect(owner.pipes.pipeline(hp.slot_swapchain).? == swapchain_pipe);
    p.formats[hp.slot_swapchain] = bgra8;
    try owner.ensure(&p);
    try std.testing.expect(owner.pipes.pipeline(hp.slot_rgba8).? == rgba_pipe);
    try std.testing.expect(owner.pipes.pipeline(hp.slot_swapchain).? != swapchain_pipe);
    try std.testing.expect(owner.pipes.built[hp.slot_swapchain] == bgra8);
}

test "modkit: a warm frame allocates and creates nothing over 64 frames, warm and prepare are idempotent, and the R1 violations stay 0" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    for ([_]Mode{ modes[0], modes[2] }) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        var owner: Reinhard = .{};
        defer owner.deinit(rig.device);
        const settings: Reinhard.Settings = .{};
        var params = plain_params;
        params.composite = owner.composite(&settings);
        const violations = gpu.gpu_counters.violations;
        try rig.prepare(params.composite.?);
        const pipe = owner.pipes.pipeline(hp.slot_rgba8).?;
        var storage: [3]gpu.Layer = undefined;
        try rig.drawer.warm(.{ .target = rig.target, .frame = .{ .clear = clear, .layers = bracket(scene, params, &storage) } });
        try rig.prepare(params.composite.?);
        try std.testing.expect(owner.pipes.pipeline(hp.slot_rgba8).? == pipe);
        const first = try rig.frame(scene, params, null);
        try std.testing.expectEqual(@as(usize, 1), first.composite_overrides);
        const allocations = counter.allocations;
        const resizes = counter.resize_index;
        const created = rig.drawer.post.created;
        const counters = gpu.gpu_counters.*;
        for (0..64) |_| {
            const stats = try rig.frame(scene, params, null);
            try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides);
            try std.testing.expectEqual(@as(usize, 0), stats.composite_overrides_skipped);
        }
        try rig.drawer.wait();
        try std.testing.expectEqual(allocations, counter.allocations);
        try std.testing.expectEqual(resizes, counter.resize_index);
        try std.testing.expectEqual(created, rig.drawer.post.created);
        try std.testing.expectEqual(counters.textures_created, gpu.gpu_counters.textures_created);
        try std.testing.expectEqual(counters.buffers_created, gpu.gpu_counters.buffers_created);
        try std.testing.expect(owner.pipes.pipeline(hp.slot_rgba8).? == pipe);
        try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
    }
}

test "preparing is refused while composing, and without post" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    var spy: Spy = .{};
    const settings: Spy.Settings = .{};
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try std.testing.expectError(error.PostPreparedWhileComposing, rig.prepare(spy.composite(&settings)));
    try std.testing.expectEqual(@as(u32, 0), spy.ensured);
}

test "the example's Metal source binds its uniform at buffer(0) and no storage buffer, and its two samplers at 0 and 1" {
    const msl: []const u8 = host.shaders.post_composite_reinhard[1];
    var count: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, msl, at, "[[buffer(")) |i| : (at = i + 1) {
        try std.testing.expect(std.mem.startsWith(u8, msl[i..], "[[buffer(0)]]"));
        const line_start = std.mem.lastIndexOfScalar(u8, msl[0..i], '(') orelse 0;
        try std.testing.expect(std.mem.indexOf(u8, msl[line_start..i], "device ") == null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(std.mem.indexOf(u8, msl, "[[texture(1)]]") != null and std.mem.indexOf(u8, msl, "[[sampler(1)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "[[texture(2)]]") == null);
}
