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
    /// `accept` returns an error (what a module's own failure, or the record's allocation, looks like).
    accept_error: bool = false,
    formats: [hp.slot_count]sdl.SDL_GPUTextureFormat = @splat(invalid),
    seen_id: u32 = 0,
    seen_look: bool = false,
    seen_pixel_art: bool = false,
    seen_slot: usize = 99,
    seen_format: sdl.SDL_GPUTextureFormat = invalid,
    seen_size: [2]u32 = .{ 0, 0 },
    seen_accept_look: bool = false,
    seen_builtin: ?hp.CompositeLook = null,

    pub const Settings = struct { id: u32 = 0 };

    pub fn accept(self: *Spy, s: *const Settings, p: *const hp.CompositeAccept, out: hp.PayloadWriter) hp.AcceptError!bool {
        self.accepted += 1;
        self.seen_accept_look = p.look;
        if (self.accept_error) return error.OutOfMemory;
        if (!self.accept_ok) return false;
        try out.put(s.id);
        return true;
    }

    pub fn ensure(self: *Spy, p: *const hp.EnsureParams) hp.Error!void {
        self.ensured += 1;
        self.formats = p.formats;
        if (self.fail_ensure) return error.EffectFailed;
    }

    pub fn draw(self: *Spy, payload: []align(16) const u8, p: *const hp.CompositeParams) bool {
        self.drawn += 1;
        self.seen_id = hp.payloadAs(u32, payload).*;
        self.seen_look = p.look;
        self.seen_pixel_art = p.pixel_art;
        self.seen_slot = p.format_slot;
        self.seen_format = p.format;
        self.seen_size = p.size;
        self.seen_builtin = p.builtin;
        return false;
    }

    fn composite(self: *Spy, settings: *const Settings) hp.Composite {
        return hp.Composite.of(Spy, self, settings);
    }
};

/// Another module type, to be prepared at the address of a `Spy`: its `ensure` calls land in `other_ensured`.
var other_ensured: u32 = 0;
const Other = struct {
    pub const Settings = struct { id: u32 = 0 };

    pub fn accept(self: *Other, s: *const Settings, p: *const hp.CompositeAccept, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        _ = p;
        try out.put(s.id);
        return true;
    }

    pub fn ensure(self: *Other, p: *const hp.EnsureParams) hp.Error!void {
        _ = self;
        _ = p;
        other_ensured += 1;
    }

    pub fn draw(self: *Other, payload: []align(16) const u8, p: *const hp.CompositeParams) bool {
        _ = self;
        _ = payload;
        _ = p;
        return false;
    }
};

/// The Reinhard override that draws, leaving its pipeline, samplers and uniform bound on the pass, and then reports that it did not: the renderer's
/// composite must draw over it as if it had never been there.
const Dirty = struct {
    inner: Reinhard = .{},

    pub const Settings = Reinhard.Settings;

    pub fn accept(self: *Dirty, s: *const Settings, p: *const hp.CompositeAccept, out: hp.PayloadWriter) hp.AcceptError!bool {
        return self.inner.accept(s, p, out);
    }

    pub fn ensure(self: *Dirty, p: *const hp.EnsureParams) hp.Error!void {
        return self.inner.ensure(p);
    }

    pub fn draw(self: *Dirty, payload: []align(16) const u8, p: *const hp.CompositeParams) bool {
        _ = self.inner.draw(payload, p);
        return false;
    }
};

const Rig = struct {
    device: gpu.Device,
    drawer: *gpu.Drawer,
    target: gpu.Offscreen,
    pixels: []u8,

    fn init(counter: *std.testing.FailingAllocator, config: ?gpu.PostConfig) !Rig {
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
        if (config) |c| try drawer.enablePost(c);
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

fn smoothstep(a: f32, b: f32, x: f32) f32 {
    const t = std.math.clamp((x - a) / (b - a), 0, 1);
    return t * t * (3 - 2 * t);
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
        defer rig.drawer.releaseComposite(&reinhard_owner);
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
    try headless.prepareComposite(spy.composite(&s));
    defer headless.releaseComposite(&spy);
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
    try headless.prepareComposite(reinhard_owner.composite(&white));
    defer headless.releaseComposite(&reinhard_owner);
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

test "the digest names the bracket: the same override in another bracket is another frame, and an absent one is the frame of main" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .medium });
    const block = [_]gpu.World{solid(0, 0, 32, 32, .{ .r = 200, .g = 90, .b = 40, .a = 255 })};
    var spy: Spy = .{};
    const s: Spy.Settings = .{ .id = 5 };
    try headless.prepareComposite(spy.composite(&s));
    defer headless.releaseComposite(&spy);
    var storage: [6]gpu.Layer = .{ .post_world, .{ .world = &block }, .{ .post = .{} }, .post_world, .{ .world = &block }, .{ .post = .{} } };
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = &storage });
    const none = headless.digest();
    storage[2] = .{ .post = .{ .composite = spy.composite(&s) } };
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = &storage });
    const first = headless.digest();
    storage[2] = .{ .post = .{} };
    storage[5] = .{ .post = .{ .composite = spy.composite(&s) } };
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = &storage });
    const second = headless.digest();
    try std.testing.expect(first != none and second != none and first != second);
    storage[5] = .{ .post = .{} };
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = &storage });
    try std.testing.expectEqual(none, headless.digest());
}

test "a headless drawer keeps the registry too: unprepared and released overrides are the absent frame, a prepared one is the GPU drawer's digest, and the skip is counted on both" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .medium });
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    const block = [_]gpu.World{solid(0, 0, 32, 32, .{ .r = 200, .g = 90, .b = 40, .a = 255 })};
    var storage: [3]gpu.Layer = undefined;
    var owner: Reinhard = .{};
    defer owner.deinit(rig.device);
    var ghost: Reinhard = .{};
    const settings: Reinhard.Settings = .{ .white_point = 2 };
    var with = plain_params;
    with.composite = owner.composite(&settings);

    // The absent frame, on both.
    _ = try headless.prepare(picture, picture, .{ .clear = clear, .layers = bracket(&block, plain_params, &storage) });
    const absent = headless.digest();
    _ = try rig.frame(&block, plain_params, null);
    try std.testing.expectEqual(absent, rig.drawer.frameDigest());

    // Unprepared: skipped and counted on both, and the digest is the absent one on both.
    const cold_headless = try headless.prepare(picture, picture, .{ .clear = clear, .layers = bracket(&block, with, &storage) });
    try std.testing.expectEqual(absent, headless.digest());
    try std.testing.expectEqual(@as(usize, 1), cold_headless.composite_overrides_skipped);
    const cold_gpu = try rig.frame(&block, with, null);
    try std.testing.expectEqual(absent, rig.drawer.frameDigest());
    try std.testing.expectEqual(@as(usize, 1), cold_gpu.composite_overrides_skipped);

    // Prepared: the same digest on both, different from the absent one.
    try headless.prepareComposite(with.composite.?);
    defer headless.releaseComposite(&owner);
    try rig.prepare(with.composite.?);
    defer rig.drawer.releaseComposite(&owner);
    const warm_headless = try headless.prepare(picture, picture, .{ .clear = clear, .layers = bracket(&block, with, &storage) });
    const shown = headless.digest();
    const warm_gpu = try rig.frame(&block, with, null);
    try std.testing.expect(shown != absent);
    try std.testing.expectEqual(shown, rig.drawer.frameDigest());
    try std.testing.expectEqual(@as(usize, 0), warm_headless.composite_overrides_skipped);
    try std.testing.expectEqual(@as(usize, 1), warm_gpu.composite_overrides);

    // Released: the absent digest again, counted on both. (`ghost` was never prepared: the same.)
    headless.releaseComposite(&owner);
    rig.drawer.releaseComposite(&owner);
    const gone_headless = try headless.prepare(picture, picture, .{ .clear = clear, .layers = bracket(&block, with, &storage) });
    try std.testing.expectEqual(absent, headless.digest());
    try std.testing.expectEqual(@as(usize, 1), gone_headless.composite_overrides_skipped);
    const gone_gpu = try rig.frame(&block, with, null);
    try std.testing.expectEqual(absent, rig.drawer.frameDigest());
    try std.testing.expectEqual(@as(usize, 1), gone_gpu.composite_overrides_skipped);
    var never = plain_params;
    never.composite = ghost.composite(&settings);
    _ = try headless.prepare(picture, picture, .{ .clear = clear, .layers = bracket(&block, never, &storage) });
    try std.testing.expectEqual(absent, headless.digest());

    // The same capacity on both.
    var spies: [gpu.Drawer.composite_capacity + 1]Spy = @splat(.{});
    const spy_settings: Spy.Settings = .{};
    defer for (&spies) |*spy| headless.releaseComposite(spy);
    for (spies[0..gpu.Drawer.composite_capacity]) |*spy| try headless.prepareComposite(spy.composite(&spy_settings));
    try std.testing.expectError(error.CompositeRegistryFull, headless.prepareComposite(spies[gpu.Drawer.composite_capacity].composite(&spy_settings)));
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
        defer rig.drawer.releaseComposite(&owner);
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
    defer rig.drawer.releaseComposite(&owner);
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
    defer rig.drawer.releaseComposite(&owner);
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
        defer rig.drawer.releaseComposite(&owner);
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
        defer rig.drawer.releaseComposite(&spy);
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
    defer rig.drawer.releaseComposite(&owner);
    const settings: Reinhard.Settings = .{};
    var params = plain_params;
    params.composite = owner.composite(&settings);
    try rig.prepare(params.composite.?);
    const bgra8 = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    // The RGBA8 slot is rebuilt for a format that is not RGBA8, as if the format of a slot had changed and nothing rebuilt it.
    var wrong: hp.EnsureParams = .{ .device = rig.device, .formats = .{ bgra8, bgra8, invalid } };
    try owner.pipes.ensure(&wrong, host.shaders.post_composite_reinhard, 2, 1, &.{hp.slot_rgba8});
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
    defer rig.drawer.releaseComposite(&spy);
    const settings: Spy.Settings = .{};
    var params = plain_params;
    params.composite = spy.composite(&settings);
    try std.testing.expectError(error.EffectFailed, rig.prepare(params.composite.?));
    try std.testing.expectEqual(@as(u32, 1), spy.ensured);
    const stats = try rig.frame(scene, params, rig.pixels);
    try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
    // At the boundary a new format asks it again; a failure there is logged once and the frame goes on.
    const bgra8 = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    try std.testing.expect(rig.drawer.composite_prepared[0].failed[hp.slot_swapchain] == invalid);
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra8 });
    try std.testing.expectEqual(@as(u32, 2), spy.ensured);
    try std.testing.expect(rig.drawer.composite_prepared[0].failed[hp.slot_swapchain] == bgra8);
    // The same format again asks nothing; another format asks and logs again (per owner and format set).
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra8 });
    try std.testing.expectEqual(@as(u32, 2), spy.ensured);
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM_SRGB });
    try std.testing.expectEqual(@as(u32, 3), spy.ensured);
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
        defer rig.drawer.releaseComposite(&spy);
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
        defer rig.drawer.releaseComposite(&owner);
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
    defer rig.drawer.releaseComposite(&owner);
    var spy_a: Spy = .{};
    var spy_b: Spy = .{};
    defer rig.drawer.releaseComposite(&spy_a);
    defer rig.drawer.releaseComposite(&spy_b);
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
    defer rig.drawer.releaseComposite(&spy);
    const settings: Spy.Settings = .{};
    const c = spy.composite(&settings);
    try rig.prepare(c);
    try std.testing.expectEqual(@as(u32, 1), spy.ensured);
    try std.testing.expect(spy.formats[hp.slot_rgba8] == hp.rgba);
    try std.testing.expect(spy.formats[hp.slot_hdr] == invalid);
    // A repeated prepare calls it again (an `ensure` is idempotent) and keeps a single registration.
    try rig.prepare(c);
    try std.testing.expectEqual(@as(u32, 2), spy.ensured);
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.composite_count);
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
        defer rig.drawer.releaseComposite(&owner);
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

// ---- accept failures, draws that give up, post off -------------------------------------------------------------------------------------

test "an accept that returns an error is a skipped override, not a failed frame; its record is rolled back" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    for ([_]Mode{ modes[0], modes[2] }) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        _ = try rig.frame(scene, plain_params, baseline);
        var spy: Spy = .{ .accept_error = true };
        defer rig.drawer.releaseComposite(&spy);
        const settings: Spy.Settings = .{ .id = 9 };
        var params = plain_params;
        params.composite = spy.composite(&settings);
        try rig.prepare(params.composite.?);
        const failed = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
        try std.testing.expectEqual(@as(u32, 1), spy.accepted);
        try std.testing.expectEqual(@as(u32, 0), spy.drawn);
        try std.testing.expectEqual(@as(usize, 0), failed.composite_overrides);
        try std.testing.expectEqual(@as(usize, 1), failed.composite_overrides_skipped);
        // The next frame is a frame like any other: the failure left nothing behind (the digest is that of a frame with a record, so it is the
        // override that is drawn once `accept` works).
        spy.accept_error = false;
        spy.accept_ok = true;
        const again = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqual(@as(u32, 1), spy.drawn);
        try std.testing.expectEqual(@as(u32, 9), spy.seen_id);
        try std.testing.expectEqual(@as(usize, 1), again.composite_overrides_skipped);
    }
}

test "a draw that binds its own pipeline, samplers and uniform and then returns false leaves the built-in composite pixel-equal to the absent case" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    for (modes) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        const absent = try rig.frame(scene, plain_params, baseline);
        var dirty: Dirty = .{};
        defer dirty.inner.deinit(rig.device);
        defer rig.drawer.releaseComposite(&dirty);
        const settings: Dirty.Settings = .{ .white_point = 1 };
        var params = plain_params;
        params.composite = hp.Composite.of(Dirty, &dirty, &settings);
        try rig.prepare(params.composite.?);
        const stats = try rig.frame(scene, params, rig.pixels);
        std.testing.expectEqualSlices(u8, baseline, rig.pixels) catch |err| {
            std.debug.print("{s}: a draw that gave up left its state in the picture\n", .{mode.name});
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), stats.composite_overrides);
        try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
        try std.testing.expectEqual(absent.passes, stats.passes);
        try std.testing.expectEqual(absent.draws, stats.draws);
    }
}

test "with post off, or a bracket that only lights, an override is dropped and counted; preparing needs post" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var spy: Spy = .{};
    const settings: Spy.Settings = .{};
    // No post at all: `prepareComposite` says so, and a frame with the override counts it skipped.
    {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, null);
        defer rig.deinit();
        try std.testing.expectError(error.PostNotEnabled, rig.prepare(spy.composite(&settings)));
        try std.testing.expectEqual(@as(usize, 0), rig.drawer.composite_count);
        var params: gpu.PostParams = .{};
        params.composite = spy.composite(&settings);
        const stats = try rig.frame(scene, params, null);
        try std.testing.expectEqual(@as(usize, 0), stats.composite_overrides);
        try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
        try std.testing.expectEqual(@as(u32, 0), spy.accepted);
    }
    // Lighting on, post off (the off tier): the bracket runs for its lights only, and the override is dropped and counted.
    {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, .{ .quality = .off });
        defer rig.deinit();
        try rig.drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
        var params: gpu.PostParams = .{};
        params.composite = spy.composite(&settings);
        var storage: [4]gpu.Layer = .{ .post_world, .{ .world = scene }, .{ .lights = .{ .ambient = .{ .r = 80, .g = 80, .b = 80, .a = 255 }, .point = &.{} } }, .{ .post = params } };
        const stats = try modkit.composed(rig.drawer, rig.target, .{ .clear = clear, .layers = &storage });
        try std.testing.expectEqual(@as(usize, 0), stats.composite_overrides);
        try std.testing.expectEqual(@as(usize, 1), stats.composite_overrides_skipped);
        try std.testing.expectEqual(@as(u32, 0), spy.accepted);
    }
}

// ---- the registry ----------------------------------------------------------------------------------------------------------------------

test "release: a released owner is not asked again at a format change, and releasing twice or an unknown owner is harmless" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    var kept: Spy = .{};
    var gone: Spy = .{};
    var never: Spy = .{};
    defer rig.drawer.releaseComposite(&kept);
    const settings: Spy.Settings = .{};
    try rig.prepare(kept.composite(&settings));
    try rig.prepare(gone.composite(&settings));
    try std.testing.expectEqual(@as(usize, 2), rig.drawer.composite_count);
    rig.drawer.releaseComposite(&gone);
    rig.drawer.releaseComposite(&gone);
    rig.drawer.releaseComposite(&never);
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.composite_count);
    const bgra8 = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra8 });
    try std.testing.expectEqual(@as(u32, 2), kept.ensured);
    try std.testing.expectEqual(@as(u32, 1), gone.ensured);
    // Released and prepared again, it is asked again.
    try rig.prepare(gone.composite(&settings));
    try std.testing.expectEqual(@as(u32, 2), gone.ensured);
    rig.drawer.releaseComposite(&gone);
    rig.drawer.releaseComposite(&kept);
    try std.testing.expectEqual(@as(usize, 0), rig.drawer.composite_count);
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM_SRGB });
    try std.testing.expectEqual(@as(u32, 2), kept.ensured);
}

test "a frame that still lists a released override is not offered to it: the renderer's composite draws, pixel for pixel, and it is counted" {
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    for ([_]Mode{ modes[0], modes[2] }) |mode| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, mode.config);
        defer rig.deinit();
        _ = try rig.frame(scene, plain_params, baseline);
        var owner: Reinhard = .{};
        defer owner.deinit(rig.device);
        const settings: Reinhard.Settings = .{};
        var params = plain_params;
        params.composite = owner.composite(&settings);
        try rig.prepare(params.composite.?);
        const live = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqual(@as(usize, 1), live.composite_overrides);
        try std.testing.expect(!std.mem.eql(u8, baseline, rig.pixels));
        // Released, the owner still alive with its pipelines built: it must not draw.
        rig.drawer.releaseComposite(&owner);
        const released = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqualSlices(u8, baseline, rig.pixels);
        try std.testing.expectEqual(@as(usize, 0), released.composite_overrides);
        try std.testing.expectEqual(@as(usize, 1), released.composite_overrides_skipped);
        // Prepared again, it draws again.
        try rig.prepare(params.composite.?);
        defer rig.drawer.releaseComposite(&owner);
        const again = try rig.frame(scene, params, rig.pixels);
        try std.testing.expectEqual(@as(usize, 1), again.composite_overrides);
    }
}

test "an owner prepared again at the same address, as another module type, is asked through its new ensure" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    const Storage = extern struct { bytes: [@max(@sizeOf(Spy), @sizeOf(Other))]u8 align(16) };
    var storage: Storage = .{ .bytes = undefined };
    const as_spy: *Spy = @ptrCast(&storage);
    as_spy.* = .{};
    const as_other: *Other = @ptrCast(&storage);
    defer rig.drawer.releaseComposite(&storage);
    const spy_settings: Spy.Settings = .{};
    const other_settings: Other.Settings = .{};
    try rig.prepare(hp.Composite.of(Spy, as_spy, &spy_settings));
    try std.testing.expectEqual(@as(u32, 1), as_spy.ensured);
    other_ensured = 0;
    try rig.prepare(hp.Composite.of(Other, as_other, &other_settings));
    try std.testing.expectEqual(@as(u32, 1), other_ensured);
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.composite_count);
    // The boundary asks the new module, not the old one.
    try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM });
    try std.testing.expectEqual(@as(u32, 2), other_ensured);
}

test "the registry has a fixed capacity: one more owner is an error, a known owner can always be prepared again, and a release frees a place" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    const capacity = gpu.Drawer.composite_capacity;
    var spies: [capacity + 1]Spy = @splat(.{});
    defer for (&spies) |*spy| rig.drawer.releaseComposite(spy);
    const settings: Spy.Settings = .{};
    try rig.prepare(spies[0].composite(&settings));
    const allocations = counter.allocations;
    for (spies[1..capacity]) |*spy| try rig.prepare(spy.composite(&settings));
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(capacity, rig.drawer.composite_count);
    try std.testing.expectError(error.CompositeRegistryFull, rig.prepare(spies[capacity].composite(&settings)));
    try std.testing.expectEqual(@as(u32, 0), spies[capacity].ensured);
    try rig.prepare(spies[3].composite(&settings));
    try std.testing.expectEqual(@as(u32, 2), spies[3].ensured);
    try std.testing.expectEqual(capacity, rig.drawer.composite_count);
    rig.drawer.releaseComposite(&spies[0]);
    try rig.prepare(spies[capacity].composite(&settings));
    try std.testing.expectEqual(capacity, rig.drawer.composite_count);
    try std.testing.expectEqual(@as(u32, 1), spies[capacity].ensured);
    try std.testing.expectEqual(allocations, counter.allocations);
}

// ---- the swapchain's slot --------------------------------------------------------------------------------------------------------------

test "a presented frame draws the override in the swapchain's slot and format (skipped where no window can be claimed)" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium, .hdr = true });
    defer rig.deinit();
    const window = sdl.SDL_CreateWindow("composite", picture, picture, if (@import("builtin").os.tag == .macos) sdl.SDL_WINDOW_HIDDEN else 0) orelse return error.SkipZigTest;
    defer sdl.SDL_DestroyWindow(window);
    if (!sdl.SDL_ClaimWindowForGPUDevice(rig.device.handle, window)) return error.SkipZigTest;
    defer sdl.SDL_ReleaseWindowFromGPUDevice(rig.device.handle, window);
    var spy: Spy = .{};
    defer rig.drawer.releaseComposite(&spy);
    const settings: Spy.Settings = .{ .id = 4 };
    var params: gpu.PostParams = .{};
    params.composite = spy.composite(&settings);
    try rig.prepare(params.composite.?);
    const flat = [_]gpu.World{solid(0, 0, picture, picture, .{ .r = 90, .g = 90, .b = 90, .a = 255 })};
    var storage: [3]gpu.Layer = undefined;
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    _ = rig.drawer.present(window, .{ .clear = clear, .layers = bracket(&flat, params, &storage) }) catch |err| switch (err) {
        error.SwapchainUnavailable, error.SwapchainAcquire => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(@as(u32, 1), spy.drawn);
    try std.testing.expect(!spy.seen_look);
    const format = rig.drawer.swapchain_format;
    try std.testing.expect(spy.seen_format == format);
    // Which path this machine's swapchain exercised: an RGBA8 swapchain takes the RGBA8 slot, any other format the swapchain slot.
    if (format == hp.rgba) {
        std.debug.print("composite swapchain test: the swapchain is RGBA8, so this checked the RGBA8 slot, not the swapchain slot\n", .{});
        try std.testing.expectEqual(hp.slot_rgba8, spy.seen_slot);
    } else {
        try std.testing.expectEqual(hp.slot_swapchain, spy.seen_slot);
    }
    // The format the module's `ensure` was given for that slot is the swapchain's.
    try std.testing.expect(spy.formats[hp.slot_swapchain] == format);
}

test "the renderer's values reach draw as a named, finite record: exposure, tonemap, vignette, flash, grain, posterize" {
    const flat = [_]gpu.World{solid(0, 0, picture, picture, .{ .r = 90, .g = 90, .b = 90, .a = 255 })};
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium, .hdr = true });
    defer rig.deinit();
    var spy: Spy = .{};
    defer rig.drawer.releaseComposite(&spy);
    const settings: Spy.Settings = .{};
    var params: gpu.PostParams = .{
        .exposure_ev = 1,
        .tonemap = .agx,
        .vignette = .{ .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 }, .intensity = 0.5, .radius = std.math.nan(f32), .softness = std.math.inf(f32) },
        .flash = .{ .color = .{ .r = 0, .g = 255, .b = 0, .a = 255 }, .amount = 0.25 },
        .grain = .{ .strength = std.math.inf(f32), .seed = 77 },
        .posterize = .{ .levels = 8, .dither = 0.5 },
        .bloom = .{ .intensity = 0 },
    };
    params.composite = spy.composite(&settings);
    try rig.prepare(params.composite.?);
    _ = try rig.frame(&flat, params, null);
    const b = spy.seen_builtin.?;
    try std.testing.expectApproxEqAbs(@as(f32, 2), b.exposure, 1e-6);
    try std.testing.expectEqual(gpu.PostTonemap.agx, b.tonemap);
    try std.testing.expectEqual(@as(f32, 0), b.bloom_intensity);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), b.vignette.intensity, 1e-6);
    try std.testing.expectEqualSlices(f32, &.{ 1, 0, 0 }, &b.vignette.color);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), b.flash.amount, 1e-6);
    try std.testing.expectEqual(@as(f32, 0), b.grain.strength);
    try std.testing.expectEqual(@as(u32, 77), b.grain.seed);
    try std.testing.expectEqual(@as(u32, 7), b.posterize.steps);
    try std.testing.expectEqual(@as(u32, 0), b.grade.lut_size);
    for ([_]f32{ b.vignette.radius, b.vignette.end, b.vignette.intensity, b.exposure, b.grain.strength, b.flash.amount, b.posterize.dither }) |v|
        try std.testing.expect(std.math.isFinite(v));
    try std.testing.expect(b.vignette.end > b.vignette.radius);
    // A radius beyond the pixel's distance and a softness that matter: the record's smoothstep is the built-in's (radius -20, softness 30).
    {
        params.vignette.radius = -20;
        params.vignette.softness = 30;
        _ = try rig.frame(&flat, params, null);
        const v = spy.seen_builtin.?.vignette;
        // The built-in's edges: end = max(radius + softness, radius + 1e-4).
        const want_end: f32 = @max(-20 + 30, -20 + 0.0001);
        for ([_]f32{ 0, 0.3, 0.7, 1, 1.42 }) |d| {
            const mine = smoothstep(v.radius, v.end, d);
            const builtin_curve = smoothstep(-20, want_end, d);
            try std.testing.expectApproxEqAbs(builtin_curve, mine, 1e-6);
        }
    }
    // A huge radius (softness 0) keeps a gap between its edges: the record's radius is bounded and `end` stays above it.
    for ([_]f32{ 5000, 2e4, -2e4, 16, 15.9999 }) |radius| {
        params.vignette.radius = radius;
        params.vignette.softness = 0;
        _ = try rig.frame(&flat, params, null);
        const v = spy.seen_builtin.?.vignette;
        std.testing.expect(v.end > v.radius and std.math.isFinite(v.radius) and std.math.isFinite(v.end) and @abs(v.radius) <= 1e4) catch |err| {
            std.debug.print("radius {d}: record radius {d}, end {d}\n", .{ radius, v.radius, v.end });
            return err;
        };
    }
}
