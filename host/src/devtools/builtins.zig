//! Dev overrides for the host's existing render parameters and mixer gain controls.
const std = @import("std");
const host = @import("../../root.zig");
const tune = @import("tune.zig");
const enabled = @import("host_options").agent_control;
const post = @import("../gpu/post.zig");
const light = @import("../gpu/light.zig");
const scene = @import("../gpu/scene3d.zig");

pub const AudioGain = struct {
    gain_db: f32 = 0,
    pub const tune = .{ .gain_db = .{ .min = -80, .max = 0, .step = 0.5, .unit = "dB", .doc = "Attenuation. -80 dB is silence." } };

    pub fn override(gain: AudioGain) ?f32 {
        return if (gain.gain_db == 0) null else gain.gain_db;
    }
};

const max_audio_buses = 64;
const dof_default: scene.Dof3d = .{ .focus = .{ .lens = .{} } };
const point_default: light.PointLight = .{ .pos = @splat(0), .radius = 0 };

pub const Settings = struct {
    bloom: post.Bloom = .{},
    grade: post.Grade = .{},
    dof: scene.Dof3d = dof_default,
    lens: scene.DofLens = .{},
    band: scene.DofBand = .{},
    plane: scene.DofPlane = .{},
    fog: scene.Fog3d = .{},
    lights: light.Layer = .{},
    point: light.PointLight = point_default,
    render_active: bool = false,

    master: AudioGain = .{},
    buses: [max_audio_buses]AudioGain = @splat(.{}),
    registered_master: bool = false,
    registered_buses: usize = 0,

    pub fn register(settings: *Settings, registry: *tune.Registry) !void {
        inline for (.{
            .{ "bloom", &settings.bloom },
            .{ "grade", &settings.grade },
            .{ "dof", &settings.dof },
            .{ "dof.lens", &settings.lens },
            .{ "dof.band", &settings.band },
            .{ "dof.plane", &settings.plane },
            .{ "fog", &settings.fog },
            .{ "lights2d", &settings.lights },
            .{ "lights2d.point", &settings.point },
        }) |entry| {
            // A game's registered path takes precedence over the corresponding built-in group.
            if (!registry.hasPath(entry[0])) try tune.register(registry, entry[0], entry[1]);
        }
    }

    pub fn registerAudio(settings: *Settings, registry: *tune.Registry, count: usize) void {
        if (count == 0) return;
        if (!settings.registered_master) {
            tune.register(registry, "audio.master", &settings.master) catch |err| reportAudio(err);
            settings.registered_master = true;
        }
        inline for (0..max_audio_buses) |i| {
            if (settings.registered_buses == i and count > i) {
                tune.register(registry, std.fmt.comptimePrint("audio.bus{d}", .{i}), &settings.buses[i]) catch |err| reportAudio(err);
                settings.registered_buses += 1;
            }
        }
    }

    fn reportAudio(err: anyerror) void {
        std.log.scoped(.tune).warn("audio bus registration: {s}", .{@errorName(err)});
    }

    pub fn updateRenderState(settings: *Settings) void {
        settings.render_active = !std.meta.eql(settings.bloom, post.Bloom{}) or
            !std.meta.eql(settings.grade, post.Grade{}) or
            !std.meta.eql(settings.dof, dof_default) or !std.meta.eql(settings.lens, scene.DofLens{}) or
            !std.meta.eql(settings.band, scene.DofBand{}) or !std.meta.eql(settings.plane, scene.DofPlane{}) or
            !std.meta.eql(settings.fog, scene.Fog3d{}) or !std.meta.eql(settings.lights.ambient, (light.Layer{}).ambient) or
            !std.meta.eql(settings.point, point_default);
    }

    pub fn postParams(settings: *const Settings, live: post.Params) post.Params {
        var result = live;
        tune.overlay(&result.bloom, .{}, settings.bloom);
        tune.overlay(&result.grade, .{}, settings.grade);
        return result;
    }

    pub fn sceneParams(settings: *const Settings, live: scene.Scene3d) scene.Scene3d {
        var result = live;
        if (result.fog) |*fog| tune.overlay(fog, .{}, settings.fog);
        if (result.dof) |*dof| {
            tune.overlay(dof, dof_default, settings.dof);
            switch (dof.focus) {
                .lens => |*lens| tune.overlay(lens, .{}, settings.lens),
                .band => |*band| tune.overlay(band, .{}, settings.band),
                .plane => |*plane| tune.overlay(plane, .{}, settings.plane),
            }
        }
        return result;
    }

    pub fn lightParams(settings: *const Settings, live: light.Layer) light.Layer {
        var result = live;
        tune.overlay(&result, .{}, settings.lights);
        return result;
    }

    pub fn pointParams(settings: *const Settings, live: light.PointLight) light.PointLight {
        var result = live;
        tune.overlay(&result, point_default, settings.point);
        return result;
    }

    pub fn syncAudio(settings: *const Settings, mixers: ?*host.audio.Mixer) void {
        var next = mixers;
        while (next) |mixer| : (next = mixer.dev_next) {
            const gains = settings.buses[0..@min(mixer.busCount(), settings.registered_buses)];
            mixer.devOverrideGains(settings.master, gains);
        }
    }
};

threadlocal var context: if (enabled) ?*host.app.Context else void = if (enabled) null else {};

pub const Scope = if (enabled) struct {
    previous: ?*host.app.Context,

    pub fn leave(scope: Scope) void {
        context = scope.previous;
    }
} else struct {
    pub inline fn leave(_: Scope) void {}
};

pub inline fn enter(ctx: *host.app.Context) Scope {
    if (!enabled) return .{};
    const previous = context;
    context = ctx;
    return .{ .previous = previous };
}

pub inline fn current() ?*host.app.Context {
    return if (enabled) context else null;
}

pub inline fn active() ?*const Settings {
    const ctx = current() orelse return null;
    if (!enabled) return null;
    const dev = ctx.dev orelse return null;
    return if (dev.builtin_settings.render_active) &dev.builtin_settings else null;
}

test "devtools builtins overlay edited leaves and keep the game's live settings otherwise" {
    var settings: Settings = .{};
    var registry: tune.Registry = .{};
    try settings.register(&registry);

    const original: post.Params = .{ .bloom = .{ .threshold = 0.3, .scatter = 0.45, .intensity = 0.25 }, .grade = .{ .strength = 0.8 } };
    try std.testing.expect(std.meta.eql(original, settings.postParams(original)));
    try registry.set("bloom.intensity", .{ .float = 0.875 });
    try registry.set("fog.density", .{ .float = 0.6 });
    try registry.set("dof.band.center", .{ .float = 0.75 });
    try std.testing.expect(registry.apply());
    const tuned = settings.postParams(original);
    try std.testing.expectEqual(@as(f32, 0.875), tuned.bloom.intensity);
    try std.testing.expectEqual(original.bloom.scatter, tuned.bloom.scatter);
    try std.testing.expectEqual(original.grade.strength, tuned.grade.strength);
    const picture = settings.sceneParams(.{
        .camera = host.scene3d.Camera.perspective(1, 1, 0.1, 100, .vulkan),
        .instances = &.{},
        .fog = .{ .ambient = 0.5 },
        .dof = .{ .focus = .{ .band = .{} } },
    });
    try std.testing.expectEqual(@as(f32, 0.6), picture.fog.?.density);
    try std.testing.expectEqual(@as(f32, 0.5), picture.fog.?.ambient);
    try std.testing.expectEqual(@as(f32, 0.75), picture.dof.?.focus.band.center);
    _ = registry.reset("");
    try std.testing.expect(registry.apply());
    try std.testing.expect(std.meta.eql(original, settings.postParams(original)));
}
