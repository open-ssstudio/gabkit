//! The shipped example effects: each imports at compile time with the `Effect` result type (the zero-parse path a
//! game uses), passes `validate` at compile time, and equals what the run-time parser makes of the same file.
const std = @import("std");
const particles = @import("gk_particles");

const names = [_][]const u8{ "hit_spark", "coin_burst", "dust_puff", "heal_glow", "level_up", "stress" };

test "examples import with the result type, validate, and parse identically at run time" {
    const compiled = [names.len]particles.Effect{
        @import("hit_spark.zon"),
        @import("coin_burst.zon"),
        @import("dust_puff.zon"),
        @import("heal_glow.zon"),
        @import("level_up.zon"),
        @import("stress.zon"),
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

test "the level-up example nests its sub-emitters" {
    const fx: particles.Effect = @import("level_up.zon");
    try std.testing.expectEqual(@as(usize, 1), fx.sub_emitters.on_birth.len);
    try std.testing.expectEqual(@as(usize, 1), fx.sub_emitters.on_death.len);
    try std.testing.expectEqual(@as(usize, 2), fx.emission.bursts.len);
}
