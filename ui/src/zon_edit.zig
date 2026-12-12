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
    /// A spec generated the node or an ancestor (`.generated = true`): the file is not edited by hand.
    Generated,
    /// The root cannot be deleted or moved.
    RootNode,
    /// A node cannot move into its own subtree.
    OwnSubtree,
    /// A sibling already has the name.
    DuplicateName,
    /// A node name is not empty, and has no `/` or `.`.
    InvalidName,
    /// A state patch or an exposure of the document addresses the node (or a node below it) by path: the edit would
    /// leave it pointing at nothing.
    Referenced,
    /// A mounted child is placed by its mount path under its parent: it cannot change parent.
    Mounted,
    /// The index is past the end of the children.
    BadIndex,
    /// The document has no such category.
    CategoryNotFound,
    /// The category has no such state.
    StateNotFound,
};

/// What a new node is: a plain node with at most one renderable, or an instance of a component.
pub const NodeKind = enum { container, sprite, nine, text };

pub const NewNode = union(enum) {
    plain: struct { name: []const u8, kind: NodeKind = .container, style: []const u8 = "ui" },
    instance: struct { name: []const u8, component: []const u8 },
};

/// A node's position in pre-order (the root is 0). Property edits keep it valid; structure edits do not.
pub const NodeRef = struct { ordinal: u32 };

/// What every splice is checked against: a `.ui.zon` document, or any text that parses as ZON. A tool for another
/// `.zon` format (the scene editor's `*.scene.zon`) uses `.zon` and checks the rest itself.
pub const Check = enum { ui, zon };

pub const Source = struct {
    gpa: Allocator,
    buf: [:0]u8,
    ast: Ast,
    /// Why the last rolled-back edit did not parse. Owned.
    message: ?[]u8 = null,
    /// The state at the start of the running call, kept to roll back to.
    held: ?struct { buf: [:0]u8, ast: Ast } = null,
    /// What each splice must parse as (`initChecked`).
    check: Check = .ui,

    /// A `.ui.zon` document.
    pub fn init(gpa: Allocator, source: []const u8) Error!Source {
        return initChecked(gpa, source, .ui);
    }

    /// Any document with a `.root` node whose children sit in `.children` lists, such as a `*.scene.zon` file: the
    /// field and tree edits work the same, and each splice only has to parse as ZON.
    pub fn initChecked(gpa: Allocator, source: []const u8, check: Check) Error!Source {
        const buf = try gpa.dupeSentinel(u8, source, 0);
        errdefer gpa.free(buf);
        return .{ .gpa = gpa, .buf = buf, .ast = try parseChecked(gpa, buf, null, check), .check = check };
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

    /// The text a string property is authored as (a palette name stays a name; the baked model only has its colour), read from
    /// the node's override or own field. Null when the source does not hold a string literal for it. Caller frees.
    pub fn authoredString(s: *const Source, ref: NodeRef, prop: schema.Property) Error!?[]u8 {
        const n = try s.resolve(ref);
        const at = switch (try s.target(ref, n, prop)) {
            .override => s.getPath(n, &.{ "overrides", @tagName(prop) }),
            .field => |m| s.getPath(n, m.slice()),
        } orelse return null;
        return s.stringOf(at);
    }

    /// The document's `.asset_root` (null when not written: the default is `.`). Caller frees.
    pub fn assetRoot(s: *const Source) Allocator.Error!?[]u8 {
        const decl = s.ast.rootDecls();
        if (decl.len == 0) return null;
        return s.stringOf(s.get(decl[0], "asset_root") orelse return null);
    }

    fn stringOf(s: *const Source, node: Index) Allocator.Error!?[]u8 {
        if (s.ast.nodeTag(node) != .string_literal) return null;
        return std.zig.string_literal.parseAlloc(s.gpa, s.ast.tokenSlice(s.ast.firstToken(node))) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidLiteral => null,
        };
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
        try s.requireEditable(ref);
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
        try s.requireEditable(ref);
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
        try s.requireFieldEdit(ref, path);
        try s.setAt(ref, path, value, false);
    }

    /// Removes the field at `path` below a node, and its comma. A missing field is not an error.
    pub fn removeField(s: *Source, ref: NodeRef, path: []const []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireFieldEdit(ref, path);
        try s.removeAt(ref, path);
    }


    // ---- tree edits ----

    /// Whether `.generated = true` is on the node or an ancestor.
    pub fn isGenerated(s: *const Source, ref: NodeRef) bool {
        var counter: u32 = 0;
        return s.generatedWalk(s.rootNode() orelse return false, ref.ordinal, &counter, false) orelse false;
    }

    /// The number of children the node declares, or null if there is no such node.
    pub fn childCount(s: *const Source, ref: NodeRef) ?usize {
        const n = s.resolve(ref) catch return null;
        var b: [2]Index = undefined;
        return s.children(n, &b).len;
    }

    /// A name no child of `parent` has: `base` itself unless `force_suffix`, else `base` with its trailing digits
    /// replaced by the first number from 2 up that is free (`Item`, `Item2`, `Item3`). The caller frees it.
    pub fn uniqueChildName(s: *const Source, gpa: Allocator, parent: NodeRef, base: []const u8, force_suffix: bool) Error![]u8 {
        const p = try s.resolve(parent);
        const Taken = struct {
            src: *const Source,
            parent: Index,
            fn call(t: @This(), name: []const u8) bool {
                return t.src.hasChildNamed(t.parent, name);
            }
        };
        return uniqueName(gpa, base, force_suffix, Taken{ .src = s, .parent = p }, Taken.call);
    }

    /// The naming rule of `uniqueChildName` for any set of taken names: `taken(ctx, name)` says whether a name is in use.
    pub fn uniqueName(gpa: Allocator, base: []const u8, force_suffix: bool, ctx: anytype, comptime taken: fn (@TypeOf(ctx), []const u8) bool) Allocator.Error![]u8 {
        if (!force_suffix and !taken(ctx, base)) return gpa.dupe(u8, base);
        var stem = base;
        while (stem.len > 1 and std.ascii.isDigit(stem[stem.len - 1])) stem = stem[0 .. stem.len - 1];
        var n: u32 = 2;
        while (true) : (n += 1) {
            const candidate = try std.fmt.allocPrint(gpa, "{s}{d}", .{ stem, n });
            if (!taken(ctx, candidate)) return candidate;
            gpa.free(candidate);
        }
    }

    /// A node name from a component name: its last `/` segment with `.` replaced by `_` (`Kit/Item.Cell` gives `Item_Cell`).
    /// The caller frees it. An empty result falls back to `Instance`.
    pub fn nameFromComponent(gpa: Allocator, component: []const u8) Allocator.Error![]u8 {
        const last = if (std.mem.lastIndexOfScalar(u8, component, '/')) |i| component[i + 1 ..] else component;
        if (last.len == 0) return gpa.dupe(u8, "Instance");
        const out = try gpa.dupe(u8, last);
        std.mem.replaceScalar(u8, out, '.', '_');
        return out;
    }

    /// Inserts a new node as child number `index` of `parent` (`index` may equal the child count: last). Returns the
    /// new node.
    pub fn insertChild(s: *Source, parent: NodeRef, index: usize, new: NewNode) Error!NodeRef {
        defer s.commit();
        errdefer s.rollback();
        try s.requireEditable(parent);
        const name = switch (new) {
            inline else => |n| n.name,
        };
        if (!validName(name)) return error.InvalidName;
        const p = try s.resolve(parent);
        if (s.hasChildNamed(p, name)) return error.DuplicateName;
        if (index > s.childCountOf(p)) return error.BadIndex;
        const quoted = try quote(s.gpa, name);
        defer s.gpa.free(quoted);
        const node_text = switch (new) {
            .plain => |n| switch (n.kind) {
                .container => try std.fmt.allocPrint(s.gpa, ".{{ .name = {s} }}", .{quoted}),
                .sprite => try std.fmt.allocPrint(s.gpa, ".{{ .name = {s}, .size = .{{ .w = 64, .h = 64 }}, .sprite = .{{}} }}", .{quoted}),
                .nine => try std.fmt.allocPrint(s.gpa, ".{{ .name = {s}, .size = .{{ .w = 64, .h = 64 }}, .nine = .{{}} }}", .{quoted}),
                .text => blk: {
                    const style = try quote(s.gpa, n.style);
                    defer s.gpa.free(style);
                    break :blk try std.fmt.allocPrint(s.gpa, ".{{ .name = {s}, .size = .{{ .w = 160, .h = 24 }}, .text = .{{ .style = {s}, .str = \"Text\" }} }}", .{ quoted, style });
                },
            },
            .instance => |n| blk: {
                const component = try quote(s.gpa, n.component);
                defer s.gpa.free(component);
                break :blk try std.fmt.allocPrint(s.gpa, ".{{ .name = {s}, .instance = {s} }}", .{ quoted, component });
            },
        };
        defer s.gpa.free(node_text);
        try s.insertAt(parent.ordinal, index, node_text, "");
        return s.childRef(parent.ordinal, index);
    }

    /// Copies the node (its text, comments inside it included) to follow it, under a fresh unique name. Returns the copy.
    pub fn duplicateNode(s: *Source, ref: NodeRef) Error!NodeRef {
        defer s.commit();
        errdefer s.rollback();
        const loc = try s.locate(ref);
        try s.requireWhole(ref);
        const parent: NodeRef = .{ .ordinal = loc.parent_ordinal };
        const name_node = s.get(loc.node, "name") orelse return error.NodeNotFound;
        const start = s.nodeStart(loc.node);
        var current: std.ArrayList(u8) = .empty;
        defer current.deinit(s.gpa);
        try s.nameInto(&current, name_node);
        const fresh = try s.uniqueChildName(s.gpa, parent, current.items, true);
        defer s.gpa.free(fresh);
        const quoted = try quote(s.gpa, fresh);
        defer s.gpa.free(quoted);
        const raw = try std.mem.concat(s.gpa, u8, &.{ s.buf[start..s.nodeStart(name_node)], quoted, s.buf[s.nodeEnd(name_node)..s.nodeEnd(loc.node)] });
        defer s.gpa.free(raw);
        const entry = try s.dedent(raw, s.indentAt(start));
        defer s.gpa.free(entry);
        try s.insertAt(loc.parent_ordinal, loc.index + 1, entry, "");
        return s.childRef(loc.parent_ordinal, loc.index + 1);
    }

    /// Removes the node and its subtree, with the comment lines directly above it.
    pub fn removeNode(s: *Source, ref: NodeRef) Error!void {
        defer s.commit();
        errdefer s.rollback();
        const loc = try s.locate(ref);
        try s.requireWhole(ref);
        if (try s.pathReferenced(ref)) return error.Referenced;
        try s.removeChild(loc);
        try s.pruneEmpty(.{ .ordinal = loc.parent_ordinal }, &.{"children"});
    }

    /// Moves the node and its subtree to be child number `index` of `new_parent`, counted after the node is taken out
    /// of its old list (so `index` is its final position). Returns the node at its new place. Moving within a parent
    /// reorders; it never changes a path, so state patches stay valid.
    pub fn moveNode(s: *Source, ref: NodeRef, new_parent: NodeRef, index: usize) Error!NodeRef {
        defer s.commit();
        errdefer s.rollback();
        const loc = try s.locate(ref);
        const size = s.subtreeSize(loc.node);
        _ = try s.resolve(new_parent);
        if (new_parent.ordinal >= ref.ordinal and new_parent.ordinal < ref.ordinal + size) return error.OwnSubtree;
        const same = new_parent.ordinal == loc.parent_ordinal;
        // Reordering within a parent moves the text of the node, generated content below it included, and changes no path.
        if (same) try s.requireEditable(ref) else try s.requireWhole(ref);
        try s.requireEditable(new_parent);
        const dest = try s.resolve(new_parent);
        var kept: usize = s.childCountOf(dest);
        if (same) kept -= 1;
        if (index > kept) return error.BadIndex;
        if (same and index == loc.index) return ref;
        if (!same) {
            if (s.getSet(loc.node, "mount")) |m| if (!s.literalIs(m, "")) return error.Mounted;
            var current: std.ArrayList(u8) = .empty;
            defer current.deinit(s.gpa);
            try s.nameInto(&current, s.get(loc.node, "name") orelse return error.NodeNotFound);
            if (s.hasChildNamed(dest, current.items)) return error.DuplicateName;
            if (try s.pathReferenced(ref)) return error.Referenced;
        }
        const taken = try s.takeEntry(loc);
        defer s.gpa.free(taken.text);
        defer s.gpa.free(taken.trailing);
        try s.removeChild(loc);
        // An empty `.children = .{}` left behind goes, unless it holds a comment. The old parent precedes the node, so
        // neither this nor the removal changes the ordinal of the new parent below it except by the subtree size.
        if (!same) try s.pruneEmpty(.{ .ordinal = loc.parent_ordinal }, &.{"children"});
        // Nodes after the removed subtree moved up by its size; the parent, being outside it, only if it came after.
        const dest_ordinal = if (new_parent.ordinal >= ref.ordinal + size) new_parent.ordinal - size else new_parent.ordinal;
        try s.insertAt(dest_ordinal, index, taken.text, taken.trailing);
        return s.childRef(dest_ordinal, index);
    }

    /// Renames the node. The root can be renamed; a name that a state patch or exposure addresses cannot.
    pub fn renameNode(s: *Source, ref: NodeRef, name: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        // Paths start below the root, so renaming the root re-paths nothing.
        if (ref.ordinal == 0) try s.requireEditable(ref) else try s.requireWhole(ref);
        if (!validName(name)) return error.InvalidName;
        const n = try s.resolve(ref);
        const name_node = s.get(n, "name") orelse return error.NodeNotFound;
        if (s.literalIs(name_node, name)) return;
        if (ref.ordinal != 0) {
            const loc = try s.locate(ref);
            if (s.hasChildNamed(try s.resolve(.{ .ordinal = loc.parent_ordinal }), name)) return error.DuplicateName;
            if (try s.pathReferenced(ref)) return error.Referenced;
        }
        const quoted = try quote(s.gpa, name);
        defer s.gpa.free(quoted);
        try s.splice(s.nodeStart(name_node), s.nodeEnd(name_node), quoted);
    }

    fn requireEditable(s: *const Source, ref: NodeRef) Error!void {
        _ = try s.resolve(ref);
        if (s.isGenerated(ref)) return error.Generated;
    }

    /// A field edit: the `generated` marker is the generator's, and `children` of a node holds whatever is below it.
    fn requireFieldEdit(s: *const Source, ref: NodeRef, path: []const []const u8) Error!void {
        if (path.len != 0 and std.mem.eql(u8, path[0], "generated")) {
            _ = try s.resolve(ref);
            return error.Generated;
        }
        if (path.len != 0 and std.mem.eql(u8, path[0], "children")) return s.requireWhole(ref);
        return s.requireEditable(ref);
    }

    /// `requireEditable`, and no generated node anywhere below: removing, copying, renaming or re-parenting such a node
    /// would delete, copy or re-path generated content through its ancestor.
    fn requireWhole(s: *const Source, ref: NodeRef) Error!void {
        try s.requireEditable(ref);
        if (s.containsGenerated(try s.resolve(ref))) return error.Generated;
    }

    fn containsGenerated(s: *const Source, node: Index) bool {
        if (s.isTrue(node, "generated")) return true;
        var b: [2]Index = undefined;
        for (s.children(node, &b)) |c| if (s.containsGenerated(c)) return true;
        return false;
    }

    fn isTrue(s: *const Source, node: Index, name: []const u8) bool {
        const v = s.getSet(node, name) orelse return false;
        return s.ast.nodeTag(v) == .identifier and std.mem.eql(u8, s.ast.tokenSlice(s.ast.nodeMainToken(v)), "true");
    }

    fn generatedWalk(s: *const Source, node: Index, want: u32, counter: *u32, inherited: bool) ?bool {
        const g = inherited or s.isTrue(node, "generated");
        if (counter.* == want) return g;
        counter.* += 1;
        var b: [2]Index = undefined;
        for (s.children(node, &b)) |c| if (s.generatedWalk(c, want, counter, g)) |r| return r;
        return null;
    }

    const Loc = struct { node: Index, parent: Index, parent_ordinal: u32, index: usize };

    /// The node, its parent and its place among the parent's children. The root has none.
    fn locate(s: *const Source, ref: NodeRef) Error!Loc {
        const root = s.rootNode() orelse return error.NodeNotFound;
        if (ref.ordinal == 0) return error.RootNode;
        var next: u32 = 1;
        return s.locateWalk(root, 0, ref.ordinal, &next) orelse error.NodeNotFound;
    }

    fn locateWalk(s: *const Source, parent: Index, parent_ordinal: u32, want: u32, next: *u32) ?Loc {
        var b: [2]Index = undefined;
        for (s.children(parent, &b), 0..) |c, i| {
            const ordinal = next.*;
            next.* += 1;
            if (ordinal == want) return .{ .node = c, .parent = parent, .parent_ordinal = parent_ordinal, .index = i };
            if (s.locateWalk(c, ordinal, want, next)) |found| return found;
        }
        return null;
    }

    fn childCountOf(s: *const Source, node: Index) usize {
        var b: [2]Index = undefined;
        return s.children(node, &b).len;
    }

    fn hasChildNamed(s: *const Source, parent: Index, name: []const u8) bool {
        var b: [2]Index = undefined;
        for (s.children(parent, &b)) |c| if (s.nameIs(c, name)) return true;
        return false;
    }

    /// The ordinal of child `index` of the node at `parent_ordinal`.
    fn childRef(s: *const Source, parent_ordinal: u32, index: usize) Error!NodeRef {
        const p = try s.resolve(.{ .ordinal = parent_ordinal });
        var b: [2]Index = undefined;
        const kids = s.children(p, &b);
        var ordinal = parent_ordinal + 1;
        for (kids[0..index]) |c| ordinal += s.subtreeSize(c);
        return .{ .ordinal = ordinal };
    }

    /// The decoded value of a node's name literal appended to `out`.
    fn nameInto(s: *const Source, out: *std.ArrayList(u8), name_node: Index) Error!void {
        const raw = s.ast.tokenSlice(s.ast.firstToken(name_node));
        if (s.ast.nodeTag(name_node) != .string_literal) return error.ParseZon;
        if (std.mem.indexOfScalar(u8, raw, '\\') == null) return out.appendSlice(s.gpa, raw[1 .. raw.len - 1]);
        var w: std.Io.Writer.Allocating = .init(s.gpa);
        defer w.deinit();
        const result = std.zig.string_literal.parseWrite(&w.writer, raw) catch return error.OutOfMemory;
        if (result != .success) return error.ParseZon;
        try out.appendSlice(s.gpa, w.written());
    }

    fn validName(name: []const u8) bool {
        return name.len <= 200 and schema.nodeName(name);
    }

    fn quote(gpa: Allocator, literal: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(gpa, "\"{f}\"", .{std.zig.fmtString(literal)});
    }

    /// Whether a state patch or an exposure of the document addresses the node or a node below it.
    fn pathReferenced(s: *const Source, ref: NodeRef) Error!bool {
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
        for (doc.states) |category| for (category.states) |state| for (state.set) |patch| {
            if (addresses(patch.node, by_name) or addresses(patch.node, by_key)) return true;
        };
        for (doc.exposes) |exposure| if (addresses(exposure.node, by_name) or addresses(exposure.node, by_key)) return true;
        return false;
    }

    /// Whether `path` is `node` or below it.
    fn addresses(path: []const u8, node: []const u8) bool {
        if (std.mem.eql(u8, path, node)) return true;
        return path.len > node.len and path[node.len] == '/' and std.mem.startsWith(u8, path, node);
    }

    const Cut = struct { text: []u8, trailing: []u8 };

    /// The node's own text, the indentation of its first line removed from each line, ready for `insertAt`; and its
    /// trailing `//` comment. A node alone on its lines (the rule of `removeEntry`) also takes the comment lines directly
    /// above it and carries its trailing comment; one that shares a line with other entries takes neither.
    fn takeEntry(s: *Source, loc: Loc) Error!Cut {
        const start = s.nodeStart(loc.node);
        const end = s.commaEnd(loc.node) orelse s.nodeEnd(loc.node);
        const rest = std.mem.trim(u8, s.buf[end..s.lineEnd(end)], " \t");
        const own_comment = std.mem.startsWith(u8, rest, "//");
        const alone = s.firstOnLine(start) and (rest.len == 0 or own_comment);
        const from = if (alone) s.commentBlockStart(s.lineStart(start)) else start;
        const body = try s.dedent(s.buf[from..s.nodeEnd(loc.node)], s.indentAt(start));
        errdefer s.gpa.free(body);
        const trailing = try s.gpa.dupe(u8, if (own_comment) rest else "");
        return .{ .text = body, .trailing = trailing };
    }

    /// `text` with `indent` removed from the start of each line, and the blanks before its first token.
    fn dedent(s: *const Source, block: []const u8, indent: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(s.gpa);
        var lines = std.mem.splitScalar(u8, block, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try out.append(s.gpa, '\n');
            var l = line;
            if (first) l = std.mem.trimStart(u8, l, " \t") else if (std.mem.startsWith(u8, l, indent)) l = l[indent.len..];
            try out.appendSlice(s.gpa, l);
            first = false;
        }
        // A file with CRLF line ends keeps them: the line scan left the `\r` in place.
        return out.toOwnedSlice(s.gpa);
    }

    /// `entry` with `indent` added in front of every line but the first.
    fn indented(s: *const Source, entry: []const u8, indent: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(s.gpa);
        var lines = std.mem.splitScalar(u8, entry, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) {
                try out.append(s.gpa, '\n');
                if (line.len != 0 and line[0] != '\r') try out.appendSlice(s.gpa, indent);
            }
            try out.appendSlice(s.gpa, line);
            first = false;
        }
        return out.toOwnedSlice(s.gpa);
    }

    /// The text for a new line of the file: the file's line end between the lines of `entry`.
    fn withEol(s: *const Source, entry: []const u8) Allocator.Error![]u8 {
        // The entry may already hold the file's own CRLFs (cut from it): normalise to LF first.
        const lf = try std.mem.replaceOwned(u8, s.gpa, entry, "\r\n", "\n");
        defer s.gpa.free(lf);
        const e = s.eol();
        if (e.len == 1) return s.gpa.dupe(u8, lf);
        return std.mem.replaceOwned(u8, s.gpa, lf, "\n", e);
    }

    /// Puts `entry` (node text, lines after the first indented relative to column 0, any comment lines first) in the
    /// children of the node at `parent_ordinal` as child number `index`. `trailing_comment` ("" or a `//` comment) goes
    /// after the entry's comma on its line; a comment forces the entry onto lines of its own.
    fn insertAt(s: *Source, parent_ordinal: u32, index: usize, entry_raw: []const u8, trailing_comment: []const u8) Error!void {
        const gpa = s.gpa;
        const parent = try s.resolve(.{ .ordinal = parent_ordinal });
        const tc = if (trailing_comment.len == 0) try gpa.dupe(u8, "") else try std.mem.concat(gpa, u8, &.{ " ", trailing_comment });
        defer gpa.free(tc);
        const entry_eol = try s.withEol(entry_raw);
        defer gpa.free(entry_eol);
        const entry = entry_eol;
        const multiline_entry = std.mem.indexOfScalar(u8, entry, '\n') != null or tc.len != 0;
        const eol_text = s.eol();
        const kids = s.get(parent, "children") orelse {
            const inline_parent = std.mem.indexOfScalar(u8, s.buf[s.nodeStart(parent)..s.nodeEnd(parent)], '\n') == null;
            if (inline_parent and !multiline_entry) {
                const value = try std.fmt.allocPrint(gpa, ".{{ {s} }}", .{entry});
                defer gpa.free(value);
                return s.insertField(parent, "children", value, false);
            }
            var b: [2]Index = undefined;
            const list = s.fields(parent, &b) orelse return error.NotARecord;
            const field_indent: []const u8 = if (list.len != 0 and s.firstOnLine(s.fieldStart(list[0]))) s.indentAt(s.fieldStart(list[0])) else s.indentAt(s.nodeStart(parent));
            const field_indent_owned = try gpa.dupe(u8, field_indent);
            defer gpa.free(field_indent_owned);
            const inner = try std.mem.concat(gpa, u8, &.{ field_indent_owned, s.indentUnit() });
            defer gpa.free(inner);
            const body = try s.indented(entry, inner);
            defer gpa.free(body);
            const value = try std.mem.concat(gpa, u8, &.{ ".{", eol_text, inner, body, ",", tc, eol_text, field_indent_owned, "}" });
            defer gpa.free(value);
            return s.insertField(parent, "children", value, false);
        };
        var b: [2]Index = undefined;
        const items = s.elements(kids, &b) orelse return error.NotARecord;
        if (index > items.len) return error.BadIndex;
        const lbrace = s.ast.tokenStart(s.ast.firstToken(kids) + 1);
        const rbrace = s.ast.tokenStart(s.ast.lastToken(kids));
        const list_multiline = std.mem.indexOfScalar(u8, s.buf[lbrace..rbrace], '\n') != null;

        if (items.len == 0) {
            const base = try gpa.dupe(u8, s.indentAt(s.nodeStart(kids)));
            defer gpa.free(base);
            if (!list_multiline and !multiline_entry) {
                const value = try std.fmt.allocPrint(gpa, "{{ {s} }}", .{entry});
                defer gpa.free(value);
                return s.splice(lbrace, rbrace + 1, value);
            }
            const inner = try std.mem.concat(gpa, u8, &.{ base, s.indentUnit() });
            defer gpa.free(inner);
            const body = try s.indented(entry, inner);
            defer gpa.free(body);
            if (list_multiline) {
                // Before the closing brace's line, in the indentation one level in from it.
                const ls = s.lineStart(rbrace);
                const closing = try gpa.dupe(u8, s.indentAt(rbrace));
                defer gpa.free(closing);
                const inner2 = try std.mem.concat(gpa, u8, &.{ closing, s.indentUnit() });
                defer gpa.free(inner2);
                const body2 = try s.indented(entry, inner2);
                defer gpa.free(body2);
                const line = try std.mem.concat(gpa, u8, &.{ inner2, body2, ",", tc, eol_text });
                defer gpa.free(line);
                return s.splice(ls, ls, line);
            }
            const value = try std.mem.concat(gpa, u8, &.{ "{", eol_text, inner, body, ",", tc, eol_text, base, "}" });
            defer gpa.free(value);
            return s.splice(lbrace, rbrace + 1, value);
        }

        if (index < items.len) {
            const at = s.nodeStart(items[index]);
            const indent = try gpa.dupe(u8, s.indentAt(at));
            defer gpa.free(indent);
            const body = try s.indented(entry, indent);
            defer gpa.free(body);
            if (s.firstOnLine(at)) {
                const block = s.commentBlockStart(s.lineStart(at));
                const line = try std.mem.concat(gpa, u8, &.{ indent, body, ",", tc, eol_text });
                defer gpa.free(line);
                return s.splice(block, block, line);
            }
            const inline_entry = if (tc.len == 0) try std.mem.concat(gpa, u8, &.{ body, ", " }) else try std.mem.concat(gpa, u8, &.{ body, ",", tc, eol_text, indent });
            defer gpa.free(inline_entry);
            return s.splice(at, at, inline_entry);
        }

        const last = items[items.len - 1];
        const last_start = s.nodeStart(last);
        const indent = try gpa.dupe(u8, s.indentAt(last_start));
        defer gpa.free(indent);
        const body = try s.indented(entry, indent);
        defer gpa.free(body);
        const value_end = s.nodeEnd(last);
        const comma_end = s.commaEnd(last);
        const after = comma_end orelse value_end;
        if (std.mem.indexOfScalar(u8, s.buf[after..rbrace], '\n') != null) {
            const eol_at = s.lineEnd(after);
            if (comma_end != null) {
                const line = try std.mem.concat(gpa, u8, &.{ eol_text, indent, body, ",", tc });
                defer gpa.free(line);
                return s.splice(eol_at, eol_at, line);
            }
            const line = try std.mem.concat(gpa, u8, &.{ ",", s.buf[value_end..eol_at], eol_text, indent, body, tc });
            defer gpa.free(line);
            return s.splice(value_end, eol_at, line);
        }
        // The closing brace is on this line: a comment needs the brace moved to its own line.
        const eol_tail: []const u8 = if (tc.len != 0) eol_text else "";
        if (comma_end != null) {
            const tail = try std.mem.concat(gpa, u8, &.{ " ", body, ",", tc, eol_tail });
            defer gpa.free(tail);
            return s.splice(after, after, tail);
        }
        const tail = try std.mem.concat(gpa, u8, &.{ ", ", body, tc, eol_tail });
        defer gpa.free(tail);
        return s.splice(value_end, value_end, tail);
    }

    /// Removes the child at `loc` from its parent's list, with the comment lines directly above it.
    fn removeChild(s: *Source, loc: Loc) Error!void {
        const kids = s.get(loc.parent, "children").?;
        var b: [2]Index = undefined;
        const items = s.elements(kids, &b).?;
        try s.removeEntry(kids, items, loc.index, s.nodeStart(loc.node), true);
    }

    // ---- state and transition edits ----
    //
    // The operations below edit the document's own `.states` and `.transitions` (category maps; `none_group` names the
    // uncategorized group, as the key `.none` does). Names are the keys as written. A document whose root is generated
    // refuses all of them; a patch whose target node is generated, and any rename, delete or copy of a category or state
    // that holds one, is refused too. A rename or delete of a category or state that a `.state` selection of this document
    // (a node's `.state`, an `.overrides` entry or a state patch of the property `.state`) or an exposure names is
    // refused with `error.Referenced`; the `.transitions` entries of a renamed or deleted state follow it. References from
    // other documents are the baker's to reject.

    /// The key of the uncategorized group in `.states` and `.transitions`.
    pub const none_group = "none";

    fn docNode(s: *const Source) Index {
        return s.ast.rootDecls()[0];
    }

    fn requireDoc(s: *const Source) Error!void {
        _ = s.rootNode() orelse return error.NodeNotFound;
        if (s.isGenerated(.{ .ordinal = 0 })) return error.Generated;
    }

    fn validKey(name: []const u8) bool {
        return name.len <= 200 and schema.validString(name, false);
    }

    fn categoryNode(s: *const Source, category: []const u8) Error!Index {
        return s.getPath(s.docNode(), &.{ "states", category }) orelse error.CategoryNotFound;
    }

    fn stateTuple(s: *const Source, category: []const u8, state: []const u8) Error!Index {
        const c = try s.categoryNode(category);
        return s.get(c, state) orelse error.StateNotFound;
    }

    /// The node a patch path addresses in this file (the root for ""), if the file declares it. Each step follows the baker's
    /// `childAt`: the prefixes of the rest, shortest first, that are some child's baked key (`mount/name` for a mounted child,
    /// else its name); the child with the lowest index wins, and the walk continues below it without backtracking. A mounted
    /// child is reached only through its mount path, never by its plain name.
    fn patchTarget(s: *const Source, path: []const u8) Error!?NodeRef {
        const root = s.rootNode() orelse return null;
        var ordinal: u32 = 0;
        return if (s.descendKeys(root, path, &ordinal)) |o| .{ .ordinal = o } else null;
    }

    /// `ordinal` is the ordinal of `node`; `rest` is the path below it.
    fn descendKeys(s: *const Source, node: Index, rest: []const u8, ordinal: *u32) ?u32 {
        if (rest.len == 0) return ordinal.*;
        ordinal.* += 1;
        var b: [2]Index = undefined;
        const kids = s.children(node, &b);
        var best: ?struct { kid: usize, end: usize } = null;
        var end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        while (true) {
            const prefix = rest[0..end];
            for (kids, 0..) |c, i| if (s.keyMatches(c, prefix)) {
                if (best == null or i < best.?.kid) best = .{ .kid = i, .end = end };
                break;
            };
            if (end == rest.len) break;
            end = std.mem.indexOfScalarPos(u8, rest, end + 1, '/') orelse rest.len;
        }
        const hit = best orelse return null;
        return s.descendKid(kids, hit.kid, if (hit.end == rest.len) "" else rest[hit.end + 1 ..], ordinal);
    }

    fn descendKid(s: *const Source, kids: []const Index, h: usize, rest: []const u8, ordinal: *u32) ?u32 {
        for (kids[0..h]) |c| ordinal.* += s.subtreeSize(c);
        return s.descendKeys(kids[h], rest, ordinal);
    }

    /// Whether a patch of the state addresses a node a spec generated.
    fn stateGenerated(s: *const Source, tuple: Index) Error!bool {
        var b: [2]Index = undefined;
        for (s.elements(tuple, &b) orelse return false) |item| {
            var ib: [2]Index = undefined;
            const parts = s.elements(item, &ib) orelse continue;
            if (parts.len != 3) continue;
            var path: std.ArrayList(u8) = .empty;
            defer path.deinit(s.gpa);
            try s.nameInto(&path, parts[0]);
            if (try s.patchTarget(path.items)) |t| if (s.isGenerated(t)) return true;
        }
        return false;
    }

    fn categoryGenerated(s: *const Source, category: Index) Error!bool {
        var b: [2]Index = undefined;
        for (s.fields(category, &b) orelse return false) |tuple| if (try s.stateGenerated(tuple)) return true;
        return false;
    }

    const PatchHit = struct { index: usize, value: Index };

    fn findPatch(s: *const Source, tuple: Index, path: []const u8, prop: schema.Property) ?PatchHit {
        var b: [2]Index = undefined;
        for (s.elements(tuple, &b) orelse return null, 0..) |item, index| {
            var ib: [2]Index = undefined;
            const parts = s.elements(item, &ib) orelse continue;
            if (parts.len != 3 or !s.literalIs(parts[0], path)) continue;
            if (s.ast.nodeTag(parts[1]) != .enum_literal) continue;
            const raw = s.ast.tokenSlice(s.ast.nodeMainToken(parts[1]));
            const same = if (raw.len != 0 and raw[0] == '@') Source.quotedIs(raw[1..], @tagName(prop)) else std.mem.eql(u8, raw, @tagName(prop));
            if (!same) continue;
            return .{ .index = index, .value = parts[2] };
        }
        return null;
    }

    fn hitsSelection(selections: []const schema.Selection, key: []const u8, state: ?[]const u8) bool {
        for (selections) |sel| {
            if (!std.mem.eql(u8, sel.category, key)) continue;
            if (state == null or std.mem.eql(u8, sel.name, state.?)) return true;
        }
        return false;
    }

    /// `root`: the document's own root. A non-root instance's `.state` and `.state` overrides name the component's categories,
    /// not this document's; the root's own selection is this document's even when the root is an instance.
    fn nodeSelects(n: *const schema.Node, key: []const u8, state: ?[]const u8, root: bool) bool {
        if (n.instance == null or root) {
            if (hitsSelection(n.state, key, state)) return true;
            for (n.overrides) |p| if (p.prop == .state and hitsSelection(p.value.state, key, state)) return true;
        }
        for (n.children) |*c| if (nodeSelects(c, key, state, false)) return true;
        return false;
    }

    /// Whether this document selects the state (or any state of the category when `state` is null), or, for a category,
    /// exposes its selector.
    fn selected(s: *const Source, category: []const u8, state: ?[]const u8) Error!bool {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
        const doc = zon.parse(s.gpa, "edit.ui.zon", s.buf, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => return error.ParseZon,
        };
        const key = if (std.mem.eql(u8, category, none_group)) "" else category;
        if (state == null) for (doc.exposes) |e| if (e.prop == .state and std.mem.eql(u8, e.category, key)) return true;
        for (doc.states) |c| for (c.states) |st| for (st.set) |p| {
            if (p.prop == .state and hitsSelection(p.value.state, key, state)) return true;
        };
        return nodeSelects(&doc.root, key, state, true);
    }

    /// The key token of a field, given its value, replaced by `name`.
    fn renameKey(s: *Source, value: Index, name: []const u8) Error!void {
        const token = s.ast.firstToken(value) - 2;
        const text_ = try std.fmt.allocPrint(s.gpa, "{f}", .{std.zig.fmtIdPU(name)});
        defer s.gpa.free(text_);
        try s.splice(s.ast.tokenStart(token), s.tokenEnd(token), text_);
    }

    /// Creates the empty records on `path` (names below the document) that are missing.
    fn ensurePath(s: *Source, path: []const []const u8) Error!void {
        for (path, 0..) |name, i| {
            if (s.getPath(s.docNode(), path[0 .. i + 1]) != null) continue;
            const parent = s.getPath(s.docNode(), path[0..i]).?;
            try s.insertField(parent, name, ".{}", false);
        }
    }

    /// Removes the record at the end of `path`, and then each parent, while it is empty and holds no comment.
    fn pruneRecords(s: *Source, path: []const []const u8) Error!void {
        var len = path.len;
        while (len > 0) : (len -= 1) {
            const rec = s.getPath(s.docNode(), path[0..len]) orelse continue;
            var b: [2]Index = undefined;
            const list = s.fields(rec, &b) orelse return;
            if (list.len != 0) return;
            if (std.mem.indexOf(u8, s.buf[s.nodeStart(rec)..s.nodeEnd(rec)], "//") != null) return;
            const parent = s.getPath(s.docNode(), path[0 .. len - 1]).?;
            const leaf = (try s.findField(parent, path[len - 1])) orelse return;
            try s.removeFieldValue(parent, leaf);
        }
    }

    /// Removes the field at the end of `path` if there is one.
    fn removeAtDoc(s: *Source, path: []const []const u8) Error!void {
        const parent = s.getPath(s.docNode(), path[0 .. path.len - 1]) orelse return;
        const leaf = (try s.findField(parent, path[path.len - 1])) orelse return;
        try s.removeFieldValue(parent, leaf);
    }

    /// Appends a single-line item to a tuple.
    fn appendElement(s: *Source, list: Index, entry: []const u8) Error!void {
        const gpa = s.gpa;
        var b: [2]Index = undefined;
        const items = s.elements(list, &b) orelse return error.NotARecord;
        const lbrace = s.ast.tokenStart(s.ast.firstToken(list) + 1);
        const rbrace = s.ast.tokenStart(s.ast.lastToken(list));
        const multiline = std.mem.indexOfScalar(u8, s.buf[lbrace..rbrace], '\n') != null;
        if (items.len == 0) {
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
        const last = items[items.len - 1];
        const value_end = s.nodeEnd(last);
        const comma_end = s.commaEnd(last);
        const after = comma_end orelse value_end;
        if (std.mem.indexOfScalar(u8, s.buf[after..rbrace], '\n') != null) {
            const eol_at = s.lineEnd(after);
            const indent = s.indentAt(s.nodeStart(last));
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

    /// Adds an empty category (`none_group` for the uncategorized one).
    pub fn addCategory(s: *Source, name: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        if (!validKey(name)) return error.InvalidName;
        if (s.getPath(s.docNode(), &.{ "states", name }) != null) return error.DuplicateName;
        try s.ensurePath(&.{"states"});
        try s.insertField(s.getPath(s.docNode(), &.{"states"}).?, name, ".{}", false);
    }

    /// Renames a category, with its `.transitions` entry. The uncategorized group has no name to change.
    pub fn renameCategory(s: *Source, old: []const u8, new: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        if (std.mem.eql(u8, old, none_group) or std.mem.eql(u8, new, none_group) or !validKey(new)) return error.InvalidName;
        const c = try s.categoryNode(old);
        if (std.mem.eql(u8, old, new)) return;
        if (s.getPath(s.docNode(), &.{ "states", new }) != null) return error.DuplicateName;
        if (try s.categoryGenerated(c)) return error.Generated;
        if (try s.selected(old, null)) return error.Referenced;
        try s.renameKey(c, new);
        if (s.getPath(s.docNode(), &.{ "transitions", old })) |t| try s.renameKey(t, new);
    }

    /// Deletes a category with its states and its `.transitions` entry.
    pub fn deleteCategory(s: *Source, name: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        const c = try s.categoryNode(name);
        if (try s.categoryGenerated(c)) return error.Generated;
        if (try s.selected(name, null)) return error.Referenced;
        try s.removeAtDoc(&.{ "transitions", name });
        try s.pruneRecords(&.{"transitions"});
        try s.removeAtDoc(&.{ "states", name });
        try s.pruneRecords(&.{"states"});
    }

    /// Adds an empty state to a category.
    pub fn addState(s: *Source, category: []const u8, name: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        const c = try s.categoryNode(category);
        if (!validKey(name)) return error.InvalidName;
        if (s.get(c, name) != null) return error.DuplicateName;
        try s.insertField(c, name, ".{}", false);
    }

    /// Renames a state, with its `.transitions` entry.
    pub fn renameState(s: *Source, category: []const u8, old: []const u8, new: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        const tuple = try s.stateTuple(category, old);
        if (!validKey(new)) return error.InvalidName;
        if (std.mem.eql(u8, old, new)) return;
        if (s.get(try s.categoryNode(category), new) != null) return error.DuplicateName;
        if (try s.stateGenerated(tuple)) return error.Generated;
        if (try s.selected(category, old)) return error.Referenced;
        try s.renameKey(tuple, new);
        if (s.getPath(s.docNode(), &.{ "transitions", category, "states", old })) |t| try s.renameKey(t, new);
    }

    /// Deletes a state with its `.transitions` entry.
    pub fn deleteState(s: *Source, category: []const u8, name: []const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        const tuple = try s.stateTuple(category, name);
        if (try s.stateGenerated(tuple)) return error.Generated;
        if (try s.selected(category, name)) return error.Referenced;
        try s.removeAtDoc(&.{ "transitions", category, "states", name });
        try s.pruneRecords(&.{ "transitions", category, "states" });
        try s.removeAtDoc(&.{ "states", category, name });
    }

    /// Copies a state (its patches and its transition) under a fresh name: `name` with a number from 2. The caller frees
    /// the new name.
    pub fn duplicateState(s: *Source, category: []const u8, name: []const u8) Error![]u8 {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        const tuple = try s.stateTuple(category, name);
        if (try s.stateGenerated(tuple)) return error.Generated;
        const Taken = struct {
            src: *const Source,
            cat: Index,
            fn call(t: @This(), n: []const u8) bool {
                return t.src.get(t.cat, n) != null;
            }
        };
        const fresh = try uniqueName(s.gpa, name, true, Taken{ .src = s, .cat = try s.categoryNode(category) }, Taken.call);
        errdefer s.gpa.free(fresh);
        const copy = try s.gpa.dupe(u8, s.buf[s.nodeStart(tuple)..s.nodeEnd(tuple)]);
        defer s.gpa.free(copy);
        try s.insertField(try s.categoryNode(category), fresh, copy, false);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        if (try s.transitionOf(arena.allocator(), category, name)) |t| try s.setStateTransitionInner(category, fresh, t);
        return fresh;
    }

    /// Sets, or when a patch of the same node and property exists replaces, a patch of a state. `node_path` is the
    /// node's path below the root (`""` for the root; a mounted child's segment is its key `mount/name`, as the baker keys
    /// it); the node must be declared in this file.
    pub fn setPatch(s: *Source, category: []const u8, state: []const u8, node_path: []const u8, prop: schema.Property, value: schema.Value) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        if (prop == .state) return error.Unmappable;
        if (!schema.validValue(prop, value)) return error.InvalidValue;
        if (!schema.nodePath(node_path)) return error.InvalidName;
        const tuple = try s.stateTuple(category, state);
        const addressed = (try s.patchTarget(node_path)) orelse return error.NodeNotFound;
        if (s.isGenerated(addressed)) return error.Generated;
        const rendered = try render(s.gpa, value);
        defer s.gpa.free(rendered);
        if (s.findPatch(tuple, node_path, prop)) |hit| {
            return s.splice(s.nodeStart(hit.value), s.nodeEnd(hit.value), rendered);
        }
        const quoted = try quote(s.gpa, node_path);
        defer s.gpa.free(quoted);
        const item = try std.fmt.allocPrint(s.gpa, ".{{ {s}, .{f}, {s} }}", .{ quoted, std.zig.fmtIdPU(@tagName(prop)), rendered });
        defer s.gpa.free(item);
        try s.appendElement(tuple, item);
    }

    /// Removes the patch of a node and property from a state; one that is not there is left alone.
    pub fn removePatch(s: *Source, category: []const u8, state: []const u8, node_path: []const u8, prop: schema.Property) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        const tuple = try s.stateTuple(category, state);
        if (try s.patchTarget(node_path)) |t| if (s.isGenerated(t)) return error.Generated;
        const hit = s.findPatch(tuple, node_path, prop) orelse return;
        var b: [2]Index = undefined;
        const items = s.elements(tuple, &b).?;
        try s.removeEntry(tuple, items, hit.index, s.nodeStart(items[hit.index]), true);
    }

    fn renderTransition(gpa: Allocator, t: schema.Transition) Allocator.Error![]u8 {
        var w: std.Io.Writer.Allocating = .init(gpa);
        errdefer w.deinit();
        if (t.clip.len != 0) {
            w.writer.print(".{{ .clip = \"{f}\" }}", .{std.zig.fmtString(t.clip)}) catch return error.OutOfMemory;
            return w.toOwnedSlice();
        }
        w.writer.print(".{{ .duration_ms = {d}", .{t.duration_ms}) catch return error.OutOfMemory;
        if (t.ease != .linear) w.writer.print(", .ease = .{f}", .{std.zig.fmtIdPU(@tagName(t.ease))}) catch return error.OutOfMemory;
        if (t.delay_ms != 0) w.writer.print(", .delay_ms = {d}", .{t.delay_ms}) catch return error.OutOfMemory;
        w.writer.writeAll(" }") catch return error.OutOfMemory;
        return w.toOwnedSlice();
    }

    /// The transition a state authors in `.transitions`, if any. Its clip name lives in `arena`.
    fn transitionOf(s: *const Source, arena: Allocator, category: []const u8, state: []const u8) Error!?schema.Transition {
        var diag: zon.Diagnostics = .{ .arena = arena };
        const doc = zon.parse(s.gpa, "edit.ui.zon", s.buf, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => return error.ParseZon,
        };
        const key = if (std.mem.eql(u8, category, none_group)) "" else category;
        for (doc.transitions) |c| if (std.mem.eql(u8, c.category, key)) {
            for (c.states) |st| if (std.mem.eql(u8, st.name, state)) return st.transition;
        };
        return null;
    }

    /// Sets the default transition of entering any state of a category, or clears it (null, or an instant one). A
    /// category with no default and no state transitions has no `.transitions` entry.
    pub fn setCategoryTransition(s: *Source, category: []const u8, t: ?schema.Transition) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        _ = try s.categoryNode(category);
        if (t) |v| if (!v.valid()) return error.InvalidValue;
        if (t == null or t.?.instant()) {
            try s.removeAtDoc(&.{ "transitions", category, "default" });
            return s.pruneRecords(&.{ "transitions", category });
        }
        try s.ensurePath(&.{ "transitions", category });
        const rendered = try renderTransition(s.gpa, t.?);
        defer s.gpa.free(rendered);
        if (s.getPath(s.docNode(), &.{ "transitions", category, "default" })) |old| {
            return s.splice(s.nodeStart(old), s.nodeEnd(old), rendered);
        }
        try s.insertField(s.getPath(s.docNode(), &.{ "transitions", category }).?, "default", rendered, false);
    }

    /// Sets the transition of entering one state, or clears it (null). An instant transition is kept: it overrides the
    /// category's default.
    pub fn setStateTransition(s: *Source, category: []const u8, state: []const u8, t: ?schema.Transition) Error!void {
        defer s.commit();
        errdefer s.rollback();
        try s.requireDoc();
        _ = try s.stateTuple(category, state);
        try s.setStateTransitionInner(category, state, t);
    }

    fn setStateTransitionInner(s: *Source, category: []const u8, state: []const u8, t: ?schema.Transition) Error!void {
        if (t) |v| if (!v.valid()) return error.InvalidValue;
        const v = t orelse {
            try s.removeAtDoc(&.{ "transitions", category, "states", state });
            return s.pruneRecords(&.{ "transitions", category, "states" });
        };
        try s.ensurePath(&.{ "transitions", category, "states" });
        const rendered = try renderTransition(s.gpa, v);
        defer s.gpa.free(rendered);
        if (s.getPath(s.docNode(), &.{ "transitions", category, "states", state })) |old| {
            return s.splice(s.nodeStart(old), s.nodeEnd(old), rendered);
        }
        try s.insertField(s.getPath(s.docNode(), &.{ "transitions", category, "states" }).?, state, rendered, false);
    }

    // ---- clips (the editor's timeline dock) ----
    //
    // A clip is named by its key in `.clips`, and its items by their place in the source: block `b` of track `t` of `.tracks`,
    // entry `u` of `.uses`, key `k` of `.keys`. A missing clip or mark is `error.NodeNotFound` and a place past the end is
    // `error.BadIndex`. The values are checked by the bake that follows an edit, as for every other edit.

    /// Something in a clip that starts at a time.
    pub const ClipItem = union(enum) {
        /// Block `block` of track `track`, counted in the source's `.tracks` list.
        block: struct { track: u32, block: u32 },
        /// An entry of the clip's `.uses`.
        use: u32,
        /// An entry of the clip's `.keys`.
        key: u32,
    };

    /// What `setClipTime` does to a block's `.dur`.
    pub const ClipDur = union(enum) {
        /// The field stays as written (a move).
        keep,
        /// The field goes: the block becomes a step.
        step,
        /// The field is written with this many seconds (a trim).
        seconds: f32,
    };

    /// Moves an item: `.at` is written as a number, a mark name or `.{ "mark", offset }`, and left out at 0. For a block,
    /// `dur` says what happens to its `.dur`; it is ignored for a use or a key.
    pub fn setClipTime(s: *Source, clip: []const u8, it: ClipItem, at: schema.ClipTime, dur: ClipDur) Error!void {
        defer s.commit();
        errdefer s.rollback();
        if (!std.math.isFinite(at.offset)) return error.InvalidValue;
        if (at.mark.len == 0 and at.offset == 0) {
            try s.removeRecordField(try s.clipItemNode(clip, it), "at");
        } else {
            const text_ = try renderClip(s.gpa, at);
            defer s.gpa.free(text_);
            try s.putRecordField(try s.clipItemNode(clip, it), "at", text_);
        }
        if (it != .block) return;
        switch (dur) {
            .keep => {},
            .step => try s.removeRecordField(try s.clipItemNode(clip, it), "dur"),
            .seconds => |d| {
                if (!std.math.isFinite(d) or d < 0) return error.InvalidValue;
                var buf: [64]u8 = undefined;
                const text_ = std.fmt.bufPrint(&buf, "{d}", .{d}) catch unreachable;
                try s.putRecordField(try s.clipItemNode(clip, it), "dur", text_);
            },
        }
    }

    /// Sets a field of a block to ZON text, or removes it (null): `path` is one name (`from`, `to`, `ease`, `curve`) or a
    /// shape and one of its fields (`ring`, `amount`).
    pub fn setClipBlockField(s: *Source, clip: []const u8, track: u32, block: u32, path: []const []const u8, value: ?[]const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        if (path.len == 0 or path.len > 2) return error.InvalidValue;
        const it: ClipItem = .{ .block = .{ .track = track, .block = block } };
        var rec = try s.clipItemNode(clip, it);
        if (path.len == 2) rec = s.get(rec, path[0]) orelse return error.NotARecord;
        const name = path[path.len - 1];
        if (value) |v| try s.putRecordField(rec, name, v) else try s.removeRecordField(rec, name);
    }

    /// Writes block `block` of track `track` again as `with` (its fields in the format's order; a comment inside the block
    /// goes).
    pub fn replaceClipBlock(s: *Source, clip: []const u8, track: u32, block: u32, with: schema.ClipBlock) Error!void {
        defer s.commit();
        errdefer s.rollback();
        const text_ = try renderClip(s.gpa, with);
        defer s.gpa.free(text_);
        const old = try s.clipItemNode(clip, .{ .block = .{ .track = track, .block = block } });
        try s.splice(s.nodeStart(old), s.nodeEnd(old), text_);
    }

    /// Appends a block to track `track`; returns its place.
    pub fn insertClipBlock(s: *Source, clip: []const u8, track: u32, block: schema.ClipBlock) Error!u32 {
        defer s.commit();
        errdefer s.rollback();
        const text_ = try renderClip(s.gpa, block);
        defer s.gpa.free(text_);
        const list = try s.trackBlocks(clip, track);
        var b: [2]Index = undefined;
        const n = (s.elements(list, &b) orelse return error.NotARecord).len;
        try s.appendElement(list, text_);
        return @intCast(n);
    }

    /// Appends a track of one block on node `node` (a path below the clip's root, "" for the root) and the target spelled
    /// `target_name` (`offset_y`, `material.phase`); returns its place.
    pub fn addClipTrack(s: *Source, clip: []const u8, node: []const u8, target_name: []const u8, block: schema.ClipBlock) Error!u32 {
        defer s.commit();
        errdefer s.rollback();
        if (!schema.nodePath(node) or target_name.len == 0) return error.InvalidName;
        if (s.get(try s.clipNode(clip), "tracks") == null) try s.insertField(try s.clipNode(clip), "tracks", ".{}", false);
        const list = s.get(try s.clipNode(clip), "tracks").?;
        var b: [2]Index = undefined;
        const n = (s.elements(list, &b) orelse return error.NotARecord).len;
        const block_text = try renderClip(s.gpa, block);
        defer s.gpa.free(block_text);
        const quoted = try quote(s.gpa, node);
        defer s.gpa.free(quoted);
        const entry = try std.fmt.allocPrint(s.gpa, ".{{ {s}, .{f}, .{{ {s} }} }}", .{ quoted, std.zig.fmtIdPU(target_name), block_text });
        defer s.gpa.free(entry);
        try s.appendElement(list, entry);
        return @intCast(n);
    }

    /// Removes a block (and its track when it was the last block), a use or a key. A list left empty goes with it.
    pub fn removeClipItem(s: *Source, clip: []const u8, it: ClipItem) Error!void {
        defer s.commit();
        errdefer s.rollback();
        switch (it) {
            .block => |p| {
                try s.removeListItem(try s.trackBlocks(clip, p.track), p.block);
                var b: [2]Index = undefined;
                if ((s.elements(try s.trackBlocks(clip, p.track), &b) orelse return error.NotARecord).len != 0) return;
                try s.removeListItem(s.get(try s.clipNode(clip), "tracks").?, p.track);
                try s.pruneClipList(clip, "tracks");
            },
            .use, .key => |i| {
                const name = if (it == .use) "uses" else "keys";
                try s.removeListItem(s.get(try s.clipNode(clip), name) orelse return error.BadIndex, i);
                try s.pruneClipList(clip, name);
            },
        }
    }

    /// Moves mark `name` of the clip to `at`. `error.NodeNotFound` when the clip has no such mark.
    pub fn setClipMark(s: *Source, clip: []const u8, name: []const u8, at: schema.ClipTime) Error!void {
        defer s.commit();
        errdefer s.rollback();
        if (!std.math.isFinite(at.offset)) return error.InvalidValue;
        const marks = s.get(try s.clipNode(clip), "marks") orelse return error.NodeNotFound;
        const old = s.get(marks, name) orelse return error.NodeNotFound;
        const text_ = try renderClip(s.gpa, at);
        defer s.gpa.free(text_);
        try s.splice(s.nodeStart(old), s.nodeEnd(old), text_);
    }

    /// Sets a field of the clip itself (`length`, `loop`) to ZON text, or removes it (null).
    pub fn setClipField(s: *Source, clip: []const u8, name: []const u8, value: ?[]const u8) Error!void {
        defer s.commit();
        errdefer s.rollback();
        const c = try s.clipNode(clip);
        if (value) |v| try s.putRecordField(c, name, v) else try s.removeRecordField(c, name);
    }

    fn renderClip(gpa: Allocator, v: anytype) Error![]u8 {
        var w: std.Io.Writer.Allocating = .init(gpa);
        errdefer w.deinit();
        zon.writeClip(gpa, v, &w.writer) catch |err| return switch (err) {
            error.InvalidSourceModel => error.InvalidValue,
            else => error.OutOfMemory,
        };
        return w.toOwnedSlice();
    }

    fn clipNode(s: *const Source, clip: []const u8) Error!Index {
        try s.requireDoc();
        return s.getPath(s.docNode(), &.{ "clips", clip }) orelse error.NodeNotFound;
    }

    fn nth(s: *const Source, list: Index, i: u32) Error!Index {
        var b: [2]Index = undefined;
        const items = s.elements(list, &b) orelse return error.NotARecord;
        return if (i < items.len) items[i] else error.BadIndex;
    }

    /// The block list of track `track`, the third item of `.{ "node", .target, .{ ... } }`.
    fn trackBlocks(s: *const Source, clip: []const u8, track: u32) Error!Index {
        const t = try s.nth(s.get(try s.clipNode(clip), "tracks") orelse return error.BadIndex, track);
        var b: [2]Index = undefined;
        const parts = s.elements(t, &b) orelse return error.NotARecord;
        return if (parts.len == 3) parts[2] else error.NotARecord;
    }

    fn clipItemNode(s: *const Source, clip: []const u8, it: ClipItem) Error!Index {
        return switch (it) {
            .block => |p| s.nth(try s.trackBlocks(clip, p.track), p.block),
            .use => |i| s.nth(s.get(try s.clipNode(clip), "uses") orelse return error.BadIndex, i),
            .key => |i| s.nth(s.get(try s.clipNode(clip), "keys") orelse return error.BadIndex, i),
        };
    }

    fn putRecordField(s: *Source, rec: Index, name: []const u8, value: []const u8) Error!void {
        if (s.get(rec, name)) |old| return s.splice(s.nodeStart(old), s.nodeEnd(old), value);
        try s.insertField(rec, name, value, false);
    }

    fn removeRecordField(s: *Source, rec: Index, name: []const u8) Error!void {
        const old = (try s.findField(rec, name)) orelse return;
        try s.removeFieldValue(rec, old);
    }

    fn removeListItem(s: *Source, list: Index, i: u32) Error!void {
        var b: [2]Index = undefined;
        const items = s.elements(list, &b) orelse return error.NotARecord;
        if (i >= items.len) return error.BadIndex;
        try s.removeEntry(list, items, i, s.nodeStart(items[i]), true);
    }

    /// Removes the clip's list `name` when nothing is left in it.
    fn pruneClipList(s: *Source, clip: []const u8, name: []const u8) Error!void {
        const c = try s.clipNode(clip);
        const list = s.get(c, name) orelse return;
        var b: [2]Index = undefined;
        if ((s.elements(list, &b) orelse return).len != 0) return;
        if (std.mem.indexOf(u8, s.buf[s.nodeStart(list)..s.nodeEnd(list)], "//") != null) return;
        try s.removeFieldValue(c, list);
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
            .fill_amount => if (s.getSet(node, "fill") != null) two("fill", "amount") else null,
            .tile_offset => if (s.getSet(node, "tile") != null) two("tile", "offset") else null,
            .flip_x, .flip_y => if (sprite or nine) one(@tagName(prop)) else null,
            .tint => if (sprite) two("sprite", "tint") else if (nine) two("nine", "tint") else if (has_text) two("text", "tint") else null,
            .text => if (has_text) two("text", "str") else null,
            .style, .font_file, .halign, .valign, .wrap, .max_lines, .line_height, .outline, .shrink => if (has_text) two("text", @tagName(prop)) else null,
            .x_percent, .y_percent, .anchor, .pivot, .padding, .layout, .ignore_layout, .visible, .clip, .alpha, .rotation, .ignore_safe_area, .mask, .mask_show_graphic, .mask_invert, .hit_padding, .view3d => one(@tagName(prop)),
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
        try s.removeEntry(record, list, at, s.fieldStart(value), false);
    }

    /// Removes entry `at` of `list` (the fields of a record, or the items of a tuple), which starts at `start`, and its
    /// comma. With `attached`, the comment lines directly above an entry that stands on its own lines go with it.
    fn removeEntry(s: *Source, record: Index, list: []const Index, at: usize, start: usize, attached: bool) Error!void {
        const value = list[at];
        const element = start == s.nodeStart(value);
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
            const from = if (attached) s.commentBlockStart(s.lineStart(start)) else s.lineStart(start);
            return s.splice(from, stop, "");
        }
        const blank_start = s.blankStart(start);
        if (at + 1 < list.len) {
            const next = if (element) s.nodeStart(list[at + 1]) else s.fieldStart(list[at + 1]);
            if (std.mem.indexOfScalar(u8, s.buf[end..next], '\n') == null) return s.splice(start, next, "");
            return s.splice(blank_start, own_end, "");
        }
        if (at > 0) {
            if (comma_end != null) return s.splice(blank_start, own_end, "");
            // The last entry has no comma of its own, so the previous one's comma goes with it. Whatever lies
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
        const ast = try parseChecked(gpa, out, s, s.check);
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

fn parseChecked(gpa: Allocator, buf: [:0]const u8, owner: ?*Source, check: Check) Error!Ast {
    if (check == .zon) {
        var ast = try Ast.parse(gpa, buf, .{ .mode = .zon });
        errdefer ast.deinit(gpa);
        if (ast.errors.len == 0) return ast;
        if (owner) |s| {
            var w: std.Io.Writer.Allocating = .init(gpa);
            defer w.deinit();
            ast.renderError(ast.errors[0], &w.writer) catch return error.OutOfMemory;
            if (s.message) |m| gpa.free(m);
            s.message = try w.toOwnedSlice();
        }
        return error.ParseZon;
    }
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
