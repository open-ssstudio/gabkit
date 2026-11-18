//! gk_save: save envelope, migrations, shape lock, slot store. Format: docs/formats/save.md.

pub const Doc = @import("doc.zig");
pub const migrate = @import("migrate.zig");
pub const shape = @import("shape.zig");
pub const module = @import("module.zig");
pub const store = @import("store.zig");

pub const Module = module.Module;
pub const lockEntries = module.lockEntries;
pub const Op = migrate.Op;
pub const Step = migrate.Step;
pub const Conflict = migrate.Conflict;
pub const Store = store.Store;
pub const LockEntry = shape.LockEntry;
pub const schema_version = Doc.schema_version;

test {
    @import("std").testing.refAllDecls(@This());
}
