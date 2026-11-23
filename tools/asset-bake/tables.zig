//! Config table schemas the baker knows. A table asset names its schema in its import settings (`.table = "units"`);
//! the schema is a Zig type, so the driver that links this library supplies the list. The stock `gk-asset-bake`
//! links GabKit's demo schemas; a game builds its own baker executable with its own (docs/assets.md).

const std = @import("std");
const gabkit = @import("gabkit");
const config = gabkit.config;
const ErrorDetail = gabkit.foundation.ErrorDetail;
const Allocator = std.mem.Allocator;

pub const TableDef = struct {
    name: []const u8,
    schema_id: u64,
    bake: *const fn (a: Allocator, source: []const u8, options: config.bake.BakeOptions, detail: *ErrorDetail) anyerror![]align(8) u8,
    /// Writes `pub const <enum_name> = enum(u32) {...}` for a string-keyed table; `error.NoStringKey` otherwise.
    keys: *const fn (bytes: []const u8, enum_name: []const u8, w: *std.Io.Writer) anyerror!void,
};

pub fn tableDef(comptime S: type) TableDef {
    const impl = struct {
        fn bake(a: Allocator, source: []const u8, options: config.bake.BakeOptions, detail: *ErrorDetail) anyerror![]align(8) u8 {
            return config.bake.bakeWith(S, a, source, options, detail);
        }
        fn keys(bytes: []const u8, enum_name: []const u8, w: *std.Io.Writer) anyerror!void {
            const T = config.Table(S, .{});
            if (comptime T.Key != []const u8) return error.NoStringKey;
            return config.bake.emitKeyEnum(S, bytes, enum_name, w);
        }
    };
    return .{ .name = config.schema.tableName(S), .schema_id = config.schema.schemaIdOf(S), .bake = impl.bake, .keys = impl.keys };
}

pub fn find(tables: []const TableDef, name: []const u8) ?TableDef {
    for (tables) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}
