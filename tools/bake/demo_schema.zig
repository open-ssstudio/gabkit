//! Test schemas for the generic baker driver. A real game builds its own bake executable that imports its own
//! schemas and calls `gabkit.config.bake`; these show the vocabulary.

const config = @import("gabkit").config;

pub const Faction = struct {
    pub const key = .id;
    pub const table_name = "factions";
    id: config.StrRef,
    color: u32 = 0xFFFFFF,
};

pub const Skill = struct {
    pub const table_name = "skills";
    name: config.StrRef,
    power: u16 = 1,
};

pub const Role = enum(u8) { melee, ranged, support };

pub const Unit = struct {
    pub const key = .id;
    pub const table_name = "units";
    id: config.StrRef,
    hp: f32,
    level: i16 = 1,
    flying: bool = false,
    role: Role = .melee,
    faction: config.RowRef(Faction) = .none,
    leader: config.RowRef(@This()) = .none,
    skills: config.ChildList(Skill) = .{},
};
