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

const Member = struct {
    // Even at the file limit, the closing brace follows the last member.
    start: u16,
    value: u16,
    end: u16,
    reported: bool = false,
};

fn memberCount(scanner: *std.json.Scanner) !usize {
    if (try scanner.next() != .object_begin) return error.ExpectedObject;
    var count: usize = 0;
    while (try scanner.peekNextTokenType() == .string) {
        try scanner.skipValue();
        switch (try scanner.peekNextTokenType()) {
            .object_end, .array_end, .end_of_document => return error.ExpectedValue,
            else => {},
        }
        try scanner.skipValue();
        count += 1;
    }
    if (try scanner.next() != .object_end or try scanner.next() != .end_of_document)
        return error.ExpectedObject;
    return count;
}

const Document = struct {
    bytes: [max_file_bytes + 1]u8 = undefined,
    // Space for the member index, decoded escaped keys and scanner nesting.
    scratch: [8 * max_file_bytes]u8 = undefined,
    members: std.StringArrayHashMapUnmanaged(Member) = .{},

    fn parse(doc: *Document, source: []const u8) !void {
        if (source.len > max_file_bytes) return error.OverridesTooLarge;
        doc.scan(source) catch return error.InvalidOverrides;
    }

    fn scan(doc: *Document, source: []const u8) !void {
        var fixed: std.heap.FixedBufferAllocator = .init(&doc.scratch);
        const a = fixed.allocator();
        var scanner: std.json.Scanner = .initCompleteInput(a, source);
        defer scanner.deinit();
        const count = try memberCount(&scanner);
        scanner.deinit();
        fixed.reset();
        scanner = .initCompleteInput(a, source);
        doc.members = .{};
        try doc.members.ensureTotalCapacity(a, count);
        _ = try scanner.next();
        for (0..count) |_| {
            _ = try scanner.peekNextTokenType();
            const start = scanner.cursor;
            const key = switch (try scanner.nextAllocMax(a, .alloc_if_needed, max_file_bytes)) {
                .string, .allocated_string => |key| key,
                else => unreachable,
            };
            _ = try scanner.peekNextTokenType();
            const value = scanner.cursor;
            try scanner.skipValue();
            const entry = doc.members.getOrPutAssumeCapacity(key);
            if (entry.found_existing) return error.DuplicateField;
            entry.value_ptr.* = .{ .start = @intCast(start), .value = @intCast(value), .end = @intCast(scanner.cursor) };
        }
    }

    fn get(doc: *const Document, path: []const u8) ?[]const u8 {
        const member = doc.members.get(path) orelse return null;
        return doc.bytes[member.value..member.end];
    }

    fn carryReports(doc: *Document, previous: *const Document) void {
        for (doc.members.keys(), doc.members.values()) |path, *member| {
            if (previous.members.get(path)) |old| member.reported = old.reported;
        }
    }
};

fn digestOf(source: []const u8) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    return digest;
}

/// Owns the most recent valid document. Parse into the inactive buffer so a bad edit leaves it intact.
pub const Cache = struct {
    documents: [2]Document = @splat(.{}),
    active: u1 = 0,
    digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    report_pending: bool = false,

    pub fn loadFile(cache: *Cache, registry: *tune.Registry, dir: std.Io.Dir, io: std.Io, path: []const u8, diagnostics: Diagnostics) !void {
        const doc = &cache.documents[cache.active ^ 1];
        const source = try dir.readFile(io, path, &doc.bytes);
        try cache.loadDocument(doc, registry, source, diagnostics);
    }

    pub fn load(cache: *Cache, registry: *tune.Registry, source: []const u8, diagnostics: Diagnostics) !void {
        if (source.len > max_file_bytes) return error.OverridesTooLarge;
        const doc = &cache.documents[cache.active ^ 1];
        @memcpy(doc.bytes[0..source.len], source);
        try cache.loadDocument(doc, registry, doc.bytes[0..source.len], diagnostics);
    }

    fn loadDocument(cache: *Cache, doc: *Document, registry: *tune.Registry, source: []const u8, diagnostics: Diagnostics) !void {
        try doc.parse(source);
        const digest = digestOf(source);
        if (cache.changed(digest)) {
            cache.report_pending = true;
        } else {
            doc.carryReports(&cache.documents[cache.active]);
        }
        cache.digest = digest;
        const previous = &cache.documents[cache.active];
        cache.active ^= 1;
        for (registry.storage[0..registry.count]) |*row| {
            if (doc.get(row.meta.path)) |entry| {
                // An unchanged value keeps whatever the panel or console staged since the last load.
                if (previous.get(row.meta.path)) |old| {
                    if (std.mem.eql(u8, old, entry)) continue;
                }
                stageFile(row, entry, diagnostics);
            } else if (row.from_file) {
                row.stageReset();
                row.from_file = false;
            }
        }
    }

    fn changed(cache: *const Cache, digest: [std.crypto.hash.sha2.Sha256.digest_length]u8) bool {
        return if (cache.digest) |old| !std.mem.eql(u8, &old, &digest) else true;
    }

    pub fn saveFile(cache: *Cache, registry: *tune.Registry, dir: std.Io.Dir, io: std.Io, path: []const u8, bytes: []u8) !?std.Io.File.Stat {
        const doc = &cache.documents[cache.active ^ 1];
        const existing = try readForSave(dir, io, path, &doc.bytes);
        if (existing) |file| {
            try doc.parse(file.source);
            if (cache.changed(digestOf(file.source))) return error.OverridesChanged;
        }
        const source = try serialize(registry, bytes[0..@min(bytes.len, max_file_bytes)], .{
            .format = .json,
            .document = if (existing != null) doc else null,
        });
        // Validate the merged document before replacing the file or changing ownership.
        @memcpy(doc.bytes[0..source.len], source);
        try doc.parse(doc.bytes[0..source.len]);
        doc.carryReports(&cache.documents[cache.active]);
        const stat = try replaceFile(dir, io, path, source, .{
            .unchanged = if (existing) |file| file.stat else null,
        });
        cache.digest = digestOf(source);
        cache.active ^= 1;
        for (registry.storage[0..registry.count]) |*row|
            row.from_file = doc.members.contains(row.meta.path);
        return stat;
    }

    pub fn stageNewRows(cache: *Cache, rows: []tune.Row, diagnostics: Diagnostics) void {
        const doc = &cache.documents[cache.active];
        for (rows) |*row| {
            if (doc.get(row.meta.path)) |entry| stageFile(row, entry, diagnostics);
        }
        if (rows.len != 0) cache.report_pending = true;
    }

    pub fn reportUnknown(cache: *Cache, registry: *const tune.Registry, declared_groups: []const []const u8, diagnostics: Diagnostics) void {
        if (!cache.report_pending) return;
        cache.report_pending = false;
        const members = &cache.documents[cache.active].members;
        // One pass over the rows finds which of the first 64 declared groups have registered rows.
        const tracked = @min(declared_groups.len, 64);
        var populated: u64 = 0;
        const all: u64 = if (tracked == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(tracked)) - 1;
        for (registry.rows()) |*row| {
            if (populated == all) break;
            for (declared_groups[0..tracked], 0..) |group, i| {
                if (tune.inGroup(row.meta.path, group)) populated |= @as(u64, 1) << @intCast(i);
            }
        }
        paths: for (members.keys(), members.values()) |path, *member| {
            if (member.reported or registry.indexOf(path) != null) continue;
            for (declared_groups, 0..) |group, i| {
                if (!tune.inGroup(path, group)) continue;
                const has_rows = if (i < tracked) populated >> @intCast(i) & 1 != 0 else hasRowsInGroup(registry, group);
                if (!has_rows) continue :paths;
            }
            diagnostics.report(diagnostics.ctx, path, .unknown_path);
            member.reported = true;
        }
    }
};

fn hasRowsInGroup(registry: *const tune.Registry, group: []const u8) bool {
    for (registry.rows()) |*row| if (tune.inGroup(row.meta.path, group)) return true;
    return false;
}

fn stageFile(row: *tune.Row, source: []const u8, diagnostics: Diagnostics) void {
    var scratch: [max_file_bytes + 1024]u8 = undefined;
    const clamped = stageLiteral(row, source, &scratch) catch {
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
    return stageLiteral(row, text, &scratch);
}

fn stageLiteral(row: *tune.Row, text: []const u8, scratch: []u8) !bool {
    var fixed: std.heap.FixedBufferAllocator = .init(scratch);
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
    document: ?*const Document = null,
    compact: bool = false,
};

pub fn write(registry: *const tune.Registry, writer: *std.Io.Writer, options: WriteOptions) std.Io.Writer.Error!void {
    const format = options.format;
    const pretty = format == .json and !options.compact;
    const diagnostics = options.diagnostics;
    var first = true;
    if (format != .diff) try writer.writeByte('{');
    for (registry.rows()) |*row| {
        const current = row.value();
        if (format != .all and !row.changedValue(current)) continue;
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
        if (pretty) {
            try writer.writeAll(if (first) "\n  " else ",\n  ");
        } else if (!first) try writer.writeByte(',');
        first = false;
        try std.json.Stringify.value(row.meta.path, .{}, writer);
        try writer.writeAll(if (options.compact) ":" else ": ");
        try writeValue(row, current, writer);
    }
    if (format == .json) if (options.document) |doc| {
        for (doc.members.keys(), doc.members.values()) |path, member| {
            if (registry.indexOf(path) != null) continue;
            if (pretty) {
                try writer.writeAll(if (first) "\n  " else ",\n  ");
            } else if (!first) try writer.writeByte(',');
            first = false;
            try writer.writeAll(doc.bytes[member.start..member.end]);
        }
    };
    switch (format) {
        .json => try writer.writeAll(if (!pretty) "}" else if (first) "}\n" else "\n}\n"),
        // Live control frames replies by newline.
        .all => try writer.writeByte('}'),
        .diff => {},
    }
}

pub fn save(registry: *const tune.Registry, dir: std.Io.Dir, io: std.Io, path: []const u8, options: WriteOptions) !void {
    var bytes: [max_file_bytes]u8 = undefined;
    _ = try replaceFile(dir, io, path, try serialize(registry, &bytes, options), .any);
}

fn serialize(registry: *const tune.Registry, bytes: []u8, options: WriteOptions) ![]const u8 {
    var writer: std.Io.Writer = .fixed(bytes);
    if (options.format != .json) {
        write(registry, &writer, options) catch return error.OverridesTooLarge;
        return writer.buffered();
    }
    // Try pretty, then compact. Only the pass that is kept may report, so each skipped path is reported once.
    var attempt = options;
    attempt.diagnostics = .{ .report = ignore };
    write(registry, &writer, attempt) catch {
        writer = .fixed(bytes);
        attempt.compact = true;
        write(registry, &writer, attempt) catch return error.OverridesTooLarge;
    };
    for (registry.rows()) |*row| {
        const current = row.value();
        if (row.changedValue(current) and !finite(row, current))
            options.diagnostics.report(options.diagnostics.ctx, row.meta.path, .non_finite);
    }
    return writer.buffered();
}

fn ignore(_: ?*anyopaque, _: []const u8, _: Problem) void {}

const SaveSource = struct {
    source: []const u8,
    stat: std.Io.File.Stat,
};

fn readForSave(dir: std.Io.Dir, io: std.Io, path: []const u8, buffer: []u8) !?SaveSource {
    const file = dir.openFile(io, path, .{ .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    var reader = file.reader(io, &.{});
    const len = reader.interface.readSliceShort(buffer) catch return reader.err.?;
    return .{ .source = buffer[0..len], .stat = stat };
}

const ExpectedFile = union(enum) {
    any,
    unchanged: ?std.Io.File.Stat,
};

fn replaceFile(dir: std.Io.Dir, io: std.Io, path: []const u8, source: []const u8, expected: ExpectedFile) !?std.Io.File.Stat {
    var file = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, source);
    try file.file.sync(io);
    const stat = file.file.stat(io) catch null;
    if (expected == .unchanged) {
        const current: ?std.Io.File.Stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (expected.unchanged) |previous| {
            const observed = current orelse return error.OverridesChanged;
            if (previous.inode != observed.inode or previous.size != observed.size or
                previous.mtime.nanoseconds != observed.mtime.nanoseconds or
                previous.ctime.nanoseconds != observed.ctime.nanoseconds)
                return error.OverridesChanged;
        } else if (current != null) return error.OverridesChanged;
    }
    try file.replace(io);
    return stat;
}

test "devtools tune-file save detects an editor replacement after reading" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = "overrides.json";
    var bytes: [128]u8 = undefined;
    try temp.dir.writeFile(io, .{ .sub_path = path, .data = "{}" });
    const snapshot = (try readForSave(temp.dir, io, path, &bytes)).?;
    const editor = "{\"late.count\":7}";
    _ = try replaceFile(temp.dir, io, path, editor, .any);
    try std.testing.expectError(error.OverridesChanged, replaceFile(temp.dir, io, path, "{}\n", .{
        .unchanged = snapshot.stat,
    }));
    try std.testing.expectEqualStrings(editor, try temp.dir.readFile(io, path, &bytes));
}

test "the compact retry reports each non-finite path once" {
    var settings: struct { gain: f32 = 0, count: u32 = 0 } = .{};
    var rows: [2]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try registry.addTunables("g", &settings);
    var doc: *Document = try std.testing.allocator.create(Document);
    defer std.testing.allocator.destroy(doc);
    doc.* = .{};
    var writer: std.Io.Writer = .fixed(&doc.bytes);
    try writer.writeAll("{\"g.count\":3");
    for (0..3000) |i| try writer.print(",\"late.v{d}\":\"\\u0031\"", .{i});
    try writer.writeByte('}');
    try doc.parse(writer.buffered());
    settings.gain = std.math.nan(f32);
    settings.count = 4;

    const Count = struct {
        var n: usize = 0;
        fn report(_: ?*anyopaque, p: []const u8, problem: Problem) void {
            if (problem == .non_finite and std.mem.eql(u8, p, "g.gain")) n += 1;
        }
    };
    var bytes: [max_file_bytes]u8 = undefined;
    const out = try serialize(&registry, &bytes, .{ .format = .json, .document = doc, .diagnostics = .{ .report = Count.report } });
    try std.testing.expect(std.mem.startsWith(u8, out, "{\"g.count\":4,"));
    try std.testing.expectEqual(1, Count.n);
}
