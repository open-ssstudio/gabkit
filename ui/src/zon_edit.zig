//! Comment- and layout-preserving edits of one `.ui.zon` source buffer.
//!
//! The editor never re-serializes a document. Each edit is one splice of the text: a value replaced in place, a
//! field inserted in the style of its siblings, or a field removed with its comma. Every result is parsed again
//! with `zon.parse`; an edit that would not parse is rolled back and reported as `error.ParseZon`.

const std = @import("std");
const schema = @import("schema.zig");
const zon = @import("zon.zig");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Index = Ast.Node.Index;

pub const Error = error{
    OutOfMemory,
    /// The source, or the source after the edit, is not a valid document. `Source.message` says why.
    ParseZon,
    /// No node has this reference.
    NodeNotFound,
    /// The property has no source field on this node: no matching renderable, no stack layout, `.state`,
    /// or baked text.
    Unmappable,
    /// The value is invalid for the property.
    InvalidValue,
    /// A field on the path is not a record.
    NotARecord,
    /// The schema requires this field, so it cannot be cleared.
    Required,
};

/// A node's position in pre-order (the root is 0). Property edits keep it valid; structure edits do not.
pub const NodeRef = struct { ordinal: u32 };

pub const Source = struct {
    gpa: Allocator,
    buf: [:0]u8,
    ast: Ast,
    /// Why the last rolled-back edit did not parse. Owned.
    message: ?[]u8 = null,

    pub fn init(gpa: Allocator, source: []const u8) Error!Source {
        const buf = try gpa.dupeSentinel(u8, source, 0);
        errdefer gpa.free(buf);
        return .{ .gpa = gpa, .buf = buf, .ast = try parseChecked(gpa, buf, null) };
    }

    pub fn deinit(s: *Source) void {
        if (s.message) |m| s.gpa.free(m);
        s.ast.deinit(s.gpa);
        s.gpa.free(s.buf);
        s.* = undefined;
    }

    pub fn text(s: *const Source) []const u8 {
        return s.buf;
    }

    /// Finds a node by name path from the document root, the root's own name first.
    pub fn findNode(s: *const Source, path: []const []const u8) ?NodeRef {
        if (path.len == 0) return null;
        const root = s.rootNode() orelse return null;
        if (!s.nameIs(root, path[0])) return null;
        var ordinal: u32 = 0;
        return if (s.descend(root, path, &ordinal)) |o| .{ .ordinal = o } else null;
    }

    /// The node's source extent, from its `.{` to its `}`.
    pub fn nodeSpan(s: *const Source, ref: NodeRef) ?[2]usize {
        const n = s.resolve(ref) catch return null;
        return .{ s.nodeStart(n), s.nodeEnd(n) };
    }

    /// Sets a schema property, writing it where the source already does or, failing that, where it belongs:
    /// the node's own field, or the bare `.overrides` key on an instance node.
    pub fn setProperty(s: *Source, ref: NodeRef, prop: schema.Property, value: schema.Value) Error!void {
        if (prop == .state) return error.Unmappable;
        if (!schema.validValue(prop, value)) return error.InvalidValue;
        const rendered = try render(s.gpa, value);
        defer s.gpa.free(rendered);
        // Optional properties set to null are already their default when absent.
        const only_if_present = switch (value) {
            .limit => |v| v == null,
            .region => |v| v == null,
            .font_file => |v| v == null,
            .outline => |v| v == null,
            .shrink => |v| v == null,
            else => false,
        };
        switch (try s.target(try s.resolve(ref), prop)) {
            .override => try s.setAt(ref, &.{ "overrides", @tagName(prop) }, rendered, only_if_present),
            .field => |m| if (m.item) |i|
                try s.setOffset(ref, i, rendered)
            else
                try s.setAt(ref, m.slice(), rendered, only_if_present),
        }
    }

    /// Removes an authored property, wherever the source writes it. Absent properties are left alone.
    pub fn clearProperty(s: *Source, ref: NodeRef, prop: schema.Property) Error!void {
        if (prop == .state) return error.Unmappable;
        const key = @tagName(prop);
        const m = try s.mapping(try s.resolve(ref), prop);
        const in_field = if (m) |mm| s.fieldExists(try s.resolve(ref), mm) else false;
        if (prop == .style and in_field) return error.Required;
        if (s.getPath(try s.resolve(ref), &.{ "overrides", key }) != null) {
            try s.removeAt(ref, &.{ "overrides", key });
            try s.pruneEmpty(ref, &.{"overrides"});
        }
        if (!in_field) return;
        const mm = m.?;
        if (mm.item) |i| {
            try s.setOffset(ref, i, "0");
            // Both items back at zero: the field itself is the default.
            const n = try s.resolve(ref);
            var b: [2]Index = undefined;
            const items = s.elements(s.get(n, "offset").?, &b).?;
            if (s.isZero(items[1 - i])) try s.removeAt(ref, &.{"offset"});
        } else {
            try s.removeAt(ref, mm.slice());
            if (mm.len == 2 and isGroup(mm.path[0])) try s.pruneEmpty(ref, mm.slice()[0..1]);
        }
    }

    /// Replaces or inserts the field at `path` below a node. `value` is ZON text. Missing records on the path
    /// are created.
    pub fn setField(s: *Source, ref: NodeRef, path: []const []const u8, value: []const u8) Error!void {
        try s.setAt(ref, path, value, false);
    }

    /// Removes the field at `path` below a node, and its comma. A missing field is not an error.
    pub fn removeField(s: *Source, ref: NodeRef, path: []const []const u8) Error!void {
        try s.removeAt(ref, path);
    }

    // ---- structure access ----

    fn rootNode(s: *const Source) ?Index {
        const doc = s.ast.rootDecls()[0];
        return s.get(doc, "root");
    }

    fn resolve(s: *const Source, ref: NodeRef) Error!Index {
        var counter: u32 = 0;
        return s.walk(s.rootNode() orelse return error.NodeNotFound, ref.ordinal, &counter) orelse error.NodeNotFound;
    }

    fn walk(s: *const Source, node: Index, want: u32, counter: *u32) ?Index {
        if (counter.* == want) return node;
        counter.* += 1;
        var b: [2]Index = undefined;
        for (s.children(node, &b)) |c| if (s.walk(c, want, counter)) |found| return found;
        return null;
    }

    fn subtreeSize(s: *const Source, node: Index) u32 {
        var b: [2]Index = undefined;
        var n: u32 = 1;
        for (s.children(node, &b)) |c| n += s.subtreeSize(c);
        return n;
    }

    /// `ordinal` is the ordinal of `node`, which already matches `path[0]`.
    fn descend(s: *const Source, node: Index, path: []const []const u8, ordinal: *u32) ?u32 {
        if (path.len == 1) return ordinal.*;
        ordinal.* += 1;
        var b: [2]Index = undefined;
        for (s.children(node, &b)) |c| {
            if (s.nameIs(c, path[1])) return s.descend(c, path[1..], ordinal);
            ordinal.* += s.subtreeSize(c);
        }
        return null;
    }

    fn children(s: *const Source, node: Index, b: *[2]Index) []const Index {
        const list = s.get(node, "children") orelse return &.{};
        return s.elements(list, b) orelse &.{};
    }

    fn nameIs(s: *const Source, node: Index, want: []const u8) bool {
        const v = s.get(node, "name") orelse return false;
        if (s.ast.nodeTag(v) != .string_literal) return false;
        const raw = s.ast.tokenSlice(s.ast.firstToken(v));
        if (std.mem.indexOfScalar(u8, raw, '\\') == null) return std.mem.eql(u8, raw[1 .. raw.len - 1], want);
        const decoded = std.zig.string_literal.parseAlloc(s.gpa, raw) catch return false;
        defer s.gpa.free(decoded);
        return std.mem.eql(u8, decoded, want);
    }

    /// The fields of a named record, or null if the node is not one.
    fn fields(s: *const Source, node: Index, b: *[2]Index) ?[]const Index {
        if (s.ast.fullStructInit(b, node)) |record| return if (record.ast.type_expr == .none) record.ast.fields else null;
        if (s.ast.fullArrayInit(b, node)) |record| return if (record.ast.type_expr == .none and record.ast.elements.len == 0) &.{} else null;
        return null;
    }

    /// The items of a tuple, or null if the node is not one.
    fn elements(s: *const Source, node: Index, b: *[2]Index) ?[]const Index {
        if (s.ast.fullArrayInit(b, node)) |record| return if (record.ast.type_expr == .none) record.ast.elements else null;
        if (s.ast.fullStructInit(b, node)) |record| return if (record.ast.type_expr == .none and record.ast.fields.len == 0) &.{} else null;
        return null;
    }

    fn keyIs(s: *const Source, value: Index, name: []const u8) bool {
        const raw = s.ast.tokenSlice(s.ast.firstToken(value) - 2);
        if (std.mem.eql(u8, raw, name)) return true;
        return raw.len >= 3 and raw[0] == '@' and raw[1] == '"' and std.mem.eql(u8, raw[2 .. raw.len - 1], name);
    }

    fn findField(s: *const Source, node: Index, name: []const u8) error{NotARecord}!?Index {
        var b: [2]Index = undefined;
        for (s.fields(node, &b) orelse return error.NotARecord) |value| {
            if (s.keyIs(value, name)) return value;
        }
        return null;
    }

    fn get(s: *const Source, node: Index, name: []const u8) ?Index {
        return s.findField(node, name) catch null;
    }

    fn getPath(s: *const Source, node: Index, path: []const []const u8) ?Index {
        var cur = node;
        for (path) |name| cur = s.get(cur, name) orelse return null;
        return cur;
    }

    fn isZero(s: *const Source, node: Index) bool {
        const t = s.buf[s.nodeStart(node)..s.nodeEnd(node)];
        return (std.fmt.parseFloat(f64, t) catch return false) == 0;
    }

    // ---- property mapping ----

    const Mapping = struct {
        path: [3][]const u8,
        len: u2,
        /// Tuple item of the final field.
        item: ?u1 = null,

        fn slice(m: *const Mapping) []const []const u8 {
            return m.path[0..m.len];
        }
    };

    fn one(a: []const u8) Mapping {
        return .{ .path = .{ a, "", "" }, .len = 1 };
    }

    fn two(a: []const u8, b: []const u8) Mapping {
        return .{ .path = .{ a, b, "" }, .len = 2 };
    }

    fn isGroup(name: []const u8) bool {
        return std.mem.eql(u8, name, "size") or std.mem.eql(u8, name, "min") or std.mem.eql(u8, name, "max");
    }

    /// The node field a property lives in, or null if this node has none for it.
    fn mapping(s: *const Source, node: Index, prop: schema.Property) Error!?Mapping {
        const sprite = s.get(node, "sprite") != null;
        const nine = s.get(node, "nine") != null;
        const has_text = s.get(node, "text") != null;
        return switch (prop) {
            .state => error.Unmappable,
            .w => two("size", "w"),
            .h => two("size", "h"),
            .min_w => two("min", "w"),
            .min_h => two("min", "h"),
            .max_w => two("max", "w"),
            .max_h => two("max", "h"),
            .x => .{ .path = .{ "offset", "", "" }, .len = 1, .item = 0 },
            .y => .{ .path = .{ "offset", "", "" }, .len = 1, .item = 1 },
            .gap => blk: {
                const layout = s.get(node, "layout") orelse break :blk null;
                var b: [2]Index = undefined;
                const kinds = s.fields(layout, &b) orelse break :blk null;
                if (kinds.len != 1) break :blk null;
                const raw = s.ast.tokenSlice(s.ast.firstToken(kinds[0]) - 2);
                if (std.mem.eql(u8, raw, "row")) break :blk .{ .path = .{ "layout", "row", "gap" }, .len = 3 };
                if (std.mem.eql(u8, raw, "column")) break :blk .{ .path = .{ "layout", "column", "gap" }, .len = 3 };
                break :blk null;
            },
            .tex, .region => if (sprite) two("sprite", @tagName(prop)) else if (nine) two("nine", @tagName(prop)) else null,
            .border, .border_scale => if (nine) two("nine", @tagName(prop)) else null,
            .tint => if (sprite) two("sprite", "tint") else if (nine) two("nine", "tint") else if (has_text) two("text", "tint") else null,
            .text => if (has_text) two("text", "str") else null,
            .style, .font_file, .halign, .valign, .wrap, .max_lines, .line_height, .outline, .shrink => if (has_text) two("text", @tagName(prop)) else null,
            .x_percent, .y_percent, .anchor, .pivot, .padding, .layout, .ignore_layout, .visible, .clip, .alpha, .rotation, .ignore_safe_area => one(@tagName(prop)),
        };
    }

    fn fieldExists(s: *const Source, node: Index, m: Mapping) bool {
        return s.getPath(node, m.slice()) != null;
    }

    const Target = union(enum) { field: Mapping, override };

    /// Where an edit of `prop` goes: an authored bare override first, then the node's own field. An instance
    /// node with neither takes a new bare override.
    fn target(s: *const Source, node: Index, prop: schema.Property) Error!Target {
        if (s.getPath(node, &.{ "overrides", @tagName(prop) }) != null) return .override;
        const instance = s.get(node, "instance") != null;
        if (try s.mapping(node, prop)) |m| {
            if (!instance or s.fieldExists(node, m)) return .{ .field = m };
        }
        return if (instance) .override else error.Unmappable;
    }

    // ---- edits ----

    fn setOffset(s: *Source, ref: NodeRef, item: u1, rendered: []const u8) Error!void {
        const n = try s.resolve(ref);
        const offset = s.get(n, "offset") orelse {
            const pair = try std.fmt.allocPrint(s.gpa, ".{{ {s}, {s} }}", if (item == 0) .{ rendered, "0" } else .{ "0", rendered });
            defer s.gpa.free(pair);
            return s.setAt(ref, &.{"offset"}, pair, false);
        };
        var b: [2]Index = undefined;
        const items = s.elements(offset, &b) orelse return error.NotARecord;
        if (items.len != 2) return error.NotARecord;
        try s.splice(s.nodeStart(items[item]), s.nodeEnd(items[item]), rendered);
    }

    fn setAt(s: *Source, ref: NodeRef, path: []const []const u8, value: []const u8, only_if_present: bool) Error!void {
        std.debug.assert(path.len > 0);
        var cur = try s.resolve(ref);
        for (path, 0..) |name, i| {
            const found = try s.findField(cur, name) orelse {
                if (only_if_present) return;
                const nested = try nest(s.gpa, path[i + 1 ..], value);
                defer s.gpa.free(nested);
                // Nodes keep their children last.
                return s.insertField(cur, name, nested, i == 0);
            };
            if (i + 1 == path.len) return s.splice(s.nodeStart(found), s.nodeEnd(found), value);
            cur = found;
        }
        unreachable;
    }

    fn removeAt(s: *Source, ref: NodeRef, path: []const []const u8) Error!void {
        std.debug.assert(path.len > 0);
        const parent = s.getPath(try s.resolve(ref), path[0 .. path.len - 1]) orelse return;
        const leaf = try s.findField(parent, path[path.len - 1]) orelse return;
        try s.removeFieldValue(parent, leaf);
    }

    fn pruneEmpty(s: *Source, ref: NodeRef, path: []const []const u8) Error!void {
        const record = s.getPath(try s.resolve(ref), path) orelse return;
        var b: [2]Index = undefined;
        if ((s.fields(record, &b) orelse return).len == 0) try s.removeAt(ref, path);
    }

    /// `.{ .a = .{ .b = value } }` for a path of `a`, `b`; the value itself for an empty path.
    fn nest(gpa: Allocator, path: []const []const u8, value: []const u8) Allocator.Error![]u8 {
        if (path.len == 0) return gpa.dupe(u8, value);
        const inner = try nest(gpa, path[1..], value);
        defer gpa.free(inner);
        return std.fmt.allocPrint(gpa, ".{{ .{f} = {s} }}", .{ std.zig.fmtIdPU(path[0]), inner });
    }

    fn insertField(s: *Source, record: Index, name: []const u8, value: []const u8, before_children: bool) Error!void {
        const gpa = s.gpa;
        var b: [2]Index = undefined;
        const list = s.fields(record, &b) orelse return error.NotARecord;
        const entry = try std.fmt.allocPrint(gpa, ".{f} = {s}", .{ std.zig.fmtIdPU(name), value });
        defer gpa.free(entry);
        const lbrace = s.ast.tokenStart(s.ast.firstToken(record) + 1);
        const rbrace = s.ast.tokenStart(s.ast.lastToken(record));
        const multiline = std.mem.indexOfScalar(u8, s.buf[lbrace..rbrace], '\n') != null;

        if (list.len == 0) {
            if (!multiline) {
                const one_line = try std.fmt.allocPrint(gpa, "{{ {s} }}", .{entry});
                defer gpa.free(one_line);
                return s.splice(lbrace, rbrace + 1, one_line);
            }
            const ls = s.lineStart(rbrace);
            const line = try std.mem.concat(gpa, u8, &.{ s.indentAt(rbrace), "    ", entry, ",", s.eol() });
            defer gpa.free(line);
            return s.splice(ls, ls, line);
        }

        if (before_children) if (s.get(record, "children")) |kids| {
            const at = s.fieldStart(kids);
            if (s.firstOnLine(at)) {
                const block = s.commentBlockStart(s.lineStart(at));
                const line = try std.mem.concat(gpa, u8, &.{ s.indentAt(at), entry, ",", s.eol() });
                defer gpa.free(line);
                return s.splice(block, block, line);
            }
            const inline_entry = try std.mem.concat(gpa, u8, &.{ entry, ", " });
            defer gpa.free(inline_entry);
            return s.splice(at, at, inline_entry);
        };

        const last = list[list.len - 1];
        const value_end = s.nodeEnd(last);
        const comma_end = s.commaEnd(last);
        const after = comma_end orelse value_end;
        if (std.mem.indexOfScalar(u8, s.buf[after..rbrace], '\n') != null) {
            // Own line below the last field's line, after any trailing comment.
            const eol_at = s.lineEnd(after);
            const indent = s.indentAt(s.fieldStart(last));
            if (comma_end != null) {
                const line = try std.mem.concat(gpa, u8, &.{ s.eol(), indent, entry, "," });
                defer gpa.free(line);
                return s.splice(eol_at, eol_at, line);
            }
            const line = try std.mem.concat(gpa, u8, &.{ ",", s.buf[value_end..eol_at], s.eol(), indent, entry });
            defer gpa.free(line);
            return s.splice(value_end, eol_at, line);
        }
        if (comma_end != null) {
            const tail = try std.mem.concat(gpa, u8, &.{ " ", entry, "," });
            defer gpa.free(tail);
            return s.splice(after, after, tail);
        }
        const tail = try std.mem.concat(gpa, u8, &.{ ", ", entry });
        defer gpa.free(tail);
        return s.splice(value_end, value_end, tail);
    }

    fn removeFieldValue(s: *Source, record: Index, value: Index) Error!void {
        var b: [2]Index = undefined;
        const list = s.fields(record, &b).?;
        const at = std.mem.indexOfScalar(Index, list, value).?;
        const start = s.fieldStart(value);
        const value_end = s.nodeEnd(value);
        const comma_end = s.commaEnd(value);
        const end = comma_end orelse value_end;
        const rest_end = s.lineEnd(end);
        const rest = std.mem.trim(u8, s.buf[end..rest_end], " \t");
        if (s.firstOnLine(start) and (rest.len == 0 or std.mem.startsWith(u8, rest, "//"))) {
            // Alone on its lines: take them whole, with a trailing comment. Comments above stay.
            var stop = rest_end;
            if (s.buf.len > stop and s.buf[stop] == '\r') stop += 1;
            if (s.buf.len > stop and s.buf[stop] == '\n') stop += 1;
            return s.splice(s.lineStart(start), stop, "");
        }
        if (at + 1 < list.len) {
            const next = s.fieldStart(list[at + 1]);
            // The next field starts a new line: keep the line break and take the field with its leading space.
            if (at > 0 and s.firstOnLine(next)) if (s.commaEnd(list[at - 1])) |prev_comma| return s.splice(prev_comma, end, "");
            return s.splice(start, next, "");
        }
        if (at > 0) {
            const prev = list[at - 1];
            const prev_end = s.nodeEnd(prev);
            if (comma_end != null) return s.splice(s.commaEnd(prev) orelse prev_end, end, "");
            return s.splice(prev_end, value_end, "");
        }
        const lbrace = s.ast.tokenStart(s.ast.firstToken(record) + 1);
        const rbrace = s.ast.tokenStart(s.ast.lastToken(record));
        if (std.mem.indexOfScalar(u8, s.buf[lbrace..rbrace], '\n') == null) return s.splice(lbrace, rbrace + 1, "{}");
        return s.splice(start, end, "");
    }

    // ---- text geometry ----

    fn tokenEnd(s: *const Source, token: Ast.TokenIndex) usize {
        return s.ast.tokenStart(token) + s.ast.tokenSlice(token).len;
    }

    fn nodeStart(s: *const Source, node: Index) usize {
        return s.ast.tokenStart(s.ast.firstToken(node));
    }

    fn nodeEnd(s: *const Source, node: Index) usize {
        return s.tokenEnd(s.ast.lastToken(node));
    }

    /// Where `.name = value` starts, given its value.
    fn fieldStart(s: *const Source, value: Index) usize {
        return s.ast.tokenStart(s.ast.firstToken(value) - 3);
    }

    fn commaEnd(s: *const Source, value: Index) ?usize {
        const next = s.ast.lastToken(value) + 1;
        return if (s.ast.tokenTag(next) == .comma) s.tokenEnd(next) else null;
    }

    fn lineStart(s: *const Source, pos: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, s.buf[0..pos], '\n')) |i| i + 1 else 0;
    }

    /// The end of the line text, before its terminator.
    fn lineEnd(s: *const Source, pos: usize) usize {
        const i = std.mem.indexOfScalarPos(u8, s.buf, pos, '\n') orelse return s.buf.len;
        return if (i > pos and s.buf[i - 1] == '\r') i - 1 else i;
    }

    fn indentAt(s: *const Source, pos: usize) []const u8 {
        const start = s.lineStart(pos);
        var end = start;
        while (end < s.buf.len and (s.buf[end] == ' ' or s.buf[end] == '\t')) end += 1;
        return s.buf[start..end];
    }

    fn firstOnLine(s: *const Source, pos: usize) bool {
        return s.indentAt(pos).len == pos - s.lineStart(pos);
    }

    /// The start of the comment-only lines directly above the line starting at `line`.
    fn commentBlockStart(s: *const Source, line: usize) usize {
        var cur = line;
        while (cur > 0) {
            const prev = s.lineStart(cur - 1);
            if (!std.mem.startsWith(u8, std.mem.trim(u8, s.buf[prev .. cur - 1], " \t\r"), "//")) break;
            cur = prev;
        }
        return cur;
    }

    fn eol(s: *const Source) []const u8 {
        const i = std.mem.indexOfScalar(u8, s.buf, '\n') orelse return "\n";
        return if (i > 0 and s.buf[i - 1] == '\r') "\r\n" else "\n";
    }

    /// Replaces `start..end` and keeps the result only if it parses as a document.
    fn splice(s: *Source, start: usize, end: usize, replacement: []const u8) Error!void {
        const gpa = s.gpa;
        const out = try gpa.allocSentinel(u8, s.buf.len - (end - start) + replacement.len, 0);
        errdefer gpa.free(out);
        @memcpy(out[0..start], s.buf[0..start]);
        @memcpy(out[start..][0..replacement.len], replacement);
        @memcpy(out[start + replacement.len ..], s.buf[end..]);
        const ast = try parseChecked(gpa, out, s);
        s.ast.deinit(gpa);
        gpa.free(s.buf);
        s.ast = ast;
        s.buf = out;
    }
};

fn parseChecked(gpa: Allocator, buf: [:0]const u8, owner: ?*Source) Error!Ast {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    _ = zon.parse(gpa, "edit.ui.zon", buf, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (owner) |s| {
                if (s.message) |m| gpa.free(m);
                s.message = if (diag.messages.items.len > 0) try gpa.dupe(u8, diag.messages.items[0]) else null;
            }
            return error.ParseZon;
        },
    };
    return Ast.parse(gpa, buf, .{ .mode = .zon });
}

fn render(gpa: Allocator, value: schema.Value) Error![]u8 {
    switch (value) {
        .state => return error.Unmappable,
        .text => |t| if (t == .baked_rich) return error.Unmappable,
        else => {},
    }
    var w: std.Io.Writer.Allocating = .init(gpa);
    errdefer w.deinit();
    zon.writeValue(gpa, value, &w.writer) catch |err| return switch (err) {
        error.InvalidSourceModel => error.InvalidValue,
        else => error.OutOfMemory,
    };
    return w.toOwnedSlice();
}
