//! Flat JSON documents keyed by reflected paths. Parsing and I/O use bounded scratch storage.
const std = @import("std");
const tune = @import("tune.zig");

pub const default_path = "tune/overrides.json";
pub const max_file_bytes = 64 * 1024;
pub const Format = enum { json, diff, all };
pub const Problem = enum { unknown_path, invalid_value, clamped_value, non_finite };

pub const Diagnostics = struct {
    ctx: ?*anyopaque = null,
    report: *const fn (?*anyopaque, []const u8, Problem) void = log,

    fn log(_: ?*anyopaque, path: []const u8, problem: Problem) void {
        std.log.scoped(.tune).warn("{s}: {s}", .{ path, @tagName(problem) });
    }
};

/// Owns the most recent valid document. Parse into the inactive buffer so a bad edit leaves it intact.
pub const Cache = struct {
    scratch: [2][2 * max_file_bytes]u8 = undefined,
    active: u1 = 0,
    values: std.json.ObjectMap = .{},
    digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    report_pending: bool = false,

    pub fn loadFile(cache: *Cache, registry: *tune.Registry, dir: std.Io.Dir, io: std.Io, path: []const u8, bytes: []u8, diagnostics: Diagnostics) !void {
        const source = try dir.readFile(io, path, bytes);
        try cache.load(registry, source, diagnostics);
    }

    fn parse(cache: *Cache, source: []const u8) !std.json.ObjectMap {
        if (source.len > max_file_bytes) return error.OverridesTooLarge;
        var fixed: std.heap.FixedBufferAllocator = .init(&cache.scratch[cache.active ^ 1]);
        const value = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), source, .{
            .parse_numbers = false,
            .allocate = .alloc_always,
        }) catch return error.InvalidOverrides;
        if (value != .object) return error.InvalidOverrides;
        return value.object;
    }

    fn publish(cache: *Cache, values: std.json.ObjectMap, source: []const u8) bool {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        const changed = if (cache.digest) |old| !std.mem.eql(u8, &old, &digest) else true;
        cache.digest = digest;
        cache.active ^= 1;
        cache.values = values;
        return changed;
    }

    pub fn load(cache: *Cache, registry: *tune.Registry, source: []const u8, diagnostics: Diagnostics) !void {
        const values = try cache.parse(source);
        if (cache.publish(values, source)) cache.report_pending = true;
        for (registry.storage[0..registry.count]) |*row| {
            if (cache.values.get(row.meta.path)) |entry| {
                stageFile(row, entry, diagnostics);
            } else if (row.from_file) {
                row.stageReset();
                row.from_file = false;
            }
        }
    }

    pub fn saveFile(cache: *Cache, registry: *tune.Registry, dir: std.Io.Dir, io: std.Io, path: []const u8, bytes: []u8) !?std.Io.File.Stat {
        const source = try serialize(registry, bytes, .{ .format = .json, .cache = cache });
        // Keep the old document and ownership if serialization, parsing or replacement fails.
        const values = try cache.parse(source);
        const stat = try replaceFile(dir, io, path, source);
        _ = cache.publish(values, source);
        for (registry.storage[0..registry.count]) |*row|
            row.from_file = cache.values.contains(row.meta.path);
        return stat;
    }

    pub fn stageNewRows(cache: *const Cache, rows: []tune.Row, diagnostics: Diagnostics) void {
        for (rows) |*row| {
            if (cache.values.get(row.meta.path)) |entry| stageFile(row, entry, diagnostics);
        }
    }

    pub fn reportUnknown(cache: *Cache, registry: *const tune.Registry, diagnostics: Diagnostics) void {
        if (!cache.report_pending) return;
        cache.report_pending = false;
        for (cache.values.keys()) |path| {
            if (registry.indexOf(path) == null) diagnostics.report(diagnostics.ctx, path, .unknown_path);
        }
    }
};

fn stageFile(row: *tune.Row, value: std.json.Value, diagnostics: Diagnostics) void {
    const clamped = stageJson(row, value) catch {
        diagnostics.report(diagnostics.ctx, row.meta.path, .invalid_value);
        return;
    };
    row.from_file = true;
    if (clamped) diagnostics.report(diagnostics.ctx, row.meta.path, .clamped_value);
}

/// The console also accepts a bare enum name. Everything else uses the file's JSON literals.
pub fn stageText(row: *tune.Row, source: []const u8) !bool {
    const text = std.mem.trim(u8, source, " \t\r\n");
    if (row.meta.kind == .choice and (text.len == 0 or text[0] != '"'))
        return stageJson(row, .{ .string = text });
    var scratch: [2048]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const value = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), text, .{
        .parse_numbers = false,
    }) catch return error.InvalidValue;
    return stageJson(row, value);
}

pub fn stageJson(row: *tune.Row, value: std.json.Value) !bool {
    const edit: tune.Value = switch (row.meta.kind) {
        .bool => .{ .bool = if (value == .bool) value.bool else return error.InvalidValue },
        .int => .{ .int = if (value == .number_string) parseInt(value.number_string) catch return error.InvalidValue else return error.InvalidValue },
        .float => .{ .float = try number(value) },
        .choice => blk: {
            if (value != .string) return error.InvalidValue;
            for (row.meta.choices, 0..) |name, i| {
                if (std.mem.eql(u8, name, value.string)) break :blk .{ .choice = @intCast(i) };
            }
            return error.InvalidValue;
        },
        .vec2, .vec3, .vec4, .color => blk: {
            if (value != .array or value.array.items.len != row.meta.channels) return error.InvalidValue;
            var components: [4]f64 = @splat(0);
            for (value.array.items, 0..) |part, i| components[i] = try number(part);
            break :blk .{ .vec = components };
        },
    };
    return row.stage(edit);
}

fn parseInt(text: []const u8) !tune.Int {
    if (std.mem.indexOfAny(u8, text, ".eE") != null) return error.InvalidValue;
    return std.fmt.parseInt(tune.Int, text, 10) catch |err| switch (err) {
        error.Overflow => if (text[0] == '-') std.math.minInt(tune.Int) else std.math.maxInt(tune.Int),
        else => err,
    };
}

fn number(value: std.json.Value) !f64 {
    if (value != .number_string) return error.InvalidValue;
    return std.fmt.parseFloat(f64, value.number_string) catch error.InvalidValue;
}

pub fn writeValue(row: *const tune.Row, value: tune.Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (value) {
        .bool => |v| try std.json.Stringify.value(v, .{}, writer),
        .int => |v| try writer.print("{d}", .{v}),
        .float => |v| try writeFloat(row, v, writer),
        .choice => |v| if (v < row.meta.choices.len) try std.json.Stringify.value(row.meta.choices[v], .{}, writer) else try writer.writeAll("null"),
        .vec => |v| {
            try writer.writeByte('[');
            for (v[0..row.meta.channels], 0..) |component, i| {
                if (i != 0) try writer.writeByte(',');
                try writeFloat(row, component, writer);
            }
            try writer.writeByte(']');
        },
    }
}

pub fn writeFloat(row: *const tune.Row, value: f64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (!std.math.isFinite(value)) return writer.writeAll("null");
    return switch (row.meta.scalar_bits) {
        16 => writeFiniteFloat(writer, @as(f16, @floatCast(value))),
        32 => writeFiniteFloat(writer, @as(f32, @floatCast(value))),
        else => writeFiniteFloat(writer, value),
    };
}

fn writeFiniteFloat(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const magnitude = @abs(@as(f64, value));
    if (magnitude >= 1e20 or (magnitude != 0 and magnitude < 1e-6))
        return writer.print("{e}", .{value});
    return writer.print("{d}", .{value});
}

fn finite(row: *const tune.Row, value: tune.Value) bool {
    switch (value) {
        .float => |v| return std.math.isFinite(v),
        .vec => |v| for (v[0..row.meta.channels]) |part| {
            if (!std.math.isFinite(part)) return false;
        },
        else => {},
    }
    return true;
}

pub const WriteOptions = struct {
    format: Format,
    diagnostics: Diagnostics = .{},
    cache: ?*const Cache = null,
};

pub fn write(registry: *const tune.Registry, writer: *std.Io.Writer, options: WriteOptions) std.Io.Writer.Error!void {
    const format = options.format;
    const diagnostics = options.diagnostics;
    var first = true;
    if (format != .diff) try writer.writeByte('{');
    for (registry.rows()) |*row| {
        const current = row.value();
        if (format != .all and !row.changed()) continue;
        if (format != .all and !finite(row, current)) {
            diagnostics.report(diagnostics.ctx, row.meta.path, .non_finite);
            continue;
        }
        if (format == .diff) {
            try writer.print("{s}: ", .{row.meta.path});
            if (row.built_in)
                try writer.writeAll("authored")
            else
                try writeValue(row, row.default, writer);
            try writer.writeAll(" -> ");
            try writeValue(row, current, writer);
            try writer.writeByte('\n');
            continue;
        }
        if (format == .json) {
            try writer.writeAll(if (first) "\n  " else ",\n  ");
        } else if (!first) try writer.writeByte(',');
        first = false;
        try std.json.Stringify.value(row.meta.path, .{}, writer);
        try writer.writeAll(": ");
        try writeValue(row, current, writer);
    }
    if (format == .json) if (options.cache) |cache| {
        // Preserve entries for settings that may still register in a later frame.
        for (cache.values.keys(), cache.values.values()) |path, value| {
            if (registry.indexOf(path) != null) continue;
            try writer.writeAll(if (first) "\n  " else ",\n  ");
            first = false;
            try std.json.Stringify.value(path, .{}, writer);
            try writer.writeAll(": ");
            try std.json.Stringify.value(value, .{}, writer);
        }
    };
    switch (format) {
        .json => try writer.writeAll(if (first) "}\n" else "\n}\n"),
        // Live control frames replies by newline.
        .all => try writer.writeByte('}'),
        .diff => {},
    }
}

pub fn save(registry: *const tune.Registry, dir: std.Io.Dir, io: std.Io, path: []const u8, options: WriteOptions) !void {
    var bytes: [max_file_bytes]u8 = undefined;
    _ = try replaceFile(dir, io, path, try serialize(registry, &bytes, options));
}

fn serialize(registry: *const tune.Registry, bytes: []u8, options: WriteOptions) ![]const u8 {
    var writer: std.Io.Writer = .fixed(bytes);
    write(registry, &writer, options) catch return error.OverridesTooLarge;
    return writer.buffered();
}

fn replaceFile(dir: std.Io.Dir, io: std.Io, path: []const u8, source: []const u8) !?std.Io.File.Stat {
    var file = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, source);
    try file.file.sync(io);
    const stat = file.file.stat(io) catch null;
    try file.replace(io);
    return stat;
}
