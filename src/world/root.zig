//! gk_world: the World's plain-data containers, type registry, snapshot and restore with migration, world hash, and
//! the headless App. Docs: docs/world.md; image format: docs/formats/world-image.md.

pub const registry = @import("registry.zig");
pub const snapshot = @import("snapshot.zig");
pub const codec = @import("codec.zig");
pub const schema = @import("schema.zig");
pub const memory = @import("memory.zig");
pub const app = @import("app.zig");
pub const path = @import("path.zig");
pub const save = @import("save.zig");

const diff_impl = @import("diff.zig");
const table = @import("table.zig");
const list = @import("list.zig");

pub const Table = table.Table;
pub const TableOf = table.TableOf;
pub const List = list.List;
pub const ListOf = list.ListOf;
pub const Options = table.Options;
pub const Layout = table.Layout;
pub const Stats = table.Stats;

pub const App = app.App;
pub const Headless = app.Headless;
pub const Ctx = app.Ctx;
pub const Ext = app.Ext;
pub const TypeId = app.TypeId;
pub const typeId = app.typeId;

pub const MemoryEntry = memory.Entry;
pub const memoryReport = memory.report;
pub const containerCount = memory.containerCount;

pub const RestoreReport = snapshot.Report;
pub const hash = snapshot.hash;

pub const diff = diff_impl.diff;
pub const Difference = diff_impl.Difference;
pub const Text = diff_impl.Text;
pub const max_differences = diff_impl.max_differences;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
    _ = @import("tests_restore.zig");
    _ = @import("tests_hash.zig");
    _ = @import("tests_path.zig");
    _ = @import("tests_list.zig");
    _ = @import("tests_save.zig");
    _ = @import("tests_diff.zig");
}
