//! gk_config: blob v2 format, reader, comptime tables, baker, registry, constants, type registry, LiveApply core.
//!
//! A schema is a Zig struct. For a scalar list, declare `field: ScalarList(T) = &.{}` (omit the
//! default to require a JSON array). `Table.get(.field, i)` returns a borrowed `[]const T`,
//! including `[]const StrRef` for strings and `[]const RowRef(Target)` for references. Use
//! `Table.str(ref)` to get string bytes and `ref.index()` to get a reference's row id. A typed
//! nonempty default can supply list elements directly. The defaults for string and reference list
//! elements are limited to empty strings and `.none` respectively.
//!
//! Use `field: ?T` for a nullable scalar or an unkeyed child struct. Both an omitted field
//! and JSON null return null, with or without an explicit `= null` default. Other fields use
//! their schema default on omission or null. Present child objects read as `?Child` via `get`
//! or as a one-row table via `optionalChild(.field, i)`. `row(i)` returns the schema struct.
//! `col(.field)` remains a borrowed slice for fixed-width, non-optional columns.
//! Scalar lists and child objects use JSON input. An empty CSV cell counts as omitted.
//! Borrowed slices and views live as long as their blob. A registry reload invalidates them.
//!
//! Constants default to f64 for JSON floats. Pass `.{ .float_type = .f32 }` to
//! `constants.generateWith`, `bakeBlobWith` and `shapeIdWith`, or use `gk-bake constants … --f32`.
//! Decimal floats round directly to f32 at bake time. Integer-only fields stay integers.
//! The float type is part of the generated shape id for each float field.
//!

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
pub const ScalarList = schema.ScalarList;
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
