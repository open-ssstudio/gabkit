//! C# bindings for the instance paths and stable ids of a baked Gum element.

const std = @import("std");
const data = @import("data.zig");
const category = @import("cs_identifier_categories.zig").category;
const Tree = @import("tree.zig").Tree;
const Node = @import("tree.zig").Node;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const keywords =
    "abstract as base bool break byte case catch char checked class const continue decimal default delegate do double " ++
    "else enum event explicit extern false finally fixed float for foreach goto if implicit in int interface internal is " ++
    "lock long namespace new null object operator out override params private protected public readonly ref return sbyte " ++
    "sealed short sizeof stackalloc static string struct switch this throw true try typeof uint ulong unchecked unsafe " ++
    "ushort using virtual void volatile while __arglist __makeref __reftype __refvalue";

fn isKeyword(name: []const u8) bool {
    var it = std.mem.splitScalar(u8, keywords, ' ');
    while (it.next()) |keyword| {
        if (std.mem.eql(u8, name, keyword)) return true;
    }
    return false;
}

fn isIdentifierStart(c: u21) bool {
    return c == '_' or category(c) == .letter;
}

pub fn validNamespace(namespace: []const u8) bool {
    var parts = std.mem.splitScalar(u8, namespace, '.');
    while (parts.next()) |part| {
        const escaped = std.mem.startsWith(u8, part, "@");
        const name = if (escaped) part[1..] else part;
        if (!escaped and isKeyword(name)) return false;
        var chars = (std.unicode.Utf8View.init(name) catch return false).iterator();
        if (!isIdentifierStart(chars.nextCodepoint() orelse return false)) return false;
        while (chars.nextCodepoint()) |c| if (category(c) == .invalid) return false;
    }
    return true;
}

fn identifier(arena: Allocator, name: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = try .initCapacity(arena, name.len + 1);
    var chars = (try std.unicode.Utf8View.init(name)).iterator();
    if (chars.nextCodepointSlice()) |first| {
        const c = try std.unicode.utf8Decode(first);
        if (isIdentifierStart(c)) {
            result.appendSliceAssumeCapacity(first);
        } else {
            result.appendAssumeCapacity('_');
            if (category(c) == .digit) result.appendSliceAssumeCapacity(first);
        }
    } else {
        result.appendAssumeCapacity('_');
    }
    while (chars.nextCodepointSlice()) |slice| switch (category(try std.unicode.utf8Decode(slice))) {
        .invalid => result.appendAssumeCapacity('_'),
        .format => {}, // C# strips formatting characters from identifier identity.
        else => result.appendSliceAssumeCapacity(slice),
    };
    return result.items;
}

fn escapedIdentifier(arena: Allocator, name: []const u8) ![]const u8 {
    return if (isKeyword(name)) std.fmt.allocPrint(arena, "@{s}", .{name}) else name;
}

fn stringLiteral(out: *Writer, value: []const u8) !void {
    try out.writeByte('"');
    var chars = (try std.unicode.Utf8View.init(value)).iterator();
    while (chars.nextCodepoint()) |c| switch (c) {
        '"', '\\' => try out.print("\\{c}", .{@as(u8, @intCast(c))}),
        0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try out.writeByte(@intCast(c)),
        else => if (c <= 0xffff)
            try out.print("\\u{x:0>4}", .{c})
        else
            try out.print("\\U{x:0>8}", .{c}),
    };
    try out.writeByte('"');
}

fn line(out: *Writer, depth: usize, comptime fmt: []const u8, args: anytype) !void {
    try out.splatByteAll(' ', depth * 4);
    try out.print(fmt ++ "\n", args);
}

/// Reads the serialized bake and writes its binding. On an identifier collision, reports both names to `err`.
pub fn generate(gpa: Allocator, bytes: []const u8, element: []const u8, namespace: []const u8, out: *Writer, err: *Writer) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const decoded = try data.read(arena, bytes);
    const tree = try Tree.init(gpa, &decoded, element);
    defer tree.deinit();
    const nodes = try tree.indexNodes(arena);
    var next_id: u32 = 0;
    try checkContiguous(tree.root, &next_id);
    const class_name = try std.fmt.allocPrint(arena, "{s}Nodes", .{try identifier(arena, element)});
    const components = try arena.alloc(Component, decoded.elements.len);
    @memset(components, .{});
    var emitter: Emitter = .{
        .gpa = gpa,
        .arena = arena,
        .out = out,
        .err = err,
        .bake = &decoded,
        .components = components,
    };
    defer for (emitter.base_trees.items) |base_tree| base_tree.deinit();

    // Instantiation builds `insts` from the element chain. Indexing walks those slices in preorder, independent
    // of layout parenting. Check each occurrence against the first before sharing any relative ids.
    for (nodes) |node| {
        if (!hasBinding(decoded.elements[node.elem].kind)) continue;
        const component = &components[node.elem];
        if (component.sample) |sample| {
            checkSharedLayout(sample, node) catch |failure| {
                try err.print("C# binding layout mismatch for component '{s}' at instance '{s}' (id {d})\n", .{
                    decoded.elements[node.elem].name, node.name, node.id,
                });
                return failure;
            };
        } else {
            component.sample = node;
        }
    }

    try emitter.includeMembers(tree.root);
    var order: std.ArrayList(u32) = .empty;
    for (components, 0..) |component, i| {
        if (component.used) try order.append(arena, @intCast(i));
    }
    std.mem.sort(u32, order.items, decoded.elements, struct {
        fn lessThan(elements: []const data.Element, a: u32, b: u32) bool {
            return std.mem.lessThan(u8, elements[a].name, elements[b].name);
        }
    }.lessThan);

    var root_names: Names = .empty;
    try root_names.put(arena, class_name, class_name);
    for ([_][]const u8{ "Root", "BakeHash", "NodeCount" }) |name| try root_names.put(arena, name, name);
    const root_members = try emitter.members(tree.root, class_name, &root_names);
    try root_names.put(arena, "Node", "Node");
    for (order.items) |index| try emitter.nameComponent(index, &root_names);

    try out.print("// <auto-generated> gum-bake --emit-cs; do not edit.\nnamespace {s};\n\n", .{namespace});
    try line(out, 0, "public sealed class {s}", .{class_name});
    try line(out, 0, "{{", .{});
    try line(out, 1, "public const ulong BakeHash = 0x{x:0>16}UL;", .{data.contentHash(bytes)});
    try line(out, 1, "public const uint NodeCount = {d}u;", .{nodes.len});
    try line(out, 1, "public readonly " ++ gum_node ++ " Root;", .{});
    try emitter.fields(root_members, 1);
    try out.writeByte('\n');
    try line(out, 1, "public {s}(global::GabKit.Mono.GumTree tree)", .{class_name});
    try line(out, 1, "{{", .{});
    try out.writeAll("        global::GabKit.Mono.GumBinding.Check(tree, BakeHash, ");
    try stringLiteral(out, tree.root.name);
    try out.writeAll(", NodeCount);\n");
    try line(out, 2, "this.Root = " ++ gum_node ++ ".Root;", .{});
    try emitter.assignments(root_members, null, 2);
    try line(out, 1, "}}", .{});
    for (order.items) |index| try emitter.emitComponent(index);
    try line(out, 0, "}}", .{});
}

fn checkContiguous(node: *const Node, next: *u32) error{BindingLayoutMismatch}!void {
    if (node.id != next.*) return error.BindingLayoutMismatch;
    next.* += 1;
    for (node.insts) |child| try checkContiguous(child, next);
}

// The outer instance name may vary. Descendant names, element types and offsets are part of the shared layout.
fn sameMembers(expected: *const Node, actual: *const Node) bool {
    if (expected.insts.len != actual.insts.len) return false;
    return membersMatch(expected.insts, expected.id, actual.insts, actual.id);
}

fn membersMatch(expected: []const *Node, expected_id: u32, actual: []const *Node, actual_id: u32) bool {
    for (expected, actual) |a, b| {
        if (a.id <= expected_id or b.id <= actual_id or a.id - expected_id != b.id - actual_id or
            a.elem != b.elem or !std.mem.eql(u8, a.name, b.name) or !sameMembers(a, b)) return false;
    }
    return true;
}

fn checkSharedLayout(sample: *const Node, node: *const Node) error{BindingLayoutMismatch}!void {
    if (!sameMembers(sample, node)) return error.BindingLayoutMismatch;
}

const gum_node = "global::GabKit.Mono.GumNode";
const Names = std.StringHashMapUnmanaged([]const u8);

fn hasBinding(kind: data.Kind) bool {
    return kind == .component or kind == .screen;
}

const Component = struct {
    sample: ?*Node = null,
    used: bool = false,
    extended: bool = false,
    base: ?u32 = null,
    incompatible_base: bool = false,
    name: ?[]const u8 = null,
};

const Emitter = struct {
    gpa: Allocator,
    arena: Allocator,
    out: *Writer,
    err: *Writer,
    bake: *const data.Data,
    components: []Component,
    base_trees: std.ArrayList(*Tree) = .empty,
    shape_elements: []data.Element = &.{},
    shape_bake: data.Data = .{},

    const Member = struct { node: *Node, name: []const u8 };

    fn includeMembers(e: *Emitter, node: *const Node) !void {
        for (node.insts) |child| {
            if (hasBinding(e.bake.elements[child.elem].kind) and child.insts.len != 0)
                try e.includeComponent(child.elem);
        }
    }

    fn includeComponent(e: *Emitter, index: u32) anyerror!void {
        const component = &e.components[index];
        if (component.used) return;
        component.used = true;
        const node = component.sample.?;
        if (e.bake.elements[index].base) |base| {
            if (e.bake.elements[base].kind == .component) {
                const parent = &e.components[base];
                if (parent.sample == null) parent.sample = try e.baseShape(base);
                const base_node = parent.sample.?;
                const inherited_count = base_node.insts.len;
                if (inherited_count <= node.insts.len and
                    membersMatch(base_node.insts, base_node.id, node.insts[0..inherited_count], node.id))
                {
                    component.base = base;
                    parent.extended = true;
                    try e.includeComponent(base);
                } else {
                    component.incompatible_base = true;
                }
            }
        }
        try e.includeMembers(node);
    }

    fn baseShape(e: *Emitter, index: u32) !*Node {
        if (e.shape_elements.len == 0) {
            // A base reached only through inheritance may rely on derived state. Build its shape using only
            // the instance declarations and base links, then use the runtime's indexer to check the offsets.
            e.shape_elements = try e.arena.alloc(data.Element, e.bake.elements.len);
            for (e.bake.elements, e.shape_elements) |original, *shape| {
                shape.* = .{ .name = "", .kind = original.kind, .base = original.base, .instances = original.instances };
            }
            e.shape_bake.elements = e.shape_elements;
        }
        // Select the element by index even when the serialized bake has duplicate names.
        e.shape_elements[index].name = "base";
        defer e.shape_elements[index].name = "";
        try e.base_trees.ensureUnusedCapacity(e.arena, 1);
        const tree = try Tree.init(e.gpa, &e.shape_bake, "base");
        e.base_trees.appendAssumeCapacity(tree);
        _ = try tree.indexNodes(e.arena);
        var next_id: u32 = 0;
        try checkContiguous(tree.root, &next_id);
        return tree.root;
    }

    /// The element name without its folder (`Kit2/InkLabel` -> `InkLabel`) when no other bound component shares
    /// that last segment; the full name otherwise.
    fn shortName(e: *const Emitter, index: u32) []const u8 {
        const full = e.bake.elements[index].name;
        const short = std.fs.path.basenamePosix(full);
        for (e.components, 0..) |other, i| {
            if (i == index or !other.used) continue;
            if (std.mem.eql(u8, std.fs.path.basenamePosix(e.bake.elements[i].name), short)) return full;
        }
        return short;
    }

    fn nameComponent(e: *Emitter, index: u32, root_names: *Names) !void {
        const component = &e.components[index];
        const stem = try std.fmt.allocPrint(e.arena, "{s}Nodes", .{try identifier(e.arena, e.shortName(index))});
        var child_names: Names = .empty;
        for (component.sample.?.insts) |child| {
            const name = try identifier(e.arena, child.name);
            try child_names.put(e.arena, name, name);
        }
        var candidate = stem;
        var suffix: usize = 2;
        while (root_names.contains(candidate) or child_names.contains(candidate)) : (suffix += 1) {
            candidate = try std.fmt.allocPrint(e.arena, "{s}{d}", .{ stem, suffix });
        }
        try root_names.put(e.arena, candidate, candidate);
        component.name = candidate;
    }

    fn members(e: Emitter, node: *const Node, class_name: []const u8, names: *Names) ![]Member {
        const result = try e.arena.alloc(Member, node.insts.len);
        for (node.insts, result) |inst, *member| {
            const name = try identifier(e.arena, inst.name);
            const entry = try names.getOrPut(e.arena, name);
            if (entry.found_existing) {
                try e.err.print("C# identifier collision in {s}: '{s}' and '{s}' both use '{s}'\n", .{
                    class_name, entry.value_ptr.*, inst.name, name,
                });
                return error.IdentifierCollision;
            }
            entry.value_ptr.* = inst.name;
            member.* = .{ .node = inst, .name = try escapedIdentifier(e.arena, name) };
        }
        return result;
    }

    fn emitComponent(e: Emitter, index: u32) !void {
        const component = e.components[index];
        const node = component.sample.?;
        const class_name = component.name.?;
        var names: Names = .empty;
        try names.put(e.arena, "Node", "Node");
        const all_members = try e.members(node, class_name, &names);
        const own_members = if (component.base) |base| all_members[e.components[base].sample.?.insts.len..] else all_members;
        const sealed = if (component.extended) "" else "sealed ";

        try e.out.writeByte('\n');
        if (component.incompatible_base) try line(e.out, 1, "// Standalone binding because the base component's member layout differs.", .{});
        if (component.base) |base| {
            try line(e.out, 1, "public {s}class {s} : {s}", .{ sealed, class_name, e.components[base].name.? });
        } else {
            try line(e.out, 1, "public {s}class {s}", .{ sealed, class_name });
        }
        try line(e.out, 1, "{{", .{});
        if (component.base == null) try line(e.out, 2, "public readonly " ++ gum_node ++ " Node;", .{});
        try e.fields(own_members, 2);
        if (component.base == null or own_members.len != 0) try e.out.writeByte('\n');
        try line(e.out, 2, "internal {s}(uint id){s}", .{ class_name, if (component.base != null) " : base(id)" else "" });
        try line(e.out, 2, "{{", .{});
        if (component.base == null) try line(e.out, 3, "this.Node = " ++ gum_node ++ ".FromId(id);", .{});
        try e.assignments(own_members, node.id, 3);
        try line(e.out, 2, "}}", .{});
        try line(e.out, 1, "}}", .{});
    }

    fn typeName(e: Emitter, member: Member) ?[]const u8 {
        return if (member.node.insts.len == 0) null else e.components[member.node.elem].name;
    }

    fn fields(e: Emitter, list: []const Member, depth: usize) !void {
        for (list) |member| {
            try line(e.out, depth, "public readonly {s} {s};", .{ e.typeName(member) orelse gum_node, member.name });
        }
    }

    fn assignments(e: Emitter, list: []const Member, base_id: ?u32, depth: usize) !void {
        for (list) |member| {
            const constructor = if (e.typeName(member) != null) "new" else gum_node ++ ".FromId";
            if (base_id) |id| {
                try line(e.out, depth, "this.{s} = {s}(id + {d}u);", .{ member.name, constructor, member.node.id - id });
            } else {
                try line(e.out, depth, "this.{s} = {s}({d}u);", .{ member.name, constructor, member.node.id });
            }
        }
    }
};

test "generated binding matches the golden C# file" {
    const allocator = std.testing.allocator;
    const fixture: data.Data = .{ .elements = &.{
        .{ .name = "Container", .kind = .container },
        .{ .name = "Card", .kind = .component, .base = 0, .instances = &.{
            .{ .name = "class", .base = 0 },
            .{ .name = "CardNodes2", .base = 0 },
        } },
        .{ .name = "Home", .kind = .screen, .instances = &.{
            .{ .name = "Card", .base = 1 },
            .{ .name = "CardNodes", .base = 0 },
            .{ .name = "2-play!", .base = 0 },
            .{ .name = "SecondCard", .base = 1 },
        } },
    } };
    const bytes = try data.write(allocator, &fixture);
    defer allocator.free(bytes);
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    var diagnostic = Writer.failing;

    try generate(allocator, bytes, "Home", "Example.Ui", &output.writer, &diagnostic);
    try std.testing.expectEqualStrings(
        \\// <auto-generated> gum-bake --emit-cs; do not edit.
        \\namespace Example.Ui;
        \\
        \\public sealed class HomeNodes
        \\{
        \\    public const ulong BakeHash = 0x5b27428bf0dd5c80UL;
        \\    public const uint NodeCount = 9u;
        \\    public readonly global::GabKit.Mono.GumNode Root;
        \\    public readonly CardNodes3 Card;
        \\    public readonly global::GabKit.Mono.GumNode CardNodes;
        \\    public readonly global::GabKit.Mono.GumNode _2_play_;
        \\    public readonly CardNodes3 SecondCard;
        \\
        \\    public HomeNodes(global::GabKit.Mono.GumTree tree)
        \\    {
        \\        global::GabKit.Mono.GumBinding.Check(tree, BakeHash, "Home", NodeCount);
        \\        this.Root = global::GabKit.Mono.GumNode.Root;
        \\        this.Card = new(1u);
        \\        this.CardNodes = global::GabKit.Mono.GumNode.FromId(4u);
        \\        this._2_play_ = global::GabKit.Mono.GumNode.FromId(5u);
        \\        this.SecondCard = new(6u);
        \\    }
        \\
        \\    public sealed class CardNodes3
        \\    {
        \\        public readonly global::GabKit.Mono.GumNode Node;
        \\        public readonly global::GabKit.Mono.GumNode @class;
        \\        public readonly global::GabKit.Mono.GumNode CardNodes2;
        \\
        \\        internal CardNodes3(uint id)
        \\        {
        \\            this.Node = global::GabKit.Mono.GumNode.FromId(id);
        \\            this.@class = global::GabKit.Mono.GumNode.FromId(id + 1u);
        \\            this.CardNodes2 = global::GabKit.Mono.GumNode.FromId(id + 2u);
        \\        }
        \\    }
        \\}
        \\
    , output.written());
}

test "derived component shares its base layout and uses a nested component" {
    const allocator = std.testing.allocator;
    const fixture: data.Data = .{ .elements = &.{
        .{ .name = "Container", .kind = .container },
        .{ .name = "Controls/KitButton", .kind = .component, .base = 0, .instances = &.{
            .{ .name = "Face", .base = 0 },
        }, .default = .{ .vars = &.{
            .{ .inst = "", .name = "LookState", .prop = null, .value = .{ .str = "On" } },
        } } },
        .{ .name = "InkLabel", .kind = .component, .base = 0, .instances = &.{
            .{ .name = "Label", .base = 0 },
        } },
        .{ .name = "CostButton", .kind = .component, .base = 1, .instances = &.{
            .{ .name = "Price", .base = 2 },
            .{ .name = "Face", .base = 0 },
        }, .categories = &.{.{ .name = "Look", .states = &.{.{ .name = "On" }} }} },
        .{ .name = "Empty", .kind = .component, .base = 0 },
        .{ .name = "Unused", .kind = .component, .base = 1 },
        .{ .name = "Overlay", .kind = .screen, .instances = &.{.{ .name = "Shade", .base = 0 }} },
        .{ .name = "Home", .kind = .screen, .instances = &.{
            .{ .name = "Buy", .base = 3 },
            .{ .name = "Coins", .base = 2 },
            .{ .name = "Host", .base = 4 },
            .{ .name = "Overlay", .base = 6 },
        } },
    } };
    const bytes = try data.write(allocator, &fixture);
    defer allocator.free(bytes);
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    var diagnostic = Writer.failing;
    try generate(allocator, bytes, "Home", "Example", &output.writer, &diagnostic);
    const cs = output.written();
    try std.testing.expect(std.mem.indexOf(u8, cs, "public class KitButtonNodes\n").? <
        std.mem.indexOf(u8, cs, "public sealed class CostButtonNodes : KitButtonNodes\n").?);
    for ([_][]const u8{
        "public readonly CostButtonNodes Buy;",
        "public readonly InkLabelNodes Coins;",
        "public readonly global::GabKit.Mono.GumNode Host;",
        "this.Buy = new(1u);",
        "this.Coins = new(5u);",
        "this.Host = global::GabKit.Mono.GumNode.FromId(7u);",
        "public readonly OverlayNodes Overlay;",
        "this.Overlay = new(8u);",
        "this.Shade = global::GabKit.Mono.GumNode.FromId(id + 1u);",
        "public readonly InkLabelNodes Price;",
        "internal CostButtonNodes(uint id) : base(id)",
        "this.Face = global::GabKit.Mono.GumNode.FromId(id + 1u);",
        "this.Price = new(id + 2u);",
        "this.Label = global::GabKit.Mono.GumNode.FromId(id + 1u);",
    }) |expected| try std.testing.expect(std.mem.indexOf(u8, cs, expected) != null);
    try std.testing.expectEqual(1, std.mem.count(u8, cs, "GumNode Face;"));
    try std.testing.expectEqual(1, std.mem.count(u8, cs, "class InkLabelNodes"));
    try std.testing.expectEqual(0, std.mem.count(u8, cs, "class UnusedNodes"));
    try std.testing.expectEqual(0, std.mem.count(u8, cs, "class EmptyNodes"));
}

test "component class names drop the folder unless two bound components share the last segment" {
    const allocator = std.testing.allocator;
    const fixture: data.Data = .{ .elements = &.{
        .{ .name = "Container", .kind = .container },
        .{ .name = "Kit/Button", .kind = .component, .base = 0, .instances = &.{.{ .name = "Face", .base = 0 }} },
        .{ .name = "Kit2/Button", .kind = .component, .base = 0, .instances = &.{.{ .name = "Face", .base = 0 }} },
        .{ .name = "Kit2/InkLabel", .kind = .component, .base = 0, .instances = &.{.{ .name = "Label", .base = 0 }} },
        .{ .name = "Home", .kind = .screen, .instances = &.{
            .{ .name = "Old", .base = 1 },
            .{ .name = "New", .base = 2 },
            .{ .name = "Coins", .base = 3 },
        } },
    } };
    const bytes = try data.write(allocator, &fixture);
    defer allocator.free(bytes);
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    var diagnostic = Writer.failing;
    try generate(allocator, bytes, "Home", "Example", &output.writer, &diagnostic);
    const cs = output.written();
    for ([_][]const u8{
        "public sealed class InkLabelNodes\n",
        "public sealed class Kit_ButtonNodes\n",
        "public sealed class Kit2_ButtonNodes\n",
        "public readonly InkLabelNodes Coins;",
    }) |expected| {
        if (std.mem.indexOf(u8, cs, expected) == null) {
            std.debug.print("missing: {s}\n{s}\n", .{ expected, cs });
            return error.TestExpectedEqual;
        }
    }
}

test "shared layout rejects a changed descendant offset or name" {
    var first_label: Node = .{ .name = "Label", .id = 2, .elem = 0, .kind = .container };
    var second_label: Node = .{ .name = "Label", .id = 7, .elem = 0, .kind = .container };
    var first_children = [_]*Node{&first_label};
    var second_children = [_]*Node{&second_label};
    const first: Node = .{ .name = "First", .id = 1, .elem = 1, .kind = .container, .insts = &first_children };
    const second: Node = .{ .name = "Second", .id = 6, .elem = 1, .kind = .container, .insts = &second_children };
    try checkSharedLayout(&first, &second);
    second_label.id += 1;
    try std.testing.expectError(error.BindingLayoutMismatch, checkSharedLayout(&first, &second));
    var next_id = second.id;
    try std.testing.expectError(error.BindingLayoutMismatch, checkContiguous(&second, &next_id));
    second_label.id -= 1;
    second_label.name = "Title";
    try std.testing.expectError(error.BindingLayoutMismatch, checkSharedLayout(&first, &second));
}

test "identifiers and namespaces" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try std.testing.expectEqualStrings("_2_play_", try identifier(arena, "2 play!"));
    try std.testing.expectEqualStrings("_", try identifier(arena, "🎲"));
    try std.testing.expectEqualStrings("Équipe_Å", try identifier(arena, "Équipe-Å"));
    try std.testing.expectEqualStrings("_٢act", try identifier(arena, "٢act"));
    try std.testing.expectEqualStrings("class", try identifier(arena, "cl\u{200c}ass"));
    try std.testing.expect(validNamespace("Équipe.Ui"));
    try std.testing.expectEqualStrings("@class", try escapedIdentifier(arena, "class"));
    try std.testing.expect(validNamespace("Example.@class"));
    try std.testing.expect(!validNamespace("Example.class"));
    try std.testing.expect(!validNamespace("Example..Ui"));
}

test "generation diagnoses collisions between instances and with fixed fields" {
    const allocator = std.testing.allocator;
    const cases = [_][3][]const u8{
        .{ "a b", "a-b", "C# identifier collision in HomeNodes: 'a b' and 'a-b' both use 'a_b'\n" },
        .{ "Other", "Root", "C# identifier collision in HomeNodes: 'Root' and 'Root' both use 'Root'\n" },
        .{ "Other", "Node", "C# identifier collision in GroupNodes: 'Node' and 'Node' both use 'Node'\n" },
    };
    for (cases, 0..) |case, i| {
        const instances = [_]data.Instance{ .{ .name = case[0], .base = 0 }, .{ .name = case[1], .base = 0 } };
        const fixture: data.Data = .{ .elements = &.{
            .{ .name = "Container", .kind = .container },
            .{ .name = "Group", .kind = .component, .base = 0, .instances = &instances },
            .{ .name = "Home", .kind = .screen, .instances = if (i == 2) &.{.{ .name = "Group", .base = 1 }} else &instances },
        } };
        const bytes = try data.write(allocator, &fixture);
        defer allocator.free(bytes);
        var output: Writer.Allocating = .init(allocator);
        defer output.deinit();
        var diagnostic: Writer.Allocating = .init(allocator);
        defer diagnostic.deinit();
        try std.testing.expectError(error.IdentifierCollision, generate(allocator, bytes, "Home", "Example", &output.writer, &diagnostic.writer));
        try std.testing.expectEqualStrings(case[2], diagnostic.written());
    }
}
