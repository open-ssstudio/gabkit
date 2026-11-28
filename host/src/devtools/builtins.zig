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
};

const max_audio_buses = 64;
const dof_default: scene.Dof3d = .{ .focus = .{ .lens = .{} } };
const point_default: light.PointLight = .{ .pos = @splat(0), .radius = 0 };

const Kind = enum { bloom, grade, dof, lens, band, plane, fog, lights, point };

const Group = struct {
    rows: []tune.Row = &.{},
    sampled: bool = false,
    enabled: bool = false,

    fn bind(group: *Group, rows: []tune.Row) void {
        group.rows = rows;
        for (rows) |*row| row.built_in = true;
    }

    fn patch(group: *Group, value: anytype) void {
        if (!group.enabled and group.sampled) return;
        const base: [*]u8 = @ptrCast(value);
        for (group.rows) |*row| {
            const field = base + row.meta.offset;
            if (!group.sampled) row.observed_default = row.meta.read(@ptrCast(field));
            if (row.overridden) row.meta.write(@ptrCast(field), row.value());
        }
        group.sampled = true;
    }

    fn refresh(group: *Group) void {
        group.enabled = for (group.rows) |row| {
            if (row.overridden) break true;
        } else false;
    }
};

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
    groups: std.EnumArray(Kind, Group) = .initFill(.{}),

    master: AudioGain = .{},
    buses: [max_audio_buses]AudioGain = @splat(.{}),
    master_row: ?*tune.Row = null,
    bus_rows: [max_audio_buses]?*tune.Row = @splat(null),
    registered_buses: usize = 0,

    pub fn register(settings: *Settings, registry: *tune.Registry) !void {
        inline for (.{
            .{ .bloom, "bloom", &settings.bloom },
            .{ .grade, "grade", &settings.grade },
            .{ .dof, "dof", &settings.dof },
            .{ .lens, "dof.lens", &settings.lens },
            .{ .band, "dof.band", &settings.band },
            .{ .plane, "dof.plane", &settings.plane },
            .{ .fog, "fog", &settings.fog },
            .{ .lights, "lights2d", &settings.lights },
            .{ .point, "lights2d.point", &settings.point },
        }) |entry| {
            // A game's registered path takes precedence over the corresponding built-in group.
            if (!registry.hasPath(entry[1])) {
                const start = registry.count;
                try tune.register(registry, entry[1], entry[2]);
                settings.groups.getPtr(entry[0]).bind(registry.storage[start..registry.count]);
            }
        }
    }

    pub fn registerAudio(settings: *Settings, registry: *tune.Registry, mixers: ?*host.audio.Mixer) void {
        const first = mixers orelse return;
        var count: usize = 0;
        var next = mixers;
        while (next) |mixer| : (next = mixer.dev_next) count = @max(count, mixer.busCount());
        if (settings.master_row == null) {
            settings.master_row = bindGain(registry, "audio.master", &settings.master, first.devRequestedDb(null));
        }
        inline for (0..max_audio_buses) |i| {
            if (settings.registered_buses == i and count > i) {
                next = mixers;
                while (next) |mixer| : (next = mixer.dev_next) {
                    if (mixer.busCount() <= i) continue;
                    settings.bus_rows[i] = bindGain(registry, std.fmt.comptimePrint("audio.bus{d}", .{i}), &settings.buses[i], mixer.devRequestedDb(i));
                    break;
                }
                settings.registered_buses += 1;
            }
        }
    }

    fn bindGain(registry: *tune.Registry, comptime group: []const u8, gain: *AudioGain, authored: f32) ?*tune.Row {
        const index = registry.count;
        tune.register(registry, group, gain) catch |err| {
            if (err != error.DuplicateTunable) std.log.scoped(.tune).warn("audio bus registration: {s}", .{@errorName(err)});
            return null;
        };
        const row = &registry.storage[index];
        row.built_in = true;
        row.default = .{ .float = authored };
        return row;
    }

    pub fn refreshRender(settings: *Settings) void {
        for (&settings.groups.values) |*group| group.refresh();
    }

    pub fn postParams(settings: *Settings, live: post.Params) post.Params {
        var result = live;
        settings.groups.getPtr(.bloom).patch(&result.bloom);
        settings.groups.getPtr(.grade).patch(&result.grade);
        return result;
    }

    pub fn sceneParams(settings: *Settings, live: scene.Scene3d) scene.Scene3d {
        var result = live;
        if (result.fog) |*fog| settings.groups.getPtr(.fog).patch(fog);
        if (result.dof) |*dof| {
            settings.groups.getPtr(.dof).patch(dof);
            switch (dof.focus) {
                .lens => |*lens| settings.groups.getPtr(.lens).patch(lens),
                .band => |*band| settings.groups.getPtr(.band).patch(band),
                .plane => |*plane| settings.groups.getPtr(.plane).patch(plane),
            }
        }
        return result;
    }

    pub fn lightParams(settings: *Settings, live: light.Layer) light.Layer {
        var result = live;
        settings.groups.getPtr(.lights).patch(&result);
        return result;
    }

    pub fn pointParams(settings: *Settings, live: light.PointLight) light.PointLight {
        var result = live;
        settings.groups.getPtr(.point).patch(&result);
        return result;
    }

    fn gainOverride(row: ?*const tune.Row) ?f32 {
        const gain = row orelse return null;
        return if (gain.overridden) @floatCast(gain.value().float) else null;
    }

    pub fn syncAudio(settings: *const Settings, mixers: ?*host.audio.Mixer) void {
        var gains: [max_audio_buses]?f32 = undefined;
        for (gains[0..settings.registered_buses], settings.bus_rows[0..settings.registered_buses]) |*db, bus|
            db.* = gainOverride(bus);
        var next = mixers;
        while (next) |mixer| : (next = mixer.dev_next)
            mixer.devOverrideGains(gainOverride(settings.master_row), gains[0..settings.registered_buses]);
    }
};

threadlocal var context: if (enabled) ?*host.app.Context else void = if (enabled) null else {};

pub const Scope = if (enabled) struct {
    previous: ?*host.app.Context,

    pub fn leave(scope: Scope) void {
        context = scope.previous;
        host.audio.setDevMixerScope(if (scope.previous) |ctx| &ctx.dev_mixers else null);
    }
} else struct {
    pub inline fn leave(_: Scope) void {}
};

pub inline fn enter(ctx: *host.app.Context) Scope {
    if (!enabled) return .{};
    const previous = context;
    context = ctx;
    host.audio.setDevMixerScope(&ctx.dev_mixers);
    return .{ .previous = previous };
}

pub inline fn current() ?*host.app.Context {
    return if (enabled) context else null;
}

pub inline fn active() ?*Settings {
    const ctx = current() orelse return null;
    if (!enabled) return null;
    const dev = ctx.dev orelse return null;
    return &dev.builtin_settings;
}

test "devtools builtins overlay edited leaves and keep the game's live settings otherwise" {
    var settings: Settings = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try settings.register(&registry);

    const original: post.Params = .{ .bloom = .{ .threshold = 0.3, .scatter = 0.45, .intensity = 0.25 }, .grade = .{ .strength = 0.8 } };
    try std.testing.expect(std.meta.eql(original, settings.postParams(original)));
    registry.publishObservedDefaults();
    try std.testing.expectEqual(@as(f64, 0.25), registry.find("bloom.intensity").?.default.float);
    try registry.set("bloom.intensity", .{ .float = 0 });
    try registry.set("fog.density", .{ .float = 0.6 });
    try registry.set("dof.band.center", .{ .float = 0.75 });
    try std.testing.expect(registry.apply());
    settings.refreshRender();
    const tuned = settings.postParams(original);
    try std.testing.expectEqual(@as(f32, 0), tuned.bloom.intensity);
    try std.testing.expect(registry.find("bloom.intensity").?.changed());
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
    try registry.set("bloom.intensity", .{ .float = 0.25 });
    try std.testing.expect(registry.apply());
    settings.refreshRender();
    try std.testing.expect(registry.find("bloom.intensity").?.changed());
    var different = original;
    different.bloom.intensity = 0.75;
    try std.testing.expectEqual(@as(f32, 0.25), settings.postParams(different).bloom.intensity);
    _ = registry.reset("");
    try std.testing.expect(registry.apply());
    settings.refreshRender();
    try std.testing.expect(std.meta.eql(original, settings.postParams(original)));
}
