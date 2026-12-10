//! The game components of the scene fixture: resss04's prop data and the landmark on a set piece's root, in the shape of
//! `TemplateProp` (`src/logic/map/types.zig`), in metres. The rules of a game import the same file.

const gk_scene = @import("gk_scene");

pub const Prop = struct {
    /// Half the blocking box, in whole metres; 0 is no blocking.
    block_half: [2]u8 = .{ 0, 0 },
    fire: bool = false,
    smoke: bool = false,
};

pub const LandmarkKind = enum(u8) { beacon_gate, bone_shrine, ruined_keep, lavafall };

pub const Landmark = struct {
    kind: LandmarkKind = .beacon_gate,
    /// Where the boss of the set piece appears.
    boss_spawn: gk_scene.ObjectRef = .{},
};

pub const components = .{ .prop = Prop, .landmark = Landmark };
