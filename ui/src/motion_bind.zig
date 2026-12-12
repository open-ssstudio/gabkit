//! Binding a `gk_motion` motion to a UI node property: the targets, the table entry and the value mapping. The tree owns
//! the table and does the writing (`Tree.bindMotion`, `Tree.applyMotions`), through the same property path as `node.set`.
//! See docs/motion.md "UI binding".
const std = @import("std");
const schema = @import("schema.zig");
const transition = @import("transition.zig");
const uib = @import("uib.zig");
const motion = @import("gk_motion");

/// The `gk_motion` module, for the types a caller needs (`motion.motions.Spec`, `Error`, ...).
pub const motion_module = motion;
pub const Motions = motion.Motions;
pub const Handle = motion.motions.Handle;
pub const Kind = motion.motions.Kind;
pub const Rgba = motion.motions.Rgba;
pub const Options = motion.motions.Options;

/// What a motion drives. `property` targets are the interpolable set of state transitions (`transition.lane`): offsets
/// (`x`, `y`, `x_percent`, `y_percent`), `rotation`, `alpha`, `tint`, a size mode of one kind (for example `w` as
/// px), size bounds that are set, `pivot`, `padding`, `gap`, `border`, `border_scale`, `line_height`. The paint targets drive
/// the node's paint transform (`Tree.setPaintTransform`), which does not relayout. `material_param` drives one parameter of
/// the node's own material block.
pub const Target = union(enum) {
    property: schema.Property,
    /// Paint scale as vec2 `(sx, sy)` about the paint pivot. Neither axis may reach zero. It stretches along the node's own
    /// axes, or the parent's when the node's `PaintTransform.parent_axes` is set (a turned node squashing flat).
    scale,
    /// Paint scale of both axes as one f32.
    scale_uniform,
    /// Paint translation in canvas pixels as vec2 `(dx, dy)`.
    paint_offset,
    /// Paint rotation in degrees (added to the authored `rotation`) as f32.
    paint_rotation,
    /// Paint colour multiplier of the subtree, as RGBA (it includes coverage alpha).
    paint_tint,
    /// A float parameter of the node's material (docs/ui-stack.md, "Materials"): `lanes` floats (1 to 4) at byte `offset` of
    /// the node's own block, as `Tree.setMaterialParam` writes them. Usually `.{ .offset = @offsetOf(sheen.Params, "width") }`
    /// for a shader from `addMaterialShader`, or `material_layout.BuiltinParams("glow")` for a built-in. The motion's kind
    /// follows the lanes: `f32`, `vec2`, `vec3` or `vec4`. Only this node changes. A clip that starts a track on the same
    /// bytes, or a `setMaterialParam` on them, takes the parameter over, and a bind takes it from a clip.
    material_param: MaterialParam,

    /// Where a material parameter sits in the node's 64-byte parameter block.
    pub const MaterialParam = struct {
        /// Byte offset in the node's parameter block, a multiple of 4.
        offset: u16,
        /// Floats the parameter has: 1 to 4.
        lanes: u8 = 1,

        /// The parameter as a clip track packs it (`Track.param`).
        pub fn param(p: MaterialParam) u32 {
            return uib.materialParam(p.offset, p.lanes);
        }
    };

    /// Two targets with the same channel write the same state, so one replaces the other. A material parameter is its own
    /// channel per offset and lane count.
    pub const Channel = union(enum) { property: schema.Property, scale, paint_offset, paint_rotation, paint_tint, material_param: MaterialParam };

    /// The channel the target writes: `scale` and `scale_uniform` share one.
    pub fn channel(t: Target) Channel {
        return switch (t) {
            .property => |p| .{ .property = p },
            .scale, .scale_uniform => .scale,
            .paint_offset => .paint_offset,
            .paint_rotation => .paint_rotation,
            .paint_tint => .paint_tint,
            .material_param => |p| .{ .material_param = p },
        };
    }

    /// Whether the target writes the paint transform (scale, offset, rotation or tint), which never lays the screen out again.
    pub fn isPaint(t: Target) bool {
        return t != .property and t != .material_param;
    }
};

/// How a target's value maps onto motion lanes, and the current value of the node.
pub const Source = struct {
    kind: Kind,
    shape: transition.Shape = .number,
    size: std.meta.Tag(schema.AxisSize) = .px,
    lanes: [4]f32,
};

/// `Kind` of a transition lane shape; null when the shape does not animate.
pub fn kindOfShape(shape: transition.Shape) ?Kind {
    return switch (shape) {
        .number, .limit, .size => .f32,
        .byte => .int,
        .pair => .vec2,
        .color => .color,
        .hold => null,
    };
}

pub const Bind = struct {
    /// Borrowed: the bank must keep its address and outlive the tree that holds this entry (the tree cancels its bound
    /// motions in `deinit`).
    bank: *Motions,
    handle: Handle,
    /// Public node id, so a removed or recycled node is recognised.
    node: u64,
    target: Target,
    shape: transition.Shape,
    size: std.meta.Tag(schema.AxisSize),
    /// The target's value when the motion was bound (or the earlier bind of the same target's): where reduced motion puts
    /// an endless motion back (`Tree.applyMotions`). Lanes as `Source.lanes`.
    rest: [4]f32 = @splat(0),
    /// The motion never ends (it loops for ever, or an enclosing sequence does), as `Motions.endLanes` says at bind time.
    /// Another tree may cancel a shared motion first, and the reduced-motion pass still has to put this target back.
    endless: bool = false,
};

pub const Applied = struct {
    /// Bindings still live after the pass.
    bound: usize,
    /// Writes attempted and accepted this pass; a write that leaves the value as it was still counts.
    written: usize,
};

/// A value for a motion lane set: a number, a tuple or array of two to four numbers, or an `Rgba`.
pub const Lanes = struct {
    len: u3,
    v: [4]f32 = @splat(0),
    rgba: bool = false,

    pub fn from(value: anytype) Lanes {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .comptime_int, .comptime_float, .float, .int => return .{ .len = 1, .v = .{ @floatCast(@as(f64, asF64(value))), 0, 0, 0 } },
            .array, .@"struct" => {
                if (T == Rgba) return .{
                    .len = 4,
                    .rgba = true,
                    .v = .{ @floatFromInt(value.r), @floatFromInt(value.g), @floatFromInt(value.b), @floatFromInt(value.a) },
                };
                const n = if (@typeInfo(T) == .array) @typeInfo(T).array.len else @typeInfo(T).@"struct".field_names.len;
                if (n < 2 or n > 4) @compileError("a motion lane value has two to four numbers");
                var l: Lanes = .{ .len = n };
                inline for (0..n) |i| l.v[i] = @floatCast(@as(f64, asF64(value[i])));
                return l;
            },
            else => @compileError("unsupported motion value " ++ @typeName(T)),
        }
    }

    fn asF64(v: anytype) f64 {
        return switch (@typeInfo(@TypeOf(v))) {
            .comptime_int, .int => @floatFromInt(v),
            else => v,
        };
    }

    /// The lanes as the node's kind of value, or null when the shape of the value does not fit it.
    pub fn forKind(l: Lanes, kind: Kind, current: [4]f32) ?[4]f32 {
        return switch (kind) {
            .f32, .int => if (l.len == 1) l.v else null,
            .vec2 => if (l.len == 2) l.v else null,
            .vec3 => if (l.len == 3) l.v else null,
            .vec4 => if (l.len == 4) l.v else null,
            // A colour takes an Rgba, four numbers or three (alpha is kept).
            .color => if (l.len == 4) l.v else if (l.len == 3) .{ l.v[0], l.v[1], l.v[2], current[3] } else null,
            // No UI property is a rotation or a 64-bit value.
            .quat, .f64, .i64 => null,
        };
    }
};
