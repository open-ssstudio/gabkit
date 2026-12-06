//! The shipped example effects: each imports at compile time with the `Effect` result type (the zero-parse path a
//! game uses), passes `validate` at compile time, and equals what the run-time parser makes of the same file.
const std = @import("std");
const particles = @import("gk_particles");

const names = [_][]const u8{ "hit_spark", "coin_burst", "dust_puff", "heal_glow", "level_up", "stress", "hooked", "sparks_stretched", "comet_shots", "glow_embers", "shockwave_rings", "blobs_squash" };

test "examples import with the result type, validate, and parse identically at run time" {
    const compiled = [names.len]particles.Effect{
        @import("hit_spark.zon"),
        @import("coin_burst.zon"),
        @import("dust_puff.zon"),
        @import("heal_glow.zon"),
        @import("level_up.zon"),
        @import("stress.zon"),
        @import("hooked.zon"),
        @import("sparks_stretched.zon"),
        @import("comet_shots.zon"),
        @import("glow_embers.zon"),
        @import("shockwave_rings.zon"),
        @import("blobs_squash.zon"),
    };
    comptime for (compiled, names) |fx, name| particles.validate(&fx, .{}) catch |e| @compileError(name ++ ": " ++ @errorName(e));

    inline for (compiled, names) |fx, name| {
        var report: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer report.deinit();
        const source = @embedFile(name ++ ".zon");
        const loaded = particles.load(std.testing.allocator, name ++ ".zon", source, &report.writer, .{}) catch |e| {
            std.debug.print("{s}", .{report.written()});
            return e;
        };
        defer loaded.deinit(std.testing.allocator);
        try std.testing.expectEqualDeep(fx, loaded.effect);
    }
}

test "the hooked example names the sample hooks" {
    const fx: particles.Effect = @import("hooked.zon");
    try std.testing.expectEqual(particles.ShapeKind.custom, fx.shape.kind);
    try std.testing.expectEqualStrings("spiral", fx.shape.custom.?);
    try std.testing.expectEqualStrings("shake", fx.over_lifetime.custom.?);
}

test "the level-up example nests its sub-emitters" {
    const fx: particles.Effect = @import("level_up.zon");
    try std.testing.expectEqual(@as(usize, 1), fx.sub_emitters.on_birth.len);
    try std.testing.expectEqual(@as(usize, 1), fx.sub_emitters.on_death.len);
    try std.testing.expectEqual(@as(usize, 2), fx.emission.bursts.len);
}

test "the 0.2.1 examples use the new fields" {
    const sparks: particles.Effect = @import("sparks_stretched.zon");
    try std.testing.expectEqual(particles.Builtin.pill, sparks.texture.builtin);
    try std.testing.expect(sparks.renderer.stretch != null);
    const rings: particles.Effect = @import("shockwave_rings.zon");
    try std.testing.expect(rings.size_y != null and rings.over_lifetime.size_x != null and rings.over_lifetime.size_y != null);
}
