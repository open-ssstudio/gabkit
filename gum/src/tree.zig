//! Runtime element tree: instantiates a baked element (screen or component) into nodes, applies default states,
//! category states and exposed-variable writes with Gum's semantics (`ElementSaveExtensions.ToGraphicalUiElement`,
//! `GraphicalUiElement.ApplyState` / `SetProperty`).
//!
//! * Instantiation: children are created for the element's own instances (each instantiated recursively from its
//!   base element), then the default states are applied base first (Container defaults, component defaults, ...).
//! * `Parent` variables in a default state place each instance under a sibling instance; they run before every other
//!   variable in the state, and children keep the order in which they were assigned.
//! * Within one state, category-state variables (`...State`) run before plain values, so explicit values win.
//! * States overlay: applying a state never reverts values set earlier.

const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("data.zig");
const text_cache = @import("text_cache.zig");

pub const Error = error{
    UnknownVariable,
    UnknownInstance,
    UnknownCategory,
    UnknownState,
    UnknownTexture,
    UnknownElement,
    TypeMismatch,
    /// A `Parent` variable would make a node its own ancestor.
    Cyclic,
    /// Nesting or node count beyond what a sane project needs (corrupt or hostile data).
    LimitExceeded,
    OutOfMemory,
};

pub const Props = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    xu: u8 = 0,
    yu: u8 = 1,
    wu: u8 = 0,
    hu: u8 = 0,
    xo: u8 = 0,
    yo: u8 = 0,
    rotation: f32 = 0,
    min_w: ?f32 = null,
    max_w: ?f32 = null,
    min_h: ?f32 = null,
    max_h: ?f32 = null,
    ignored: bool = false,
    spacing: f32 = 0,
    layout: u8 = 0,
    clips: bool = false,
    visible: bool = true,
    /// Input (hit.zig): `InteractiveGue.HasEvents` / `ExposeChildrenEvents` / `IsEnabled`.
    has_events: bool = false,
    expose_children: bool = true,
    enabled: bool = true,
    r: u8 = 255,
    g: u8 = 255,
    b: u8 = 255,
    a: u8 = 255,
    // sprite / nine slice
    source: []const u8 = "",
    tex_addr: u8 = 0,
    tex_l: i32 = 0,
    tex_t: i32 = 0,
    tex_w: i32 = 0,
    tex_h: i32 = 0,
    tex_ws: f32 = 1,
    tex_hs: f32 = 1,
    border_scale: f32 = 1,
    frame_w: ?f32 = null,
    // text
    text: []const u8 = "",
    font: []const u8 = "",
    font_size: f32 = 18,
    font_scale: f32 = 1,
    bold: bool = false,
    italic: bool = false,
    outline: i32 = 0,
    use_custom: bool = false,
    custom_font: []const u8 = "",
    line_mult: f32 = 1,
    halign: u8 = 0,
    valign: u8 = 0,
    max_lines: ?i32 = null,
    smooth: bool = true,
};

pub const PaintTransform = struct {
    sx: f32 = 1,
    sy: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,
    px: f32 = 0.5,
    py: f32 = 0.5,
};

pub const Node = struct {
    name: []const u8,
    /// Index assigned by `Tree.indexNodes`.
    id: u32 = 0,
    elem: u32,
    kind: data.Kind,
    is_screen: bool = false,
    parent: ?*Node = null,
    /// Layout and paint order.
    children: std.ArrayList(*Node) = .empty,
    /// This element's own instances, in declaration order (independent of re-parenting).
    insts: []*Node = &.{},
    p: Props = .{},
    paint_transform: PaintTransform = .{},
    /// Storage `p.text` points into after a host write, reused while it fits and grown by doubling, so a label that
    /// changes every frame does not grow the tree's arena without bound.
    text_buf: []u8 = &.{},
    // layout results, relative to the parent's top-left corner
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    /// The commands this node's subtree produced in the last emitted draw list, `[cmd_begin, cmd_end)` (emit.zig).
    /// Equal for a hidden or empty node; a clipping node's range holds its scissor push and pop.
    cmd_begin: u32 = 0,
    cmd_end: u32 = 0,
    /// End of the node's own commands, before its scissor push and its children: `[cmd_begin, cmd_self_end)`.
    cmd_self_end: u32 = 0,
    /// Queued in `Tree.layout_dirty` / `Tree.paint_dirty`.
    in_layout_dirty: bool = false,
    in_paint_dirty: bool = false,
    /// Scratch marks of a partial layout (layout.zig): a subtree root it re-lays out, and the geometry before.
    relayout_unit: bool = false,
    old_rect: [4]f32 = @splat(0),
    /// The rectangle of the first of two layout passes (`layout.settle`).
    probe_rect: [4]f32 = @splat(0),
    /// Text measurements (layout.measureText).
    text_cache: text_cache.TextCache = .{},
};

/// Identifies what a layout was computed from: the tree revision and the canvas size. Equal keys mean equal
/// geometry, so `emit.Cache` reuses its draw list while the key holds.
pub const LayoutKey = struct {
    rev: u64,
    w: f32,
    h: f32,

    pub fn eql(a: LayoutKey, b: LayoutKey) bool {
        return a.rev == b.rev and a.w == b.w and a.h == b.h;
    }
};

/// A revision is `tree id << 32 | per-tree counter`. Tree ids come from one process-wide counter, so two trees never
/// share a revision and a cache can follow a host that switches trees. The counter is 32-bit because armeabi-v7a
/// has no 64-bit atomic read-modify-write.
var next_tree: std.atomic.Value(u32) = .init(1);

fn firstRev() u64 {
    return @as(u64, next_tree.fetchAdd(1, .monotonic)) << 32;
}

fn bumpRev(rev: u64) u64 {
    return (rev & ~@as(u64, 0xFFFF_FFFF)) | @as(u32, @truncate(rev)) +% 1;
}

pub const Tree = struct {
    gpa: Allocator,
    data: *const data.Data,
    arena: std.heap.ArenaAllocator,
    /// Per-layout scratch memory, reset by each layout.
    scratch: std.heap.ArenaAllocator,
    root: *Node,
    tex_index: std.StringHashMapUnmanaged(u32) = .empty,
    font_index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Baked FontCache pages grouped by variant (the font key without its size), sizes ascending: `rasterFor`
    /// picks the smallest page at or above a raster size from it.
    font_sizes: std.StringHashMapUnmanaged([]const FontPage) = .empty,
    /// Interned string property values (`storeStr`).
    strings: std.StringHashMapUnmanaged(void) = .empty,
    nodes: u32 = 0,
    depth: u16 = 0,
    state_depth: u8 = 0,
    /// Changes on every write through `set`, `setState`, `setEnabled` or `touch`. A host that writes `Node.p`
    /// directly calls `touch` afterwards.
    rev: u64,
    /// Nodes whose layout inputs changed since the last layout, each once (`Node.in_layout_dirty`); meaningless while
    /// `layout_full`, which a generic `touch`, a reparent or a long list sets. `layout.ensure` re-lays out only the
    /// subtrees they can affect.
    layout_dirty: std.ArrayList(*Node) = .empty,
    layout_full: bool = true,
    /// False when the last layout is not a fixed point: a second pass would change it, because a node read sizes the
    /// pass had not computed yet (children measured against their parent's previous size, ratio siblings). Gum's
    /// layout reads them too; a partial layout would leave the rest of the tree a pass behind, so `layout.ensure`
    /// lays out everything until a pass settles.
    layout_settled: bool = false,
    /// Nodes whose own draw commands may differ from the last emission (written values, and nodes a partial layout
    /// moved, with their descendants); meaningless while `paint_full`. `emit.Cache` re-emits only those.
    paint_dirty: std.ArrayList(*Node) = .empty,
    paint_full: bool = true,
    /// Counts emissions: `Node.cmd_*` ranges belong to the emission of this number (`emit.Cache` patches only its own).
    emit_epoch: u32 = 0,
    /// Set by `layout.layout`; null until the first layout.
    layout_key: ?LayoutKey = null,
    /// Text raster scale `k` (`setTextScale`): glyphs are drawn from FontCache pages rasterized at `k` times the
    /// drawn size. 1 draws the regular pages.
    text_scale: f32 = 1,
    /// Camera zoom the host draws at (`setZoom`). It only decides how text snaps to screen pixels.
    zoom: f32 = 1,

    const max_nodes = 1 << 20;
    /// Beyond this many changed nodes a full layout or emission is as cheap as tracking them.
    pub const max_dirty = 256;
    const max_depth = 256;
    const max_state_depth = 32;

    /// Instantiates the element called `element` (a screen or a component). The tree lives on the heap because
    /// its arenas are referenced by pointer.
    pub fn init(gpa: Allocator, d: *const data.Data, element: []const u8) Error!*Tree {
        const t = try gpa.create(Tree);
        errdefer gpa.destroy(t);
        t.* = .{ .gpa = gpa, .data = d, .arena = .init(gpa), .scratch = .init(gpa), .root = undefined, .rev = firstRev() };
        errdefer t.arena.deinit();
        errdefer t.scratch.deinit();
        const ei = d.findElement(element) orelse return error.UnknownElement;
        const a = t.arena.allocator();
        for (d.textures, 0..) |tx, i| try t.tex_index.put(a, tx.path, @intCast(i));
        for (d.fonts, 0..) |f, i| try t.font_index.put(a, f.name, @intCast(i));
        try t.indexFontSizes();
        t.root = try t.instantiate(ei, d.elements[ei].name); // the baked name: `element` is the caller's
        try t.paint_dirty.ensureTotalCapacity(gpa, @min(t.nodes, max_dirty));
        return t;
    }

    /// Assigns stable ids in instance-path order, including root 0. Layout parenting can change independently.
    /// The caller owns the returned table, indexed by id.
    pub fn indexNodes(t: *Tree, allocator: Allocator) Allocator.Error![]*Node {
        const table = try allocator.alloc(*Node, t.nodes);
        var next: u32 = 0;
        indexNode(t.root, table, &next);
        std.debug.assert(next == t.nodes); // every instantiated node is in its parent's `insts`
        return table;
    }

    fn indexNode(n: *Node, table: []*Node, next: *u32) void {
        n.id = next.*;
        table[next.*] = n;
        next.* += 1;
        for (n.insts) |inst| indexNode(inst, table, next);
    }

    /// Fills `font_sizes` from the baked font names (`FontCache/Font<size><rest>.fnt`). A name without a numeric size
    /// (a custom font file) is skipped; a family whose name starts with a digit cannot be split from its size, so
    /// its pages are only found by exact size.
    fn indexFontSizes(t: *Tree) Error!void {
        const a = t.arena.allocator();
        const prefix = "FontCache/Font";
        var lists: std.StringHashMapUnmanaged(std.ArrayList(FontPage)) = .empty;
        for (t.data.fonts, 0..) |f, i| {
            if (!std.mem.startsWith(u8, f.name, prefix)) continue;
            const rest = f.name[prefix.len..];
            var n: usize = 0;
            while (n < rest.len and (std.ascii.isDigit(rest[n]) or rest[n] == '.')) n += 1;
            const size = std.fmt.parseFloat(f32, rest[0..n]) catch continue;
            if (!(size > 0) or !std.math.isFinite(size)) continue;
            const key = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, rest[n..] });
            const e = try lists.getOrPut(a, key);
            if (!e.found_existing) e.value_ptr.* = .empty;
            try e.value_ptr.append(a, .{ .size = size, .font = @intCast(i) });
        }
        var it = lists.iterator();
        while (it.next()) |e| {
            std.mem.sort(FontPage, e.value_ptr.items, {}, struct {
                fn lt(_: void, x: FontPage, y: FontPage) bool {
                    return x.size < y.size;
                }
            }.lt);
            try t.font_sizes.put(a, e.key_ptr.*, e.value_ptr.items);
        }
    }

    /// Marks the whole tree changed: the next layout and emission are full. Call it after writing `Node.p`
    /// directly, then lay out again before emitting. (`set`, `setState` and `setEnabled` track what they change.)
    pub fn touch(t: *Tree) void {
        t.rev = bumpRev(t.rev);
        t.layout_full = true;
        t.paint_full = true;
    }

    /// A change to `n` that may move or resize it or its contents.
    fn changedLayout(t: *Tree, n: *Node) void {
        t.rev = bumpRev(t.rev);
        if (!t.layout_full and !n.in_layout_dirty) {
            if (t.layout_dirty.items.len >= max_dirty) {
                t.layout_full = true;
            } else if (t.layout_dirty.append(t.gpa, n)) |_| {
                n.in_layout_dirty = true;
            } else |_| t.layout_full = true;
        }
        t.markPaint(n);
    }

    /// A change to how `n` draws only (tint).
    fn changedPaint(t: *Tree, n: *Node) void {
        t.rev = bumpRev(t.rev);
        t.markPaint(n);
    }

    /// A change that redraws everything without moving anything (zoom, text scale).
    fn changedPaintAll(t: *Tree) void {
        t.rev = bumpRev(t.rev);
        t.paint_full = true;
    }

    /// Queues `n` for re-emission (also used by a partial layout for the nodes it moved).
    pub fn markPaint(t: *Tree, n: *Node) void {
        if (t.paint_full or n.in_paint_dirty) return;
        if (t.paint_dirty.items.len >= max_dirty) {
            t.paint_full = true;
        } else if (t.paint_dirty.append(t.gpa, n)) |_| {
            n.in_paint_dirty = true;
        } else |_| t.paint_full = true;
    }

    /// After a layout that covered every queued change.
    pub fn clearLayoutDirty(t: *Tree) void {
        for (t.layout_dirty.items) |n| n.in_layout_dirty = false;
        t.layout_dirty.clearRetainingCapacity();
        t.layout_full = false;
    }

    /// After an emission that covered every queued change.
    pub fn clearPaintDirty(t: *Tree) void {
        for (t.paint_dirty.items) |n| n.in_paint_dirty = false;
        t.paint_dirty.clearRetainingCapacity();
        t.paint_full = false;
    }

    /// Sets the text raster scale, Gum's oversampling ratio (`TextRuntime.RegenerateOversampledFont`): a text
    /// draws from the FontCache page rasterized at `FontSize * max(1, FontScale * k)` (else the smallest baked page above it,
    /// see `rasterFor`), shrunk back by `OversampleCompensationScale`, and falls back to its regular page when the bake has none. Layout
    /// does not change: Gum measures against the regular page at the nominal scale. 1 turns it off. The value must
    /// be finite and positive (anything else is ignored). An unchanged value keeps the revision.
    pub fn setTextScale(t: *Tree, k: f32) void {
        std.debug.assert(std.math.isFinite(k) and k > 0);
        if (!std.math.isFinite(k) or k <= 0 or t.text_scale == k) return;
        t.text_scale = k;
        t.changedPaintAll(); // layout measures against the regular font
    }

    /// Sets the camera zoom the draw list is emitted for: Gum's glyph placement snaps to screen pixels at the
    /// zoom (`BitmapFont.DrawTextLines`). Must be finite and positive (anything else is ignored). An unchanged
    /// value keeps the revision.
    pub fn setZoom(t: *Tree, z: f32) void {
        std.debug.assert(std.math.isFinite(z) and z > 0);
        if (!std.math.isFinite(z) or z <= 0 or t.zoom == z) return;
        t.zoom = z;
        t.changedPaintAll();
    }

    /// Maps the node's emitted subtree about a pivot in its laid-out rectangle.
    pub fn setPaintTransform(t: *Tree, n: *Node, transform: PaintTransform) error{InvalidArgument}!void {
        for ([_]f32{ transform.sx, transform.sy, transform.dx, transform.dy, transform.px, transform.py }) |v| {
            if (!std.math.isFinite(v)) return error.InvalidArgument;
        }
        if (transform.sx <= 0 or transform.sy <= 0) return error.InvalidArgument;
        if (std.meta.eql(n.paint_transform, transform)) return;
        n.paint_transform = transform;
        const laid_out = t.isLaidOut();
        t.rev = bumpRev(t.rev);
        if (laid_out) t.layout_key.?.rev = t.rev;
        t.markPaintSubtree(n);
    }

    fn markPaintSubtree(t: *Tree, n: *Node) void {
        if (t.paint_full) return;
        t.markPaint(n);
        for (n.children.items) |child| {
            if (t.paint_full) break;
            t.markPaintSubtree(child);
        }
    }

    /// True when the last layout used the current revision (no change since).
    pub fn isLaidOut(t: *const Tree) bool {
        const k = t.layout_key orelse return false;
        return k.rev == t.rev;
    }

    pub fn deinit(t: *Tree) void {
        const gpa = t.gpa;
        t.layout_dirty.deinit(gpa);
        t.paint_dirty.deinit(gpa);
        t.arena.deinit();
        t.scratch.deinit();
        gpa.destroy(t);
    }

    fn instantiate(t: *Tree, ei: u32, name: []const u8) Error!*Node {
        if (t.depth >= max_depth or t.nodes >= max_nodes) return error.LimitExceeded;
        t.depth += 1;
        defer t.depth -= 1;
        t.nodes += 1;
        const a = t.arena.allocator();
        const el = &t.data.elements[ei];
        const n = try a.create(Node);
        n.* = .{ .name = name, .elem = ei, .kind = el.root_kind };
        n.is_screen = isScreen(t.data, ei);
        if (n.is_screen) n.p = .{ .wu = 2, .hu = 2 };
        // A derived component also gets its base components' instances, base-most first, as Gum creates them
        // (a project need not list them with DefinedByBase). An instance the derived file lists again by name keeps
        // its first position.
        var count: usize = 0;
        var e: ?u32 = ei;
        while (e) |x| : (e = t.data.elements[x].base) count += t.data.elements[x].instances.len;
        var insts: std.ArrayList(*Node) = try .initCapacity(a, count);
        try t.instantiateChain(n, ei, &insts);
        n.insts = insts.items;
        try t.applyDefaults(n, ei);
        return n;
    }

    fn instantiateChain(t: *Tree, n: *Node, ei: u32, insts: *std.ArrayList(*Node)) Error!void {
        const el = &t.data.elements[ei];
        if (el.base) |b| try t.instantiateChain(n, b, insts);
        const a = t.arena.allocator();
        for (el.instances) |inst| {
            if (findIn(insts.items, inst.name) != null) continue;
            const c = try t.instantiate(inst.base, inst.name);
            c.parent = n;
            insts.appendAssumeCapacity(c);
            try n.children.append(a, c);
        }
    }

    fn findIn(nodes: []const *Node, name: []const u8) ?*Node {
        for (nodes) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    fn isScreen(d: *const data.Data, ei: u32) bool {
        return d.elements[ei].kind == .screen;
    }

    fn applyDefaults(t: *Tree, n: *Node, ei: u32) Error!void {
        const el = &t.data.elements[ei];
        if (el.base) |b| try t.applyDefaults(n, b);
        try t.applyState(n, &el.default);
    }

    fn findInst(n: *Node, name: []const u8) ?*Node {
        return findIn(n.insts, name);
    }

    /// Finds a descendant instance by a dotted path of instance names ("Row.Badge1"), or the root for "".
    pub fn find(t: *Tree, path: []const u8) ?*Node {
        var n = t.root;
        if (path.len == 0) return n;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |seg| n = findInst(n, seg) orelse return null;
        return n;
    }

    fn findExposure(t: *Tree, ei: u32, name: []const u8) ?data.Exposure {
        const el = &t.data.elements[ei];
        for (el.exposures) |x| if (std.mem.eql(u8, x.name, name)) return x;
        if (el.base) |b| return t.findExposure(b, name);
        return null;
    }

    fn reparent(t: *Tree, n: *Node, child_name: []const u8, parent_name: []const u8) Error!void {
        const child = findInst(n, child_name) orelse return error.UnknownInstance;
        const np = if (parent_name.len == 0) n else findInst(n, parent_name) orelse return error.UnknownInstance;
        var up: ?*Node = np;
        while (up) |a| : (up = a.parent) if (a == child) return error.Cyclic;
        if (child.parent == np) return; // Gum's Parent setter ignores the same parent: no touch, order kept
        t.touch();
        if (child.parent) |op| {
            for (op.children.items, 0..) |c, i| if (c == child) {
                _ = op.children.orderedRemove(i);
                break;
            };
        }
        child.parent = np;
        try np.children.append(t.arena.allocator(), child);
    }

    fn applyState(t: *Tree, n: *Node, state: *const data.State) Error!void {
        if (t.state_depth >= max_state_depth) return error.LimitExceeded;
        t.state_depth += 1;
        defer t.state_depth -= 1;
        // Parent variables run first, ordered by the index of their instance in the element's instance list
        // (`GetOrderedIndexForParentVariable`; stable, unknown instances first).
        const instances = t.data.elements[n.elem].instances;
        var rank: i32 = -1;
        while (rank < @as(i32, @intCast(instances.len))) : (rank += 1) {
            for (state.vars) |v| {
                if (!std.mem.eql(u8, v.name, "Parent") or v.inst.len == 0) continue;
                var idx: i32 = -1;
                for (instances, 0..) |inst, i| if (std.mem.eql(u8, inst.name, v.inst)) {
                    idx = @intCast(i);
                    break;
                };
                if (idx != rank) continue;
                try t.reparent(n, v.inst, v.value.asStr() orelse return error.TypeMismatch);
            }
        }
        for (state.vars) |v| {
            if (isStateVar(v.name) and !std.mem.eql(u8, v.name, "Parent")) try t.applyVar(n, v);
        }
        for (state.vars) |v| {
            if (!isStateVar(v.name) and !std.mem.eql(u8, v.name, "Parent")) try t.applyVar(n, v);
        }
    }

    fn isStateVar(name: []const u8) bool {
        const last = if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name[i + 1 ..] else name;
        return std.mem.endsWith(u8, last, "State");
    }

    fn applyVar(t: *Tree, n: *Node, v: data.Var) Error!void {
        if (v.inst.len != 0) {
            const c = findInst(n, v.inst) orelse return error.UnknownInstance;
            return t.set(c, v.name, v.value);
        }
        return t.set(n, v.name, v.value);
    }

    /// Sets a variable by name, as `GraphicalUiElement.SetProperty`: exposed names forward to the instance they
    /// expose, `Inst.Var` routes to a child, `<Category>State` applies a state, anything else is a property.
    /// Only a write that changes a value marks the tree changed, so a host may set the same value every frame
    /// without invalidating the layout or the draw list cache. A string value is copied when stored, so the caller's
    /// buffer is read during the call only.
    pub fn set(t: *Tree, n: *Node, name: []const u8, value: data.Value) Error!void {
        if (value == .none) return;
        if (t.findExposure(n.elem, name)) |x| {
            const c = findInst(n, x.inst) orelse return error.UnknownInstance;
            return t.set(c, x.var_name, value);
        }
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            const c = findInst(n, name[0..dot]) orelse return error.UnknownInstance;
            return t.set(c, name[dot + 1 ..], value);
        }
        if (data.Prop.parse(name)) |p| return t.setProp(n, p, value);
        if (std.mem.endsWith(u8, name, "State")) {
            const s = value.asStr() orelse return error.TypeMismatch;
            return t.setState(n, name[0 .. name.len - 5], s);
        }
        return error.UnknownVariable;
    }

    /// Applies the state `state` of `category` (empty category: an uncategorized state) to `n`.
    pub fn setState(t: *Tree, n: *Node, category: []const u8, state: []const u8) Error!void {
        var saw_cat = false;
        const found = try t.applyCategoryState(n, n.elem, category, state, &saw_cat);
        if (!found) return if (saw_cat) error.UnknownState else error.UnknownCategory;
    }

    fn applyCategoryState(t: *Tree, n: *Node, ei: u32, cat: []const u8, state: []const u8, saw_cat: *bool) Error!bool {
        const el = &t.data.elements[ei];
        var found = false;
        if (el.base) |b| found = try t.applyCategoryState(n, b, cat, state, saw_cat);
        for (el.categories) |*c| {
            if (!std.mem.eql(u8, c.name, cat)) continue;
            saw_cat.* = true;
            if (c.state(state)) |s| {
                try t.applyState(n, s);
                found = true;
            }
        }
        return found;
    }

    /// Gum Forms `FrameworkElement.IsEnabled`: applies `Enabled` / `Disabled` of the category named after each
    /// behavior of the element (`ButtonBehavior` -> `ButtonCategory`). Elements without a matching state are
    /// unaffected, as in Forms.
    pub fn setEnabled(t: *Tree, n: *Node, enabled: bool) Error!void {
        if (n.p.enabled != enabled) t.rev = bumpRev(t.rev); // input only: nothing moves or draws differently
        n.p.enabled = enabled;
        const state = if (enabled) "Enabled" else "Disabled";
        var ei: ?u32 = n.elem;
        while (ei) |e| : (ei = t.data.elements[e].base) {
            for (t.data.elements[e].behaviors) |bn| {
                const suffix = "Behavior";
                if (!std.mem.endsWith(u8, bn, suffix)) continue;
                var buf: [128]u8 = undefined;
                const cat = std.fmt.bufPrint(&buf, "{s}Category", .{bn[0 .. bn.len - suffix.len]}) catch continue;
                t.setState(n, cat, state) catch |err| switch (err) {
                    error.UnknownState, error.UnknownCategory => {},
                    else => return err,
                };
            }
        }
    }

    pub fn setFloat(t: *Tree, n: *Node, name: []const u8, v: f32) Error!void {
        return t.set(n, name, .{ .float = v });
    }

    pub fn setString(t: *Tree, n: *Node, name: []const u8, v: []const u8) Error!void {
        return t.set(n, name, .{ .str = v });
    }

    fn fl(v: data.Value) Error!f32 {
        return v.asFloat() orelse error.TypeMismatch;
    }
    fn optFl(v: data.Value) Error!?f32 {
        return v.asFloat() orelse error.TypeMismatch;
    }
    fn in(v: data.Value) Error!i32 {
        return v.asInt() orelse error.TypeMismatch;
    }
    fn u(v: data.Value) Error!u8 {
        const i = try in(v);
        return std.math.cast(u8, i) orelse error.TypeMismatch;
    }
    fn chan(v: data.Value) Error!u8 {
        return @intCast(std.math.clamp(try in(v), 0, 255));
    }
    fn bo(v: data.Value) Error!bool {
        return v.asBool() orelse error.TypeMismatch;
    }
    fn st(v: data.Value) Error![]const u8 {
        return v.asStr() orelse error.TypeMismatch;
    }

    fn setProp(t: *Tree, n: *Node, prop: data.Prop, v: data.Value) Error!void {
        const before = n.p;
        try t.writeProp(n, prop, v);
        if (propsEql(&before, &n.p)) return;
        switch (prop) {
            .Red, .Green, .Blue, .Alpha => t.changedPaint(n),
            .HasEvents, .ExposeChildrenEvents => t.rev = bumpRev(t.rev),
            .IsEnabled => {}, // `setEnabled` tracked it and the states it applied
            .Text => t.changedText(n),
            // Showing or hiding a node, or clipping, changes how many commands the list holds.
            .Visible, .ClipsChildren => {
                t.changedLayout(n);
                t.paint_full = true;
            },
            else => t.changedLayout(n),
        }
    }

    /// A text change moves nothing unless the node sizes itself to its text (RelativeToChildren on an axis).
    fn changedText(t: *Tree, n: *Node) void {
        if (n.p.wu == 4 or n.p.hu == 4) t.changedLayout(n) else t.changedPaint(n);
    }

    fn writeProp(t: *Tree, n: *Node, prop: data.Prop, v: data.Value) Error!void {
        const p = &n.p;
        switch (prop) {
            .X => p.x = try fl(v),
            .Y => p.y = try fl(v),
            .Width => p.w = try fl(v),
            .Height => p.h = try fl(v),
            .XUnits => p.xu = try u(v),
            .YUnits => p.yu = try u(v),
            .WidthUnits => p.wu = try u(v),
            .HeightUnits => p.hu = try u(v),
            .XOrigin => p.xo = try u(v),
            .YOrigin => p.yo = try u(v),
            .Rotation => p.rotation = try fl(v),
            .MinWidth => p.min_w = try optFl(v),
            .MaxWidth => p.max_w = try optFl(v),
            .MinHeight => p.min_h = try optFl(v),
            .MaxHeight => p.max_h = try optFl(v),
            .IgnoredByParentSize => p.ignored = try bo(v),
            .StackSpacing => p.spacing = try fl(v),
            .ChildrenLayout => p.layout = try u(v),
            .ClipsChildren => p.clips = try bo(v),
            .Visible => p.visible = try bo(v),
            .Red => p.r = try chan(v),
            .Green => p.g = try chan(v),
            .Blue => p.b = try chan(v),
            .Alpha => p.a = try chan(v),
            .SourceFile => {
                const s = try st(v);
                if (s.len == 0) {
                    p.source = "";
                } else {
                    // Point at the texture table's own key, which lives as long as the tree.
                    const key = t.tex_index.getKeyPtr(s) orelse return error.UnknownTexture;
                    p.source = key.*;
                }
            },
            .TextureAddress => p.tex_addr = try u(v),
            .TextureLeft => p.tex_l = try in(v),
            .TextureTop => p.tex_t = try in(v),
            .TextureWidth => p.tex_w = try in(v),
            .TextureHeight => p.tex_h = try in(v),
            .TextureWidthScale => p.tex_ws = try fl(v),
            .TextureHeightScale => p.tex_hs = try fl(v),
            .BorderScale => p.border_scale = try fl(v),
            .CustomFrameTextureCoordinateWidth => p.frame_w = try optFl(v),
            .Text => p.text = try t.storeText(n, try st(v)),
            .Font => p.font = try t.storeStr(p.font, try st(v)),
            .FontSize => p.font_size = try fl(v),
            .FontScale => p.font_scale = try fl(v),
            .IsBold => p.bold = try bo(v),
            .IsItalic => p.italic = try bo(v),
            .UseCustomFont => p.use_custom = try bo(v),
            .CustomFontFile => p.custom_font = try t.storeStr(p.custom_font, try st(v)),
            .OutlineThickness => p.outline = try in(v),
            .LineHeightMultiplier => p.line_mult = try fl(v),
            .HorizontalAlignment => p.halign = try u(v),
            .VerticalAlignment => p.valign = try u(v),
            .MaxNumberOfLines => p.max_lines = try in(v),
            .UseFontSmoothing => p.smooth = try bo(v),
            .HasEvents => p.has_events = try bo(v),
            .ExposeChildrenEvents => p.expose_children = try bo(v),
            .IsEnabled => try t.setEnabled(n, try bo(v)),
            // Parent is handled while applying a state; the rest have no runtime effect (the baker checks them).
            else => {},
        }
    }

    /// `p.text` for a new value: unchanged when equal, else a copy in the node's reusable buffer. It records the
    /// change itself, because `setProp`'s snapshot of `p.text` aliases the same buffer and cannot see a same-length one.
    fn storeText(t: *Tree, n: *Node, s: []const u8) Error![]const u8 {
        if (std.mem.eql(u8, n.p.text, s)) return n.p.text;
        if (s.len > n.text_buf.len) n.text_buf = try t.arena.allocator().alloc(u8, @max(s.len, 2 * n.text_buf.len, 16));
        @memcpy(n.text_buf[0..s.len], s);
        t.changedText(n);
        return n.text_buf[0..s.len];
    }

    /// A string property from a small set of values (font names): interned, so a state that toggles between
    /// two values allocates each once and the host's buffer is never kept.
    fn storeStr(t: *Tree, old: []const u8, s: []const u8) Error![]const u8 {
        if (std.mem.eql(u8, old, s)) return old;
        const a = t.arena.allocator();
        const e = try t.strings.getOrPut(a, s);
        if (!e.found_existing) e.key_ptr.* = try a.dupe(u8, s);
        return e.key_ptr.*;
    }

    /// Resolves the BMFont a text node uses (Gum's font cache naming, `BmfcSave.GetFontCacheFileNameFor`).
    pub fn fontFor(t: *Tree, n: *const Node, buf: []u8) error{ MissingFont, NameTooLong }!*const data.Font {
        const name = fontKey(&n.p, buf) catch return error.NameTooLong;
        const i = t.font_index.get(name) orelse return error.MissingFont;
        return &t.data.fonts[i];
    }

    /// The font a text node draws its glyphs from, with the scale that shrinks it back (Gum's
    /// `OversampleCompensationScale`). Measurement always uses `fontFor`; this differs from it only while a text
    /// scale is set. The raster size is `FontSize * max(1, FontScale * k)`: the page of exactly that size when the
    /// bake holds it (Gum's own choice), else the smallest baked page of the same font variant (family, outline,
    /// bold, italic, smoothing) at or above it, drawn at `FontSize / page size`. Without such a page, and for custom
    /// font files, the regular font stays (Gum does the same when a FontCache file is missing).
    pub fn rasterFor(t: *Tree, n: *const Node, regular: *const data.Font) Raster {
        const none: Raster = .{ .font = regular, .comp = 1 };
        const p = &n.p;
        if (t.text_scale == 1 or p.use_custom) return none;
        const raster = p.font_size * @max(@as(f32, 1), p.font_scale * t.text_scale);
        if (!(raster > 0) or !std.math.isFinite(raster)) return none;
        // `TextRuntime.OversamplingRegenerateThresholdPixels`: a raster under a pixel above the font size is not worth a new font.
        if (raster - p.font_size < 1) return none;
        var q = p.*;
        q.font_size = raster;
        var buf: [256]u8 = undefined;
        // The sorted pages of the variant cover the exact size too; the exact key is the fallback for a family the
        // size cannot be split from (a name starting with a digit).
        const vk = variantKey(&q, &buf) catch return none;
        if (t.font_sizes.get(vk)) |pages| {
            if (pageAtLeast(pages, raster)) |page| return .{ .font = &t.data.fonts[page.font], .comp = p.font_size / page.size };
        }
        const name = fontKey(&q, &buf) catch return none;
        const i = t.font_index.get(name) orelse return none;
        return .{ .font = &t.data.fonts[i], .comp = p.font_size / raster };
    }
};

/// A baked FontCache page: its size and its index in `Data.fonts`.
pub const FontPage = struct { size: f32, font: u32 };

/// Page-size slack, the baker's: `ceil(raster - 1e-4)` is the page it asks for.
const page_slack: f32 = 1e-4;

/// The first of `pages` (sorted by size) whose size is at least `raster`, or null.
pub fn pageAtLeast(pages: []const FontPage, raster: f32) ?FontPage {
    var lo: usize = 0;
    var hi: usize = pages.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pages[mid].size < raster - page_slack) lo = mid + 1 else hi = mid;
    }
    return if (lo < pages.len) pages[lo] else null;
}

/// See `Tree.rasterFor`.
pub const Raster = struct {
    font: *const data.Font,
    /// `FontSize / rasterFontSize`; 1 for the regular font.
    comp: f32,
};

/// Field-wise equality, strings by content.
fn propsEql(a: *const Props, b: *const Props) bool {
    const info = @typeInfo(Props).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const x = @field(a, name);
        const y = @field(b, name);
        if (F == []const u8) {
            if (!std.mem.eql(u8, x, y)) return false;
        } else if (!std.meta.eql(x, y)) return false;
    }
    return true;
}

fn fmtSize(w: *std.Io.Writer, v: f32) !void {
    // "0.###" invariant format
    const r = @round(v * 1000) / 1000;
    if (r == @floor(r)) {
        try w.print("{d}", .{data.sat(i64, r, 1e15)});
    } else {
        var tmp: [32]u8 = undefined;
        var s = std.fmt.bufPrint(&tmp, "{d:.3}", .{r}) catch return error.WriteFailed;
        while (s.len > 0 and s[s.len - 1] == '0') s = s[0 .. s.len - 1];
        try w.writeAll(s);
    }
}

/// Font cache path for a text node's properties, e.g. `FontCache/Font13AlegreyaSans-Black_ttf_o1.fnt`.
pub fn fontKey(p: *const Props, buf: []u8) ![]const u8 {
    if (p.use_custom and p.custom_font.len != 0) return p.custom_font;
    var w = std.Io.Writer.fixed(buf);
    try writeKey(&w, p, true);
    return w.buffered();
}

/// `fontKey` without the size (`FontCache/FontAlegreyaSans-Black_ttf_o1.fnt`): what all pages of one font variant share.
pub fn variantKey(p: *const Props, buf: []u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try writeKey(&w, p, false);
    return w.buffered();
}

fn writeKey(w: *std.Io.Writer, p: *const Props, with_size: bool) !void {
    try w.writeAll("FontCache/Font");
    if (with_size) try fmtSize(w, p.font_size);
    const from_file = std.mem.endsWith(u8, p.font, ".ttf") or std.mem.indexOfScalar(u8, p.font, '/') != null;
    var base = p.font;
    if (from_file) {
        if (std.mem.lastIndexOfAny(u8, base, "/\\")) |i| base = base[i + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| base = base[0..i];
    }
    for (base) |c| try w.writeByte(if (c == ' ') '_' else c);
    if (from_file) try w.writeAll("_ttf");
    if (p.outline != 0) try w.print("_o{d}", .{p.outline});
    if (!p.smooth) try w.writeAll("_noSmooth");
    if (p.italic) try w.writeAll("_Italic");
    if (p.bold) try w.writeAll("_Bold");
    try w.writeAll(".fnt");
}

test "font cache key" {
    var buf: [256]u8 = undefined;
    var p: Props = .{ .font = "Fonts/AlegreyaSans-Black.ttf", .font_size = 13, .outline = 1 };
    try std.testing.expectEqualStrings("FontCache/Font13AlegreyaSans-Black_ttf_o1.fnt", try fontKey(&p, &buf));
    p = .{ .font = "Fonts/LiberationSans-Regular.ttf", .font_size = 12.5, .bold = true, .italic = true, .smooth = false };
    try std.testing.expectEqualStrings("FontCache/Font12.5LiberationSans-Regular_ttf_noSmooth_Italic_Bold.fnt", try fontKey(&p, &buf));
    p = .{ .font = "Arial", .font_size = 18 };
    try std.testing.expectEqualStrings("FontCache/Font18Arial.fnt", try fontKey(&p, &buf));
}

fn testData() data.Data {
    const D = struct {
        const std_vars = [_]data.Var{
            .{ .inst = "", .name = "Width", .prop = .Width, .value = .{ .float = 150 } },
        };
        const comp_vars = [_]data.Var{
            .{ .inst = "A", .name = "Parent", .prop = .Parent, .value = .{ .str = "Row" } },
            .{ .inst = "B", .name = "Parent", .prop = .Parent, .value = .{ .str = "Row" } },
            .{ .inst = "A", .name = "Width", .prop = .Width, .value = .{ .float = 10 } },
            .{ .inst = "", .name = "SelState", .prop = null, .value = .{ .str = "Off" } },
        };
        const on = [_]data.Var{.{ .inst = "A", .name = "Width", .prop = .Width, .value = .{ .float = 77 } }};
        const off = [_]data.Var{.{ .inst = "A", .name = "Width", .prop = .Width, .value = .{ .float = 5 } }};
        const states = [_]data.State{ .{ .name = "On", .vars = &on }, .{ .name = "Off", .vars = &off } };
        const cats = [_]data.Category{.{ .name = "Sel", .states = &states }};
        const insts = [_]data.Instance{ .{ .name = "Row", .base = 0 }, .{ .name = "A", .base = 0 }, .{ .name = "B", .base = 0 } };
        const exps = [_]data.Exposure{.{ .name = "AWidth", .inst = "A", .var_name = "Width" }};
        const elements = [_]data.Element{
            .{ .name = "Container", .kind = .container, .default = .{ .vars = &std_vars } },
            .{ .name = "Comp", .kind = .component, .base = 0, .default = .{ .vars = &comp_vars }, .categories = &cats, .instances = &insts, .exposures = &exps },
        };
    };
    return .{ .elements = &D.elements };
}

test "instantiate, parent vars, states and exposed variables" {
    const d = testData();
    const t = try Tree.init(std.testing.allocator, &d, "Comp");
    defer t.deinit();
    // Row is the only root child; A and B moved under it in variable order
    try std.testing.expectEqual(@as(usize, 1), t.root.children.items.len);
    const row = t.find("Row").?;
    try std.testing.expectEqual(@as(usize, 2), row.children.items.len);
    try std.testing.expectEqualStrings("A", row.children.items[0].name);
    try std.testing.expectEqual(@as(f32, 150), row.p.w);
    // SelState=Off ran before the plain Width=10, which therefore wins
    try std.testing.expectEqual(@as(f32, 10), t.find("A").?.p.w);
    try t.setState(t.root, "Sel", "On");
    try std.testing.expectEqual(@as(f32, 77), t.find("A").?.p.w);
    try t.setFloat(t.root, "AWidth", 33);
    try std.testing.expectEqual(@as(f32, 33), t.find("A").?.p.w);
    try std.testing.expectError(error.UnknownState, t.setState(t.root, "Sel", "Nope"));
    try std.testing.expectError(error.UnknownCategory, t.setState(t.root, "Nope", "On"));
    try std.testing.expectError(error.UnknownVariable, t.set(t.root, "Bogus", .{ .int = 1 }));
}

test "IsEnabled applies the Disabled state of the behavior category" {
    const D = struct {
        const std_vars = [_]data.Var{.{ .inst = "", .name = "Width", .prop = .Width, .value = .{ .float = 150 } }};
        const on = [_]data.Var{.{ .inst = "Box", .name = "Alpha", .prop = .Alpha, .value = .{ .int = 255 } }};
        const off = [_]data.Var{.{ .inst = "Box", .name = "Alpha", .prop = .Alpha, .value = .{ .int = 140 } }};
        const states = [_]data.State{ .{ .name = "Enabled", .vars = &on }, .{ .name = "Disabled", .vars = &off } };
        const cats = [_]data.Category{.{ .name = "ButtonCategory", .states = &states }};
        const insts = [_]data.Instance{.{ .name = "Box", .base = 0 }};
        const btn_vars = [_]data.Var{};
        const screen_insts = [_]data.Instance{ .{ .name = "On", .base = 1 }, .{ .name = "Off", .base = 1 } };
        const screen_vars = [_]data.Var{.{ .inst = "Off", .name = "IsEnabled", .prop = .IsEnabled, .value = .{ .boolean = false } }};
        const elements = [_]data.Element{
            .{ .name = "Container", .kind = .container, .default = .{ .vars = &std_vars } },
            .{ .name = "Btn", .kind = .component, .base = 0, .default = .{ .vars = &btn_vars }, .categories = &cats, .instances = &insts, .behaviors = &.{"ButtonBehavior"} },
            .{ .name = "S", .kind = .screen, .default = .{ .vars = &screen_vars }, .instances = &screen_insts },
        };
    };
    const d: data.Data = .{ .elements = &D.elements };
    const t = try Tree.init(std.testing.allocator, &d, "S");
    defer t.deinit();
    try std.testing.expectEqual(@as(u8, 255), t.find("On.Box").?.p.a);
    try std.testing.expectEqual(@as(u8, 140), t.find("Off.Box").?.p.a);
    try t.set(t.find("Off").?, "IsEnabled", .{ .boolean = true });
    try std.testing.expectEqual(@as(u8, 255), t.find("Off.Box").?.p.a);
}
