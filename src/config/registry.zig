//! Registry of loaded config blobs (tables and constants): owns an aligned copy of each blob's bytes, tracks the
//! content version per entry, and replaces bytes on reload.
//!
//! Single-threaded, like a world. A reload frees the old bytes, so every `Table` view, `str` slice and constants
//! handle taken before it is invalid afterwards; re-fetch with `get` (compare `generation` to notice).
//! `suspendReloads` holds validated candidate bytes back until `resumeReloads`, so a battle in flight keeps one
//! consistent configuration.

const std = @import("std");
const foundation = @import("gk_foundation");
const blob = @import("blob.zig");
const schema = @import("schema.zig");
const table = @import("table.zig");
const constants = @import("constants.zig");

const Allocator = std.mem.Allocator;
const ErrorDetail = foundation.ErrorDetail;

pub const ValidateFn = *const fn (bytes: []const u8, detail: *ErrorDetail) table.LoadError!void;

pub const RegistryError = table.LoadError || error{ OutOfMemory, NotFound, AlreadyExists };

pub const ReloadResult = enum {
    /// Bytes replaced, version bumped.
    applied,
    /// Registry suspended: candidate validated and held until `resumeReloads`.
    deferred,
    /// Same content version as the current bytes; nothing changed.
    unchanged,
};

/// Schema (or constants shape) id and content version of a table blob or constants blob.
pub fn peekAny(bytes: []const u8) error{CorruptData}!blob.Info {
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], &constants.magic)) return constants.inspect(bytes);
    return blob.peek(bytes) catch error.CorruptData;
}

pub fn fmix64(x: u64) u64 {
    var k = x;
    k ^= k >> 33;
    k *%= 0xff51afd7ed558ccd;
    k ^= k >> 33;
    k *%= 0xc4ceb9fe1a85ec53;
    k ^= k >> 33;
    return k;
}

pub const Entry = struct {
    schema_id: u64,
    bytes: []align(blob.base_align) u8,
    /// Content version: the blob's XxHash3 content hash.
    version: u64,
    /// Incremented on every applied reload.
    generation: u32 = 0,
    pending: ?[]align(blob.base_align) u8 = null,
    validate: ValidateFn,
};

pub const ConfigRegistry = struct {
    allocator: Allocator,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    suspended: bool = false,

    pub fn init(allocator: Allocator) ConfigRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ConfigRegistry) void {
        for (self.entries.keys(), self.entries.values()) |k, e| {
            self.allocator.free(e.bytes);
            if (e.pending) |p| self.allocator.free(p);
            self.allocator.free(k);
        }
        self.entries.deinit(self.allocator);
    }

    fn tableValidator(comptime S: type) ValidateFn {
        return struct {
            fn f(bytes: []const u8, detail: *ErrorDetail) table.LoadError!void {
                _ = try table.Table(S, .{}).loadDetail(bytes, detail);
            }
        }.f;
    }

    /// Validates `bytes` (any alignment) and stores a private aligned copy under the schema's table name.
    pub fn register(self: *ConfigRegistry, comptime S: type, bytes: []const u8, detail: *ErrorDetail) RegistryError!void {
        return self.registerRaw(comptime schema.tableName(S), bytes, tableValidator(S), detail);
    }

    /// Registers a constants blob (see `constants.zig`) under `name`.
    pub fn registerConstants(self: *ConfigRegistry, name: []const u8, bytes: []const u8, detail: *ErrorDetail) RegistryError!void {
        return self.registerRaw(name, bytes, constants.validate, detail);
    }

    pub fn registerRaw(self: *ConfigRegistry, name: []const u8, bytes: []const u8, validate: ValidateFn, detail: *ErrorDetail) RegistryError!void {
        if (self.entries.contains(name)) {
            detail.set("config '{s}' is already registered", .{name});
            return error.AlreadyExists;
        }
        const copy = try self.copyValidated(bytes, validate, detail);
        errdefer self.allocator.free(copy);
        const info = peekAny(copy) catch unreachable; // validated
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        try self.entries.put(self.allocator, key, .{
            .schema_id = info.schema_id,
            .bytes = copy,
            .version = info.content_hash,
            .validate = validate,
        });
    }

    fn copyValidated(self: *ConfigRegistry, bytes: []const u8, validate: ValidateFn, detail: *ErrorDetail) RegistryError![]align(blob.base_align) u8 {
        const copy = try self.allocator.alignedAlloc(u8, .@"8", bytes.len);
        errdefer self.allocator.free(copy);
        @memcpy(copy, bytes);
        try validate(copy, detail);
        return copy;
    }

    /// Typed view of a registered table. Null when absent or registered under a different schema.
    pub fn get(self: *const ConfigRegistry, comptime S: type) ?table.Table(S, .{}) {
        const e = self.entries.get(comptime schema.tableName(S)) orelse return null;
        if (e.schema_id != comptime schema.schemaIdOf(S)) return null;
        return table.Table(S, .{}).viewValidated(e.bytes);
    }

    /// Raw bytes of a registered blob (constants, or anything registered by name).
    pub fn blobBytes(self: *const ConfigRegistry, name: []const u8) ?[]const u8 {
        const e = self.entries.get(name) orelse return null;
        return e.bytes;
    }

    pub fn find(self: *const ConfigRegistry, name: []const u8) ?*const Entry {
        return self.entries.getPtr(name);
    }

    pub fn version(self: *const ConfigRegistry, name: []const u8) ?u64 {
        return (self.entries.get(name) orelse return null).version;
    }

    pub fn generation(self: *const ConfigRegistry, name: []const u8) ?u32 {
        return (self.entries.get(name) orelse return null).generation;
    }

    /// Order-independent fingerprint of every loaded config: XOR of `fmix64(version)` per entry. Replays stamp it.
    pub fn aggregateVersion(self: *const ConfigRegistry) u64 {
        var acc: u64 = 0;
        for (self.entries.values()) |e| acc ^= fmix64(e.version);
        return acc;
    }

    pub fn isSuspended(self: *const ConfigRegistry) bool {
        return self.suspended;
    }

    pub fn suspendReloads(self: *ConfigRegistry) void {
        self.suspended = true;
    }

    /// Lifts the suspension and applies every held candidate.
    pub fn resumeReloads(self: *ConfigRegistry) void {
        self.suspended = false;
        for (self.entries.values()) |*e| {
            if (e.pending) |p| {
                e.pending = null;
                self.swap(e, p);
            }
        }
    }

    fn swap(self: *ConfigRegistry, e: *Entry, new_bytes: []align(blob.base_align) u8) void {
        const info = peekAny(new_bytes) catch unreachable; // validated
        self.allocator.free(e.bytes);
        e.bytes = new_bytes;
        e.version = info.content_hash;
        e.generation +%= 1;
    }

    /// Validates `new_bytes` against the entry's schema; on success replaces the entry's bytes in one step (or
    /// holds them while suspended). On any error the registry is untouched.
    pub fn reload(self: *ConfigRegistry, name: []const u8, new_bytes: []const u8, detail: *ErrorDetail) RegistryError!ReloadResult {
        const e = self.entries.getPtr(name) orelse {
            detail.set("config '{s}' is not registered", .{name});
            return error.NotFound;
        };
        const copy = try self.copyValidated(new_bytes, e.validate, detail);
        errdefer self.allocator.free(copy);
        const info = peekAny(copy) catch unreachable;
        if (self.suspended) {
            if (e.pending) |p| self.allocator.free(p);
            e.pending = if (info.content_hash == e.version) null else copy;
            if (e.pending == null) {
                self.allocator.free(copy);
                return .unchanged;
            }
            return .deferred;
        }
        if (info.content_hash == e.version) {
            self.allocator.free(copy);
            return .unchanged;
        }
        self.swap(e, copy);
        return .applied;
    }
};

test "register, reload, suspend, aggregate" {
    const bake = @import("bake.zig");
    const Item = struct {
        pub const key = .code;
        pub const table_name = "items";
        code: u32,
        cost: u32,
    };
    const a = std.testing.allocator;
    var d: ErrorDetail = .{};
    const v1 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":5}]", &d);
    defer a.free(v1);
    const v2 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":6}]", &d);
    defer a.free(v2);
    const v3 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":7}]", &d);
    defer a.free(v3);

    var reg = ConfigRegistry.init(a);
    defer reg.deinit();
    try std.testing.expectEqual(@as(u64, 0), reg.aggregateVersion());
    try reg.register(Item, v1, &d);
    try std.testing.expectError(error.AlreadyExists, reg.register(Item, v1, &d));
    const agg1 = reg.aggregateVersion();
    try std.testing.expect(agg1 != 0);
    try std.testing.expectEqual(@as(u32, 5), reg.get(Item).?.row(0).cost);

    try std.testing.expectEqual(ReloadResult.unchanged, try reg.reload("items", v1, &d));
    try std.testing.expectEqual(ReloadResult.applied, try reg.reload("items", v2, &d));
    try std.testing.expectEqual(@as(u32, 6), reg.get(Item).?.row(0).cost);
    try std.testing.expectEqual(@as(?u32, 1), reg.generation("items"));
    try std.testing.expect(reg.aggregateVersion() != agg1);

    // a bad candidate leaves everything as it was
    var bad = try a.alignedAlloc(u8, .@"8", v3.len);
    defer a.free(bad);
    @memcpy(bad, v3);
    bad[bad.len - 1] ^= 1;
    try std.testing.expectError(error.CorruptData, reg.reload("items", bad, &d));
    try std.testing.expectEqual(@as(u32, 6), reg.get(Item).?.row(0).cost);
    try std.testing.expectError(error.NotFound, reg.reload("nope", v3, &d));

    reg.suspendReloads();
    try std.testing.expectEqual(ReloadResult.deferred, try reg.reload("items", v3, &d));
    try std.testing.expectEqual(@as(u32, 6), reg.get(Item).?.row(0).cost);
    reg.resumeReloads();
    try std.testing.expectEqual(@as(u32, 7), reg.get(Item).?.row(0).cost);
    try std.testing.expectEqual(@as(?u32, 2), reg.generation("items"));

    // order independence: two entries XOR the same either way
    try std.testing.expectEqual(fmix64(reg.version("items").?), reg.aggregateVersion());
}
