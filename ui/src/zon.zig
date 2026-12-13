const std = @import("std");
const schema = @import("schema.zig");
const motion = @import("gk_motion");
const Allocator = std.mem.Allocator;

pub const SourceLocation = struct { line: usize = 1, column: usize = 1 };
const Locations = std.StringHashMapUnmanaged(SourceLocation);

pub const Diagnostics = struct {
    arena: Allocator,
    messages: std.ArrayList([]const u8) = .empty,
    files: std.StringHashMapUnmanaged(Locations) = .empty,

    pub fn locate(d: Diagnostics, file: []const u8, field: []const u8, fallback: []const u8) SourceLocation {
        const locations = d.files.get(file) orelse return .{};
        return locations.get(field) orelse locations.get(fallback) orelse .{};
    }

    pub fn add(d: *Diagnostics, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try d.messages.append(d.arena, try std.fmt.allocPrint(d.arena, fmt, args));
    }
};

pub const max_depth = 256;
const Ast = std.zig.Ast;
const ParseError = error{ OutOfMemory, ParseZon };
const NodeIndex = Ast.Node.Index;
const eql = schema.eql;

/// Parsed strings, nodes and diagnostics belong to the diagnostics arena.
pub fn parse(gpa: Allocator, file: []const u8, source: [:0]const u8, d: *Diagnostics) ParseError!schema.Document {
    var tokens: Ast.TokenList = .empty;
    defer tokens.deinit(gpa);
    var tokenizer: std.zig.Tokenizer = .init(source);
    var depth: usize = 0;
    var previous: std.zig.Token.Tag = .eof;
    // Bound the parser's recursion as well as our own. ZON needs no other operators.
    while (true) {
        const token = tokenizer.next();
        const message: ?[]const u8 = switch (token.tag) {
            .l_brace => blk: {
                depth += 1;
                break :blk if (depth > max_depth) "nesting exceeds 256 braces" else null;
            },
            .r_brace => blk: {
                depth -|= 1;
                break :blk null;
            },
            .minus => if (previous == .minus) "expected a numeric literal after '-'" else null,
            .period, .comma, .equal, .identifier, .string_literal, .multiline_string_literal_line, .number_literal, .char_literal, .eof => null,
            else => "unexpected token in UI ZON",
        };
        if (message) |msg| {
            const before = source[0..token.loc.start];
            const start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |newline| newline + 1 else 0;
            try d.add("{s}:{d}:{d}: <document>: {s}", .{ file, std.mem.count(u8, before, "\n") + 1, before.len - start + 1, msg });
            return error.ParseZon;
        }
        try tokens.append(gpa, .{ .tag = token.tag, .start = @intCast(token.loc.start) });
        if (token.tag == .eof) break;
        previous = token.tag;
    }
    const owned = tokens.toOwnedSlice();
    var ast = Ast.parseTokens(gpa, source, owned, .{ .mode = .zon }) catch |err| {
        var abandoned = owned;
        abandoned.deinit(gpa);
        return err;
    };
    defer ast.deinit(gpa);
    var lines: std.ArrayList(usize) = .empty;
    defer lines.deinit(gpa);
    try lines.append(gpa, 0);
    var offset: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, offset, '\n')) |newline| {
        offset = newline + 1;
        try lines.append(gpa, offset);
    }
    var locations: Locations = .empty;
    const reader: Reader = .{ .ast = ast, .gpa = gpa, .file = file, .diag = d, .lines = lines.items, .locations = &locations };
    if (ast.errors.len > 0) {
        const issue = ast.errors[0];
        var message: std.Io.Writer.Allocating = .init(gpa);
        defer message.deinit();
        ast.renderError(issue, &message.writer) catch return error.OutOfMemory;
        return reader.fail(issue.token + @intFromBool(issue.token_is_prev), "", message.written());
    }
    const doc = try reader.value(schema.Document, ast.rootDecls()[0], "");
    try d.files.put(d.arena, try d.arena.dupe(u8, file), locations);
    return doc;
}

pub fn mapField(a: Allocator, path: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}.{f}", .{ path, std.zig.fmtIdPU(name) });
}

const Address = struct { node: []const u8, prop: schema.Property };

const Reader = struct {
    ast: Ast,
    gpa: Allocator,
    file: []const u8,
    diag: *Diagnostics,
    lines: []const usize,
    locations: *Locations,

    fn mark(r: Reader, token: Ast.TokenIndex, path: []const u8) Allocator.Error!void {
        const offset = r.ast.tokenStart(token);
        const line = std.sort.upperBound(usize, r.lines, offset, struct {
            fn compare(byte: Ast.ByteOffset, start: usize) std.math.Order {
                return std.math.order(@as(usize, byte), start);
            }
        }.compare);
        try r.locations.put(r.diag.arena, path, .{ .line = line, .column = offset - r.lines[line - 1] + 1 });
    }

    fn fail(r: Reader, token: Ast.TokenIndex, path: []const u8, message: []const u8) ParseError {
        const loc = r.ast.tokenLocation(0, token);
        r.diag.add("{s}:{d}:{d}: {s}: {s}", .{ r.file, loc.line + 1, loc.column + 1, if (path.len == 0) "<document>" else path, message }) catch return error.OutOfMemory;
        return error.ParseZon;
    }

    fn fieldPath(r: Reader, path: []const u8, field: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(r.diag.arena, "{s}.{s}", .{ path, field });
    }

    fn itemPath(r: Reader, path: []const u8, index: usize) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(r.diag.arena, "{s}[{d}]", .{ path, index });
    }

    fn fields(r: Reader, node: NodeIndex, path: []const u8, buffer: *[2]NodeIndex) ParseError![]const NodeIndex {
        const init = r.ast.fullStructInit(buffer, node) orelse {
            if (r.ast.fullArrayInit(buffer, node)) |array| {
                if (array.ast.type_expr == .none and array.ast.elements.len == 0) return &.{};
            }
            return r.fail(r.ast.firstToken(node), path, "expected a named record");
        };
        if (init.ast.type_expr != .none) return r.fail(r.ast.firstToken(node), path, "expected a named record");
        return init.ast.fields;
    }

    fn items(r: Reader, node: NodeIndex, path: []const u8, buffer: *[2]NodeIndex) ParseError![]const NodeIndex {
        const init = r.ast.fullArrayInit(buffer, node) orelse {
            if (r.ast.fullStructInit(buffer, node)) |object| {
                if (object.ast.type_expr == .none and object.ast.fields.len == 0) return &.{};
            }
            return r.fail(r.ast.firstToken(node), path, "expected a tuple");
        };
        if (init.ast.type_expr != .none) return r.fail(r.ast.firstToken(node), path, "expected a tuple");
        return init.ast.elements;
    }

    fn key(r: Reader, token: Ast.TokenIndex, path: []const u8) ParseError![]const u8 {
        const raw = r.ast.tokenSlice(token);
        if (raw[0] != '@') return r.diag.arena.dupe(u8, raw);
        return std.zig.string_literal.parseAlloc(r.diag.arena, raw[1..]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return r.fail(token, path, "invalid quoted field"),
        };
    }

    fn unique(r: Reader, seen: *std.StringHashMapUnmanaged(void), key_token: Ast.TokenIndex, name: []const u8, path: []const u8) ParseError!void {
        if ((try seen.getOrPut(r.gpa, name)).found_existing) return r.fail(key_token, path, "duplicate field");
    }

    fn value(r: Reader, comptime T: type, node: NodeIndex, path: []const u8) ParseError!T {
        if (T == schema.Node) try r.mark(r.ast.firstToken(node), path);
        if (T == []const u8) return r.leaf(T, node, path);
        if (T == schema.String and switch (r.ast.nodeTag(node)) {
            .string_literal, .multiline_string_literal => true,
            else => false,
        }) return .{ .literal = try r.leaf([]const u8, node, path) };
        if (T == schema.AxisSize and switch (r.ast.nodeTag(node)) {
            .number_literal, .negation, .identifier => true,
            else => false,
        }) return .{ .px = try r.leaf(f32, node, path) };
        if (T == schema.ClipTime) return r.clipTime(node, path);
        if (T == schema.ClipValue) return r.clipValue(node, path);
        return switch (@typeInfo(T)) {
            .optional => |info| if (r.ast.nodeTag(node) == .identifier and eql(r.ast.tokenSlice(r.ast.nodeMainToken(node)), "null"))
                null
            else
                try r.value(info.child, node, path),
            .array => |info| blk: {
                var buffer: [2]NodeIndex = undefined;
                const children = try r.items(node, path, &buffer);
                if (children.len != info.len) return r.fail(r.ast.firstToken(node), path, "wrong tuple length");
                var out: T = undefined;
                for (children, &out, 0..) |child, *item, i| item.* = try r.value(info.child, child, try r.itemPath(path, i));
                break :blk out;
            },
            .pointer => |info| blk: {
                var buffer: [2]NodeIndex = undefined;
                const children = try r.items(node, path, &buffer);
                const out = try r.diag.arena.alloc(info.child, children.len);
                for (children, out, 0..) |child, *item, i| item.* = try r.value(info.child, child, try r.itemPath(path, i));
                break :blk out;
            },
            .@"struct" => r.record(T, node, path),
            .@"union" => r.tagged(T, node, path),
            else => r.leaf(T, node, path),
        };
    }

    fn leaf(r: Reader, comptime T: type, node: NodeIndex, path: []const u8) ParseError!T {
        const first = r.ast.firstToken(node);
        const tag = r.ast.nodeTag(node);
        const valid = if (T == []const u8)
            tag == .string_literal or tag == .multiline_string_literal
        else switch (@typeInfo(T)) {
            .bool => tag == .identifier,
            .@"enum" => tag == .enum_literal,
            .int, .float => tag == .number_literal or tag == .identifier or (tag == .negation and switch (r.ast.nodeTag(r.ast.nodeData(node).node)) {
                .number_literal, .identifier => true,
                else => false,
            }),
            else => unreachable,
        };
        if (!valid) return r.fail(first, path, "wrong value kind, expected " ++ @typeName(T));
        const a = r.diag.arena;
        if (T == []const u8) {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            switch (std.zig.ZonGen.parseStrLit(&r.ast, node, &out.writer) catch return error.OutOfMemory) {
                .success => return out.toOwnedSlice(),
                .failure => |err| return r.failFmt(first, path, "{f}", .{err.fmt(r.ast.tokenSlice(first))}),
            }
        }
        if (@typeInfo(T) == .@"enum") {
            const raw = r.ast.tokenSlice(first + 1);
            const name = if (raw[0] == '@') try r.quoted(path, raw[1..], first) else raw;
            if (name.len == 0) return r.fail(first, path, "identifier cannot be empty");
            if (std.mem.indexOfScalar(u8, name, 0) != null) return r.fail(first, path, "identifier cannot contain null bytes");
            return std.meta.stringToEnum(T, name) orelse r.failFmt(first, path, "unexpected enum literal '{s}'", .{name});
        }
        const negative = tag == .negation;
        const number = if (negative) r.ast.nodeData(node).node else node;
        const raw = r.ast.tokenSlice(r.ast.nodeMainToken(number));
        if (r.ast.nodeTag(number) == .identifier) {
            const id = std.meta.stringToEnum(enum { true, false, null, nan, inf }, raw);
            if (negative and id != .inf) return r.fail(first, path, "expected number or 'inf' after '-'");
            if (id == null) return r.fail(first, path, "invalid expression");
            if (T == bool) {
                if (id == .true) return true;
                if (id == .false) return false;
            }
            if (@typeInfo(T) == .float) {
                if (id == .inf) return if (negative) -std.math.inf(T) else std.math.inf(T);
                if (id == .nan) return std.math.nan(T);
            }
            return r.fail(first, path, "expected type '" ++ @typeName(T) ++ "'");
        }
        if (T == bool) unreachable;
        const unrepresentable = "type '" ++ @typeName(T) ++ "' cannot represent value";
        switch (std.zig.parseNumberLiteral(raw)) {
            .int => |n| {
                if (negative and n == 0) return r.fail(first, path, "integer literal '-0' is ambiguous: write 0, or -0.0 for a negative zero");
                const signed = if (negative) -@as(i65, n) else @as(i65, n);
                return if (@typeInfo(T) == .float) @floatFromInt(signed) else std.math.cast(T, signed) orelse r.fail(first, path, unrepresentable);
            },
            .big_int => |base| {
                if (@typeInfo(T) == .int) return r.fail(first, path, unrepresentable);
                var n = try std.math.big.int.Managed.init(r.gpa);
                defer n.deinit();
                n.setString(@backingInt(base), if (base == .decimal) raw else raw[2..]) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return r.fail(first, path, "invalid expression"),
                };
                if (negative) n.negate();
                return n.toConst().toFloat(T, .nearest_even)[0];
            },
            .float => {
                const n = std.fmt.parseFloat(f128, raw) catch return r.fail(first, path, "invalid expression");
                const signed = if (negative) -n else n;
                if (@typeInfo(T) == .float) return @floatCast(signed);
                if (signed >= @as(f128, @floatFromInt(std.math.maxInt(T))) + 1 or
                    signed < @as(f128, @floatFromInt(std.math.minInt(T))) or std.math.trunc(signed) != signed)
                    return r.fail(first, path, unrepresentable);
                return @intFromFloat(signed);
            },
            .failure => |err| return r.numberError(first, path, raw, err),
        }
    }

    fn quoted(r: Reader, path: []const u8, raw: []const u8, at: Ast.TokenIndex) ParseError![]const u8 {
        var out: std.Io.Writer.Allocating = .init(r.diag.arena);
        defer out.deinit();
        switch (std.zig.string_literal.parseWrite(&out.writer, raw) catch return error.OutOfMemory) {
            .success => return out.toOwnedSlice(),
            .failure => |err| return r.failFmt(at, path, "{f}", .{err.fmt(raw)}),
        }
    }

    fn failFmt(r: Reader, token: Ast.TokenIndex, path: []const u8, comptime fmt: []const u8, args: anytype) ParseError {
        const message = std.fmt.allocPrint(r.gpa, fmt, args) catch return error.OutOfMemory;
        defer r.gpa.free(message);
        return r.fail(token, path, message);
    }

    fn numberError(r: Reader, token: Ast.TokenIndex, path: []const u8, raw: []const u8, err: std.zig.number_literal.Error) ParseError {
        return switch (err) {
            .leading_zero => r.failFmt(token, path, "number '{s}' has leading zero", .{raw}),
            .digit_after_base => r.fail(token, path, "expected a digit after base prefix"),
            .upper_case_base => r.fail(token, path, "base prefix must be lowercase"),
            .invalid_float_base => r.fail(token, path, "invalid base for float literal"),
            .repeated_underscore => r.fail(token, path, "repeated digit separator"),
            .invalid_underscore_after_special => r.fail(token, path, "expected digit before digit separator"),
            .invalid_digit => |info| r.failFmt(token, path, "invalid digit '{c}' for {s} base", .{ raw[info.i], @tagName(info.base) }),
            .invalid_digit_exponent => |i| r.failFmt(token, path, "invalid digit '{c}' in exponent", .{raw[i]}),
            .duplicate_exponent => r.fail(token, path, "duplicate exponent"),
            .exponent_after_underscore => r.fail(token, path, "expected digit before exponent"),
            .special_after_underscore => |i| r.failFmt(token, path, "expected digit before '{c}'", .{raw[i]}),
            .trailing_special => |i| r.failFmt(token, path, "expected digit after '{c}'", .{raw[i - 1]}),
            .trailing_underscore => r.fail(token, path, "trailing digit separator"),
            .invalid_exponent_sign => |i| r.failFmt(token, path, "sign '{c}' cannot follow digit '{c}' in hex base", .{ raw[i], raw[i - 1] }),
            .period_after_exponent => r.fail(token, path, "unexpected period after exponent"),
            .duplicate_period, .invalid_character => r.fail(token, path, "invalid expression"),
        };
    }

    fn record(r: Reader, comptime T: type, node: NodeIndex, path: []const u8) ParseError!T {
        const info = @typeInfo(T).@"struct";
        var seen: [info.field_names.len]bool = @splat(false);
        var out: T = undefined;
        var buffer: [2]NodeIndex = undefined;
        for (try r.fields(node, path, &buffer)) |child| {
            const token = r.ast.firstToken(child) - 2;
            const name = try r.key(token, path);
            const field = try r.fieldPath(path, name);
            inline for (info.field_names, info.field_types, 0..) |key_name, Field, i| {
                if ((T != schema.Node or comptime !eql(key_name, "authored_defaults")) and
                    (T != schema.CategoryTransition or comptime !eql(key_name, "category")) and
                    (T != schema.Clip or comptime !eql(key_name, "name")) and
                    (T != schema.Material or comptime !eql(key_name, "name")) and eql(name, key_name))
                {
                    if (seen[i]) return r.fail(token, field, "duplicate field");
                    seen[i] = true;
                    try r.mark(token, field);
                    @field(out, key_name) = if (T == schema.Document and comptime eql(key_name, "exposes"))
                        try r.exposures(child, field)
                    else if (T == schema.Document and comptime eql(key_name, "states"))
                        try r.categories(child, field)
                    else if (T == schema.Document and comptime eql(key_name, "transitions"))
                        try r.transitions(child, field)
                    else if (T == schema.Document and comptime eql(key_name, "curves"))
                        try r.clipCurves(child, field)
                    else if (T == schema.Document and comptime eql(key_name, "clips"))
                        try r.clips(child, field)
                    else if (T == schema.Document and comptime eql(key_name, "materials"))
                        try r.materials(child, field)
                    else if (T == schema.Material and comptime eql(key_name, "params"))
                        try r.materialParams(child, field)
                    else if (T == schema.Node and comptime eql(key_name, "material"))
                        try r.nodeMaterial(child, field)
                    else if (T == schema.Clip and comptime eql(key_name, "marks"))
                        try r.clipMarks(child, field)
                    else if (T == schema.Clip and comptime eql(key_name, "pivots"))
                        try r.clipPivots(child, field)
                    else if (T == schema.Clip and comptime eql(key_name, "tracks"))
                        try r.clipTracks(child, field)
                    else if (T == schema.ClipUse and comptime eql(key_name, "on"))
                        try r.nodeList(child, field)
                    else if (T == schema.CategoryTransition and comptime eql(key_name, "states"))
                        try r.stateTransitions(child, field)
                    else if (T == schema.Node and comptime eql(key_name, "state"))
                        try r.selections(child, field)
                    else if (T == schema.Node and comptime eql(key_name, "overrides"))
                        try r.overrides(child, field)
                    else
                        try r.value(Field, child, field);
                    break;
                }
            } else return r.fail(token, field, "unknown field");
        }
        inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attr, i| {
            if (!seen[i]) @field(out, name) = attr.defaultValue(Field) orelse
                return r.fail(r.ast.firstToken(node), try r.fieldPath(path, name), "missing required field");
        }
        if (T == schema.Node and out.state.len != 0) {
            const defaults = schema.defaultPropertyBits(out);
            for (std.enums.values(schema.Property)) |prop| {
                const bit = schema.propertyBit(prop);
                if (defaults & bit == 0) continue;
                const field = try r.fieldPath(path, schema.nodeField(out, prop));
                if (r.locations.contains(field)) out.authored_defaults |= bit;
            }
        }
        return out;
    }

    fn tagged(r: Reader, comptime T: type, node: NodeIndex, path: []const u8) ParseError!T {
        const first = r.ast.firstToken(node);
        if (r.ast.nodeTag(node) == .enum_literal) {
            const name = try r.key(first + 1, path);
            if (T == schema.AxisSize and eql(name, "fit")) return .{ .fit = 0 };
            inline for (@typeInfo(T).@"union".field_names, @typeInfo(T).@"union".field_types) |field, Field| {
                if (Field == void and eql(name, field)) return @unionInit(T, field, {});
            }
            return r.fail(first, path, "invalid tag or missing tag payload");
        }
        var buffer: [2]NodeIndex = undefined;
        const children = try r.fields(node, path, &buffer);
        if (children.len == 0) return r.fail(first, path, "expected a tagged field");
        if (children.len > 1) {
            const second = r.ast.firstToken(children[1]) - 2;
            const name = try r.key(second, path);
            return r.fail(second, try r.fieldPath(path, name), "expected a single tagged field");
        }
        const child = children[0];
        const token = r.ast.firstToken(child) - 2;
        const name = try r.key(token, path);
        const field_path = try r.fieldPath(path, name);
        try r.mark(token, field_path);
        inline for (@typeInfo(T).@"union".field_names, @typeInfo(T).@"union".field_types) |field, Field| {
            if (Field != void and (T != schema.AxisSize or !(comptime eql(field, "px") or eql(field, "fill_weight"))) and
                (T != schema.String or !comptime (eql(field, "literal") or eql(field, "baked_rich"))) and eql(field, name))
                return @unionInit(T, field, try r.value(Field, child, field_path));
        }
        if (T == schema.AxisSize and eql(name, "fill")) return .{ .fill_weight = try r.value(f32, child, field_path) };
        return r.fail(token, field_path, "unknown tag");
    }

    fn address(r: Reader, token: Ast.TokenIndex, path: []const u8, text: []const u8) ParseError!Address {
        const dot = std.mem.lastIndexOfScalar(u8, text, '.');
        if (dot == 0) return r.fail(token, path, "use a bare property for the scope root");
        return .{
            .node = if (dot) |i| text[0..i] else "",
            .prop = std.meta.stringToEnum(schema.Property, if (dot) |i| text[i + 1 ..] else text) orelse
                return r.fail(token, path, "unknown property"),
        };
    }

    fn propertyValue(r: Reader, prop: schema.Property, node: NodeIndex, path: []const u8) ParseError!schema.Value {
        if (prop == .state) return .{ .state = try r.selections(node, path) };
        return switch (schema.propertyType(prop)) {
            .state => unreachable,
            inline else => |tag| @unionInit(schema.Value, @tagName(tag), try r.value(@FieldType(schema.Value, @tagName(tag)), node, path)),
        };
    }

    fn overrides(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.Patch {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.fields(node, path, &buffer);
        const out = try r.diag.arena.alloc(schema.Patch, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *patch| {
            const token = r.ast.firstToken(child) - 2;
            const key_name = try r.key(token, path);
            const field = try r.fieldPath(path, key_name);
            try r.unique(&seen, token, key_name, field);
            try r.mark(token, field);
            const target = try r.address(token, field, key_name);
            patch.* = .{ .node = target.node, .prop = target.prop, .value = try r.propertyValue(target.prop, child, field) };
        }
        return out;
    }

    fn selections(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.Selection {
        var buffer: [2]NodeIndex = undefined;
        const hint = "expected a category map with at least one selection; use .none for uncategorized states";
        const object = r.ast.fullStructInit(&buffer, node) orelse return r.fail(r.ast.firstToken(node), path, hint);
        const entries = object.ast.fields;
        if (object.ast.type_expr != .none or entries.len == 0) return r.fail(r.ast.firstToken(node), path, hint);
        const out = try r.diag.arena.alloc(schema.Selection, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *entry| {
            const token = r.ast.firstToken(child) - 2;
            const key_name = try r.key(token, path);
            const field = try mapField(r.diag.arena, path, key_name);
            if (key_name.len == 0) return r.fail(token, field, "use .none for uncategorized states");
            try r.unique(&seen, token, key_name, field);
            const name = try r.value([]const u8, child, field);
            if (!schema.validString(key_name, false)) return r.fail(token, field, "invalid category name");
            if (!schema.validString(name, false)) return r.fail(r.ast.firstToken(child), field, "invalid state name");
            try r.mark(token, field);
            entry.* = .{ .category = if (eql(key_name, "none")) "" else key_name, .name = name };
        }
        return out;
    }

    fn exposures(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.Exposure {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.fields(node, path, &buffer);
        const out = try r.diag.arena.alloc(schema.Exposure, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *exposure| {
            const start = r.ast.firstToken(child);
            const name = try r.key(start - 2, path);
            const field = try mapField(r.diag.arena, path, name);
            try r.unique(&seen, start - 2, name, field);
            var tuple_buffer: [2]NodeIndex = undefined;
            try r.mark(start - 2, field);
            const is_selector = r.ast.fullArrayInit(&tuple_buffer, child) != null;
            const entry: [2][]const u8 = if (is_selector) try r.value([2][]const u8, child, field) else .{ try r.value([]const u8, child, field), "" };
            const target = try r.address(start, field, entry[0]);
            if (is_selector and target.prop != .state) return r.fail(start, field, "only a state exposure takes a category");
            if (is_selector and (entry[1].len == 0 or eql(entry[1], "none")))
                return r.fail(start, field, "use a bare state address for an uncategorized exposure (.none)");
            exposure.* = .{ .name = name, .node = target.node, .prop = target.prop, .category = entry[1] };
        }
        return out;
    }

    fn categories(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.Category {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.fields(node, path, &buffer);
        const out = try r.diag.arena.alloc(schema.Category, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *category| {
            const token = r.ast.firstToken(child) - 2;
            const name = try r.key(token, path);
            const field = try mapField(r.diag.arena, path, name);
            if (name.len == 0) return r.fail(token, field, "use .none for uncategorized states");
            try r.unique(&seen, token, name, field);
            try r.mark(token, field);
            category.* = .{ .name = if (eql(name, "none")) "" else name, .states = try r.states(child, field) };
        }
        return out;
    }

    fn transitions(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.CategoryTransition {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.fields(node, path, &buffer);
        const out = try r.diag.arena.alloc(schema.CategoryTransition, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *entry| {
            const token = r.ast.firstToken(child) - 2;
            const name = try r.key(token, path);
            const field = try mapField(r.diag.arena, path, name);
            if (name.len == 0) return r.fail(token, field, "use .none for uncategorized states");
            try r.unique(&seen, token, name, field);
            try r.mark(token, field);
            entry.* = try r.record(schema.CategoryTransition, child, field);
            entry.category = if (eql(name, "none")) "" else name;
        }
        return out;
    }

    fn stateTransitions(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.StateTransition {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.fields(node, path, &buffer);
        const out = try r.diag.arena.alloc(schema.StateTransition, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *entry| {
            const token = r.ast.firstToken(child) - 2;
            const name = try r.key(token, path);
            const field = try mapField(r.diag.arena, path, name);
            try r.unique(&seen, token, name, field);
            try r.mark(token, field);
            entry.* = .{ .name = name, .transition = try r.record(schema.Transition, child, field) };
        }
        return out;
    }

    fn states(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.State {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.fields(node, path, &buffer);
        const out = try r.diag.arena.alloc(schema.State, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *state| {
            const token = r.ast.firstToken(child) - 2;
            const name = try r.key(token, path);
            const field = try mapField(r.diag.arena, path, name);
            try r.unique(&seen, token, name, field);
            try r.mark(token, field);
            var tuple_buffer: [2]NodeIndex = undefined;
            const assignments = try r.items(child, field, &tuple_buffer);
            const patches = try r.diag.arena.alloc(schema.Patch, assignments.len);
            for (assignments, patches, 0..) |assignment, *patch, i| {
                const item = try r.itemPath(field, i);
                try r.mark(r.ast.firstToken(assignment), item);
                patch.* = try r.statePatch(assignment, item);
            }
            state.* = .{ .name = name, .set = patches };
        }
        return out;
    }

    /// A map of names to records or values, read by `read(r, child, field, name)`.
    fn named(r: Reader, comptime T: type, node: NodeIndex, path: []const u8, comptime read: fn (Reader, NodeIndex, []const u8, []const u8) ParseError!T) ParseError![]const T {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.fields(node, path, &buffer);
        const out = try r.diag.arena.alloc(T, entries.len);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(r.gpa);
        for (entries, out) |child, *entry| {
            const token = r.ast.firstToken(child) - 2;
            const name = try r.key(token, path);
            const field = try mapField(r.diag.arena, path, name);
            try r.unique(&seen, token, name, field);
            try r.mark(token, field);
            entry.* = try read(r, child, field, name);
        }
        return out;
    }

    fn clipCurves(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.ClipCurve {
        return r.named(schema.ClipCurve, node, path, struct {
            fn read(rr: Reader, child: NodeIndex, field: []const u8, name: []const u8) ParseError!schema.ClipCurve {
                return .{ .name = name, .keys = try rr.value([]const motion.Key, child, field) };
            }
        }.read);
    }

    fn clips(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.Clip {
        return r.named(schema.Clip, node, path, struct {
            fn read(rr: Reader, child: NodeIndex, field: []const u8, name: []const u8) ParseError!schema.Clip {
                var clip = try rr.record(schema.Clip, child, field);
                clip.name = name;
                return clip;
            }
        }.read);
    }

    fn materials(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.Material {
        return r.named(schema.Material, node, path, struct {
            fn read(rr: Reader, child: NodeIndex, field: []const u8, name: []const u8) ParseError!schema.Material {
                var material = try rr.record(schema.Material, child, field);
                material.name = name;
                return material;
            }
        }.read);
    }

    fn materialParams(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.MaterialParam {
        return r.named(schema.MaterialParam, node, path, struct {
            fn read(rr: Reader, child: NodeIndex, field: []const u8, name: []const u8) ParseError!schema.MaterialParam {
                return .{ .name = name, .value = try rr.clipValue(child, field) };
            }
        }.read);
    }

    /// `"preset"` or `.{ "preset", .{ .param = value, ... } }`.
    fn nodeMaterial(r: Reader, node: NodeIndex, path: []const u8) ParseError!?schema.NodeMaterial {
        switch (r.ast.nodeTag(node)) {
            .string_literal, .multiline_string_literal => return .{ .preset = try r.value([]const u8, node, path) },
            .identifier => if (eql(r.ast.tokenSlice(r.ast.nodeMainToken(node)), "null")) return null,
            else => {},
        }
        var buffer: [2]NodeIndex = undefined;
        const parts = try r.items(node, path, &buffer);
        if (parts.len != 2) return r.fail(r.ast.firstToken(node), path, "expected \"preset\" or .{ \"preset\", .{ .param = value } }");
        return .{
            .preset = try r.value([]const u8, parts[0], try r.itemPath(path, 0)),
            .set = try r.materialParams(parts[1], try r.itemPath(path, 1)),
        };
    }

    fn clipMarks(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.ClipMark {
        return r.named(schema.ClipMark, node, path, struct {
            fn read(rr: Reader, child: NodeIndex, field: []const u8, name: []const u8) ParseError!schema.ClipMark {
                return .{ .name = name, .at = try rr.clipTime(child, field) };
            }
        }.read);
    }

    fn clipPivots(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.ClipPivot {
        return r.named(schema.ClipPivot, node, path, struct {
            fn read(rr: Reader, child: NodeIndex, field: []const u8, name: []const u8) ParseError!schema.ClipPivot {
                return .{ .node = name, .pivot = try rr.value([2]f32, child, field) };
            }
        }.read);
    }

    /// Each track is `.{ "node/path", .target, .{ block, ... } }`. Tracks and blocks are marked as `tracks[i]` and
    /// `tracks[i].blocks[j]` for diagnostics.
    fn clipTracks(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const schema.ClipTrack {
        var buffer: [2]NodeIndex = undefined;
        const entries = try r.items(node, path, &buffer);
        const out = try r.diag.arena.alloc(schema.ClipTrack, entries.len);
        for (entries, out, 0..) |child, *track, i| {
            const item = try r.itemPath(path, i);
            try r.mark(r.ast.firstToken(child), item);
            var tuple_buffer: [2]NodeIndex = undefined;
            const parts = try r.items(child, item, &tuple_buffer);
            if (parts.len != 3) return r.fail(r.ast.firstToken(child), item, "expected a track .{ \"node/path\", .target, .{ blocks } }");
            const blocks_path = try r.fieldPath(item, "blocks");
            var blocks_buffer: [2]NodeIndex = undefined;
            const block_nodes = try r.items(parts[2], blocks_path, &blocks_buffer);
            const blocks = try r.diag.arena.alloc(schema.ClipBlock, block_nodes.len);
            for (block_nodes, blocks, 0..) |block_node, *block, j| {
                const block_path = try r.itemPath(blocks_path, j);
                try r.mark(r.ast.firstToken(block_node), block_path);
                block.* = try r.clipBlock(block_node, block_path);
            }
            track.* = .{
                .node = try r.value([]const u8, parts[0], try r.itemPath(item, 0)),
                .target = undefined,
                .blocks = blocks,
            };
            // A material parameter is written `.@"material.NAME"`; every other target is a plain tag.
            const target_path = try r.itemPath(item, 1);
            const first = r.ast.firstToken(parts[1]);
            if (r.ast.nodeTag(parts[1]) == .enum_literal and r.ast.tokenSlice(first + 1)[0] == '@') {
                const tag = try r.quoted(target_path, r.ast.tokenSlice(first + 1)[1..], first);
                if (std.mem.startsWith(u8, tag, "material.")) {
                    const param = tag["material.".len..];
                    if (!schema.validString(param, false) or std.mem.indexOfScalar(u8, param, '.') != null)
                        return r.fail(first, target_path, "expected .@\"material.NAME\" with a parameter name");
                    track.target = .material;
                    track.param = param;
                    continue;
                }
            }
            track.target = try r.value(schema.ClipTarget, parts[1], target_path);
            if (track.target == .material) return r.fail(first, target_path, "write a material parameter as .@\"material.NAME\"");
        }
        return out;
    }

    fn clipBlock(r: Reader, node: NodeIndex, path: []const u8) ParseError!schema.ClipBlock {
        const Field = enum { at, dur, from, to, ease, curve, ring, shake, wobble };
        var seen = std.EnumSet(Field).empty;
        var out: schema.ClipBlock = .{ .shape = undefined };
        var tween: schema.ClipTween = .{ .to = undefined };
        var shape: ?schema.ClipBlock.Shape = null;
        var buffer: [2]NodeIndex = undefined;
        for (try r.fields(node, path, &buffer)) |child| {
            const token = r.ast.firstToken(child) - 2;
            const name = try r.key(token, path);
            const field = try r.fieldPath(path, name);
            const which = std.meta.stringToEnum(Field, name) orelse return r.fail(token, field, "unknown field");
            if (seen.contains(which)) return r.fail(token, field, "duplicate field");
            seen.insert(which);
            try r.mark(token, field);
            switch (which) {
                .at => out.at = try r.clipTime(child, field),
                .dur => out.dur = try r.value(f32, child, field),
                .from => tween.from = try r.clipValue(child, field),
                .to => tween.to = try r.clipValue(child, field),
                .ease => tween.ease = try r.value(motion.Ease, child, field),
                .curve => tween.curve = try r.value([]const u8, child, field),
                inline .ring, .shake, .wobble => |tag| {
                    if (shape != null) return r.fail(token, field, "a block is one of a tween (.to), .ring, .shake or .wobble");
                    shape = @unionInit(schema.ClipBlock.Shape, @tagName(tag), try r.value(@FieldType(schema.ClipBlock.Shape, @tagName(tag)), child, field));
                },
            }
        }
        const tween_only = seen.contains(.from) or seen.contains(.ease) or seen.contains(.curve);
        if (seen.contains(.to)) {
            if (shape != null) return r.fail(r.ast.firstToken(node), path, "a block is one of a tween (.to), .ring, .shake or .wobble");
            out.shape = .{ .tween = tween };
        } else if (shape) |s| {
            if (tween_only) return r.fail(r.ast.firstToken(node), path, "only a tween block (.to) takes .from, .ease or .curve");
            out.shape = s;
        } else return r.fail(r.ast.firstToken(node), path, "expected .to (a tween), .ring, .shake or .wobble");
        return out;
    }

    /// A number of seconds, a mark name, or `.{ "mark", offset }`.
    fn clipTime(r: Reader, node: NodeIndex, path: []const u8) ParseError!schema.ClipTime {
        const first = r.ast.firstToken(node);
        switch (r.ast.nodeTag(node)) {
            .string_literal, .multiline_string_literal => {
                const name = try r.value([]const u8, node, path);
                if (!schema.validString(name, false)) return r.fail(first, path, "expected a mark name");
                return .{ .mark = name };
            },
            .number_literal, .negation, .identifier => return .{ .offset = try r.value(f32, node, path) },
            else => {
                var buffer: [2]NodeIndex = undefined;
                const parts = try r.items(node, path, &buffer);
                if (parts.len != 2) return r.fail(first, path, "expected seconds, a mark name or .{ \"mark\", offset }");
                const name = try r.value([]const u8, parts[0], try r.itemPath(path, 0));
                if (!schema.validString(name, false)) return r.fail(first, path, "expected a mark name");
                return .{ .mark = name, .offset = try r.value(f32, parts[1], try r.itemPath(path, 1)) };
            },
        }
    }

    /// A number, a pair `.{ x, y }`, three or four numbers, a colour string or `true` / `false`.
    fn clipValue(r: Reader, node: NodeIndex, path: []const u8) ParseError!schema.ClipValue {
        return switch (r.ast.nodeTag(node)) {
            .string_literal, .multiline_string_literal => .{ .color = try r.value([]const u8, node, path) },
            .number_literal, .negation => .{ .number = try r.value(f32, node, path) },
            .identifier => if (eql(r.ast.tokenSlice(r.ast.nodeMainToken(node)), "true") or eql(r.ast.tokenSlice(r.ast.nodeMainToken(node)), "false"))
                .{ .boolean = try r.value(bool, node, path) }
            else
                .{ .number = try r.value(f32, node, path) },
            else => blk: {
                const numbers = try r.value([]const f32, node, path);
                break :blk switch (numbers.len) {
                    2 => .{ .pair = numbers[0..2].* },
                    3, 4 => .{ .numbers = numbers },
                    else => r.fail(r.ast.firstToken(node), path, "expected a number, two to four numbers, a colour or a flag"),
                };
            },
        };
    }

    /// One node path, or a nonempty list of them.
    fn nodeList(r: Reader, node: NodeIndex, path: []const u8) ParseError![]const []const u8 {
        switch (r.ast.nodeTag(node)) {
            .string_literal, .multiline_string_literal => {
                const out = try r.diag.arena.alloc([]const u8, 1);
                out[0] = try r.value([]const u8, node, path);
                return out;
            },
            else => {
                const out = try r.value([]const []const u8, node, path);
                if (out.len == 0) return r.fail(r.ast.firstToken(node), path, "expected a node path or a nonempty list of them");
                return out;
            },
        }
    }

    fn statePatch(r: Reader, node: NodeIndex, path: []const u8) ParseError!schema.Patch {
        var buffer: [2]NodeIndex = undefined;
        const tuple = try r.items(node, path, &buffer);
        if (tuple.len != 3) return r.fail(r.ast.firstToken(node), path, "expected a three-item patch; use a category map with .none for uncategorized selections");
        const name = try r.value([]const u8, tuple[0], try r.itemPath(path, 0));
        const prop = try r.value(schema.Property, tuple[1], try r.itemPath(path, 1));
        return .{ .node = name, .prop = prop, .value = try r.propertyValue(prop, tuple[2], try r.fieldPath(path, @tagName(prop))) };
    }
};

const Serializer = std.zon.Serializer;
const compact: Serializer.ContainerOptions = .{ .whitespace_style = .{ .wrap = false } };
const WriteError = std.Io.Writer.Error || Allocator.Error || error{InvalidSourceModel};

pub fn write(gpa: Allocator, doc: schema.Document, writer: *std.Io.Writer) WriteError!void {
    var encoder: SourceWriter = .{ .gpa = gpa, .zon = .{ .writer = writer } };
    try encoder.value(doc);
    try writer.writeByte('\n');
}

/// Writes one property value in its source spelling, as `write` does inside a patch.
pub fn writeValue(gpa: Allocator, v: schema.Value, writer: *std.Io.Writer) WriteError!void {
    var encoder: SourceWriter = .{ .gpa = gpa, .zon = .{ .writer = writer } };
    try encoder.patchValue(v);
}

/// Writes a clip block, a clip time or a clip value in its source spelling, as `write` does inside `.clips`.
pub fn writeClip(gpa: Allocator, v: anytype, writer: *std.Io.Writer) WriteError!void {
    var encoder: SourceWriter = .{ .gpa = gpa, .zon = .{ .writer = writer } };
    switch (@TypeOf(v)) {
        schema.ClipBlock => try encoder.clipBlock(v),
        schema.ClipTime => try encoder.clipTime(v),
        schema.ClipValue => try encoder.clipValue(v),
        else => @compileError("writeClip takes a ClipBlock, a ClipTime or a ClipValue"),
    }
}

pub fn writeAlloc(gpa: Allocator, doc: schema.Document) WriteError![]u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    write(gpa, doc, &w.writer) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |e| e,
    };
    return w.toOwnedSlice();
}

const SourceWriter = struct {
    gpa: Allocator,
    zon: Serializer,

    fn value(w: *SourceWriter, v: anytype) WriteError!void {
        return w.valueWithFields(v, &.{});
    }

    fn nestedFields(field: []const u8, paths: []const []const u8, nested: *[schema.property_count][]const u8) struct { exact: bool, paths: []const []const u8 } {
        var exact = false;
        var count: usize = 0;
        for (paths) |path| {
            if (eql(path, field)) exact = true else if (path.len > field.len and path[field.len] == '.' and std.mem.startsWith(u8, path, field)) {
                nested[count] = path[field.len + 1 ..];
                count += 1;
            }
        }
        return .{ .exact = exact, .paths = nested[0..count] };
    }

    fn valueWithFields(w: *SourceWriter, v: anytype, fields: []const []const u8) WriteError!void {
        const T = @TypeOf(v);
        if (T == []const u8) return w.zon.string(v, .{});
        if (T == []const schema.Selection) return w.selections(v);
        if (T == schema.ClipTime) return w.clipTime(v);
        if (T == schema.ClipValue) return w.clipValue(v);
        switch (@typeInfo(T)) {
            .@"struct" => {
                const info = @typeInfo(T).@"struct";
                var object = try w.zon.beginStruct(if (T == schema.Document or T == schema.Node or T == schema.Text or T == schema.Clip) .{} else compact);
                var node_fields: [schema.property_count][]const u8 = undefined;
                const paths = if (T == schema.Node) blk: {
                    var count: usize = 0;
                    for (std.enums.values(schema.Property)) |prop| {
                        if (v.authored_defaults & schema.propertyBit(prop) == 0) continue;
                        node_fields[count] = schema.nodeField(v, prop);
                        count += 1;
                    }
                    break :blk node_fields[0..count];
                } else fields;
                inline for (info.field_names, info.field_attrs) |name, attr| {
                    if (T == schema.Node and comptime eql(name, "authored_defaults")) continue;
                    if ((T == schema.Clip or T == schema.Material) and comptime eql(name, "name")) continue;
                    var nested: [schema.property_count][]const u8 = undefined;
                    const authored = nestedFields(name, paths, &nested);
                    const payload = @field(v, name);
                    if (authored.exact or authored.paths.len != 0 or attr.defaultValue(@TypeOf(payload)) == null or !schema.equal(payload, attr.defaultValue(@TypeOf(payload)).?)) {
                        try object.fieldPrefix(name);
                        if (T == schema.Document and comptime eql(name, "exposes")) {
                            try w.exposures(payload);
                        } else if (T == schema.Document and comptime eql(name, "states")) {
                            try w.categories(payload);
                        } else if (T == schema.Document and comptime eql(name, "transitions")) {
                            try w.transitions(payload);
                        } else if (T == schema.Document and comptime eql(name, "curves")) {
                            try w.clipCurves(payload);
                        } else if (T == schema.Document and comptime eql(name, "clips")) {
                            try w.clips(payload);
                        } else if (T == schema.Document and comptime eql(name, "materials")) {
                            try w.materials(payload);
                        } else if (T == schema.Material and comptime eql(name, "params")) {
                            try w.materialParams(payload);
                        } else if (T == schema.Node and comptime eql(name, "material")) {
                            try w.nodeMaterial(payload.?);
                        } else if (T == schema.Clip and comptime eql(name, "marks")) {
                            try w.clipMarks(payload);
                        } else if (T == schema.Clip and comptime eql(name, "pivots")) {
                            try w.clipPivots(payload);
                        } else if (T == schema.Clip and comptime eql(name, "tracks")) {
                            try w.clipTracks(payload);
                        } else if (T == schema.ClipUse and comptime eql(name, "on")) {
                            if (payload.len == 1) try w.value(payload[0]) else try w.value(payload);
                        } else if (T == schema.Node and comptime eql(name, "overrides")) {
                            try w.overrides(payload);
                        } else try w.valueWithFields(payload, authored.paths);
                    }
                }
                try object.end();
            },
            .optional => if (v) |item| try w.valueWithFields(item, fields) else try w.zon.writer.writeAll("null"),
            .pointer, .array => {
                var tuple = try w.zon.beginTuple(if (@typeInfo(T) == .array) compact else .{});
                for (v) |item| {
                    try tuple.fieldPrefix();
                    try w.value(item);
                }
                try tuple.end();
            },
            .@"union" => switch (v) {
                inline else => |payload, tag| {
                    const name = @tagName(tag);
                    if (@TypeOf(payload) == void) return w.zon.ident(name);
                    if (T == schema.AxisSize and comptime eql(name, "fit")) {
                        if (payload == 0) return w.zon.ident(name);
                    }
                    if ((T == schema.AxisSize and comptime eql(name, "px")) or
                        (T == schema.String and comptime eql(name, "literal"))) return w.value(payload);
                    var object = try w.zon.beginStruct(compact);
                    try object.fieldPrefix(if (T == schema.AxisSize and comptime eql(name, "fill_weight")) "fill" else name);
                    var nested: [schema.property_count][]const u8 = undefined;
                    try w.valueWithFields(payload, nestedFields(name, fields, &nested).paths);
                    try object.end();
                },
            },
            .@"enum" => |info| if (info.mode == .exhaustive)
                try w.zon.value(v, .{})
            else
                try w.zon.ident(std.enums.tagName(T, v) orelse return error.InvalidSourceModel),
            .float => try w.zon.value(if (v == 0) @as(T, 0) else v, .{}),
            else => try w.zon.value(v, .{}),
        }
    }

    fn address(w: *SourceWriter, node: []const u8, prop: schema.Property) Allocator.Error![]u8 {
        return if (node.len == 0) w.gpa.dupe(u8, @tagName(prop)) else std.fmt.allocPrint(w.gpa, "{s}.{s}", .{ node, @tagName(prop) });
    }

    fn overrides(w: *SourceWriter, patches: []const schema.Patch) WriteError!void {
        var object = try w.zon.beginStruct(.{});
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var iterator = keys.keyIterator();
            while (iterator.next()) |key| w.gpa.free(key.*);
            keys.deinit(w.gpa);
        }
        for (patches) |patch| {
            const key = try w.address(patch.node, patch.prop);
            const entry = keys.getOrPut(w.gpa, key) catch |err| {
                w.gpa.free(key);
                return err;
            };
            if (entry.found_existing) {
                w.gpa.free(key);
                return error.InvalidSourceModel;
            }
            try object.fieldPrefix(key);
            if (patch.value != schema.propertyType(patch.prop)) return error.InvalidSourceModel;
            try w.patchValue(patch.value);
        }
        try object.end();
    }

    fn exposures(w: *SourceWriter, entries: []const schema.Exposure) WriteError!void {
        var object = try w.zon.beginStruct(.{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.name);
            if (eql(entry.category, "none")) return error.InvalidSourceModel;
            const path = try w.address(entry.node, entry.prop);
            defer w.gpa.free(path);
            try object.fieldPrefix(entry.name);
            if (entry.category.len == 0) {
                try w.value(@as([]const u8, path));
            } else if (entry.prop == .state) {
                try w.value([2][]const u8{ path, entry.category });
            } else return error.InvalidSourceModel;
        }
        try object.end();
    }

    fn categories(w: *SourceWriter, entries: []const schema.Category) WriteError!void {
        var categories_out = try w.zon.beginStruct(.{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |category| {
            try w.unique(&seen, category.name);
            if (eql(category.name, "none")) return error.InvalidSourceModel;
            var states_out = try categories_out.beginStructField(if (category.name.len == 0) "none" else category.name, .{});
            var names: std.StringHashMapUnmanaged(void) = .empty;
            defer names.deinit(w.gpa);
            for (category.states) |state| {
                try w.unique(&names, state.name);
                var patches = try states_out.beginTupleField(state.name, .{});
                for (state.set) |patch| try w.statePatch(&patches, patch);
                try patches.end();
            }
            try states_out.end();
        }
        try categories_out.end();
    }

    fn transitions(w: *SourceWriter, entries: []const schema.CategoryTransition) WriteError!void {
        var object = try w.zon.beginStruct(.{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.category);
            if (eql(entry.category, "none")) return error.InvalidSourceModel;
            try object.fieldPrefix(if (entry.category.len == 0) "none" else entry.category);
            var category = try w.zon.beginStruct(.{});
            if (!schema.equal(entry.default, schema.Transition{})) {
                try category.fieldPrefix("default");
                try w.value(entry.default);
            }
            if (entry.states.len != 0) {
                try category.fieldPrefix("states");
                var states_out = try w.zon.beginStruct(.{});
                var names: std.StringHashMapUnmanaged(void) = .empty;
                defer names.deinit(w.gpa);
                for (entry.states) |state| {
                    try w.unique(&names, state.name);
                    try states_out.fieldPrefix(state.name);
                    try w.value(state.transition);
                }
                try states_out.end();
            }
            try category.end();
        }
        try object.end();
    }

    fn clipCurves(w: *SourceWriter, entries: []const schema.ClipCurve) WriteError!void {
        var object = try w.zon.beginStruct(.{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.name);
            try object.fieldPrefix(entry.name);
            var keys = try w.zon.beginTuple(.{ .whitespace_style = .{ .fields = entry.keys.len } });
            for (entry.keys) |key| {
                try keys.fieldPrefix();
                try w.value(key);
            }
            try keys.end();
        }
        try object.end();
    }

    fn clips(w: *SourceWriter, entries: []const schema.Clip) WriteError!void {
        var object = try w.zon.beginStruct(.{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.name);
            try object.fieldPrefix(entry.name);
            try w.value(entry);
        }
        try object.end();
    }

    fn materials(w: *SourceWriter, entries: []const schema.Material) WriteError!void {
        var object = try w.zon.beginStruct(.{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.name);
            try object.fieldPrefix(entry.name);
            try w.value(entry);
        }
        try object.end();
    }

    fn materialParams(w: *SourceWriter, entries: []const schema.MaterialParam) WriteError!void {
        var object = try w.zon.beginStruct(compact);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.name);
            try object.fieldPrefix(entry.name);
            try w.clipValue(entry.value);
        }
        try object.end();
    }

    fn nodeMaterial(w: *SourceWriter, material: schema.NodeMaterial) WriteError!void {
        if (material.set.len == 0) return w.value(material.preset);
        var tuple = try w.zon.beginTuple(compact);
        try tuple.fieldPrefix();
        try w.value(material.preset);
        try tuple.fieldPrefix();
        try w.materialParams(material.set);
        try tuple.end();
    }

    fn clipMarks(w: *SourceWriter, entries: []const schema.ClipMark) WriteError!void {
        var object = try w.zon.beginStruct(.{ .whitespace_style = .{ .fields = entries.len } });
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.name);
            try object.fieldPrefix(entry.name);
            try w.clipTime(entry.at);
        }
        try object.end();
    }

    fn clipPivots(w: *SourceWriter, entries: []const schema.ClipPivot) WriteError!void {
        var object = try w.zon.beginStruct(.{ .whitespace_style = .{ .fields = entries.len } });
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.node);
            try object.fieldPrefix(entry.node);
            try w.value(entry.pivot);
        }
        try object.end();
    }

    fn clipTracks(w: *SourceWriter, tracks: []const schema.ClipTrack) WriteError!void {
        var list = try w.zon.beginTuple(.{});
        for (tracks) |track| {
            try list.fieldPrefix();
            var tuple = try w.zon.beginTuple(compact);
            try tuple.field(track.node, .{});
            if (track.target == .material) {
                const tag = try std.fmt.allocPrint(w.gpa, "material.{s}", .{track.param});
                defer w.gpa.free(tag);
                try tuple.fieldPrefix();
                try w.zon.ident(tag);
            } else try tuple.field(track.target, .{});
            try tuple.fieldPrefix();
            var blocks = try w.zon.beginTuple(.{ .whitespace_style = .{ .wrap = track.blocks.len > 1 } });
            for (track.blocks) |block| {
                try blocks.fieldPrefix();
                try w.clipBlock(block);
            }
            try blocks.end();
            try tuple.end();
        }
        try list.end();
    }

    fn clipBlock(w: *SourceWriter, block: schema.ClipBlock) WriteError!void {
        var object = try w.zon.beginStruct(compact);
        if (!schema.equal(block.at, schema.ClipTime{})) {
            try object.fieldPrefix("at");
            try w.clipTime(block.at);
        }
        if (block.dur) |dur| {
            try object.fieldPrefix("dur");
            try w.value(dur);
        }
        switch (block.shape) {
            .tween => |tween| {
                if (tween.from) |from| {
                    try object.fieldPrefix("from");
                    try w.clipValue(from);
                }
                try object.fieldPrefix("to");
                try w.clipValue(tween.to);
                if (tween.ease != .linear) {
                    try object.fieldPrefix("ease");
                    try w.value(tween.ease);
                }
                if (tween.curve.len != 0) {
                    try object.fieldPrefix("curve");
                    try w.value(tween.curve);
                }
            },
            inline else => |payload, tag| {
                try object.fieldPrefix(@tagName(tag));
                try w.value(payload);
            },
        }
        try object.end();
    }

    fn clipTime(w: *SourceWriter, at: schema.ClipTime) WriteError!void {
        if (at.mark.len == 0) return w.value(at.offset);
        if (at.offset == 0) return w.value(at.mark);
        var tuple = try w.zon.beginTuple(compact);
        try tuple.fieldPrefix();
        try w.value(at.mark);
        try tuple.fieldPrefix();
        try w.value(at.offset);
        try tuple.end();
    }

    fn clipValue(w: *SourceWriter, v: schema.ClipValue) WriteError!void {
        switch (v) {
            inline else => |payload| try w.value(payload),
        }
    }

    fn statePatch(w: *SourceWriter, list: *Serializer.Tuple, entry: schema.Patch) WriteError!void {
        if (entry.value != schema.propertyType(entry.prop)) return error.InvalidSourceModel;
        var tuple = try list.beginTupleField(compact);
        try tuple.field(entry.node, .{});
        try tuple.field(entry.prop, .{});
        try tuple.fieldPrefix();
        try w.patchValue(entry.value);
        try tuple.end();
    }

    fn unique(w: *SourceWriter, seen: *std.StringHashMapUnmanaged(void), name: []const u8) WriteError!void {
        if ((try seen.getOrPut(w.gpa, name)).found_existing) return error.InvalidSourceModel;
    }

    fn selections(w: *SourceWriter, entries: []const schema.Selection) WriteError!void {
        if (!schema.validValue(.state, .{ .state = entries })) return error.InvalidSourceModel;
        var object = try w.zon.beginStruct(compact);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(w.gpa);
        for (entries) |entry| {
            try w.unique(&seen, entry.category);
            try object.field(if (entry.category.len == 0) "none" else entry.category, entry.name, .{});
        }
        try object.end();
    }

    fn patchValue(w: *SourceWriter, value_in: schema.Value) WriteError!void {
        switch (value_in) {
            inline else => |payload| try w.value(payload),
        }
    }
};
test "canonical round trip covers the source vocabulary" {
    const fixture = @embedFile("all-fields.zon");
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    const first = try parse(gpa, "all-fields.zon", fixture, &diag);
    const bytes = try writeAlloc(gpa, first);
    defer gpa.free(bytes);
    const zero = try gpa.dupeSentinel(u8, bytes, 0);
    defer gpa.free(zero);
    const second = try parse(gpa, "canonical.ui.zon", zero, &diag);
    try std.testing.expectEqualDeep(first, second);
    const again = try writeAlloc(gpa, second);
    defer gpa.free(again);
    try std.testing.expectEqualStrings(bytes, again);
}

test "unknown nested field reports file, line and field" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    try std.testing.expectError(error.ParseZon, parse(gpa, "Typo.ui.zon",
        \\.{ .name = "X", .kind = .screen, .root = .{
        \\    .name = "Root", .visble = false,
        \\} }
    , &diag));
    try std.testing.expectEqual(@as(usize, 1), diag.messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], "Typo.ui.zon:2:") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], "visble") != null);
}

test "type errors name the field even when the value is on another line" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    try std.testing.expectError(error.ParseZon, parse(gpa, "bad.ui.zon",
        \\ .{ .name = "X", .kind = .screen, .root = .{ .name = "Root",
        \\ .visible =
        \\   21,
        \\ } }
    , &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], "bad.ui.zon:3:") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], ".root.visible") != null);
}

test "compact property values and content defaults" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    const doc = try parse(gpa, "short.ui.zon",
        \\.{ .kind = .component, .name = "Short", .asset_root = ".", .root = .{
        \\    .name = "Root", .mount = "", .size = .{ .w = 48 }, .sprite = .{ .tint = "#FFFFFF" },
        \\    .overrides = .{ .h = .{ .fill = 2 }, .@"Label.text" = "hello" },
        \\}, .states = .{ .none = .{ .pressed = .{ .{ "", .h, 52 } } } } }
    , &diag);
    try std.testing.expectEqual(@as(f32, 48), doc.root.size.w.px);
    try std.testing.expectEqual(@as(f32, 2), doc.root.overrides[0].value.size.fill_weight);
    try std.testing.expectEqualStrings("hello", doc.root.overrides[1].value.text.literal);
    try std.testing.expectEqualStrings("", doc.states[0].name);
    const bytes = try writeAlloc(gpa, doc);
    defer gpa.free(bytes);
    for ([_][]const u8{ ".asset_root", ".mount", ".tint" }) |field|
        try std.testing.expect(std.mem.indexOf(u8, bytes, field) == null);
}

test "duplicate names report their decoded field path" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    try std.testing.expectError(error.ParseZon, parse(gpa, "duplicate.ui.zon",
        \\.{ .kind = .component, .name = "X", .root = .{ .name = "Root",
        \\    .overrides = .{ .@"Label.h" = 24, .@"Label.\x68" = 48 },
        \\} }
    , &diag));
    try std.testing.expectEqualStrings(
        "duplicate.ui.zon:2:40: .root.overrides.Label.h: duplicate field",
        diag.messages.items[0],
    );
}

test "the tokenizer rejects excess nesting before recursive parsing" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    var source: [4000:0]u8 = undefined;
    for (0..2000) |i| source[i * 2 ..][0..2].* = ".{".*;
    try std.testing.expectError(error.ParseZon, parse(gpa, "deep.ui.zon", &source, &diag));
    try std.testing.expectEqualStrings("deep.ui.zon:1:514: <document>: nesting exceeds 256 braces", diag.messages.items[0]);
}

test "duplicate selections and reserved category spellings have located diagnostics" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    const head = ".{ .kind = .component, .name = \"X\", ";
    const cases = [_]struct { source: [:0]const u8, field: []const u8, hint: []const u8 }{
        .{ .source = head ++ ".root = .{ .name = \"R\", .state = .{ .look = \"on\", .@\"look\" = \"off\" } } }", .field = ".root.state.look", .hint = "duplicate field" },
        .{ .source = head ++ ".root = .{ .name = \"R\", .state = .{ .@\"\" = \"on\" } } }", .field = ".root.state.@\"\"", .hint = "use .none" },
        .{ .source = head ++ ".root = .{ .name = \"R\" }, .exposes = .{ .bad = .{ \"state\", \"none\" } } }", .field = ".exposes.bad", .hint = "use a bare state address" },
    };
    for (cases) |case| {
        try std.testing.expectError(error.ParseZon, parse(gpa, "selectors.ui.zon", case.source, &diag));
        const message = diag.messages.items[diag.messages.items.len - 1];
        try std.testing.expectStringStartsWith(message, "selectors.ui.zon:1:");
        try std.testing.expect(std.mem.indexOf(u8, message, case.field) != null);
        try std.testing.expect(std.mem.indexOf(u8, message, case.hint) != null);
    }
}

test "writer rejects duplicate category, state and exposure names" {
    const a = std.testing.allocator;
    const state: schema.State = .{ .name = "on" };
    const category: schema.Category = .{ .name = "look" };
    const exposure: schema.Exposure = .{ .name = "width", .prop = .w };
    var doc: schema.Document = .{ .name = "Widget", .kind = .component, .root = .{ .name = "Root" } };
    doc.states = &.{ category, category };
    try std.testing.expectError(error.InvalidSourceModel, writeAlloc(a, doc));
    doc.states = &.{.{ .name = "look", .states = &.{ state, state } }};
    try std.testing.expectError(error.InvalidSourceModel, writeAlloc(a, doc));
    doc.states = &.{};
    doc.exposes = &.{ exposure, exposure };
    try std.testing.expectError(error.InvalidSourceModel, writeAlloc(a, doc));
}

test "allocating source writer reports out of memory at every allocation" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: Diagnostics = .{ .arena = arena.allocator() };
    const doc = try parse(gpa, "all-fields.zon", @embedFile("all-fields.zon"), &diag);
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn writeOnce(a: Allocator, document: schema.Document) !void {
            const bytes = try writeAlloc(a, document);
            a.free(bytes);
        }
    }.writeOnce, .{doc});
}
