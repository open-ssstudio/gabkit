//! Reflected edit descriptors are static. A registry binds them to live settings and stages writes for the host.
const std = @import("std");

pub const Kind = enum { bool, int, float, choice, color, vec2, vec3, vec4 };
pub const Int = i129;

/// `Int` to f64 through u128. A direct `@floatFromInt` of an i129 has no libcall on aarch64 Android: LLVM aborts with "unsupported
/// library call operation" when a dev-profile APK (agent control on) reaches it.
pub fn intToFloat(v: Int) f64 {
    const magnitude: f64 = @floatFromInt(std.math.cast(u128, @abs(v)) orelse std.math.maxInt(u128));
    return if (v < 0) -magnitude else magnitude;
}
pub const Value = union(enum) {
    bool: bool,
    int: Int,
    float: f64,
    choice: u32,
    vec: [4]f64,
};

const IntegerRange = struct { min: Int, max: Int };

pub const Meta = struct {
    path: []const u8,
    group: []const u8,
    name: []const u8,
    kind: Kind,
    unit: []const u8,
    doc: []const u8,
    choices: []const []const u8 = &.{},
    display_choices: []const []const u8 = &.{},
    channels: u8 = 0,
    default: ?Value,
    min: ?f64,
    max: ?f64,
    step: ?f64,
    scalar_limit: f64,
    scalar_bits: u16,
    byte_color: bool,
    normalize: *const fn (Value) Value,
    integer_range: IntegerRange = .{ .min = 0, .max = 0 },
    offset: usize,
    read: *const fn (*const anyopaque) Value,
    write: *const fn (*anyopaque, Value) void,
};

pub const Row = struct {
    meta: *const Meta,
    default: Value,
    min: f64,
    max: f64,
    step: f64,
    ptr: *anyopaque,
    pending: ?Value = null,
    reset_pending: bool = false,
    built_in: bool = false,
    overridden: bool = false,
    observed_default: ?Value = null,
    from_file: bool = false,

    pub fn value(row: *const Row) Value {
        return if (row.built_in and !row.overridden) row.default else row.meta.read(row.ptr);
    }

    pub fn changed(row: *const Row) bool {
        if (row.built_in) return row.overridden;
        return row.changedValue(row.value());
    }

    pub fn changedValue(row: *const Row, current: Value) bool {
        return if (row.built_in) row.overridden else !equal(row.default, current);
    }

    /// Returns whether the requested value exceeded a declared or type bound.
    pub fn stage(row: *Row, edit: Value) error{InvalidValue}!bool {
        if (std.meta.activeTag(edit) != std.meta.activeTag(row.default)) return error.InvalidValue;
        const bounded: Value = switch (edit) {
            .bool => edit,
            .choice => |v| if (v < row.meta.choices.len) edit else return error.InvalidValue,
            .int => |v| .{ .int = std.math.clamp(v, row.meta.integer_range.min, row.meta.integer_range.max) },
            .float => |v| .{ .float = try row.clamp(v) },
            .vec => |v| blk: {
                var result = v;
                for (result[0..row.meta.channels]) |*component| component.* = try row.clamp(component.*);
                break :blk .{ .vec = result };
            },
        };
        row.pending = row.meta.normalize(bounded);
        row.reset_pending = false;
        return !equal(bounded, edit);
    }

    pub fn stageReset(row: *Row) void {
        row.pending = row.default;
        row.reset_pending = true;
    }

    fn clamp(row: *const Row, n: f64) error{InvalidValue}!f64 {
        if (!std.math.isFinite(n)) return error.InvalidValue;
        const meta = row.meta;
        const lo = if (meta.byte_color) 0 else -meta.scalar_limit;
        const hi = if (meta.byte_color) 1 else meta.scalar_limit;
        return std.math.clamp(n, @max(lo, meta.min orelse lo), @min(hi, meta.max orelse hi));
    }
};

pub const Registry = struct {
    pub const default_capacity = 1024;
    storage: []Row = &.{},
    count: usize = 0,

    pub fn init(storage: []Row) Registry {
        return .{ .storage = storage };
    }

    pub fn addTunables(registry: *Registry, comptime group: []const u8, settings: anytype) !void {
        const ptr = @typeInfo(@TypeOf(settings)).pointer;
        if (ptr.attrs.@"const" or ptr.size != .one) @compileError("tune requires a mutable struct pointer");
        if (group.len == 0) @compileError("tune group cannot be empty");
        const table = comptime blk: {
            @setEvalBranchQuota(1_000_000);
            break :blk descriptors(ptr.child, group, 0, null);
        };
        if (table.len > registry.storage.len - registry.count) {
            std.log.scoped(.tune).warn("{s}: {d} tunables exceed capacity {d} ({d} already registered)", .{
                group, registry.count + table.len, registry.storage.len, registry.count,
            });
            return error.TooManyTunables;
        }
        for (table) |*meta| {
            if (registry.find(meta.path) != null) return error.DuplicateTunable;
        }
        const base: [*]u8 = @ptrCast(settings);
        for (table) |*meta| {
            const field: *anyopaque = @ptrCast(base + meta.offset);
            const default = meta.default orelse meta.read(field);
            const magnitude: f64 = switch (default) {
                .float => |v| @abs(v),
                .int => |v| @abs(intToFloat(v)),
                .vec => |v| @max(@abs(v[0]), @abs(v[1]), @abs(v[2]), @abs(v[3])),
                else => 0,
            };
            const radius = @min(meta.scalar_limit, 2 * @max(1, magnitude));
            var min = meta.min orelse @min(meta.max orelse 0, if (meta.kind == .color) 0 else -radius);
            var max = meta.max orelse @max(meta.min orelse 0, if (meta.kind == .color) 1 else radius);
            const int_range = meta.integer_range;
            if (meta.kind == .int) {
                // An inferred display bound must include the exact default even when f64 rounds it.
                const drag_min = if (meta.min != null) int_range.min else @min(default.int, saturatedInt(@ceil(min)));
                const drag_max = if (meta.max != null) int_range.max else @max(default.int, saturatedInt(@floor(max)));
                min = intToFloat(std.math.clamp(drag_min, int_range.min, int_range.max));
                max = intToFloat(std.math.clamp(drag_max, int_range.min, int_range.max));
            }
            min = @max(min, -meta.scalar_limit);
            max = @min(max, meta.scalar_limit);
            registry.storage[registry.count] = .{
                .meta = meta,
                .default = default,
                .ptr = field,
                .min = min,
                .max = max,
                .step = meta.step orelse if (meta.kind == .int) 1 else @max(0.001, radius / 200),
            };
            registry.count += 1;
        }
    }

    pub fn rows(registry: *const Registry) []const Row {
        return registry.storage[0..registry.count];
    }

    pub fn indexOf(registry: *const Registry, path: []const u8) ?usize {
        for (registry.rows(), 0..) |*row, i| {
            if (std.mem.eql(u8, path, row.meta.path)) return i;
        }
        return null;
    }

    pub fn find(registry: *Registry, path: []const u8) ?*Row {
        return &registry.storage[registry.indexOf(path) orelse return null];
    }

    pub fn set(registry: *Registry, path: []const u8, edit: Value) !void {
        const row = registry.find(path) orelse return error.UnknownPath;
        if (try row.stage(edit)) std.log.scoped(.tune).warn("{s}: clamped_value", .{path});
    }

    pub fn hasPath(registry: *const Registry, path: []const u8) bool {
        if (path.len == 0) return true;
        for (registry.rows()) |*row| if (matches(row.meta.path, path)) return true;
        return false;
    }

    /// Empty path resets all rows. A group matches on a dot boundary.
    pub fn reset(registry: *Registry, path: []const u8) usize {
        var count: usize = 0;
        for (registry.storage[0..registry.count]) |*row| {
            if (!matches(row.meta.path, path)) continue;
            const changed = if (row.built_in)
                (if (row.pending != null) !row.reset_pending else row.overridden)
            else
                !equal(row.pending orelse row.value(), row.default);
            if (changed) count += 1;
            row.stageReset();
        }
        return count;
    }

    pub fn publishObservedDefaults(registry: *Registry) void {
        for (registry.storage[0..registry.count]) |*row| {
            const value = row.observed_default orelse continue;
            row.default = value;
            row.observed_default = null;
        }
    }

    pub fn apply(registry: *Registry) bool {
        return registry.applyIn(&.{}, false).touched;
    }

    pub const Applied = struct {
        touched: bool = false,
        /// A changed row's value lies inside `range`.
        inside: bool = false,
        /// Rows inside `range` stayed pending (`hold`).
        held: bool = false,
    };

    fn within(row: *const Row, range: []const u8) bool {
        const at = @intFromPtr(row.ptr);
        const lo = @intFromPtr(range.ptr);
        return range.len != 0 and at >= lo and at < lo + range.len;
    }

    /// A pending row points outside `range` (it may still be game state: a tunable in a World container's storage).
    pub fn pendingOutside(registry: *const Registry, range: []const u8) bool {
        for (registry.storage[0..registry.count]) |*row| if (row.pending != null and !within(row, range)) return true;
        return false;
    }

    /// `apply`, also saying whether a row it changed points into `range` (the rewind history: a tunable of the World).
    /// With `hold`, rows inside `range` stay pending, to apply on a later call (the World is the past while in history).
    pub fn applyIn(registry: *Registry, range: []const u8, hold: bool) Applied {
        var out: Applied = .{};
        for (registry.storage[0..registry.count]) |*row| {
            if (row.pending == null) continue;
            const inside = within(row, range);
            if (hold and inside) {
                out.held = true;
                continue;
            }
            const value = row.pending.?;
            const was_overridden = row.overridden;
            const old = row.value();
            if (row.built_in) row.overridden = !row.reset_pending;
            if (!row.built_in or row.overridden) row.meta.write(row.ptr, value);
            row.pending = null;
            row.reset_pending = false;
            const changed = was_overridden != row.overridden or !equal(old, row.value());
            out.touched = out.touched or changed;
            if (changed and inside) out.inside = true;
        }
        return out;
    }
};

pub fn equal(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .float => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(b.float)),
        .vec => |v| std.mem.eql(u64, &@as([4]u64, @bitCast(v)), &@as([4]u64, @bitCast(b.vec))),
        else => std.meta.eql(a, b),
    };
}

fn matches(name: []const u8, path: []const u8) bool {
    return path.len == 0 or std.mem.eql(u8, name, path) or inGroup(name, path);
}

pub fn inGroup(path: []const u8, group: []const u8) bool {
    return group.len != 0 and path.len > group.len and path[group.len] == '.' and std.mem.startsWith(u8, path, group);
}

fn saturatedInt(n: f64) Int {
    if (n >= @as(f64, @floatFromInt(std.math.maxInt(Int)))) return std.math.maxInt(Int);
    if (n <= @as(f64, @floatFromInt(std.math.minInt(Int)))) return std.math.minInt(Int);
    // Through u128, like `intToFloat`: `@intFromFloat` to an i129 has no libcall on aarch64 Android either.
    const magnitude: u128 = @intFromFloat(@abs(n));
    return if (n < 0) -@as(Int, magnitude) else magnitude;
}

/// A settings struct and its enclosing dev object must stay at stable addresses until shutdown.
pub fn register(dev: anytype, comptime group: []const u8, settings: anytype) !void {
    try dev.addTunables(group, settings);
}

const Hints = struct {
    min: ?f64 = null,
    max: ?f64 = null,
    min_int: ?Int = null,
    max_int: ?Int = null,
    step: ?f64 = null,
    unit: []const u8 = "",
    doc: []const u8 = "",
    color: bool = false,
    skip: bool = false,
};

fn fieldHints(comptime T: type, comptime name: []const u8) Hints {
    if (!@hasDecl(T, "tune") or !@hasField(@TypeOf(T.tune), name)) return .{};
    const hint = @field(T.tune, name);
    if (@TypeOf(hint) == @TypeOf(.color)) return switch (hint) {
        .color => .{ .color = true },
        .skip => .{ .skip = true },
        else => @compileError("unknown tune hint for " ++ name),
    };
    var hints: Hints = .{};
    for (@typeInfo(@TypeOf(hint)).@"struct".field_names) |field| {
        const value = @field(hint, field);
        switch (@typeInfo(@TypeOf(value))) {
            .comptime_int, .int => {
                @field(hints, field) = @as(f64, @floatFromInt(value));
                if (@typeInfo(@FieldType(T, name)) == .int) {
                    if (std.mem.eql(u8, field, "min")) hints.min_int = value;
                    if (std.mem.eql(u8, field, "max")) hints.max_int = value;
                }
            },
            else => @field(hints, field) = value,
        }
    }
    if ((hints.min != null and !std.math.isFinite(hints.min.?)) or
        (hints.max != null and !std.math.isFinite(hints.max.?)) or
        (hints.min != null and hints.max != null and hints.min.? > hints.max.?) or
        (hints.step != null and (!std.math.isFinite(hints.step.?) or hints.step.? <= 0)))
        @compileError("invalid tune range for " ++ name);
    return hints;
}

fn descriptors(comptime T: type, comptime group: []const u8, comptime offset: usize, comptime defaults: ?T) []const Meta {
    const info = @typeInfo(T);
    if (info != .@"struct" or info.@"struct".layout == .@"packed") @compileError("tune requires a non-packed struct");
    var table: []const Meta = &.{};
    for (info.@"struct".field_names, info.@"struct".field_types, info.@"struct".field_attrs) |name, F, attrs| {
        if (attrs.@"comptime") continue;
        const initial: ?F = if (defaults) |value| @field(value, name) else attrs.defaultValue(F);
        const hints = fieldHints(T, name);
        if (hints.skip) continue;
        const path = group ++ "." ++ name;
        const at = offset + @offsetOf(T, name);
        const dimensions = channels(F, hints.color);
        if (@typeInfo(F) == .@"struct" and dimensions == 0) {
            table = table ++ descriptors(F, path, at, initial);
        } else {
            const codec = Codec(F, dimensions, hints.color);
            const kind: Kind = switch (dimensions) {
                2 => .vec2,
                3 => if (hints.color) .color else .vec3,
                4 => if (hints.color) .color else .vec4,
                else => switch (@typeInfo(F)) {
                    .int => .int,
                    .float => .float,
                    .bool => .bool,
                    .@"enum" => .choice,
                    else => @compileError("unsupported tunable: " ++ path),
                },
            };
            const scalar = if (dimensions == 0) F else componentType(F, hints.color);
            const limit = if (@typeInfo(scalar) == .float) @as(f64, std.math.floatMax(scalar)) else std.math.floatMax(f64);
            const byte_color = dimensions != 0 and scalar == u8;
            const int_range: IntegerRange = if (kind == .int) blk: {
                if (@typeInfo(F).int.bits > 128) @compileError("tunables support integers up to 128 bits: " ++ path);
                const lo = @max(std.math.minInt(F), hints.min_int orelse saturatedInt(@ceil(hints.min orelse -std.math.floatMax(f64))));
                const hi = @min(std.math.maxInt(F), hints.max_int orelse saturatedInt(@floor(hints.max orelse std.math.floatMax(f64))));
                if (lo > hi) @compileError("tune range has no representable integer: " ++ path);
                break :blk .{ .min = lo, .max = hi };
            } else .{ .min = 0, .max = 0 };
            if ((hints.min orelse 0) > (if (byte_color) 1 else limit) or
                (hints.max orelse 0) < (if (byte_color) 0 else -limit))
            {
                @compileError("tune range is outside the field's type: " ++ path);
            }
            table = table ++ &[_]Meta{.{
                .path = path,
                .group = group,
                .name = name,
                .kind = kind,
                .unit = hints.unit,
                .doc = hints.doc,
                .choices = enumChoices(F, false),
                .display_choices = enumChoices(F, true),
                .channels = dimensions,
                .default = if (initial) |v| codec.encode(v) else null,
                .min = hints.min,
                .max = hints.max,
                .step = hints.step,
                .scalar_limit = limit,
                .scalar_bits = if (@typeInfo(scalar) == .float) @bitSizeOf(scalar) else 0,
                .byte_color = byte_color,
                .integer_range = int_range,
                .normalize = codec.normalize,
                .offset = at,
                .read = codec.read,
                .write = codec.write,
            }};
        }
    }
    return table;
}

fn enumChoices(comptime T: type, comptime display: bool) []const []const u8 {
    if (@typeInfo(T) != .@"enum") return &.{};
    var result: []const []const u8 = &.{};
    for (@typeInfo(T).@"enum".field_names) |name|
        result = result ++ &[_][]const u8{if (display) displayChoice(name) else name};
    return result;
}

fn displayChoice(name: []const u8) []const u8 {
    const first_line = std.mem.indexOfAny(u8, name, "\r\n") orelse name.len;
    var end = @min(128, first_line);
    while (end < name.len and name[end] & 0xc0 == 0x80) end -= 1;
    return name[0..end];
}

const vector_names = [_][]const u8{ "x", "y", "z", "w" };
const color_names = [_][]const u8{ "r", "g", "b", "a" };

fn channels(comptime T: type, comptime color: bool) u8 {
    const min = if (color) 3 else 2;
    const n = switch (@typeInfo(T)) {
        .array => |a| a.len,
        .vector => |v| v.len,
        .@"struct" => |s| blk: {
            if (s.field_names.len < min or s.field_names.len > 4) break :blk 0;
            const names = if (color) color_names else vector_names;
            for (names[0..s.field_names.len]) |name| {
                if (!@hasField(T, name) or @FieldType(T, name) != @FieldType(T, names[0])) break :blk 0;
            }
            break :blk s.field_names.len;
        },
        else => 0,
    };
    if (color and (n < min or n > 4)) @compileError("colour hint requires RGB or RGBA components");
    if (n < min or n > 4) return 0;
    const scalar = componentType(T, color);
    if (@typeInfo(scalar) == .float or (color and scalar == u8)) return n;
    if (color) @compileError("colour components must be floats or u8");
    return 0;
}

fn componentType(comptime T: type, comptime color: bool) type {
    return switch (@typeInfo(T)) {
        .array => |a| a.child,
        .vector => |v| v.child,
        .@"struct" => @FieldType(T, if (color) "r" else "x"),
        else => unreachable,
    };
}

fn Codec(comptime T: type, comptime n: u8, comptime color: bool) type {
    return struct {
        const names = if (color) color_names else vector_names;

        fn encode(v: T) Value {
            if (n != 0) {
                const C = componentType(T, color);
                var values: [4]f64 = @splat(0);
                inline for (0..n) |i| {
                    const x = if (@typeInfo(T) == .@"struct") @field(v, names[i]) else v[i];
                    values[i] = if (C == u8) @as(f64, @floatFromInt(x)) / 255 else @floatCast(x);
                }
                return .{ .vec = values };
            }
            return switch (@typeInfo(T)) {
                .int => .{ .int = v },
                .float => .{ .float = @floatCast(v) },
                .bool => .{ .bool = v },
                .@"enum" => blk: {
                    inline for (@typeInfo(T).@"enum".field_values, 0..) |tag, i| {
                        if (@backingInt(v) == tag) break :blk .{ .choice = i };
                    }
                    break :blk .{ .choice = std.math.maxInt(u32) };
                },
                else => unreachable,
            };
        }

        fn read(ptr: *const anyopaque) Value {
            const field: *align(1) const T = @ptrCast(ptr);
            return encode(field.*);
        }

        fn normalize(value: Value) Value {
            return encode(decode(value));
        }

        fn write(ptr: *anyopaque, value: Value) void {
            const field: *align(1) T = @ptrCast(ptr);
            if (@typeInfo(T) == .@"enum" and value.choice >= @typeInfo(T).@"enum".field_names.len) return;
            field.* = decode(value);
        }

        fn decode(value: Value) T {
            if (n != 0) {
                const C = componentType(T, color);
                var next: T = undefined;
                inline for (0..n) |i| {
                    const x: C = if (C == u8) @intFromFloat(@round(std.math.clamp(value.vec[i], 0, 1) * 255)) else @floatCast(value.vec[i]);
                    if (@typeInfo(T) == .@"struct") @field(next, names[i]) = x else next[i] = x;
                }
                return next;
            }
            return switch (@typeInfo(T)) {
                .int => @intCast(value.int),
                .float => @floatCast(value.float),
                .bool => value.bool,
                .@"enum" => blk: {
                    inline for (@typeInfo(T).@"enum".field_values, 0..) |tag, i| {
                        if (value.choice == i) break :blk @fromBackingInt(@intCast(tag));
                    }
                    unreachable;
                },
                else => unreachable,
            };
        }
    };
}

test "Int to f64 and f64 to Int agree with the direct conversions and saturate at the i129 extremes" {
    const t = std.testing;
    const two128: f64 = 0x1p128;
    try t.expectEqual(@as(f64, 0), intToFloat(0));
    try t.expectEqual(@as(f64, 1), intToFloat(1));
    try t.expectEqual(@as(f64, -1), intToFloat(-1));
    try t.expectEqual(@as(f64, 0x1p127), intToFloat(@as(Int, 1) << 127));
    try t.expectEqual(@as(f64, -0x1p127), intToFloat(-(@as(Int, 1) << 127)));
    // maxInt(i129) is 2^128 - 1: it rounds to 2^128 in f64. minInt(i129) is -2^128, whose magnitude does not fit a u128.
    try t.expectEqual(two128, intToFloat(std.math.maxInt(Int)));
    try t.expectEqual(-two128, intToFloat(std.math.minInt(Int)));
    // `inline` keeps the reference conversion at compile time: a run-time i129 `@floatFromInt` aborts LLVM on aarch64 (Android and macOS).
    inline for ([_]Int{ 7, -7, 1 << 53, -(1 << 53), (1 << 100) + 12345, -((1 << 100) + 12345) }) |v|
        try t.expectEqual(@as(f64, @floatFromInt(v)), intToFloat(v));

    try t.expectEqual(@as(Int, 0), saturatedInt(0));
    try t.expectEqual(@as(Int, 0), saturatedInt(-0.0));
    try t.expectEqual(@as(Int, 42), saturatedInt(42));
    try t.expectEqual(@as(Int, -42), saturatedInt(-42));
    try t.expectEqual(@as(Int, 1) << 127, saturatedInt(0x1p127));
    try t.expectEqual(-(@as(Int, 1) << 127), saturatedInt(-0x1p127));
    try t.expectEqual(std.math.maxInt(Int), saturatedInt(two128));
    try t.expectEqual(std.math.minInt(Int), saturatedInt(-two128));
    try t.expectEqual(std.math.maxInt(Int), saturatedInt(1e300));
    try t.expectEqual(std.math.minInt(Int), saturatedInt(-1e300));
    try t.expectEqual(std.math.maxInt(Int), saturatedInt(std.math.floatMax(f64)));
}
