//! gk_config: blob v1 format, reader, comptime tables, baker, registry, constants, type registry, LiveApply core.

pub const blob = @import("blob.zig");
pub const schema = @import("schema.zig");
pub const table = @import("table.zig");
pub const bake = @import("bake.zig");
pub const registry = @import("registry.zig");
pub const constants = @import("constants.zig");
pub const type_registry = @import("type_registry.zig");
pub const live_apply = @import("live_apply.zig");
pub const live_transport = @import("live_transport.zig");

pub const StrRef = schema.StrRef;
pub const RowRef = schema.RowRef;
pub const ChildList = schema.ChildList;
pub const Table = table.Table;
pub const TableOptions = table.TableOptions;
pub const ConfigBytes = table.ConfigBytes;
pub const LoadError = table.LoadError;
pub const ConfigRegistry = registry.ConfigRegistry;
pub const ReloadResult = registry.ReloadResult;
pub const TypeRegistry = type_registry.TypeRegistry;
pub const LiveListener = live_transport.LiveListener;
pub const fmix64 = registry.fmix64;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("bake_test.zig");
}
