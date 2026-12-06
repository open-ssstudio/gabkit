//! Semantic checks of an effect definition: ranges, positive capacities, ascending keys, sprite names. Used for
//! shipped (`@import`) and reloaded (`load`) effects alike, and callable at comptime with a null or comptime
//! diagnostic. An error names the field, such as `over_lifetime.size: curve keys must ascend`.

const std = @import("std");
const anim = @import("gk_anim");
const fx = @import("effect.zig");
const value = @import("value.zig");

const Effect = fx.Effect;

pub const Error = error{InvalidEffect};

pub const Diagnostic = struct {
    buf: [192]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }
};

pub const Options = struct {
    /// When set, `frames` region ids and `clip` names are checked against this set.
    sprites: ?anim.SpriteSet = null,
    diag: ?*Diagnostic = null,
};

const Ctx = struct {
    opts: Options,
    prefix: []const u8,

    fn fail(c: Ctx, field: []const u8, reason: []const u8) Error {
        if (c.opts.diag) |d| {
            const text = std.fmt.bufPrint(&d.buf, "{s}{s}: {s}", .{ c.prefix, field, reason }) catch d.buf[0..0];
            d.len = text.len;
        }
        return error.InvalidEffect;
    }

    fn finite(c: Ctx, field: []const u8, v: f32) Error!void {
        if (!std.math.isFinite(v)) return c.fail(field, "must be finite");
    }

    fn min(c: Ctx, field: []const u8, v: f32, lo: f32) Error!void {
        try c.finite(field, v);
        if (v < lo) return c.fail(field, "is below its minimum");
    }

    fn scalar(c: Ctx, field: []const u8, s: value.Scalar, lo: f32) Error!void {
        switch (s) {
            .constant => |v| try c.min(field, v, lo),
            .range => |r| {
                try c.min(field, r[0], lo);
                try c.min(field, r[1], lo);
                if (r[0] > r[1]) return c.fail(field, "range ends must ascend");
            },
            .curve => |keys| try c.curveKeys(field, keys, lo),
            .eased => |e| try c.curveKeys(field, e.keys, lo),
        }
    }

    fn curveKeys(c: Ctx, field: []const u8, ks: []const value.Key, lo: f32) Error!void {
        if (ks.len == 0) return c.fail(field, "curve needs at least one key");
        var prev: f32 = -1;
        for (ks) |k| {
            if (!std.math.isFinite(k[0]) or k[0] < 0 or k[0] > 1) return c.fail(field, "curve key times must lie in 0..1");
            if (k[0] <= prev) return c.fail(field, "curve keys must ascend");
            prev = k[0];
            try c.min(field, k[1], lo);
        }
    }

    fn color(c: Ctx, field: []const u8, v: value.Color) Error!void {
        for (v) |ch| try c.min(field, ch, 0);
    }

    fn colorValue(c: Ctx, field: []const u8, v: value.ColorValue) Error!void {
        switch (v) {
            .constant => |k| try c.color(field, k),
            .range => |r| {
                try c.color(field, r[0]);
                try c.color(field, r[1]);
            },
            .gradient => |ks| {
                if (ks.len == 0) return c.fail(field, "gradient needs at least one key");
                var prev: f32 = -1;
                for (ks) |k| {
                    if (!std.math.isFinite(k[0]) or k[0] < 0 or k[0] > 1) return c.fail(field, "gradient key times must lie in 0..1");
                    if (k[0] <= prev) return c.fail(field, "gradient keys must ascend");
                    prev = k[0];
                    try c.color(field, k[1..5].*);
                }
            },
        }
    }

    /// A hook name must be present and short; whether it is registered is only known to the system that plays the effect.
    fn hookName(c: Ctx, field: []const u8, name: ?[]const u8) Error!void {
        const n = name orelse return c.fail(field, "a custom hook needs a name");
        if (n.len == 0 or n.len > fx.max_hook_name) return c.fail(field, "name must be 1 to max_hook_name bytes");
    }

    fn optScalar(c: Ctx, field: []const u8, s: ?value.Scalar, lo: f32) Error!void {
        if (s) |v| try c.scalar(field, v, lo);
    }
};

/// Validates `effect` and the effects nested in its sub-emitters.
pub fn validate(effect: *const Effect, opts: Options) Error!void {
    return validateAt(effect, .{ .opts = opts, .prefix = "" }, 0);
}

fn validateAt(effect: *const Effect, c: Ctx, depth: usize) Error!void {
    const f = effect.*;
    if (!(f.duration > 0) or !std.math.isFinite(f.duration)) return c.fail("duration", "must be positive");
    // A looping child would run forever: nothing stops a sub-emitter's emitter.
    if (depth > 0 and f.looping) return c.fail("looping", "a sub-emitter effect must not loop");
    try c.min("start_delay", f.start_delay, 0);
    try c.scalar("lifetime", f.lifetime, 0);
    switch (f.lifetime) {
        .constant => |v| if (v <= 0) return c.fail("lifetime", "must be positive"),
        .range => |r| if (r[0] <= 0) return c.fail("lifetime", "must be positive"),
        .curve, .eased => {},
    }
    try c.scalar("speed", f.speed, -std.math.floatMax(f32));
    try c.scalar("size", f.size, 0);
    try c.optScalar("size_y", f.size_y, 0);
    try c.scalar("rotation", f.rotation, -std.math.floatMax(f32));
    try c.colorValue("color", f.color);
    try c.finite("gravity", f.gravity[0]);
    try c.finite("gravity", f.gravity[1]);
    try c.min("drag", f.drag, 0);
    if (f.max_particles == 0) return c.fail("max_particles", "must be positive");

    try c.min("emission.rate", f.emission.rate, 0);
    if (f.emission.rate > fx.max_rate) return c.fail("emission.rate", "is above max_rate");
    for (f.emission.bursts, 0..) |b, i| {
        var buf: [48]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "emission.bursts[{d}]", .{i}) catch "emission.bursts";
        try c.min(name, b.time, 0);
        if (b.time >= f.duration) return c.fail(name, "time must be below duration");
        if (b.count > fx.max_burst_count or b.count_max > fx.max_burst_count) return c.fail(name, "count is above max_burst_count");
        if (b.count_max != 0 and b.count_max < b.count) return c.fail(name, "count_max is below count");
        if (b.cycles != 1 and !(b.interval > 0)) return c.fail(name, "interval must be positive for repeating bursts");
        try c.finite(name, b.interval);
    }

    const sh = f.shape;
    if (sh.kind == .custom) {
        // The hook reads these as it likes (an arc of 540 degrees, a negative size), so only finiteness is required.
        try c.finite("shape.radius", sh.radius);
        try c.finite("shape.arc", sh.arc);
        try c.finite("shape.size", sh.size[0]);
        try c.finite("shape.size", sh.size[1]);
    } else {
        try c.min("shape.radius", sh.radius, 0);
        if (!(sh.arc > 0 and sh.arc <= 360)) return c.fail("shape.arc", "must be in (0, 360]");
        try c.min("shape.size", sh.size[0], 0);
        try c.min("shape.size", sh.size[1], 0);
    }
    try c.min("shape.length", sh.length, 0);
    try c.finite("shape.angle", sh.angle);
    if (!(sh.spread >= 0 and sh.spread <= 360)) return c.fail("shape.spread", "must be in 0..360");
    if (sh.kind == .custom) try c.hookName("shape.custom", sh.custom);

    const ol = f.over_lifetime;
    try c.optScalar("over_lifetime.velocity_x", ol.velocity_x, -std.math.floatMax(f32));
    try c.optScalar("over_lifetime.velocity_y", ol.velocity_y, -std.math.floatMax(f32));
    try c.optScalar("over_lifetime.radial", ol.radial, -std.math.floatMax(f32));
    try c.optScalar("over_lifetime.size", ol.size, 0);
    try c.optScalar("over_lifetime.size_x", ol.size_x, 0);
    try c.optScalar("over_lifetime.size_y", ol.size_y, 0);
    if (ol.color) |v| try c.colorValue("over_lifetime.color", v);
    try c.optScalar("over_lifetime.alpha", ol.alpha, 0);
    try c.optScalar("over_lifetime.angular_velocity", ol.angular_velocity, -std.math.floatMax(f32));
    if (ol.custom != null) try c.hookName("over_lifetime.custom", ol.custom);
    for (ol.custom_params) |v| try c.finite("over_lifetime.custom_params", v);

    const tx = f.texture;
    if (tx.clip != null and tx.frames.len != 0) return c.fail("texture", "set either frames or clip, not both");
    if (tx.play == .fps and !(tx.fps > 0 and std.math.isFinite(tx.fps))) return c.fail("texture.fps", "must be positive");
    if (tx.builtin != .none and (tx.clip != null or tx.frames.len != 0)) return c.fail("texture", "a built-in shape takes no frames or clip");
    if (!(tx.stroke >= 0 and tx.stroke <= 1)) return c.fail("texture.stroke", "must be in 0..1");
    if (f.renderer.stretch) |st| {
        try c.min("renderer.stretch.length", st.length, 0);
        try c.min("renderer.stretch.speed", st.speed, 0);
    }
    if (c.opts.sprites) |set| {
        for (tx.frames) |id| if (id >= set.regions.len) return c.fail("texture.frames", "region id is not in the sprite set");
        if (tx.clip) |name| {
            const found = for (set.clip_names) |n| {
                if (std.mem.eql(u8, set.nameText(n), name)) break true;
            } else false;
            if (!found) return c.fail("texture.clip", "no clip of that name in the sprite set");
        }
    }

    for ([_][]const fx.SubEmitter{ f.sub_emitters.on_birth, f.sub_emitters.on_death }, [_][]const u8{ "on_birth", "on_death" }) |list, label| {
        for (list, 0..) |sub, i| {
            if (depth + 1 > fx.max_sub_depth) return c.fail("sub_emitters", "nests deeper than max_sub_depth");
            var buf: [128]u8 = undefined;
            const prefix = std.fmt.bufPrint(&buf, "{s}sub_emitters.{s}[{d}].effect.", .{ c.prefix, label, i }) catch c.prefix;
            try validateAt(&sub.effect, .{ .opts = c.opts, .prefix = prefix }, depth + 1);
        }
    }
}
