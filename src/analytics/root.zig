//! gk_analytics: typed analytics events checked against Firebase's limits at compile time, and the fixed record queue
//! the host's sinks read. Headless: no I/O, no allocation. The host side (`host.analytics`, `host.firebase`) owns the
//! sinks and the platform calls. See docs/analytics.md.

pub const limits = @import("limits.zig");
pub const queue = @import("queue.zig");
pub const catalog = @import("catalog.zig");

pub const Catalog = catalog.Catalog;
pub const Queue = queue.Queue;
pub const Value = queue.Value;
pub const Param = queue.Param;
pub const Consent = queue.Consent;
pub const Stats = queue.Stats;
pub const Reader = queue.Reader;
pub const formatRecord = queue.formatRecord;
pub const record_sep = queue.record_sep;
pub const field_sep = queue.field_sep;
pub const default_bytes = queue.default_bytes;
pub const checkName = limits.checkName;
pub const Kind = limits.Kind;

test {
    @import("std").testing.refAllDecls(@This());
}
