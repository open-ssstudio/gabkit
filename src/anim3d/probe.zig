//! Build probe for `zig build cross`: a library that exercises the whole `gk_anim3d` surface (load, instance, evaluate, skin
//! matrices) so the Zig and C++ halves are compiled and linked for Android and iOS. Not a product; nothing calls it.

const std = @import("std");
const a3 = @import("gk_anim3d");

/// Loads a GKAN container, evaluates its first clip at `seconds` into a one-layer instance and returns the first skin matrix's
/// translation x (0 on any failure).
export fn gk_anim3d_probe(bytes: [*]const u8, len: usize, seconds: f32) f32 {
    const a = std.heap.c_allocator;
    var rig = a3.Rig.load(a, bytes[0..len]) catch return 0;
    defer rig.deinit(a);
    var inst = a3.Instance.init(a, &rig, 0, .{ .max_layers = 1 }) catch return 0;
    defer inst.deinit(a);
    inst.evaluate(&.{.{ .clip = 0, .time = seconds }}) catch return 0;
    return inst.skinMatrices()[0][12];
}
