//! Comment- and layout-preserving edits of one `.ui.zon` source buffer.
//!
//! The editor never re-serializes a document. Each edit is a splice of the text: a value replaced in place, a
//! field inserted in the style of its siblings, or a field removed with its comma. Every splice is parsed again
//! with `zon.parse`; one that would not parse is rejected as `error.ParseZon`. Each public call is atomic: on
//! any error the text is what it was before the call.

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
    /// The node has `.state` and a state of the document patches the other offset axis. `.offset` writes both
    /// axes, so editing one would pin the other against that state.
    CoupledAxis,
};

/// A node's position in pre-order (the root is 0). Property edits keep it valid; structure edits do not.
pub const NodeRef = struct { ordinal: u32 };

pub const Source = struct {
    gpa: Allocator,
    buf: [:0]u8,
    ast: Ast,
    /// Why the last rolled-back edit did not parse. Owned.
    message: ?[]u8 = null,
    /// The state at the start of the running call, kept to roll back to.
    held: ?struct { buf: [:0]u8, ast: Ast } = null,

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

    /// Finds a node by name path from the document root, the root's own name first. A mounted child is
    /// addressed as `mount/name`; its plain name works while no sibling shares it. Null if nothing matches or
    /// the match is ambiguous.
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
    /// the node's own field, or the bare `.overrides` key on an inheriting node (an instance, or the root of a
    /// document with `.extends`). Setting an optional property to null leaves a plain node alone when the field
    /// is absent, but writes the null where it matters: on inheriting nodes and on nodes with `.state`.
    pub fn setProperty(s: *Source, ref: NodeRef, prop: schema.Property, value: schema.Value) Error!void {
        defer s.commit();
        errdefer s.rollback();
        if (prop == .state) return error.Unmappable;
        if (!schema.validValue(prop, value)) return error.InvalidValue;
        const rendered = try render(s.gpa, value);
        defer s.gpa.free(rendered);
        const n = try s.resolve(ref);
        switch (try s.target(ref, n, prop)) {
            .override => switch (value) {
                .number => if (prop == .gap) try s.setGapOverride(ref, rendered) else try s.setAt(ref, &.{ "overrides", @tagName(prop) }, rendered, false),
                .layout => |layout| try s.setLayoutOverride(ref, layout),
                else => try s.setAt(ref, &.{ "overrides", @tagName(prop) }, rendered, false),
            },
            .field => |m| if (m.item) |i| {
                try s.checkCoupled(ref, n, i);
                try s.setOffset(ref, i, rendered);
            } else {
                const null_value = switch (value) {
                    .limit => |v| v == null,
                    .region => |v| v == null,
                    .font_file => |v| v == null,
                    .outline => |v| v == null,
                    .shrink => |v| v == null,
                    else => false,
                };
                // An authored default beats a state patch, so a stateful node keeps its explicit null.
                try s.setAt(ref, m.slice(), rendered, null_value and s.get(n, "state") == null);
            },
        }
    }

    /// Removes an authored property, wherever the source writes it. Absent properties are left alone.
    pub fn clearProperty(s: *Source, ref: NodeRef, prop: schema.Property) Error!void {
        defer s.commit();
        errdefer s.rollback();
        if (prop == .state) return error.Unmappable;
        const key = @tagName(prop);
        const n = try s.resolve(ref);
        const m = try s.mapping(n, prop);
        const in_field = if (m) |mm| s.fieldExists(n, mm) else false;
        if (prop == .style and in_field) return error.Required;
        if (in_field) if (m.?.item) |i| try s.checkCoupled(ref, n, i);
        if (s.getPath(n, &.{ "overrides", key }) != null) {
            try s.removeAt(ref, &.{ "overrides", key });
            try s.pruneEmpty(ref, &.{"overrides"});
        }
        if (prop == .gap) if (s.overrideStack(try s.resolve(ref))) |kind| {
            try s.removeAt(ref, &.{ "overrides", "layout", kind, "gap" });
        };
        if (!in_field) return;
        const mm = m.?;
        if (mm.item) |i| {
            try s.setOffset(ref, i, "0");
            // Both items back at zero: the field itself is the default.
            var b: [2]Index = undefined;
            const items = s.elements(s.get(try s.resolve(ref), "offset").?, &b).?;
            if (s.isZero(items[1 - i])) try s.removeAt(ref, &.{"offset"});
        } else {
            try s.removeAt(ref, mm.slice());
            if (mm.len == 2 and isGroup(mm.path[0])) try s.pruneEmpty(ref, mm.slice()[0..1]);
        }
    }

    /// Replaces or inserts the field at `path` below a node. `value` is ZON text. Missing records on the path
    /// are created.
    pub fn setField(s: *Source, ref: NodeRef, path: []const []const u8, value: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.setAt(ref, path, value, false);
    }

    /// Removes the field at `path` below a node, and its comma. A missing field is not an error.
    pub fn removeField(s: *Source, ref: NodeRef, path: []const []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.removeAt(ref, path);
    }

    // ---- atomic calls ----

    fn commit(s: *Source) void {
        const h = s.held orelse return;
        var ast = h.ast;
        ast.deinit(s.gpa);
        s.gpa.free(h.buf);
        s.held = null;
    }

    fn rollback(s: *Source) void {
        const h = s.held orelse return;
        s.ast.deinit(s.gpa);
        s.gpa.free(s.buf);
        s.buf = h.buf;
        s.ast = h.ast;
        s.held = null;
    }

    // ---- structure access ----

    fn rootNode(s: *const Source) ?Index {
        return s.get(s.ast.rootDecls()[0], "root");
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
        const kids = s.children(node, &b);
        // The baked child key is `mount/name`; fall back to a plain name nobody else shares.
        var hit: ?usize = null;
        for (kids, 0..) |c, i| if (s.keyMatches(c, path[1])) {
            if (hit != null) return null;
            hit = i;
        };
        if (hit == null) for (kids, 0..) |c, i| if (s.nameIs(c, path[1])) {
            if (hit != null) return null;
            hit = i;
        };
        const h = hit orelse return null;
        for (kids[0..h]) |c| ordinal.* += s.subtreeSize(c);
        return s.descend(kids[h], path[1..], ordinal);
    }

    fn children(s: *const Source, node: Index, b: *[2]Index) []const Index {
        const list = s.get(node, "children") orelse return &.{};
        return s.elements(list, b) orelse &.{};
    }

    /// Compares the decoded value of a string literal with `want`, without a buffer.
    const Matcher = struct {
        want: []const u8,
        pos: usize = 0,
        ok: bool = true,
        writer: std.Io.Writer,

        fn init(want: []const u8) Matcher {
            return .{ .want = want, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
        }

        fn push(m: *Matcher, bytes: []const u8) void {
            if (!m.ok) return;
            if (bytes.len > m.want.len - m.pos or !std.mem.eql(u8, bytes, m.want[m.pos..][0..bytes.len])) {
                m.ok = false;
                return;
            }
            m.pos += bytes.len;
        }

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const m: *Matcher = @alignCast(@fieldParentPtr("writer", w));
            var total: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                m.push(bytes);
                total += bytes.len;
            }
            const pattern = data[data.len - 1];
            for (0..splat) |_| m.push(pattern);
            return total + pattern.len * splat;
        }
    };

    /// Whether a quoted string literal token decodes to `want`. Escape-free literals compare in place.
    fn quotedIs(raw: []const u8, want: []const u8) bool {
        if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw.len >= 2 and std.mem.eql(u8, raw[1 .. raw.len - 1], want);
        var m: Matcher = .init(want);
        const result = std.zig.string_literal.parseWrite(&m.writer, raw) catch return false;
        return result == .success and m.ok and m.pos == want.len;
    }

    /// Whether a node is a string literal with the value `want`.
    fn literalIs(s: *const Source, node: Index, want: []const u8) bool {
        switch (s.ast.nodeTag(node)) {
            .string_literal => return Source.quotedIs(s.ast.tokenSlice(s.ast.firstToken(node)), want),
            .multiline_string_literal => {
                var m: Matcher = .init(want);
                const result = std.zig.ZonGen.parseStrLit(&s.ast, node, &m.writer) catch return false;
                return result == .success and m.ok and m.pos == want.len;
            },
            else => return false,
        }
    }

    fn nameIs(s: *const Source, node: Index, want: []const u8) bool {
        return s.literalIs(s.get(node, "name") orelse return false, want);
    }

    /// Whether `want` is the node's baked child key: `mount/name`, or just the name without a mount.
    fn keyMatches(s: *const Source, node: Index, want: []const u8) bool {
        const mount_node = s.get(node, "mount") orelse return s.nameIs(node, want);
        if (s.literalIs(mount_node, "")) return s.nameIs(node, want);
        const slash = std.mem.lastIndexOfScalar(u8, want, '/') orelse return false;
        return s.literalIs(mount_node, want[0..slash]) and s.nameIs(node, want[slash + 1 ..]);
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

    /// Whether a field's key is `name`, decoding `@"..."` keys.
    fn keyIs(s: *const Source, value: Index, name: []const u8) bool {
        const raw = s.ast.tokenSlice(s.ast.firstToken(value) - 2);
        if (raw.len == 0 or raw[0] != '@') return std.mem.eql(u8, raw, name);
        return Source.quotedIs(raw[1..], name);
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

    /// Like `get`, but an authored `null` counts as absent.
    fn getSet(s: *const Source, node: Index, name: []const u8) ?Index {
        const v = s.get(node, name) orelse return null;
        if (s.ast.nodeTag(v) == .identifier and std.mem.eql(u8, s.ast.tokenSlice(s.ast.nodeMainToken(v)), "null")) return null;
        return v;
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

    /// `row` or `column` if the record holds a stack layout as its single field.
    fn stackKind(s: *const Source, layout: Index) ?[]const u8 {
        var b: [2]Index = undefined;
        const kinds = s.fields(layout, &b) orelse return null;
        if (kinds.len != 1) return null;
        if (s.keyIs(kinds[0], "row")) return "row";
        if (s.keyIs(kinds[0], "column")) return "column";
        return null;
    }

    /// The stack kind of an authored `.overrides.layout`.
    fn overrideStack(s: *const Source, node: Index) ?[]const u8 {
        return s.stackKind(s.getPath(node, &.{ "overrides", "layout" }) orelse return null);
    }

    /// Whether a node takes its properties through overrides: an instance, or the root of an extending
    /// document. The baker rejects node fields there.
    fn inherits(s: *const Source, ref: NodeRef, node: Index) bool {
        if (s.getSet(node, "instance") != null) return true;
        return ref.ordinal == 0 and s.getSet(s.ast.rootDecls()[0], "extends") != null;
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
        const sprite = s.getSet(node, "sprite") != null;
        const nine = s.getSet(node, "nine") != null;
        const has_text = s.getSet(node, "text") != null;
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
                const kind = s.stackKind(s.get(node, "layout") orelse break :blk null) orelse break :blk null;
                break :blk .{ .path = .{ "layout", kind, "gap" }, .len = 3 };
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

    /// Where an edit of `prop` goes: an authored bare override first, then the node's own field. An inheriting
    /// node with neither takes a new bare override.
    fn target(s: *const Source, ref: NodeRef, node: Index, prop: schema.Property) Error!Target {
        if (s.getPath(node, &.{ "overrides", @tagName(prop) }) != null) return .override;
        const inheriting = s.inherits(ref, node);
        if (try s.mapping(node, prop)) |m| {
            if (!inheriting or s.fieldExists(node, m)) return .{ .field = m };
        }
        return if (inheriting) .override else error.Unmappable;
    }

    // ---- edits ----

    /// A stateful node's `.offset` is authored whole, so one axis cannot be edited while a state of this node
    /// patches the other. States are matched by the node's path from the root, by baked key or by plain names.
    fn checkCoupled(s: *const Source, ref: NodeRef, node: Index, item: u1) Error!void {
        if (s.get(node, "state") == null) return;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var diag: zon.Diagnostics = .{ .arena = a };
        const doc = zon.parse(s.gpa, "edit.ui.zon", s.buf, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => return error.ParseZon,
        };
        var chain: std.ArrayList(*const schema.Node) = .empty;
        var counter: u32 = 0;
        if (!try ancestors(a, &doc.root, ref.ordinal, &counter, &chain)) return error.NodeNotFound;
        var names: std.ArrayList([]const u8) = .empty;
        var keys: std.ArrayList([]const u8) = .empty;
        for (chain.items[1..]) |n| {
            try names.append(a, n.name);
            try keys.append(a, if (n.mount.len == 0) n.name else try std.fmt.allocPrint(a, "{s}/{s}", .{ n.mount, n.name }));
        }
        const by_name = try std.mem.join(a, "/", names.items);
        const by_key = try std.mem.join(a, "/", keys.items);
        const other: schema.Property = if (item == 0) .y else .x;
        for (doc.states) |category| for (category.states) |state| for (state.set) |patch| {
            if (patch.prop == other and (std.mem.eql(u8, patch.node, by_key) or std.mem.eql(u8, patch.node, by_name)))
                return error.CoupledAxis;
        };
    }

    /// Fills `chain` with the nodes from the root down to the one at pre-order position `want`.
    fn ancestors(a: Allocator, node: *const schema.Node, want: u32, counter: *u32, chain: *std.ArrayList(*const schema.Node)) Allocator.Error!bool {
        try chain.append(a, node);
        if (counter.* == want) return true;
        counter.* += 1;
        for (node.children) |*c| if (try ancestors(a, c, want, counter, chain)) return true;
        _ = chain.pop();
        return false;
    }

    /// Whether the layout this node ends up with is known to be free: an authored layout override, else an
    /// authored layout field, that is not a stack.
    fn layoutKnownFree(s: *const Source, node: Index) bool {
        const layout = s.getPath(node, &.{ "overrides", "layout" }) orelse s.getSet(node, "layout") orelse return false;
        return s.stackKind(layout) == null;
    }

    /// Overrides apply in order and a `layout` write replaces the whole stack, gap included. So a gap goes into
    /// an authored layout override, and a bare gap entry behind it would only go stale. A free layout has no gap.
    fn setGapOverride(s: *Source, ref: NodeRef, rendered: []const u8) Error!void {
        const n = try s.resolve(ref);
        if (s.layoutKnownFree(n)) return error.Unmappable;
        const kind = s.overrideStack(n) orelse return s.setAt(ref, &.{ "overrides", "gap" }, rendered, false);
        try s.setAt(ref, &.{ "overrides", "layout", kind, "gap" }, rendered, false);
        try s.removeAt(ref, &.{ "overrides", "gap" });
    }

    /// The caller passes the whole stack, so its gap wins; a bare gap override would only be replaced by the
    /// new layout and is dropped.
    fn setLayoutOverride(s: *Source, ref: NodeRef, layout: schema.Layout) Error!void {
        const rendered = try render(s.gpa, .{ .layout = layout });
        defer s.gpa.free(rendered);
        try s.setAt(ref, &.{ "overrides", "layout" }, rendered, false);
        try s.removeAt(ref, &.{ "overrides", "gap" });
    }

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
        if ((s.fields(record, &b) orelse return).len != 0) return;
        // A comment inside the empty record is not ours to drop.
        if (std.mem.indexOf(u8, s.buf[s.nodeStart(record)..s.nodeEnd(record)], "//") != null) return;
        try s.removeAt(ref, path);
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
            const line = try std.mem.concat(gpa, u8, &.{ s.indentAt(rbrace), s.indentUnit(), entry, ",", s.eol() });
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

    /// Removes a field and its comma. Only the field's own text and its trailing `//` comment go; comment lines
    /// around it, and anything on other lines, stay.
    fn removeFieldValue(s: *Source, record: Index, value: Index) Error!void {
        var b: [2]Index = undefined;
        const list = s.fields(record, &b).?;
        const at = std.mem.indexOfScalar(Index, list, value).?;
        const start = s.fieldStart(value);
        const value_end = s.nodeEnd(value);
        const comma_end = s.commaEnd(value);
        const end = comma_end orelse value_end;
        const line_end = s.lineEnd(end);
        const rest = std.mem.trim(u8, s.buf[end..line_end], " \t");
        const own_comment = std.mem.startsWith(u8, rest, "//");
        const own_end = if (own_comment) line_end else end;
        if (s.firstOnLine(start) and (rest.len == 0 or own_comment)) {
            // Alone on its lines: take them whole, with the trailing comment.
            var stop = line_end;
            if (s.buf.len > stop and s.buf[stop] == '\r') stop += 1;
            if (s.buf.len > stop and s.buf[stop] == '\n') stop += 1;
            return s.splice(s.lineStart(start), stop, "");
        }
        const blank_start = s.blankStart(start);
        if (at + 1 < list.len) {
            const next = s.fieldStart(list[at + 1]);
            if (std.mem.indexOfScalar(u8, s.buf[end..next], '\n') == null) return s.splice(start, next, "");
            return s.splice(blank_start, own_end, "");
        }
        if (at > 0) {
            if (comma_end != null) return s.splice(blank_start, own_end, "");
            // The last field has no comma of its own, so the previous field's comma goes with it. Whatever lies
            // between the two stays.
            const prev_comma = s.commaEnd(list[at - 1]).?;
            const between = s.buf[prev_comma..start];
            const keep = if (std.mem.trim(u8, between, " \t").len == 0) "" else std.mem.trimEnd(u8, between, " \t");
            return s.splice(prev_comma - 1, own_end, keep);
        }
        const lbrace = s.ast.tokenStart(s.ast.firstToken(record) + 1);
        const rbrace = s.ast.tokenStart(s.ast.lastToken(record));
        if (std.mem.indexOfScalar(u8, s.buf[lbrace..rbrace], '\n') == null) return s.splice(lbrace, rbrace + 1, "{}");
        return s.splice(blank_start, own_end, "");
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

    /// `pos` moved back over blanks on its own line.
    fn blankStart(s: *const Source, pos: usize) usize {
        var p = pos;
        while (p > 0 and (s.buf[p - 1] == ' ' or s.buf[p - 1] == '\t')) p -= 1;
        return p;
    }

    fn indentAt(s: *const Source, pos: usize) []const u8 {
        const start = s.lineStart(pos);
        var end = start;
        while (end < s.buf.len and (s.buf[end] == ' ' or s.buf[end] == '\t')) end += 1;
        return s.buf[start..end];
    }

    /// One level of the file's indentation, from its first indented line.
    fn indentUnit(s: *const Source) []const u8 {
        var pos: usize = 0;
        while (pos < s.buf.len) {
            const indent = s.indentAt(pos);
            if (indent.len != 0) return if (indent[0] == '\t') "\t" else "        "[0..@min(indent.len, 8)];
            pos = (std.mem.indexOfScalarPos(u8, s.buf, pos, '\n') orelse break) + 1;
        }
        return "    ";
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

    /// Replaces `start..end` and keeps the result only if it parses as a document. The state before the first
    /// splice of a call is held for `rollback`.
    fn splice(s: *Source, start: usize, end: usize, replacement: []const u8) Error!void {
        const gpa = s.gpa;
        const out = try gpa.allocSentinel(u8, s.buf.len - (end - start) + replacement.len, 0);
        errdefer gpa.free(out);
        @memcpy(out[0..start], s.buf[0..start]);
        @memcpy(out[start..][0..replacement.len], replacement);
        @memcpy(out[start + replacement.len ..], s.buf[end..]);
        const ast = try parseChecked(gpa, out, s);
        if (s.held == null) {
            s.held = .{ .buf = s.buf, .ast = s.ast };
        } else {
            s.ast.deinit(gpa);
            gpa.free(s.buf);
        }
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
                const message = if (diag.messages.items.len > 0) try gpa.dupe(u8, diag.messages.items[0]) else null;
                if (s.message) |m| gpa.free(m);
                s.message = message;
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
