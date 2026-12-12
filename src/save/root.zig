//! gk_save: save envelope, migrations, shape lock, slot store. Format: docs/formats/save.md.

pub const Doc = @import("doc.zig");
pub const migrate = @import("migrate.zig");
pub const shape = @import("shape.zig");
pub const module = @import("module.zig");
pub const store = @import("store.zig");
/// Signed saves: the MAC that detects edits (`docs/formats/save.md` "Signed saves").
pub const sign = @import("sign.zig");
pub const world = @import("world.zig");
/// Typed device settings in their own file: `settings.Settings(Module)` (`docs/formats/save.md` "Device settings").
pub const settings = @import("settings.zig");

pub const Module = module.Module;
pub const lockEntries = module.lockEntries;
pub const Op = migrate.Op;
pub const Step = migrate.Step;
pub const Conflict = migrate.Conflict;
/// Number access for custom migration steps (numbers arrive as `.number_string`): see `migrate.intOf`.
pub const intOf = migrate.intOf;
pub const floatOf = migrate.floatOf;
pub const setNumber = migrate.setNumber;
pub const Store = store.Store;
/// Short name for `settings.Settings`.
pub const Settings = settings.Settings;
/// How far a loaded save can be trusted, and the key that signs saves: see `sign`.
pub const Trust = sign.Trust;
pub const Signer = sign.Signer;
pub const LockEntry = shape.LockEntry;
pub const schema_version = Doc.schema_version;
pub const max_depth = Doc.max_depth;

pub const WorldModule = world.WorldModule;
pub const WorldConfig = world.WorldConfig;
pub const AppModule = world.AppModule;
pub const AppOptions = world.AppOptions;
pub const ApplyOptions = world.ApplyOptions;
pub const ApplyError = world.ApplyError;

test {
    @import("std").testing.refAllDecls(@This());
}
