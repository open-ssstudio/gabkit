const std = @import("std");
const tune = @import("tune.zig");
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const eqs = std.testing.expectEqualStrings;

test "reflect scalar, vector, colour and nested fields" {
    const Settings = struct {
        density: f32 = 0.5,
        rate: f64 = 3,
        count: u64 = 10,
        bias: i16 = -4,
        enabled: bool = true,
        mode: enum { low, high } = .low,
        rgb: [3]f32 = .{ 1, 0.5, 0 },
        rgba: [4]f32 = .{ 0, 0.25, 0.5, 1 },
        bytes: extern struct { r: u8, g: u8, b: u8, a: u8 } = .{ .r = 255, .g = 0, .b = 0, .a = 255 },
        offset: @Vector(2, f32) = .{ 1, -3 },
        direction: [3]f64 = .{ 4, 5, 6 },
        transform: struct {
            position: extern struct { x: f32, y: f32, z: f32, w: f32 } = .{ .x = 1, .y = 2, .z = 3, .w = 4 },
            strength: f32 = 7,
        } = .{ .strength = 8 },

        pub const tune = .{
            .density = .{ .min = 0, .max = 2, .step = 0.01, .unit = "/m", .doc = "Fog density" },
            .rgb = .color,
            .rgba = .color,
            .bytes = .color,
        };
    };
    var settings: Settings = .{ .density = 1 };
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try tune.register(&registry, "fog", &settings);
    try eq(@as(usize, 13), registry.rows().len);
    try eqs("fog.transform.position", registry.rows()[11].meta.path);
    try eqs("fog.transform", registry.rows()[11].meta.group);
    try eq(@as(f64, 8), registry.rows()[12].default.float);
    const density = registry.find("fog.density").?;
    try eq(@as(f64, 0.5), density.default.float);
    try eq(@as(f64, 0), density.min);
    try eq(@as(f64, 2), density.max);
    try eq(@as(f64, 0.01), density.step);
    try eqs("/m", density.meta.unit);
    try eqs("Fog density", density.meta.doc);
    const rate = registry.find("fog.rate").?;
    try expect(rate.min < 3 and rate.max > 3 and rate.step > 0);
    try eq(@as(f64, 0), registry.find("fog.count").?.min);
    try expect(registry.find("fog.bias").?.min < -4);
    try eqs("high", registry.find("fog.mode").?.meta.choices[1]);
    try eq(tune.Kind.color, registry.find("fog.bytes").?.meta.kind);
    try eq(@as(u8, 3), registry.find("fog.rgb").?.meta.channels);
    try eq(@as(u8, 4), registry.find("fog.rgba").?.meta.channels);
    try eq(@as(u8, 2), registry.find("fog.offset").?.meta.channels);
    try eq(@as(u8, 3), registry.find("fog.direction").?.meta.channels);

    try registry.set("fog.density", .{ .float = 0.75 });
    try registry.set("fog.rate", .{ .float = 2.25 });
    try registry.set("fog.count", .{ .int = 11 });
    try registry.set("fog.bias", .{ .int = -3 });
    try registry.set("fog.enabled", .{ .bool = false });
    try registry.set("fog.mode", .{ .choice = 1 });
    try registry.set("fog.rgb", .{ .vec = .{ 0, 1, 0, 0 } });
    try registry.set("fog.rgba", .{ .vec = .{ 0, 0, 1, 0.5 } });
    try registry.set("fog.bytes", .{ .vec = .{ 0, 1, 0, 1 } });
    try registry.set("fog.offset", .{ .vec = .{ 2, 3, 0, 0 } });
    try registry.set("fog.direction", .{ .vec = .{ 3, 2, 1, 0 } });
    try registry.set("fog.transform.position", .{ .vec = .{ 2, 3, 4, 5 } });
    try eq(@as(f32, 1), settings.density);
    try expect(registry.apply());
    try eq(@as(f32, 0.75), settings.density);
    try eq(@as(f64, 2.25), settings.rate);
    try eq(@as(u64, 11), settings.count);
    try eq(@as(i16, -3), settings.bias);
    try expect(!settings.enabled);
    try eq(.high, settings.mode);
    try eq([3]f32{ 0, 1, 0 }, settings.rgb);
    try eq([4]f32{ 0, 0, 1, 0.5 }, settings.rgba);
    try eq(@as(u8, 255), settings.bytes.g);
    try eq(@Vector(2, f32){ 2, 3 }, settings.offset);
    try eq([3]f64{ 3, 2, 1 }, settings.direction);
    try eq(@as(f32, 5), settings.transform.position.w);
    try expect(!registry.apply());
    try eq(@as(usize, 12), registry.reset("fog"));
    try expect(registry.apply());
    try eq(@as(f32, 0.5), settings.density);
    try eq(@as(f32, 8), settings.transform.strength);
}

test "typed writes use declared and type bounds without the inferred panel range" {
    const Settings = struct {
        count: u32 = 100,
        zero: u32 = 0,
        scalar: f32 = 1,
        bounded: u8 = 5,
        pub const tune = .{ .bounded = .{ .max = 10 } };
    };
    var settings: Settings = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try registry.addTunables("game", &settings);
    try std.testing.expectEqual(@as(f64, 200), registry.find("game.count").?.max);
    try registry.set("game.count", .{ .int = 1000 });
    try registry.set("game.zero", .{ .int = 50 });
    try registry.set("game.scalar", .{ .float = 30 });
    try std.testing.expect(try registry.find("game.bounded").?.stage(.{ .int = 256 }));
    try std.testing.expect(registry.apply());
    try std.testing.expectEqualDeep(Settings{ .count = 1000, .zero = 50, .scalar = 30, .bounded = 10 }, settings);
    try std.testing.expect(try registry.find("game.zero").?.stage(.{ .int = -1 }));
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(u32, 0), settings.zero);
}

test "applyIn says whether a changed row points into a range (the rewind history's World)" {
    const Inside = struct { speed: f32 = 1 };
    const Outside = struct { volume: f32 = 1 };
    const World = struct { pad: u64 = 0, tuned: Inside = .{} };
    var world: World = .{};
    var other: Outside = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try tune.register(&registry, "game", &world.tuned);
    try tune.register(&registry, "audio", &other);
    const range = std.mem.asBytes(&world);

    try registry.set("audio.volume", .{ .float = 0.5 });
    try expect(registry.pendingOutside(range));
    const a = registry.applyIn(range, false);
    try expect(a.touched and !a.inside);

    // Held (in history): the World row stays pending, the other applies.
    try registry.set("game.speed", .{ .float = 2 });
    try registry.set("audio.volume", .{ .float = 0.25 });
    const held = registry.applyIn(range, true);
    try expect(held.held and held.touched and !held.inside);
    try eq(@as(f32, 1), world.tuned.speed);
    try eq(@as(f32, 0.25), other.volume);
    try expect(!registry.pendingOutside(range));
    const b = registry.applyIn(range, false);
    try expect(b.touched and b.inside and !b.held);
    try eq(@as(f32, 2), world.tuned.speed);

    // The same value again changes nothing.
    try registry.set("game.speed", .{ .float = 2 });
    const c = registry.applyIn(range, false);
    try expect(!c.touched and !c.inside);
}
