//! An instantiated document with stable public IDs and reusable runtime item storage.
const paint = @import("paint.zig");
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const text = @import("gk_ui_text_api");
const draw = @import("draw.zig");
const transition = @import("transition.zig");
const motion_bind = @import("motion_bind.zig");
const clip = @import("clip.zig");
const text_fx = @import("text_fx.zig");
const node_material = @import("node_material.zig");
const Allocator = std.mem.Allocator;
/// The high 32 bits store a generation. Authored nodes use generation zero.
pub const Id = u64;
pub const Index = u32;
/// `MaskDepth`: soft masks nest deeper than `draw.max_mask_depth`.
pub const Error = error{ OutOfMemory, UnknownElement, UnknownNode, UnknownState, InvalidProperty, InvalidValue, ExpansionLimit, BindingCapacity, MaskDepth };

pub const TextureRegistryError = error{ OutOfMemory, TextureIdOverflow, InvalidTexture, DuplicateTexture, UnknownTexture, TextureInUse };

const RuntimeTexture = struct {
    name: []const u8,
    bounds: [4]u32,
    /// Registered as a region of a larger texture (an atlas entry), which a tiled sprite cannot repeat.
    region: bool,
};

/// A draw-time change to a node and its subtree: scale, move, turn and tint without laying the screen out again
/// (`Tree.setPaintTransform`, `setPaintChannels`). Hit testing follows it. The default changes nothing.
pub const PaintTransform = struct {
    /// Horizontal scale. Must not be zero.
    sx: f32 = 1,
    /// Vertical scale. Must not be zero.
    sy: f32 = 1,
    /// Horizontal move in canvas pixels.
    dx: f32 = 0,
    /// Vertical move in canvas pixels.
    dy: f32 = 0,
    /// The one pivot of a paint transform: scale and turn both happen about this point, 0..1 from the left and top of the
    /// node, not mirrored in RTL. The authored `rotation` still turns about the authored pivot. When null, scale is about the
    /// centre of the node and the turn is about the node's authored pivot, so set it whenever the transform scales and turns.
    pivot: ?[2]f32 = null,
    /// Degrees counterclockwise around the node pivot, added to its authored rotation.
    rotation: f32 = 0,
    /// Stretch `sx` and `sy` along the parent's axes instead of the node's own. When false (the default) the scale turns
    /// with the node, so a turned card squashes along its own tilted edges. When true the stretch stays on the parent's
    /// horizontal and vertical while the node is turned: a tilted card that squashes on landing goes flat against the
    /// parent's floor, and the turn and the stretch together shear it. A node that is not turned draws the same either
    /// way. The stretch is about the paint pivot when it is set, otherwise about the node's centre after the turn.
    parent_axes: bool = false,
    /// Multiply the subtree color, including coverage alpha.
    tint: draw.Color = .white,
};

pub const Constraint = struct {
    available: [2]f32,
    definite: [2]bool = .{ true, true },
    forced: [2]?f32 = .{ null, null },
};

/// The plural form a text shows when the game names none: `other`, the last of CLDR's six categories (zero, one, two,
/// few, many, other).
pub const default_text_form: u8 = 5;

pub const Localize = struct {
    ptr: *anyopaque,
    lookup: *const fn (*anyopaque, []const u8) []const u8,
    /// Return a validated GKRT template that stays valid until the next locale change,
    /// or null to use the baked source.
    lookupRich: ?*const fn (*anyopaque, []const u8) ?[]const u8 = null,
    /// Like `lookupRich` for a plural key: the template of one form (a CLDR category index, 0 to 5). Used for a text
    /// whose arguments were set with a form other than `default_text_form`; without it every text uses `lookupRich`.
    lookupRichForm: ?*const fn (*anyopaque, []const u8, u8) ?[]const u8 = null,
};

pub const Node = struct {
    p: schema.Node,
    parent: ?Index,
    first: ?Index = null,
    last: ?Index = null,
    next: ?Index = null,
    prev: ?Index = null,
    position_offset: [2]f32 = .{ 0, 0 },
    /// One bit per property (`@intFromEnum`) set through the public write path, for hot reload carry-over.
    written: u64 = 0,
    generation: u32 = 0,
    item_root: ?Index = null,
    component: ?u32 = null,
    state_doc: ?u32 = null,
    base_record: u32 = 0,
    base_id: Index = 0,
    texture: ?draw.TextureId = null,
    /// The rect list `Tree.setRects` gave the node, borrowed from the caller.
    rects: []const draw.RectFill = &.{},
    // ---- materials (M5; `node_material.zig` owns these three fields and `Tree.material_blocks`) ----
    /// The node's material: a one-based index in `Model.materials`, zero for none.
    material: u16 = 0,
    /// The node's own copy of its material's parameter block: an index in `Tree.material_blocks`, `node_material.no_slot`
    /// for none. Out of line, so a node without a material does not carry 64 bytes.
    material_slot: u16 = node_material.no_slot,
    /// One-based index of this node's entry in the emit cache's material table; zero unless its sprite drew with one.
    material_entry: u16 = 0,
    // ---- end materials ----
    rect: draw.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    own_ink: paint.Ink = .{},
    subtree_ink: paint.Ink = .{},
    /// This node or a visible descendant has hit padding (see `hit.zig`).
    hit_padded: bool = false,
    ink_dirty: bool = true,
    text_dirty: bool = true,
    text_block: ?TextBlock = null,
    patch_revision: u64 = 0,
    patch_scope: paint.PatchScope = .covered,
    allocation: ?f32 = null,
    measured: [2]f32 = .{ 0, 0 },
    measure_key: ?Constraint = null,
    fit_text_width: ?f32 = null,
    layout_key: ?Constraint = null,
    measure_dirty: bool = true,
    arrange_dirty: bool = true,
    queued: bool = false,
    paint_queued: bool = false,
    paint_subtree: bool = false,
    paint_skipped: bool = false,
    paint: PaintTransform = .{},
    paint_geometry_dirty: bool = false,
    table_slot: u16 = 0,
    enclosing_slot: u16 = 0,
    table_subtree: bool = false,
    table_clip: bool = false,
    table_rotated: bool = false,
    table_nine: bool = false,
    table_nested: bool = false,
    table_scroll_margin: bool = false,
    /// One-based index of this node's entry in the emit cache's mask table; zero unless it is an emitted mask.
    mask_entry: u16 = 0,
    cmd_begin: u32 = 0,
    cmd_self_end: u32 = 0,
    cmd_end: u32 = 0,
    style: ?text.StyleId = null,
    reserved_text: ?text.ReserveLayout = null,
    text_cache: [2]?TextEntry = .{ null, null },
    /// Text FX (`text_fx.zig`): how the effects of this text stood at its last emission, and when it first drew.
    fx_state: text_fx.State = .none,
    fx_started: bool = false,
    fx_start: f64 = 0,
    text_args: ?*TextArgs = null,
    owned_strings: [4]std.ArrayList(u8) = @splat(.empty),

    pub const TextBlock = struct {
        id: text.LayoutId,
        x: f32,
        y: f32,
        em: f32 = 0,
        sdf_base: f32 = 0,
        line_alignment: LineAlignment = .none,
        rich_wire: ?[]const u8 = null,

        pub fn glyphRect(block: TextBlock, glyph: text.Glyph, offset: f32) draw.Rect {
            return .{ .x = block.x + offset + glyph.dst.x, .y = block.y + glyph.dst.y, .w = glyph.dst.w, .h = glyph.dst.h };
        }

        pub fn lines(block: TextBlock, engine: text.Engine) []const text.Line {
            return if (block.line_alignment != .none) engine.lines(block.id) else &.{};
        }

        pub fn cursor(block: TextBlock, engine: text.Engine) LineCursor {
            return .{ .lines = block.lines(engine), .alignment = block.line_alignment };
        }

        pub const LineAlignment = union(enum) {
            none,
            wrapped_overflow,
            unwrapped: struct { spare: f32, halign: text.HAlign },

            pub fn offset(alignment: LineAlignment, line: text.Line) f32 {
                return switch (alignment) {
                    .none => 0,
                    .wrapped_overflow => @min(0, line.inset),
                    .unwrapped => |value| text.lineInset(value.spare, line.direction, value.halign),
                };
            }
        };

        const LineCursor = struct {
            lines: []const text.Line,
            alignment: LineAlignment,

            pub fn offset(c: *LineCursor, index: usize, comptime end_field: enum { glyph_end, link_end }) f32 {
                while (c.lines.len != 0 and index >= @field(c.lines[0], @tagName(end_field))) {
                    c.lines = c.lines[1..];
                }
                return if (c.lines.len != 0) c.alignment.offset(c.lines[0]) else 0;
            }
        };
    };

    const TextArgs = struct {
        table: text.rich.Arguments = @splat(null),
        bytes: std.ArrayList(u8) = .empty,
        /// The plural form the key's template is looked up for.
        form: u8 = default_text_form,
    };

    const TextEntry = struct { width: ?f32, layout: text.Layout, rich_wire: ?[]const u8 = null };

    pub fn boundary(n: *const Node) bool {
        return independent(n.p.size.w) and independent(n.p.size.h);
    }

    fn independent(size: schema.AxisSize) bool {
        return switch (size) {
            .px, .percent, .parent, .fill, .fill_weight => true,
            else => false,
        };
    }
};

const RichScratch = struct {
    bytes: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(text.StyleRun) = .empty,
    styles: std.ArrayList(text.RichStyle) = .empty,
    style_lookup: std.ArrayList(u32) = .empty,
    objects: std.ArrayList(text.Object) = .empty,
    links: std.ArrayList([]const u8) = .empty,
    slots: std.ArrayList(text.rich.Slot) = .empty,

    fn deinit(s: *RichScratch, a: Allocator) void {
        inline for (@typeInfo(RichScratch).@"struct".field_names) |field| @field(s, field).deinit(a);
    }

    fn buffers(s: *RichScratch, a: Allocator, cap: text.rich.Capacity, substitute: bool) Allocator.Error!text.rich.Buffers {
        if (substitute) {
            try s.bytes.resize(a, cap.text);
            try s.style_lookup.resize(a, std.math.mul(usize, cap.styles, 2) catch return error.OutOfMemory);
        }
        inline for (.{ "runs", "styles", "objects", "links", "slots" }) |field|
            try @field(s, field).resize(a, @field(cap, field));
        return .{
            .text = s.bytes.items,
            .runs = s.runs.items,
            .styles = s.styles.items,
            .style_lookup = s.style_lookup.items,
            .objects = s.objects.items,
            .links = s.links.items,
            .slots = s.slots.items,
            .stack = &.{},
        };
    }
};

var next_identity: std.atomic.Value(u32) = .init(1);

pub const Tree = struct {
    a: Allocator,
    model: uib.Model,
    document: uib.Document,
    runtime_textures: std.ArrayList(?RuntimeTexture) = .empty,
    /// The parameter blocks of the nodes with a material (`Node.material_slot`); grows only when an item pool grows.
    material_blocks: std.ArrayList([16]u32) = .empty,
    document_index: u32,
    nodes: []Node,
    engine: ?text.Engine,
    localize: ?Localize = null,
    rich_wire_scratch: std.ArrayList(u8) = .empty,
    rich_decode: RichScratch = .{},
    rich_substitute: RichScratch = .{},
    language: []const u8 = "",
    identity: u32,
    revision: u64 = 1,
    layout_revision: u64 = 0,
    layout_dirty: std.ArrayList(Index) = .empty,
    paint_dirty: std.ArrayList(Index) = .empty,
    paint_full: bool = true,
    emit_epoch: u64 = 0,
    laid_out: bool = false,
    view: ?View = null,
    scale: f32 = 1,
    /// Resolved canvas extent before safe insets and zoom.
    reference: [2]f32 = .{ 0, 0 },
    sprite_unit_scale: f64 = 1,
    letterboxed: bool = true,
    has_safe_area_bleed: bool = false,
    state_writes: std.ArrayList(Write) = .empty,
    /// Set by hot reload (`HotReload.add`): remember state selections. Off, selecting never allocates for the record.
    remember: bool = false,
    /// Last state selected through the public write path per authored node and category, oldest first (only while
    /// `remember`). Names borrow the model. Hot reload replays them; a failed append only loses the carry-over.
    selections: std.ArrayList(Selected) = .empty,
    /// Running state-change tweens, oldest first. Allocated once when the model declares a transition.
    tweens: []transition.Slot = &.{},
    tween_len: usize = 0,
    /// Text effects: the game's registry (null draws every `<fx>` plain and costs nothing), the UI clock they read
    /// (the sum of the positive steps), the reduced-motion switch and the per-text transform scratch.
    text_fx: ?*const text_fx.Registry = null,
    fx_clock: f64 = 0,
    /// When set, a text's effects start at this time instead of the clock at its first draw (`setFxStart`).
    fx_start_at: ?f64 = null,
    /// Texts whose effects were live at their last emission. An upper bound the scan in `touchTextFx` corrects; zero
    /// lets `step` skip the node table.
    fx_live: u32 = 0,
    fx_reduced_motion: bool = false,
    fx_scratch: std.ArrayList(text_fx.GlyphXform) = .empty,
    fx_stats: text_fx.Stats = .{},
    /// Motions bound to node properties (`bindMotion`), oldest first. Empty until `reserveMotionBinds` sizes it.
    binds: []motion_bind.Bind = &.{},
    bind_len: usize = 0,
    /// Clip players and their events (clip.zig). Allocated once when the model has a clip; empty otherwise.
    clips: clip.Table = .{},
    base_values: BaseValues,
    pending: std.ArrayList(schema.Node) = .empty,
    pending_ids: std.ArrayList(Index) = .empty,
    pending_index: []?usize,
    node_capacity: usize,
    pending_capacity: usize,
    static_count: Index,
    max_nodes: usize,
    components: std.AutoHashMapUnmanaged(u32, Pool) = .empty,

    pub const Selected = struct { node: Index, category: []const u8, name: []const u8 };

    const Pool = struct {
        template: *Tree,
        free: ?Index = null,
        free_last: ?Index = null,
        available: usize = 0,
        height: usize,
    };

    pub const View = struct {
        /// Design resolution for letterbox and scale_with_screen_size unless it declares a reference_resolution.
        /// Ignored by constant_pixel_size and constant_physical_size.
        reference: [2]f32,
        pixels: [2]f32,
        zoom: f32 = 1,
        /// Left, top, right, bottom in device pixels.
        safe: [4]f32 = .{ 0, 0, 0, 0 },
        rtl: bool = false,
        /// Set by a host that supplies an explicit text direction, including LTR.
        text_direction: ?text.Direction = null,
        /// A host override takes precedence over the document's scaler.
        scaler: ?schema.CanvasScaler = null,
        /// Drawable pixels per inch, when available.
        screen_dpi: ?f32 = null,

        pub fn textDirection(view: View) ?text.Direction {
            return view.text_direction orelse if (view.rtl) @as(?text.Direction, .rtl) else null;
        }
    };

    /// The model and engine must outlive the tree.
    pub fn init(a: Allocator, model: uib.Model, name: []const u8, engine: ?text.Engine) Error!Tree {
        return initWithLimit(a, model, name, engine, null);
    }

    pub fn initWithLimit(a: Allocator, model: uib.Model, name: []const u8, engine: ?text.Engine, maximum: ?u32) Error!Tree {
        const doc = for (model.documents, 0..) |d, i| {
            if (schema.eql(name, d.name)) break @as(u32, @intCast(i));
        } else return error.UnknownElement;
        return initDocument(a, model, doc, engine, maximum);
    }

    pub fn initDocument(a: Allocator, model: uib.Model, doc: u32, engine: ?text.Engine, maximum: ?u32) Error!Tree {
        return initWith(a, model, doc, engine, maximum, true);
    }

    fn initWith(a: Allocator, model: uib.Model, doc: u32, engine: ?text.Engine, maximum: ?u32, with_tweens: bool) Error!Tree {
        if (doc >= model.documents.len) return error.UnknownElement;
        const count = uib.countInstancesWithLimit(a, model, doc, null, maximum) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValidationLimit => return error.ExpansionLimit,
            else => return error.InvalidValue,
        };
        const nodes = try a.alloc(Node, count);
        errdefer a.free(nodes);
        var base_values: BaseValues = .empty;
        errdefer base_values.deinit(a);
        var blocks: std.ArrayList([16]u32) = .empty;
        errdefer blocks.deinit(a);
        {
            var build: Builder = .{ .a = a, .model = model, .nodes = nodes, .base_values = &base_values, .keep_base = hasStateDefaults(model), .blocks = &blocks };
            defer build.writes.deinit(a);
            _ = try build.instantiate(model.documents[doc].root, doc, null, null, 0);
            if (build.len != nodes.len) return error.ExpansionLimit;
            const indices = try a.alloc(Index, nodes.len);
            defer a.free(indices);
            var next: Index = 0;
            try build.order(0, indices, &next, 0);
            for (nodes) |*n| {
                n.parent = remap(indices, n.parent);
                n.first = remap(indices, n.first);
                n.last = remap(indices, n.last);
                n.next = remap(indices, n.next);
                n.prev = remap(indices, n.prev);
                n.texture = textureId(model, &.{}, n.p);
                try validateProperties(n.p, textureBounds(model, &.{}, n.texture), false);
            }
            for (indices, 0..) |*destination, i| {
                while (destination.* != i) {
                    const j = destination.*;
                    std.mem.swap(Node, &nodes[i], &nodes[j]);
                    std.mem.swap(Index, destination, &indices[j]);
                }
            }
            for (nodes, 0..) |n, i| {
                if (n.p.mask and maskDepth(nodes, @intCast(i)) > draw.max_mask_depth) return maskTooDeep(n.p.name);
            }
        }
        const pending_index = try a.alloc(?usize, nodes.len);
        @memset(pending_index, null);
        errdefer a.free(pending_index);
        const tweens: []transition.Slot = if (with_tweens and transition.declared(model))
            try a.alloc(transition.Slot, transition.capacity(nodes.len))
        else
            &.{};
        errdefer if (tweens.len != 0) a.free(tweens);
        var clips: clip.Table = if (with_tweens) try clip.Table.init(a, model) else .{};
        errdefer clips.deinit(a);
        var t: Tree = .{
            .a = a,
            .model = model,
            .document = model.documents[doc],
            .document_index = doc,
            .nodes = nodes,
            .engine = engine,
            .identity = next_identity.fetchAdd(1, .monotonic),
            .pending_index = pending_index,
            .tweens = tweens,
            .clips = clips,
            .base_values = base_values,
            .material_blocks = blocks,
            .node_capacity = nodes.len,
            .pending_capacity = nodes.len,
            .static_count = @intCast(nodes.len),
            .max_nodes = uib.instanceLimit(model, maximum),
        };
        try t.layout_dirty.ensureTotalCapacity(a, nodes.len);
        errdefer t.layout_dirty.deinit(a);
        try t.paint_dirty.ensureTotalCapacity(a, nodes.len);
        return t;
    }

    pub fn deinit(t: *Tree) void {
        for (t.nodes) |*n| {
            t.invalidateText(n);
            for (&n.owned_strings) |*buffer| buffer.deinit(t.a);
            if (n.text_args) |args| {
                args.bytes.deinit(t.a);
                t.a.destroy(args);
            }
        }
        for (t.runtime_textures.items) |entry| if (entry) |texture| t.a.free(texture.name);
        t.runtime_textures.deinit(t.a);
        t.material_blocks.deinit(t.a);
        t.fx_scratch.deinit(t.a);
        t.rich_wire_scratch.deinit(t.a);
        t.rich_decode.deinit(t.a);
        t.rich_substitute.deinit(t.a);
        var pools = t.components.valueIterator();
        while (pools.next()) |pool| {
            pool.template.deinit();
            t.a.destroy(pool.template);
        }
        t.components.deinit(t.a);
        t.a.free(t.nodes.ptr[0..t.node_capacity]);
        t.a.free(t.pending_index.ptr[0..t.pending_capacity]);
        t.pending.deinit(t.a);
        t.pending_ids.deinit(t.a);
        t.state_writes.deinit(t.a);
        t.selections.deinit(t.a);
        if (t.tweens.len != 0) t.a.free(t.tweens);
        t.unbindMotions();
        if (t.binds.len != 0) t.a.free(t.binds);
        t.clips.deinit(t.a);
        t.base_values.deinit(t.a);
        t.layout_dirty.deinit(t.a);
        t.paint_dirty.deinit(t.a);
        t.* = undefined;
    }

    pub fn find(t: *const Tree, path: []const u8) ?Id {
        return t.findFrom(0, path);
    }

    /// At each path segment, authored children take precedence over appended items.
    pub fn findFrom(t: *const Tree, root: Id, path: []const u8) ?Id {
        const index = findIn(t.nodes, t.slot(root) orelse return null, path, false) orelse return null;
        return t.publicId(index);
    }

    pub fn slot(t: *const Tree, id: Id) ?Index {
        const index: Index = @truncate(id);
        const generation: u32 = @intCast(id >> 32);
        if (generation == 0) return if (index < t.static_count) index else null;
        if (index >= t.nodes.len) return null;
        const node = &t.nodes[index];
        return if (node.item_root != null and node.generation == generation) index else null;
    }

    pub fn publicId(t: *const Tree, index: Index) Id {
        std.debug.assert(index < t.static_count or t.nodes[index].item_root != null);
        return (@as(Id, t.nodes[index].generation) << 32) | index;
    }

    /// The returned pointer can be invalidated by reserve or addItem.
    pub fn readNode(t: *const Tree, id: Id) ?*const Node {
        return &t.nodes[t.slot(id) orelse return null];
    }

    /// Indices from generated component bindings are relative to the expanded component root.
    pub fn itemNode(t: *const Tree, item: Id, index: Index) Error!Id {
        const root = t.slot(item) orelse return error.UnknownNode;
        const component = t.nodes[root].component orelse return error.UnknownNode;
        if (index >= t.components.get(component).?.template.nodes.len) return error.UnknownNode;
        return t.publicId(root + index);
    }

    fn componentIndex(t: *const Tree, name: []const u8) Error!u32 {
        return for (t.model.documents, 0..) |d, i| {
            if (d.kind == .component and schema.eql(d.name, name)) break @as(u32, @intCast(i));
        } else return error.UnknownElement;
    }

    fn poolFor(t: *Tree, doc: u32) Error!*Pool {
        if (doc >= t.model.documents.len or t.model.documents[doc].kind != .component) return error.UnknownElement;
        if (t.components.getPtr(doc)) |pool| return pool;
        const template = try t.a.create(Tree);
        errdefer t.a.destroy(template);
        template.* = try initWith(t.a, t.model, doc, null, @intCast(t.max_nodes), false);
        errdefer template.deinit();
        var height: usize = 0;
        for (template.nodes) |node| {
            var depth: usize = 1;
            var parent = node.parent;
            while (parent) |index| : (parent = template.nodes[index].parent) depth += 1;
            height = @max(height, depth);
        }
        try t.components.put(t.a, doc, .{ .template = template, .height = height });
        return t.components.getPtr(doc).?;
    }

    /// Ensure at least count detached items of this type are available.
    pub fn reserve(t: *Tree, component: []const u8, count: usize) Error!void {
        try t.reserveDocument(try t.componentIndex(component), count);
    }

    pub fn reserveDocument(t: *Tree, doc: u32, count: usize) Error!void {
        if (count == 0) return;
        try t.reservePool(try t.poolFor(doc), count);
    }

    fn reservePool(t: *Tree, pool: *Pool, count: usize) Error!void {
        if (pool.available >= count) return;
        const width = pool.template.nodes.len;
        const additional = count - pool.available;
        if (additional > (t.max_nodes - t.nodes.len) / width) return error.ExpansionLimit;
        const total = t.nodes.len + additional * width;
        try t.layout_dirty.ensureTotalCapacity(t.a, total);
        try t.paint_dirty.ensureTotalCapacity(t.a, total);
        if (t.tweens.len != 0) try t.reserveTransitions(transition.capacity(total));
        try node_material.reserve(t, pool.template, additional);
        if (total > t.pending_capacity) {
            const pending = try t.a.realloc(t.pending_index.ptr[0..t.pending_capacity], total);
            t.pending_index = pending[0..t.nodes.len];
            t.pending_capacity = pending.len;
        }
        if (total > t.node_capacity) {
            const nodes = try t.a.realloc(t.nodes.ptr[0..t.node_capacity], total);
            t.nodes = nodes[0..t.nodes.len];
            t.node_capacity = nodes.len;
        }
        @memset(t.pending_index.ptr[t.nodes.len..total], null);
        t.pending_index = t.pending_index.ptr[0..total];
        while (t.nodes.len < total) {
            const root: Index = @intCast(t.nodes.len);
            t.nodes = t.nodes.ptr[0 .. root + width];
            for (t.nodes[root..]) |*node| node.* = .{ .p = .{ .name = "" }, .parent = null };
            node_material.assign(t, pool.template, root);
            t.enqueueFree(pool, root);
        }
    }

    fn enqueueFree(t: *Tree, pool: *Pool, root: Index) void {
        t.nodes[root].next = null;
        if (pool.free_last) |last| t.nodes[last].next = root else pool.free = root;
        pool.free_last = root;
        pool.available += 1;
    }

    /// Append an instance to the parent's child list and return its fresh public root ID.
    pub fn addItem(t: *Tree, parent: Id, component: []const u8) Error!Id {
        return t.addDocument(parent, try t.componentIndex(component));
    }

    pub fn addDocument(t: *Tree, parent: Id, doc: u32) Error!Id {
        const target = t.slot(parent) orelse return error.UnknownNode;
        const pool = try t.poolFor(doc);
        var depth: usize = 0;
        var ancestor: ?Index = target;
        while (ancestor) |index| : (ancestor = t.nodes[index].parent) depth += 1;
        const template = pool.template;
        if (depth + pool.height > depth_limit) return error.ExpansionLimit;
        try t.reservePool(pool, 1);
        const root = pool.free.?;
        pool.free = t.nodes[root].next;
        if (pool.free == null) pool.free_last = null;
        pool.available -= 1;
        const previous = t.nodes[root].generation;
        const generation = if (previous == std.math.maxInt(u32)) 1 else previous + 1;
        for (template.nodes, t.nodes[root..][0..template.nodes.len]) |base, *node| {
            const strings = node.owned_strings;
            const args = node.text_args;
            const reserved_text = node.reserved_text;
            const material_slot = node.material_slot;
            node.* = base;
            node.owned_strings = strings;
            node.text_args = args;
            node.reserved_text = reserved_text;
            node_material.copy(t, template, node, material_slot);
            if (args) |storage| {
                storage.table = @splat(null);
                storage.form = default_text_form;
            }
            node.generation = generation;
            node.item_root = root;
            node.parent = shift(base.parent, root);
            node.first = shift(base.first, root);
            node.last = shift(base.last, root);
            node.next = shift(base.next, root);
            node.prev = shift(base.prev, root);
        }
        t.nodes[root].component = doc;
        t.attach(root, target, null);
        t.structureChanged(target);
        return t.publicId(root);
    }

    pub fn removeItem(t: *Tree, item: Id) Error!void {
        const root = t.slot(item) orelse return error.UnknownNode;
        if (t.nodes[root].component == null) return error.UnknownNode;
        const parent = t.nodes[root].parent.?;
        t.recycle(root);
        t.dropStaleTweens();
        t.dropStaleBinds();
        clip.dropStale(t);
        t.dropRemoved(&t.layout_dirty);
        t.dropRemoved(&t.paint_dirty);
        t.structureChanged(parent);
    }

    fn dropRemoved(t: *Tree, list: *std.ArrayList(Index)) void {
        var keep: usize = 0;
        for (list.items) |index| {
            if (index >= t.static_count and t.nodes[index].item_root == null) continue;
            list.items[keep] = index;
            keep += 1;
        }
        list.shrinkRetainingCapacity(keep);
    }

    fn recycle(t: *Tree, root: Index) void {
        const pool = t.components.getPtr(t.nodes[root].component.?).?;
        t.detach(root);
        for (t.nodes[root..][0..pool.template.nodes.len]) |*node| {
            var child = node.first;
            while (child) |i| {
                child = t.nodes[i].next;
                if (t.nodes[i].component != null) t.recycle(i);
            }
            t.invalidateText(node);
            node.item_root = null;
        }
        t.enqueueFree(pool, root);
    }

    /// Move the item before a sibling, or to the end when before is null.
    pub fn moveItem(t: *Tree, item: Id, before: ?Id) Error!void {
        const root = t.slot(item) orelse return error.UnknownNode;
        if (t.nodes[root].component == null) return error.UnknownNode;
        return t.moveNode(item, before);
    }

    /// Move any node but the root before a sibling, or to the end when before is null: sibling order is draw order,
    /// and the last sibling is topmost for hit testing. The next rebuild repaints everything.
    pub fn moveNode(t: *Tree, node: Id, before: ?Id) Error!void {
        const root = t.slot(node) orelse return error.UnknownNode;
        const parent = t.nodes[root].parent orelse return error.UnknownNode;
        const target = if (before) |sibling| t.slot(sibling) orelse return error.UnknownNode else null;
        if (target) |index| {
            if (t.nodes[index].parent != parent) return error.InvalidValue;
            if (index == root) return;
        }
        if (t.nodes[root].next == target) return;
        t.detach(root);
        t.attach(root, parent, target);
        t.structureChanged(parent);
    }

    fn attach(t: *Tree, root: Index, parent: Index, before: ?Index) void {
        const p = &t.nodes[parent];
        const prev = if (before) |id| t.nodes[id].prev else p.last;
        t.nodes[root].parent = parent;
        t.nodes[root].prev = prev;
        t.nodes[root].next = before;
        if (prev) |id| t.nodes[id].next = root else p.first = root;
        if (before) |id| t.nodes[id].prev = root else p.last = root;
    }

    fn detach(t: *Tree, root: Index) void {
        const node = &t.nodes[root];
        const p = &t.nodes[node.parent.?];
        if (node.prev) |id| t.nodes[id].next = node.next else p.first = node.next;
        if (node.next) |id| t.nodes[id].prev = node.prev else p.last = node.prev;
    }

    fn structureChanged(t: *Tree, parent: Index) void {
        t.revision +%= 1;
        t.paint_full = true;
        t.markLayout(parent);
        t.markInk(parent);
    }

    /// Registers metadata for a host texture. The returned ID indexes the host's texture table.
    pub fn registerTexture(t: *Tree, name: []const u8, width: u32, height: u32, region: ?[4]u32) TextureRegistryError!draw.TextureId {
        const bounds: [4]u32 = region orelse .{ 0, 0, width, height };
        if (!schema.validValue(.tex, .{ .string = name }) or name.len == 0 or bounds[2] == 0 or bounds[3] == 0 or
            schema.textureIssue(width, height, bounds, 0, false) != null)
            return error.InvalidTexture;
        if (findTexture(t.model, t.runtime_textures.items, name) != null) return error.DuplicateTexture;
        const slots = t.runtime_textures.items;
        const index = for (slots, 0..) |entry, i| {
            if (entry == null) break i;
        } else slots.len;
        const id = std.math.cast(draw.TextureId, t.model.textures.len + index) orelse return error.TextureIdOverflow;
        const owned = try t.a.dupe(u8, name);
        errdefer t.a.free(owned);
        const texture: RuntimeTexture = .{ .name = owned, .bounds = bounds, .region = region != null };
        if (index < slots.len) {
            slots[index] = texture;
        } else {
            try t.runtime_textures.append(t.a, texture);
        }
        return id;
    }

    /// Update a registered texture's metadata, keeping its ID and all node bindings.
    /// The host replaces the borrowed handle at this ID before drawing.
    pub fn replaceTexture(t: *Tree, id: draw.TextureId, width: u32, height: u32, region: ?[4]u32) TextureRegistryError!void {
        if (id < t.model.textures.len) return error.UnknownTexture;
        const index = id - t.model.textures.len;
        if (index >= t.runtime_textures.items.len) return error.UnknownTexture;
        const texture = if (t.runtime_textures.items[index]) |*entry| entry else return error.UnknownTexture;
        const bounds = region orelse [4]u32{ 0, 0, width, height };
        if (bounds[2] == 0 or bounds[3] == 0 or schema.textureIssue(width, height, bounds, 0, false) != null)
            return error.InvalidTexture;
        for (t.nodes, 0..) |node, i| {
            if (node.texture != id or (i >= t.static_count and node.item_root == null)) continue;
            const subregion = schema.property(node.p, .region).?.region;
            const border = if (node.p.nine) |nine| nine.border else 0;
            if (schema.textureIssue(bounds[2], bounds[3], subregion, border, false) != null) return error.InvalidTexture;
            if (node.p.tile != null and region != null) return error.InvalidTexture;
        }
        const width_changed = texture.bounds[2] != bounds[2];
        const height_changed = texture.bounds[3] != bounds[3];
        texture.bounds = bounds;
        texture.region = region != null;
        for (t.nodes, 0..) |node, i| {
            if (node.texture != id or (i >= t.static_count and node.item_root == null)) continue;
            const node_index: Index = @intCast(i);
            t.markPaint(node_index);
            const size = node.p.size;
            const extent_changed = (width_changed and size.w.usesTexture()) or (height_changed and size.h.usesTexture()) or
                ((width_changed or height_changed) and (size.w == .texture_aspect or size.h == .texture_aspect));
            if (extent_changed and schema.property(node.p, .region).?.region == null) t.markLayout(node_index);
        }
        t.revision +%= 1;
    }

    pub fn replaceTextureNamed(t: *Tree, name: []const u8, width: u32, height: u32, region: ?[4]u32) TextureRegistryError!void {
        try t.replaceTexture(findTexture(t.model, t.runtime_textures.items, name) orelse return error.UnknownTexture, width, height, region);
    }

    /// The id of the baked or runtime texture called `name`.
    pub fn textureNamed(t: *const Tree, name: []const u8) ?draw.TextureId {
        return findTexture(t.model, t.runtime_textures.items, name);
    }

    /// Number of slots required for a host texture table, including vacant runtime IDs.
    pub fn textureTableLen(t: *const Tree) usize {
        return t.model.textures.len + t.runtime_textures.items.len;
    }

    /// A draw list already collected by the host can still refer to this ID until the next collect.
    pub fn unregisterTexture(t: *Tree, id: draw.TextureId) TextureRegistryError!void {
        if (id < t.model.textures.len) return error.UnknownTexture;
        const index = id - t.model.textures.len;
        if (index >= t.runtime_textures.items.len) return error.UnknownTexture;
        const entry = &t.runtime_textures.items[index];
        const texture = entry.* orelse return error.UnknownTexture;
        for (t.nodes, 0..) |node, i| {
            if (i >= t.static_count and node.item_root == null) continue;
            if (node.texture == id) return error.TextureInUse;
        }
        entry.* = null;
        t.a.free(texture.name);
    }

    pub fn setTexture(t: *Tree, node: Id, texture_id: draw.TextureId) Error!void {
        try t.set(node, .tex, t.textureName(texture_id) orelse return error.InvalidValue);
    }

    fn textureName(t: *const Tree, id: draw.TextureId) ?[]const u8 {
        if (id < t.model.textures.len) return t.model.textures[id].path;
        const index = id - t.model.textures.len;
        if (index >= t.runtime_textures.items.len) return null;
        return (t.runtime_textures.items[index] orelse return null).name;
    }

    /// A node region is relative to the registered region, in texture pixels.
    pub fn textureSource(t: *const Tree, n: *const Node) ?[4]u32 {
        const bounds = textureBounds(t.model, t.runtime_textures.items, n.texture) orelse return null;
        const region = schema.property(n.p, .region).?.region orelse return bounds;
        return .{ bounds[0] + region[0], bounds[1] + region[1], region[2], region[3] };
    }

    pub fn set(t: *Tree, id: Id, comptime prop: schema.Property, value: @FieldType(schema.Value, @tagName(schema.propertyType(prop)))) Error!void {
        try t.setValue(id, prop, @unionInit(schema.Value, @tagName(schema.propertyType(prop)), value));
    }

    pub fn setValue(t: *Tree, node_id: Id, prop: schema.Property, value: schema.Value) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        if (!schema.validValue(prop, value) or (prop == .text and (value.text == .rich or value.text == .rich_key or value.text == .baked_rich))) return error.InvalidValue;
        try t.setResolvedValue(id, prop, value);
        t.cancelTween(node_id, prop);
        if (prop == .state) t.recordSelections(id, value.state) else t.nodes[id].written |= @as(u64, 1) << @intFromEnum(prop);
    }

    /// Hot reload: write a value read back from another tree. Unlike `setValue` it accepts rich text, which `setRich` stored.
    pub fn setCarried(t: *Tree, node_id: Id, prop: schema.Property, value: schema.Value) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        if (prop == .state or !schema.validValue(prop, value)) return error.InvalidValue;
        try t.setResolvedValue(id, prop, value);
        t.cancelTween(node_id, prop);
        t.nodes[id].written |= @as(u64, 1) << @intFromEnum(prop);
    }

    fn recordSelections(t: *Tree, id: Index, selections: []const schema.Selection) void {
        if (!t.remember or id >= t.static_count) return;
        for (selections) |selection| {
            const canonical = canonicalSelection(t.model, t.nodes[id].state_doc, selection) orelse continue;
            for (t.selections.items, 0..) |known, i| {
                if (known.node == id and schema.eql(known.category, canonical.category)) {
                    _ = t.selections.orderedRemove(i);
                    break;
                }
            }
            t.selections.append(t.a, .{ .node = id, .category = canonical.category, .name = canonical.name }) catch {};
        }
    }

    fn setResolvedValue(t: *Tree, id: Index, prop: schema.Property, value: schema.Value) Error!void {
        if (prop == .state) return t.select(id, value.state, true);
        const n = &t.nodes[id];
        const old = n.p;
        const before = schema.property(old, prop) orelse return error.InvalidProperty;
        if (schema.equal(before, value)) return;
        var new = old;
        if (!assign(&new, prop, value)) unreachable;
        const texture = if (prop == .tex) textureId(t.model, t.runtime_textures.items, new) else n.texture;
        try validateProperties(new, textureBounds(t.model, t.runtime_textures.items, texture), isAtlasRegion(t.runtime_textures.items, t.model.textures.len, texture));
        if (prop == .mask and new.mask) try t.checkMaskDepth(id);
        const owned = switch (prop) {
            .text => .{ &n.owned_strings[0], switch (value.text) {
                .literal => |bytes| bytes,
                .key => |bytes| bytes,
                .baked_rich => |b| b.wire,
                .rich, .rich_key => unreachable,
            } },
            .style => .{ &n.owned_strings[1], value.string },
            .tint => .{ &n.owned_strings[2], value.string },
            .font_file => .{ &n.owned_strings[3], value.font_file orelse "" },
            else => null,
        };
        if (owned) |entry| {
            const buffer, const bytes = entry;
            // Keep the previous bytes intact while commit compares and invalidates text.
            var replacement: std.ArrayList(u8) = .empty;
            errdefer replacement.deinit(t.a);
            if (bytes.len > buffer.capacity) try replacement.ensureTotalCapacity(t.a, bytes.len);
            t.commit(id, old, new);
            if (replacement.capacity != 0) {
                buffer.deinit(t.a);
                buffer.* = replacement;
            }
            buffer.items.len = bytes.len;
            std.mem.copyForwards(u8, buffer.items, bytes);
            const stored: schema.Value = switch (prop) {
                .text => .{ .text = switch (value.text) {
                    .literal => .{ .literal = buffer.items },
                    .key => .{ .key = buffer.items },
                    .baked_rich => .{ .baked_rich = .{ .key = null, .wire = buffer.items } },
                    .rich, .rich_key => unreachable,
                } },
                .style, .tint => .{ .string = buffer.items },
                .font_file => .{ .font_file = if (value.font_file != null) buffer.items else null },
                else => unreachable,
            };
            if (!assign(&n.p, prop, stored)) unreachable;
        } else {
            if (prop == .tex) {
                const resolved = if (texture) |tex| t.textureName(tex).? else "";
                if (!assign(&new, prop, .{ .string = resolved })) unreachable;
            }
            t.commit(id, old, new);
        }
    }

    /// Reserve the larger of the node's UTF-8 strings, localization keys and encoded rich records.
    /// Pass an argument byte budget to also reserve storage for setTextArgs.
    pub fn reserveTextFor(t: *Tree, node_id: Id, storage_bytes: usize, argument_bytes: ?usize) Error!void {
        try t.reserveTextForClass(node_id, storage_bytes, argument_bytes, .{
            .storage_bytes = storage_bytes +| (argument_bytes orelse 0),
        });
    }

    pub fn reserveTextForClass(t: *Tree, node_id: Id, storage_bytes: usize, argument_bytes: ?usize, selection: text.ReserveLayout) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        const n = &t.nodes[id];
        const style = n.p.text orelse return error.InvalidProperty;
        const buffer = &n.owned_strings[0];
        if (storage_bytes > buffer.capacity) {
            const bytes = switch (style.str) {
                .literal, .key => |bytes| bytes,
                .baked_rich => |b| b.wire,
                .rich, .rich_key => unreachable,
            };
            const owned = bytes.ptr == buffer.items.ptr;
            try buffer.ensureTotalCapacityPrecise(t.a, storage_bytes);
            if (owned) {
                n.p.text.?.str = switch (style.str) {
                    .literal => .{ .literal = buffer.items },
                    .key => .{ .key = buffer.items },
                    .baked_rich => |b| .{ .baked_rich = .{ .key = b.key, .wire = buffer.items } },
                    .rich, .rich_key => unreachable,
                };
                if (style.str == .baked_rich) {
                    t.invalidateText(n);
                    t.markInk(id);
                    t.markPaint(id);
                    if (n.p.size.w == .fit or n.p.size.h == .fit) t.markLayout(id);
                    t.revision +%= 1;
                }
            }
        }
        if (argument_bytes) |size| {
            const args = n.text_args orelse blk: {
                const storage = try t.a.create(Node.TextArgs);
                storage.* = .{};
                break :blk storage;
            };
            errdefer if (n.text_args == null) t.a.destroy(args);
            var offsets: [args.table.len]usize = @splat(0);
            for (args.table, &offsets) |entry, *offset| {
                if (entry) |bytes| offset.* = @intFromPtr(bytes.ptr) - @intFromPtr(args.bytes.items.ptr);
            }
            try args.bytes.ensureTotalCapacityPrecise(t.a, size);
            for (&args.table, offsets) |*entry, offset| {
                if (entry.*) |bytes| entry.* = args.bytes.items[offset..][0..bytes.len];
            }
            n.text_args = args;
        }
        if (!std.meta.eql(n.reserved_text, @as(?text.ReserveLayout, selection))) {
            n.reserved_text = selection;
            t.invalidateText(n);
            t.markInk(id);
            t.markPaint(id);
            if (n.p.size.w == .fit or n.p.size.h == .fit) t.markLayout(id);
            t.revision +%= 1;
        }
    }

    /// Reserve shared rich encoding, decoding and substitution buffers.
    pub fn reserveRichText(t: *Tree, wire_bytes: usize, cap: text.rich.Capacity) Error!void {
        try t.rich_wire_scratch.ensureTotalCapacityPrecise(t.a, wire_bytes);
        _ = try t.rich_decode.buffers(t.a, cap, false);
        _ = try t.rich_substitute.buffers(t.a, cap, true);
    }

    pub fn setRich(t: *Tree, node_id: Id, value: text.rich.Attributed) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        if (t.nodes[id].p.text == null) return error.InvalidProperty;
        // Builder arguments are already part of the text. Slot metadata belongs to compiled templates.
        var built = value;
        built.slots = &.{};
        const len = text.rich_wire.encodedSize(built) catch return error.InvalidValue;
        try t.rich_wire_scratch.resize(t.a, len);
        const wire = text.rich_wire.encode(built, t.rich_wire_scratch.items) catch return error.InvalidValue;
        _ = t.decodeRich(wire, null, null) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidValue,
        };
        try t.setResolvedValue(id, .text, .{ .text = .{ .baked_rich = .{ .key = null, .wire = wire } } });
        t.nodes[id].written |= @as(u64, 1) << @intFromEnum(schema.Property.text);
    }

    /// Copies arguments into retained node storage. Pass null to clear them.
    pub fn setTextArgs(t: *Tree, node_id: Id, args: ?*const text.rich.Arguments) Error!void {
        return t.setTextArgsForm(node_id, args, default_text_form);
    }

    /// `setTextArgs` for a plural key: `form` is the CLDR category index (zero 0, one 1, two 2, few 3, many 4, other 5)
    /// the count selected, so the text shows that form's template. A form the language does not have shows `other`.
    pub fn setTextArgsForm(t: *Tree, node_id: Id, args: ?*const text.rich.Arguments, form: u8) Error!void {
        if (form > default_text_form) return error.InvalidValue;
        const id = t.slot(node_id) orelse return error.UnknownNode;
        const n = &t.nodes[id];
        const style = n.p.text orelse return error.InvalidProperty;
        if (style.str != .baked_rich) return error.InvalidProperty;
        if (args) |table| {
            var size: usize = 0;
            for (table) |argument| if (argument) |bytes| {
                if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidValue;
                size = std.math.add(usize, size, bytes.len) catch return error.OutOfMemory;
            };
            const storage = n.text_args orelse blk: {
                const storage = try t.a.create(Node.TextArgs);
                storage.* = .{};
                break :blk storage;
            };
            errdefer if (n.text_args == null) t.a.destroy(storage);
            try storage.bytes.resize(t.a, size);
            var offset: usize = 0;
            for (table, &storage.table) |argument, *saved| {
                saved.* = if (argument) |bytes| blk: {
                    const dest = storage.bytes.items[offset..][0..bytes.len];
                    @memcpy(dest, bytes);
                    offset += bytes.len;
                    break :blk dest;
                } else null;
            }
            storage.form = form;
            n.text_args = storage;
        } else if (n.text_args) |storage| {
            storage.table = @splat(null);
            storage.form = form;
        }
        t.invalidateText(n);
        t.markInk(id);
        t.markPaint(id);
        if (n.p.size.w == .fit or n.p.size.h == .fit) t.markLayout(id);
        t.revision +%= 1;
    }

    pub const Address = struct { id: Id, prop: schema.Property, category: []const u8 };

    pub fn exposure(t: *const Tree, node_id: Id, name: []const u8) ?Address {
        const id = t.slot(node_id) orelse return null;
        var current = t.nodes[id].state_doc;
        while (current) |doc| {
            const d = t.model.documents[doc];
            for (d.exposes) |exposed| {
                if (!schema.eql(exposed.name, name)) continue;
                return .{ .id = t.publicId(findIn(t.nodes, id, exposed.node, true) orelse return null), .prop = exposed.prop, .category = exposed.category };
            }
            current = d.base orelse t.model.nodes[d.root].component;
        }
        return null;
    }

    pub fn setState(t: *Tree, id: Id, category: []const u8, state: []const u8) Error!void {
        try t.set(id, .state, &.{.{ .category = category, .name = state }});
    }

    /// Checks that `state` of `category` exists for the node and resolves its writes without applying them. It grows
    /// the scratch buffers a real selection uses, so a caller can warm them during setup.
    pub fn checkState(t: *Tree, id: Id, category: []const u8, state: []const u8) Error!void {
        try t.select(t.slot(id) orelse return error.UnknownNode, &.{.{ .category = category, .name = state }}, false);
    }

    pub fn validateRootState(t: *Tree, category: []const u8, state: []const u8) Error!void {
        try t.select(0, &.{.{ .category = category, .name = state }}, false);
    }

    fn select(t: *Tree, id: Index, selections: []const schema.Selection, publish: bool) Error!void {
        t.state_writes.clearRetainingCapacity();
        var budget: usize = work_limit;
        const collector: Collector = .{ .a = t.a, .model = t.model, .nodes = t.nodes, .writes = &t.state_writes, .budget = &budget };
        for (selections) |selection| try collector.select(id, selection, 0, null);
        defer {
            for (t.pending_ids.items) |target| t.pending_index[target] = null;
            t.pending_ids.clearRetainingCapacity();
            t.pending.clearRetainingCapacity();
        }
        const base = if (t.nodes[id].item_root) |root| t.components.get(t.nodes[root].component.?).?.template.base_values else t.base_values;
        for (t.state_writes.items) |write| {
            const index = t.pending_index[write.id] orelse blk: {
                try t.pending.ensureUnusedCapacity(t.a, 1);
                try t.pending_ids.append(t.a, write.id);
                const index = t.pending.items.len;
                t.pending.appendAssumeCapacity(t.nodes[write.id].p);
                t.pending_index[write.id] = index;
                break :blk index;
            };
            if (!try write.apply(&t.pending.items[index], t.model, &t.nodes[write.id], base)) return error.InvalidProperty;
        }
        for (t.pending.items) |p| {
            const id_texture = textureId(t.model, t.runtime_textures.items, p);
            try validateProperties(p, textureBounds(t.model, t.runtime_textures.items, id_texture), isAtlasRegion(t.runtime_textures.items, t.model.textures.len, id_texture));
        }
        try t.checkPendingMasks();
        if (!publish) return;
        for (t.state_writes.items) |write| {
            const written = t.publicId(write.id);
            t.cancelTween(written, write.prop);
            if (write.prop == .layout) t.cancelTween(written, .gap);
        }
        // A transition that names a clip applies the state's values at once and plays the clip over them; a node it
        // hides stays visible until the clip ends.
        var clip_hold: f32 = 0;
        const tween = for (selections) |selection| {
            if (findTransition(t.model, t.nodes[id].state_doc, selection)) |declared| {
                if (declared.clip.len != 0) clip_hold = clip.holdLength(t, id, declared.clip);
                break if (declared.instant() or declared.clip.len != 0 or t.fx_reduced_motion) null else declared;
            }
        } else null;
        for (t.pending_ids.items, t.pending.items) |target, p| {
            if (tween) |spec| {
                t.commitTween(target, spec, p, false);
            } else if (clip_hold > 0) {
                t.commitTween(target, .{ .duration_ms = clip_hold * 1000 }, p, true);
            } else t.commit(target, t.nodes[target].p, p);
        }
        if (t.clips.players.len != 0) for (selections) |selection| {
            const canonical = canonicalSelection(t.model, t.nodes[id].state_doc, selection) orelse continue;
            const declared = findTransition(t.model, t.nodes[id].state_doc, selection);
            const name = if (declared) |d| (if (d.clip.len != 0) d.clip else null) else null;
            clip.selectState(t, id, canonical.category, name);
        };
    }

    /// Commit a state's values, starting a tween for each property that interpolates and applying the rest now.
    /// Visibility turning off is held until the tween ends. A property whose tween cannot start is applied now. With
    /// `hold_only` (a state that plays a clip) only that hold starts, for the clip's length.
    fn commitTween(t: *Tree, target: Index, spec: schema.Transition, new: schema.Node, hold_only: bool) void {
        const old = t.nodes[target].p;
        const id = t.publicId(target);
        var now = new;
        var started: [schema.property_count]schema.Property = undefined;
        var started_len: usize = 0;
        for (std.enums.values(schema.Property)) |prop| {
            if (prop == .state or (hold_only and prop != .visible)) continue;
            const to = schema.property(new, prop) orelse continue;
            const from = schema.property(old, prop) orelse continue;
            if (schema.equal(from, to)) continue;
            // At most one slot per node and property, whether or not a new one starts.
            t.cancelTween(id, prop);
            const tween: ?transition.Slot = if (prop == .visible)
                (if (from.boolean and !to.boolean) .{
                    .node = id,
                    .prop = prop,
                    .shape = .hold,
                    .from = @splat(0),
                    .to = @splat(0),
                    .delay = spec.delay_ms / 1000,
                    .duration = spec.duration_ms / 1000,
                    .ease = spec.ease,
                } else null)
            else if (transition.lane(prop, from)) |a| blk: {
                const b = transition.lane(prop, to) orelse break :blk null;
                if (a.shape != b.shape or a.size != b.size) break :blk null;
                break :blk transition.Slot.start(id, prop, a, b, spec);
            } else null;
            const tw = tween orelse continue;
            if (t.tween_len == t.tweens.len) continue;
            // Reserve the tint storage now so that a step never allocates.
            if (tw.shape == .color) t.nodes[target].owned_strings[2].ensureTotalCapacity(t.a, 7) catch continue;
            t.tweens[t.tween_len] = tw;
            t.tween_len += 1;
            started[started_len] = prop;
            started_len += 1;
            _ = assign(&now, prop, from);
        }
        if (started_len != 0) {
            // Old values for the tweened properties beside new ones for the rest can break a cross-property bound,
            // such as min above max or a border wider than a smaller texture. Then the whole state applies now.
            const texture = textureId(t.model, t.runtime_textures.items, now);
            validateProperties(now, textureBounds(t.model, t.runtime_textures.items, texture), isAtlasRegion(t.runtime_textures.items, t.model.textures.len, texture)) catch {
                for (started[0..started_len]) |prop| t.cancelTween(id, prop);
                now = new;
            };
        }
        t.commit(target, old, now);
    }

    /// Grow the tween table to at least `count` slots. Call it during setup for many runtime items or a big screen;
    /// `reserve` already does so for the items it reserves.
    pub fn reserveTransitions(t: *Tree, count: usize) Error!void {
        if (count <= t.tweens.len) return;
        const grown = try t.a.alloc(transition.Slot, count);
        @memcpy(grown[0..t.tween_len], t.tweens[0..t.tween_len]);
        if (t.tweens.len != 0) t.a.free(t.tweens);
        t.tweens = grown;
    }

    /// A write of `prop` on `node` replaces whatever else drives it: the running state transition and a bound motion.
    fn cancelTween(t: *Tree, node: Id, prop: schema.Property) void {
        t.cancelTransition(node, prop);
        t.cancelBinds(node, .{ .property = prop });
        clip.release(t, node, clip.propertyBits(prop), null);
    }

    fn cancelTransition(t: *Tree, node: Id, prop: schema.Property) void {
        for (t.tweens[0..t.tween_len], 0..) |tw, i| {
            if (tw.node != node or tw.prop != prop) continue;
            std.mem.copyForwards(transition.Slot, t.tweens[i..], t.tweens[i + 1 .. t.tween_len]);
            t.tween_len -= 1;
            return;
        }
    }

    fn dropStaleTweens(t: *Tree) void {
        var keep: usize = 0;
        for (0..t.tween_len) |i| {
            const tw = t.tweens[i];
            if (t.slot(tw.node) == null) continue;
            t.tweens[keep] = tw;
            keep += 1;
        }
        t.tween_len = keep;
    }

    // ---- bound motions (docs/motion.md "UI binding") --------------------------------------------------------------

    /// Grow the motion binding table to at least `count` entries. Call it during setup; `bindMotion` never allocates
    /// and fails with `error.BindingCapacity` when the table is full.
    pub fn reserveMotionBinds(t: *Tree, count: usize) Error!void {
        if (count <= t.binds.len) return;
        const grown = try t.a.alloc(motion_bind.Bind, count);
        // The entries (and the holds they took in the banks) move to the new slice as they are.
        @memcpy(grown[0..t.bind_len], t.binds[0..t.bind_len]);
        if (t.binds.len != 0) t.a.free(t.binds);
        t.binds = grown;
    }

    /// The node's current value for `target`, and the kind of motion that drives it. `error.InvalidProperty` for a
    /// property that does not animate, `error.InvalidValue` when its current value cannot (a `fill` size, an unset bound).
    pub fn motionSource(t: *const Tree, node_id: Id, target: motion_bind.Target) Error!motion_bind.Source {
        const index = t.slot(node_id) orelse return error.UnknownNode;
        const n = &t.nodes[index];
        return switch (target) {
            .property => |prop| blk: {
                const value = schema.property(n.p, prop) orelse return error.InvalidProperty;
                if (prop == .state or prop == .visible) return error.InvalidProperty;
                const l = transition.lane(prop, value) orelse return error.InvalidValue;
                const kind = motion_bind.kindOfShape(l.shape) orelse return error.InvalidProperty;
                var lanes = l.v;
                if (l.shape == .color) lanes[3] = 255;
                break :blk .{ .kind = kind, .shape = l.shape, .size = l.size, .lanes = lanes };
            },
            .scale => .{ .kind = .vec2, .lanes = .{ n.paint.sx, n.paint.sy, 0, 0 } },
            .scale_uniform => .{ .kind = .f32, .lanes = .{ n.paint.sx, 0, 0, 0 } },
            .paint_offset => .{ .kind = .vec2, .lanes = .{ n.paint.dx, n.paint.dy, 0, 0 } },
            .paint_rotation => .{ .kind = .f32, .lanes = .{ n.paint.rotation, 0, 0, 0 } },
            .paint_tint => .{ .kind = .color, .lanes = .{
                @floatFromInt(n.paint.tint.r), @floatFromInt(n.paint.tint.g), @floatFromInt(n.paint.tint.b), @floatFromInt(n.paint.tint.a),
            } },
            .material_param => |p| blk: {
                const material = node_material.preset(t, index) orelse return error.InvalidProperty;
                const param = p.param();
                const at = uib.MaterialParam.of(param) orelse return error.InvalidValue;
                if (at.offset + 4 * @as(u32, at.lanes) > material.size) return error.InvalidValue;
                const kinds = [_]motion_bind.Kind{ .f32, .vec2, .vec3, .vec4 };
                break :blk .{ .kind = kinds[at.lanes - 1], .lanes = node_material.readTrack(t, index, param) };
            },
        };
    }

    /// A bind on `channel` of `node` takes the values it writes from the clips playing them.
    fn takeFromClips(t: *Tree, node: Id, channel: motion_bind.Target.Channel) void {
        switch (channel) {
            .material_param => |p| clip.releaseParam(t, node, clip.claimBits(.material), p.param(), null),
            else => clip.release(t, node, clip.bindBits(channel), null),
        }
    }

    /// A clip track or a direct write took bytes `param` (as `Track.param` packs them) of `node`'s material block: the
    /// motions bound to overlapping parameters are cancelled.
    pub fn cancelMaterialBinds(t: *Tree, node: Id, param: u32) void {
        const taken = uib.MaterialParam.of(param) orelse return;
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            if (b.node == node and b.target == .material_param and paramsOverlap(b.target.material_param, .{ .offset = taken.offset, .lanes = taken.lanes })) {
                endBind(b, .cancel);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
    }

    /// Drives `target` of `node_id` with the motion `handle`, written after every `applyMotions`. The motion's kind must
    /// match the target (`motionSource`). Starting it cancels a running state transition on a property target, and replaces
    /// any motion already bound to the same target, except motions of the same sequence: items of one sequence may drive
    /// one target in turn (slide in, wait, slide out), and the latest one the timeline has reached writes. A direct `set`
    /// of the property (or `setPaintTransform` for paint targets), or a state selection that writes it, cancels the
    /// binding again. The bound timeline is held in the bank (`Motions.hold`) until its binding ends, so the final value
    /// is written even when the bank was stepped several times or was full. The bank must keep its address and outlive
    /// this tree: the tree cancels the motions it still has bound when it is freed.
    pub fn bindMotion(t: *Tree, bank: *motion_bind.Motions, handle: motion_bind.Handle, node_id: Id, target: motion_bind.Target) Error!void {
        const index = t.slot(node_id) orelse return error.UnknownNode;
        const source = try t.motionSource(node_id, target);
        const reading = bank.read(handle) orelse return error.InvalidValue;
        if (reading.kind != source.kind) return error.InvalidValue;
        const channel = target.channel();
        // The same motion on the same target: nothing to do (replacing it would cancel it).
        for (t.binds[0..t.bind_len]) |b| {
            if (b.node == node_id and b.bank == bank and std.meta.eql(b.handle, handle) and std.meta.eql(b.target, target)) return;
        }
        // The entries that stay (the same sequence) plus this one must fit; nothing changes before that is known.
        var replaced: usize = 0;
        for (t.binds[0..t.bind_len]) |b| {
            if (b.node == node_id and channelsClash(b.target.channel(), channel) and !Tree.siblings(b, bank, handle)) replaced += 1;
        }
        if (t.bind_len - replaced >= t.binds.len) return error.BindingCapacity;
        // Reserve the tint storage now so that a write never allocates.
        if (source.shape == .color and target == .property)
            try t.nodes[index].owned_strings[2].ensureTotalCapacity(t.a, 7);
        if (!bank.hold(handle)) return error.BindingCapacity;
        if (target == .property) t.cancelTransition(node_id, target.property);
        t.takeFromClips(node_id, channel);
        // The value a motion that replaces another on this target rests at is the first one's.
        var rest = source.lanes;
        for (t.binds[0..t.bind_len]) |b| {
            if (b.node == node_id and std.meta.eql(b.target, target)) {
                rest = b.rest;
                break;
            }
        }
        t.replaceBinds(node_id, channel, bank, handle);
        t.binds[t.bind_len] = .{ .bank = bank, .handle = handle, .node = node_id, .target = target, .shape = source.shape, .size = source.size, .rest = rest, .endless = bank.endLanes(handle) == null };
        t.bind_len += 1;
        if (reading.phase != .pending and !t.beaten(t.bind_len - 1)) _ = t.writeBind(index, t.binds[t.bind_len - 1], reading.lanes);
    }

    /// Whether `lanes` is a value the property of `target` accepts (a size must not be negative, an alpha is a byte...).
    /// Paint targets accept every finite value. For a caller that knows the end value of a motion: a bound motion whose
    /// final write is refused would stop short of it.
    pub fn checkMotionValue(t: *const Tree, node_id: Id, target: motion_bind.Target, lanes: [4]f32) Error!void {
        const source = try t.motionSource(node_id, target);
        const prop = switch (target) {
            .property => |p| p,
            else => return,
        };
        var buf: [7]u8 = undefined;
        if (!schema.validValue(prop, transition.build(source.shape, source.size, lanes, &buf))) return error.InvalidValue;
    }

    /// The value the motions bound to `target`'s channel end on (`Motions.endLanes`), in the lanes of `target`'s kind
    /// (scale: sx, sy; offset: dx, dy; rotation; tint: r g b a): of the bound items, the one that ends last on its
    /// timeline. Null when nothing is bound, or when the last one has no end value (it loops endlessly, or an enclosing
    /// sequence loops): the caller then has nothing but the current value. Where the node will be, not where an entrance
    /// tween has got to.
    pub fn motionEnd(t: *const Tree, node_id: Id, target: motion_bind.Target) ?[4]f32 {
        const channel = target.channel();
        var found: ?[4]f32 = null;
        var latest: f64 = -std.math.inf(f64);
        for (t.binds[0..t.bind_len]) |b| {
            if (b.node != node_id or !std.meta.eql(b.target.channel(), channel)) continue;
            const lanes = b.bank.endLanes(b.handle) orelse {
                // An endless motion never settles: nothing else on the channel can be the final value.
                found = null;
                latest = std.math.inf(f64);
                break;
            };
            const at = b.bank.endTime(b.handle) orelse continue;
            if (at < latest) continue;
            latest = at;
            // A uniform scale is one lane: both axes take it.
            found = if (b.target == .scale_uniform) .{ lanes[0], lanes[0], 0, 0 } else lanes;
        }
        return found;
    }

    /// Cancels the motion bound to `target` of `node_id`, if any (the value stays where it is).
    pub fn cancelMotion(t: *Tree, node_id: Id, target: motion_bind.Target) bool {
        const before = t.bind_len;
        t.cancelBinds(node_id, target.channel());
        return t.bind_len != before;
    }

    pub fn motionBound(t: *const Tree, node_id: Id, target: motion_bind.Target) bool {
        return t.hasBind(node_id, target.channel());
    }

    fn hasBind(t: *const Tree, node: Id, channel: motion_bind.Target.Channel) bool {
        for (t.binds[0..t.bind_len]) |b| if (b.node == node and std.meta.eql(b.target.channel(), channel)) return true;
        return false;
    }

    const BindEnd = enum {
        /// The binding ends because the motion did (or its slot is gone): just release the hold.
        unbind,
        /// A write took the target over: cancel the motion. An item of a sequence only unbinds, and its sequence is
        /// cancelled when nothing else holds it (as for `release`).
        cancel,
        /// The binding goes away with its owner (the tree or the node): release the hold, and cancel the whole timeline
        /// of the motion when nobody else (another tree) holds it.
        release,
    };

    fn endBind(b: motion_bind.Bind, how: BindEnd) void {
        switch (how) {
            .unbind => b.bank.unhold(b.handle),
            .cancel => if (!b.bank.cancel(b.handle)) {
                _ = b.bank.releaseHold(b.handle);
            },
            .release => _ = b.bank.releaseHold(b.handle),
        }
    }

    /// Whether bind `b` drives another item of the sequence `handle` belongs to (a different handle, the same bank).
    fn paramsOverlap(a: motion_bind.Target.MaterialParam, b: motion_bind.Target.MaterialParam) bool {
        return a.offset < b.offset + 4 * @as(u32, b.lanes) and b.offset < a.offset + 4 * @as(u32, a.lanes);
    }

    /// Whether a bind on channel `a` writes state that one on `b` writes: the same channel, or material parameters whose
    /// bytes overlap (a `vec4` and one of its lanes).
    fn channelsClash(a: motion_bind.Target.Channel, b: motion_bind.Target.Channel) bool {
        if (a == .material_param and b == .material_param) return paramsOverlap(a.material_param, b.material_param);
        return std.meta.eql(a, b);
    }

    fn siblings(b: motion_bind.Bind, bank: *motion_bind.Motions, handle: motion_bind.Handle) bool {
        return b.bank == bank and !std.meta.eql(b.handle, handle) and bank.sameSequence(b.handle, handle);
    }

    /// Drops the binds of `channel` of `node` (or of material bytes that overlap it) that `handle` does not share a sequence with. A bind of `handle` itself
    /// (on another target of the channel) only unbinds: the motion goes on under the new bind.
    fn replaceBinds(t: *Tree, node: Id, channel: motion_bind.Target.Channel, bank: *motion_bind.Motions, handle: motion_bind.Handle) void {
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            if (b.node == node and channelsClash(b.target.channel(), channel) and !Tree.siblings(b, bank, handle)) {
                endBind(b, if (b.bank == bank and std.meta.eql(b.handle, handle)) .unbind else .cancel);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
    }

    /// Whether another bind of the same target, on an item of the same sequence, writes instead of bind `i`. The writer is
    /// the item with the greatest `Reading.start` (when its current pass began, loops of enclosing sequences included) that
    /// the timeline has reached in its current pass, so a restart
    /// or yoyo loop shows the item the pass position is in, not one that comes later. While no item has been reached in
    /// a later pass (the pass has just begun), the one that starts first writes: its `from` resets the target. Ties go to
    /// the bind made last.
    fn beaten(t: *const Tree, i: usize) bool {
        const b = t.binds[i];
        const channel = b.target.channel();
        const me = b.bank.read(b.handle) orelse return false;
        const mine = me.start;
        for (t.binds[0..t.bind_len], 0..) |o, j| {
            if (j == i or o.node != b.node or o.bank != b.bank or !std.meta.eql(o.target.channel(), channel)) continue;
            if (!b.bank.sameSequence(b.handle, o.handle)) continue;
            const them = o.bank.read(o.handle) orelse continue;
            if (them.phase == .pending) continue;
            const theirs = them.start;
            const starts_later = theirs > mine or (theirs == mine and j > i);
            if (me.reached) {
                if (them.reached and starts_later) return true;
            } else if (them.reached or theirs < mine or (theirs == mine and j > i)) return true;
        }
        return false;
    }

    /// Unbinds `channel` of `node` and cancels the motions that drove it (an item of a sequence only unbinds; its
    /// sequence is cancelled when nothing else holds it).
    fn cancelBinds(t: *Tree, node: Id, channel: motion_bind.Target.Channel) void {
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            if (b.node == node and std.meta.eql(b.target.channel(), channel)) {
                endBind(b, .cancel);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
    }

    fn cancelPaintBinds(t: *Tree, node: Id) void {
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            if (b.node == node and b.target.isPaint()) {
                endBind(b, .cancel);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
    }

    fn dropStaleBinds(t: *Tree) void {
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            if (t.slot(b.node) == null) {
                endBind(b, .release);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
    }

    /// Hot reload: takes over a motion bound in another tree of the same document, on `node_id` (the node with the same
    /// path). False when the node no longer takes the target the same way or the table is full; the caller then releases
    /// it (`releaseBind`).
    pub fn adoptBind(t: *Tree, b: motion_bind.Bind, node_id: Id) bool {
        const index = t.slot(node_id) orelse return false;
        const source = t.motionSource(node_id, b.target) catch return false;
        if (source.shape != b.shape or source.size != b.size or t.bind_len == t.binds.len) return false;
        if (source.shape == .color and b.target == .property)
            t.nodes[index].owned_strings[2].ensureTotalCapacity(t.a, 7) catch return false;
        var moved = b;
        moved.node = node_id;
        t.binds[t.bind_len] = moved;
        t.bind_len += 1;
        // The bind outlived the reload, so it is newer than any clip the reload carried: it keeps its values.
        t.takeFromClips(node_id, b.target.channel());
        return true;
    }

    /// Ends a binding taken out of a tree: the hold is released, and the motion cancelled unless another tree holds it.
    pub fn releaseBind(b: motion_bind.Bind) void {
        endBind(b, .release);
    }

    /// Releases every bound motion and empties the table: each timeline (the whole sequence of an item) is cancelled
    /// unless another tree still holds it. The values stay where they are. `deinit` does this, so a bank that outlives
    /// the tree is not left with endless motions.
    pub fn unbindMotions(t: *Tree) void {
        for (t.binds[0..t.bind_len]) |b| endBind(b, .release);
        t.bind_len = 0;
    }

    /// Ends every bound motion at its end value: finite timelines complete and write their last value (marked written,
    /// so hot reload carries it), endless ones are cancelled where they stand. Then the table is empty. Hot reload does
    /// this to the old tree before carrying its state.
    pub fn settleMotions(t: *Tree) void {
        for (t.binds[0..t.bind_len]) |b| {
            if (!b.bank.completeRoot(b.handle)) _ = b.bank.cancelRoot(b.handle);
        }
        _ = t.applyMotions();
        t.unbindMotions();
    }

    /// Writes the current value of every bound motion through the ordinary property path (or the paint transform), so
    /// layout and paint invalidation work as for `node.set`. Call it after each `Motions.step` (or after several): a
    /// motion that finished is written one last time and unbound, a cancelled or stale one is just unbound. A motion
    /// that is still in its delay, or an item of a sequence the timeline has not reached, writes nothing. Of several
    /// items of one sequence on one target the latest reached writes. Allocation-free. A value the property rejects
    /// (a negative size from an overshooting ease) is skipped until the next pass; `checkMotionValue` finds an end
    /// value that would be refused.
    ///
    /// Under reduced motion (`setReducedMotion`) every bound motion first ends in this pass and unbinds: a finite one jumps
    /// to its end value, an endless one (a pulse, a sheen) is cancelled and its target goes back to the value it had when it
    /// was bound, whatever the target.
    pub fn applyMotions(t: *Tree) motion_bind.Applied {
        if (t.fx_reduced_motion) t.endBindsForReducedMotion();
        var written: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            const index = t.slot(b.node) orelse continue;
            const reading = b.bank.read(b.handle) orelse continue;
            if (reading.phase == .pending or t.beaten(i)) continue;
            if (t.writeBind(index, b, reading.lanes)) written += 1;
        }
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            if (t.slot(b.node) == null) {
                endBind(b, .release);
                continue;
            }
            const reading = b.bank.read(b.handle) orelse continue;
            if (reading.phase == .settled) {
                endBind(b, .unbind);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
        return .{ .bound = keep, .written = written };
    }

    /// The paint transform rejects a zero scale (it cannot be inverted), so a motion that shrinks to nothing ends on the
    /// smallest scale instead of stopping a frame short.
    pub fn nonZeroScale(v: f32) f32 {
        const smallest = 1e-4;
        return if (@abs(v) < smallest) std.math.copysign(@as(f32, smallest), v) else v;
    }

    /// The reduced-motion pass of `applyMotions`, in two sweeps because motions can be shared: one endless sequence may drive
    /// several binds, and one motion may be bound in several trees. The first sweep completes the finite motions and writes
    /// the rest value of every endless one (a motion another tree already cancelled counts as endless when it was bound so);
    /// the second cancels what still runs, once nothing reads it any more.
    fn endBindsForReducedMotion(t: *Tree) void {
        for (t.binds[0..t.bind_len]) |b| {
            if (b.bank.completeRoot(b.handle)) continue;
            if (b.bank.read(b.handle)) |reading| {
                if (reading.phase == .settled) continue;
            } else if (!b.endless) continue;
            if (t.slot(b.node)) |index| _ = t.writeBind(index, b, b.rest);
        }
        for (t.binds[0..t.bind_len]) |b| {
            const reading = b.bank.read(b.handle) orelse continue;
            if (reading.phase != .settled) _ = b.bank.cancelRoot(b.handle);
        }
    }

    fn writeBind(t: *Tree, index: Index, b: motion_bind.Bind, lanes: [4]f32) bool {
        switch (b.target) {
            .property => |prop| {
                var buf: [7]u8 = undefined;
                const value = transition.build(b.shape, b.size, lanes, &buf);
                if (!schema.validValue(prop, value)) return false;
                t.setResolvedValue(index, prop, value) catch return false;
                // Hot reload carries what the game wrote, and a motion's value is one.
                t.nodes[index].written |= @as(u64, 1) << @intFromEnum(prop);
            },
            .material_param => |p| node_material.write(t, index, p.offset, std.mem.sliceAsBytes(lanes[0..p.lanes])) catch return false,
            else => {
                var p = t.nodes[index].paint;
                switch (b.target) {
                    .scale => {
                        p.sx = nonZeroScale(lanes[0]);
                        p.sy = nonZeroScale(lanes[1]);
                    },
                    .scale_uniform => {
                        p.sx = nonZeroScale(lanes[0]);
                        p.sy = p.sx;
                    },
                    .paint_offset => {
                        p.dx = lanes[0];
                        p.dy = lanes[1];
                    },
                    .paint_rotation => p.rotation = lanes[0],
                    .paint_tint => p.tint = .{
                        .r = transition.channel(lanes[0]),
                        .g = transition.channel(lanes[1]),
                        .b = transition.channel(lanes[2]),
                        .a = transition.channel(lanes[3]),
                    },
                    .property, .material_param => unreachable,
                }
                validatePaint(p) catch return false;
                t.storePaint(index, p);
            },
        }
        return true;
    }

    pub const TransitionStep = struct {
        /// Tweens still running after the step.
        running: usize,
        /// Tweens that reached their target during the step.
        finished: usize,
        /// Clips still playing after the step (`Screen.step` fills it).
        clips: usize = 0,
    };

    /// Advance every tween by `dt` seconds and write the blended values through the ordinary property path.
    /// Allocation-free. A blend a property rejects, such as a negative size from an overshooting ease, is skipped
    /// until the next step; the target itself was validated when the state was selected.
    pub fn stepTransitions(t: *Tree, dt: f32) TransitionStep {
        // Infinity runs everything to its end; zero, negative and NaN steps do nothing.
        if (dt == std.math.inf(f32)) return .{ .running = 0, .finished = t.finishTransitions(null) };
        if (!(dt > 0) or !std.math.isFinite(dt)) return .{ .running = t.tween_len, .finished = 0 };
        t.fx_clock += dt;
        t.touchTextFx(false);
        var keep: usize = 0;
        var finished: usize = 0;
        for (0..t.tween_len) |i| {
            var tw = t.tweens[i];
            const index = t.slot(tw.node) orelse continue;
            tw.elapsed += dt;
            const complete = tw.done();
            if (complete or tw.active()) t.applyTween(index, tw);
            if (complete) {
                finished += 1;
            } else {
                t.tweens[keep] = tw;
                keep += 1;
            }
        }
        t.tween_len = keep;
        return .{ .running = keep, .finished = finished };
    }

    /// Whether a text node's effects can show now: it and its ancestors are visible, it is not culled, and its alpha
    /// is not zero. A node that fails this keeps its commands until it shows again, and re-emits then.
    fn fxShows(t: *const Tree, index: usize) bool {
        if (t.nodes[index].p.alpha == 0) return false;
        var at: ?usize = index;
        while (at) |i| : (at = if (t.nodes[i].parent) |p| @as(usize, p) else null) {
            if (!t.nodes[i].p.visible or t.nodes[i].paint_skipped) return false;
        }
        return true;
    }

    /// Record how a text's effects stood at its emission.
    pub fn setFxState(t: *Tree, n: *Node, state: text_fx.State) void {
        if (n.fx_state != .live and state == .live) t.fx_live +|= 1;
        if (n.fx_state == .live and state != .live) t.fx_live -|= 1;
        n.fx_state = state;
    }

    /// Mark the text nodes whose effects change with the clock (or, with `all`, every text with an effect) for
    /// re-emission, those that show. Does nothing without a registry. Allocation-free; with no live text it does not
    /// scan the node table.
    fn touchTextFx(t: *Tree, all: bool) void {
        if (t.text_fx == null or (!all and t.fx_live == 0)) return;
        var any = false;
        var live: u32 = 0;
        for (t.nodes, 0..) |*n, i| {
            if (n.fx_state == .none) continue;
            if (!t.fxShows(i)) {
                // It keeps its commands until it shows again, which re-emits it and sets its state anew.
                n.fx_state = .settled;
                continue;
            }
            if (n.fx_state == .live) live +|= 1;
            if (!all and n.fx_state != .live) continue;
            t.markPaint(@intCast(i));
            any = true;
        }
        t.fx_live = live;
        if (any) t.revision +%= 1;
    }

    /// Whether a text that shows had an effect that changes with the clock at its last emission: a host that steps only
    /// while something moves keeps stepping while this is true. It reflects the last emission.
    pub fn textFxLive(t: *const Tree) bool {
        if (t.text_fx == null or t.fx_live == 0) return false;
        for (t.nodes, 0..) |*n, i| {
            if (n.fx_state == .live and t.fxShows(i)) return true;
        }
        return false;
    }

    /// Set the text-effect clock to `seconds` (finite, not negative). The next frame re-emits every text with an effect.
    pub fn setFxClock(t: *Tree, seconds: f64) void {
        if (!std.math.isFinite(seconds) or seconds < 0) return;
        t.fx_clock = seconds;
        t.touchTextFx(true);
    }

    /// Make every text start its effects at `seconds` (finite) instead of at its first draw: the ones that have drawn
    /// are rebased now, the others and any new text start at it. The override stays set until it is cleared, so pass
    /// null after a shot or replay: null goes back to starting at the clock at first draw. Shots, replays and scrubbing set this first, so a frame does not depend on which frames came before.
    pub fn setFxStart(t: *Tree, seconds: ?f64) void {
        if (seconds) |v| if (!std.math.isFinite(v)) return;
        t.fx_start_at = seconds;
        if (seconds) |v| for (t.nodes) |*n| if (n.fx_started) {
            n.fx_start = v;
        };
        t.touchTextFx(true);
    }

    /// The one reduced-motion switch (`Screen.setReducedMotion`). It stands text effects down and makes movement instant:
    /// a clip plays its `reduced` variant or jumps to its end (`clip.play`), a state transition applies at once, and a
    /// bound motion ends at the next `applyMotions`, a running one included, while the switch is on (a finite one at its end
    /// value, an endless one back at the value it was bound at). A clip or
    /// a state reads it when it starts, so a running one is not cut short.
    pub fn setReducedMotion(t: *Tree, on: bool) void {
        if (t.fx_reduced_motion == on) return;
        t.fx_reduced_motion = on;
        t.touchTextFx(true);
    }

    /// Restart the effects of one text at the current clock, so a typewriter begins again at the next frame.
    pub fn restartTextFx(t: *Tree, node_id: Id) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        t.nodes[id].fx_started = true;
        t.nodes[id].fx_start = t.fx_clock;
        t.markPaint(id);
        t.revision +%= 1;
    }

    /// Puts every running tween at `seconds` since it started (clamped to its delay and duration) with the tween's own
    /// interpolation, and keeps it running with that elapsed time, so a later `stepTransitions` continues from the seek
    /// point: a scrub can go back and forth, and `finishTransitions` ends it. Before a tween's delay a property shows its starting value; a visibility turning off shows visible
    /// until the end. Allocation-free.
    pub fn seekTransitions(t: *Tree, seconds: f32) void {
        const at = if (std.math.isNan(seconds)) 0 else @max(seconds, 0);
        for (t.tweens[0..t.tween_len]) |*slot_| {
            const index = t.slot(slot_.node) orelse continue;
            var tw = slot_.*;
            const total = tw.delay + tw.duration;
            slot_.elapsed = @min(at, total);
            if (tw.shape == .hold) {
                if (at >= total) {
                    tw.elapsed = total;
                    t.applyTween(index, tw);
                } else t.setResolvedValue(index, tw.prop, .{ .boolean = true }) catch {};
                continue;
            }
            if (at <= tw.delay) {
                tw.to = tw.from;
                tw.elapsed = total;
            } else tw.elapsed = @min(at, total);
            t.applyTween(index, tw);
        }
    }

    fn applyTween(t: *Tree, index: Index, tw: transition.Slot) void {
        var buf: [7]u8 = undefined;
        const value = tw.value(&buf);
        if (!schema.validValue(tw.prop, value)) return;
        t.setResolvedValue(index, tw.prop, value) catch {};
    }

    /// Whether a tween, or a clip a state played (its own length, not a `then` clip after it), is running on `root` or a
    /// descendant, or anywhere when `root` is null.
    pub fn transitioning(t: *const Tree, root: ?Id) bool {
        const top = if (root) |id| (t.slot(id) orelse return false) else null;
        if (clip.stateClipRunning(t, top)) return true;
        for (t.tweens[0..t.tween_len]) |tw| {
            const index = t.slot(tw.node) orelse continue;
            if (top == null or t.within(index, top.?)) return true;
        }
        return false;
    }

    /// Jump the tweens on `root` and its descendants, or all of them when `root` is null, to their targets.
    /// Returns how many tweens finished.
    pub fn finishTransitions(t: *Tree, root: ?Id) usize {
        const top = if (root) |id| (t.slot(id) orelse return 0) else null;
        const before = t.tween_len;
        var keep: usize = 0;
        for (0..t.tween_len) |i| {
            const tw = t.tweens[i];
            const index = t.slot(tw.node) orelse continue;
            if (top == null or t.within(index, top.?)) {
                var last = tw;
                last.elapsed = last.delay + last.duration;
                t.applyTween(index, last);
            } else {
                t.tweens[keep] = tw;
                keep += 1;
            }
        }
        t.tween_len = keep;
        return before - keep;
    }

    fn within(t: *const Tree, index: Index, root: Index) bool {
        var at: ?Index = index;
        while (at) |i| : (at = t.nodes[i].parent) if (i == root) return true;
        return false;
    }

    /// Fails when making `id` a mask would nest masks deeper than `draw.max_mask_depth` anywhere in its subtree.
    fn checkMaskDepth(t: *Tree, id: Index) Error!void {
        const was = t.nodes[id].p.mask;
        t.nodes[id].p.mask = true;
        defer t.nodes[id].p.mask = was;
        for (t.nodes, 0..) |n, i| {
            if (n.p.mask and within(t, @intCast(i), id) and maskDepth(t.nodes, @intCast(i)) > draw.max_mask_depth) return maskTooDeep(n.p.name);
        }
    }

    /// Masks as they will be once the pending state writes land.
    fn pendingMask(t: *const Tree, index: Index) bool {
        const pending = t.pending_index[index] orelse return t.nodes[index].p.mask;
        return t.pending.items[pending].mask;
    }

    /// A state selection that turns a mask on must not nest masks deeper than `draw.max_mask_depth` either.
    fn checkPendingMasks(t: *Tree) Error!void {
        const turns_on = for (t.pending_ids.items, t.pending.items) |id, p| {
            if (p.mask and !t.nodes[id].p.mask) break true;
        } else false;
        if (!turns_on) return;
        for (t.nodes, 0..) |n, i| {
            if (!t.pendingMask(@intCast(i))) continue;
            var depth: u32 = 0;
            var at: ?Index = @intCast(i);
            while (at) |j| : (at = t.nodes[j].parent) depth += @intFromBool(t.pendingMask(j));
            if (depth > draw.max_mask_depth) return maskTooDeep(n.p.name);
        }
    }

    /// Bake-time check over every state a document could select. The states of one category are alternatives, so each
    /// category adds the worst of its states, and categories combine (they can be active together). A category is one name
    /// in one instance scope, with the categories of its base documents folded in. Two categories that both switch the same
    /// node's mask on count it twice, which is slightly pessimistic.
    pub fn checkStateMasks(t: *Tree) Error!void {
        const Entry = struct { scope: Index, category: []const u8, state: *const schema.State, target: Index };
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(t.a);
        for (t.nodes, 0..) |n, i| {
            var current = n.state_doc;
            while (current) |doc| {
                const d = t.model.documents[doc];
                for (d.states) |category| for (category.states) |*state| for (state.set) |patch| {
                    if (patch.prop != .mask or patch.value != .boolean or !patch.value.boolean) continue;
                    const target = findIn(t.nodes, @intCast(i), patch.node, true) orelse continue;
                    if (t.nodes[target].p.mask) continue;
                    try entries.append(t.a, .{ .scope = @intCast(i), .category = category.name, .state = state, .target = target });
                };
                current = d.base orelse t.model.nodes[d.root].component;
            }
        }
        if (entries.items.len == 0) return;
        for (t.nodes, 0..) |n, x| {
            var depth: u32 = maskDepth(t.nodes, @intCast(x));
            for (entries.items, 0..) |entry, k| {
                // Once per category: its first entry stands for it.
                const first = for (entries.items[0..k]) |other| {
                    if (other.scope == entry.scope and schema.eql(other.category, entry.category)) break false;
                } else true;
                if (!first) continue;
                var worst: u32 = 0;
                for (entries.items, 0..) |candidate, c| {
                    if (candidate.scope != entry.scope or !schema.eql(candidate.category, entry.category)) continue;
                    // Once per state: its first entry stands for it.
                    const lead = for (entries.items[0..c]) |other| {
                        if (other.scope == entry.scope and schema.eql(other.category, entry.category) and other.state == candidate.state) break false;
                    } else true;
                    if (!lead) continue;
                    var count: u32 = 0;
                    for (entries.items, 0..) |member, m| {
                        if (member.scope != entry.scope or !schema.eql(member.category, entry.category) or member.state != candidate.state) continue;
                        const seen = for (entries.items[0..m]) |other| {
                            if (other.scope == member.scope and schema.eql(other.category, member.category) and other.state == member.state and other.target == member.target) break true;
                        } else false;
                        if (!seen and within(t, @intCast(x), member.target)) count += 1;
                    }
                    worst = @max(worst, count);
                }
                depth += worst;
            }
            if (depth > draw.max_mask_depth) return maskTooDeep(n.p.name);
        }
    }

    fn commit(t: *Tree, id: Index, old: schema.Node, new: schema.Node) void {
        if (schema.equal(old, new)) return;
        const n = &t.nodes[id];
        n.p = new;
        t.revision +%= 1;
        t.markPaint(id);
        const pivot_changed = !schema.equal(old.pivot, new.pivot);
        if (old.rotation != new.rotation or (pivot_changed and (new.rotation != 0 or n.paint.rotation != 0))) {
            t.markSubtreePaint(id);
            if (n.parent) |parent| t.markInk(parent);
        }
        if (old.visible != new.visible or old.clip != new.clip or old.mask != new.mask or
            old.mask_show_graphic != new.mask_show_graphic or old.mask_invert != new.mask_invert or old.view3d != new.view3d)
        {
            t.paint_full = true;
            t.markInk(id);
        }
        if (!schema.equal(old.hit_padding, new.hit_padding)) t.markInk(id);
        const dimensions = !schema.equal(old.size, new.size) or !schema.equal(old.min, new.min) or !schema.equal(old.max, new.max);
        const position = old.anchor != new.anchor or pivot_changed or
            !schema.equal(old.offset, new.offset) or old.x_percent != new.x_percent or old.y_percent != new.y_percent;
        const bleed_changed = old.ignore_safe_area != new.ignore_safe_area and n.parent == 0 and t.document.kind == .screen;
        if (bleed_changed) {
            t.paint_full = true;
            t.markInk(0);
        }
        const flow = old.visible != new.visible or old.ignore_layout != new.ignore_layout or bleed_changed;
        const container = !schema.equal(old.layout, new.layout) or !schema.equal(old.padding, new.padding);
        const shrink_changed = dimensions and (shrinkForWidth(old) != null) != (shrinkForWidth(new) != null);
        if (new.text != null and (container or shrink_changed)) {
            n.text_dirty = true;
            t.markInk(id);
        }
        const asset = !schema.equal(schema.property(old, .tex), schema.property(new, .tex));
        const old_texture = n.texture;
        if (asset) n.texture = textureId(t.model, t.runtime_textures.items, new);
        const texture_size = new.size.w.usesTexture() or new.size.h.usesTexture();
        const text_changed = textChanged(old.text, new.text) or shrinkOutline(old) != shrinkOutline(new);
        if (text_changed) {
            t.invalidateText(n);
            t.markInk(id);
            if (!schema.equal(schema.property(old, .style), schema.property(new, .style))) n.style = null;
        }
        const region_changed = !schema.equal(schema.property(old, .region), schema.property(new, .region));
        const texture_extent_changed = if (asset and texture_size and !region_changed) blk: {
            if (schema.property(new, .region).?.region != null) break :blk false;
            const old_bounds = textureBounds(t.model, t.runtime_textures.items, old_texture);
            const new_bounds = textureBounds(t.model, t.runtime_textures.items, n.texture);
            break :blk if (old_bounds != null and new_bounds != null)
                !std.mem.eql(u32, old_bounds.?[2..4], new_bounds.?[2..4])
            else
                (old_bounds == null) != (new_bounds == null);
        } else false;
        if (dimensions or position or flow or container or
            (texture_size and (texture_extent_changed or region_changed)) or
            (text_changed and new.text != null and (new.size.w == .fit or new.size.h == .fit)))
        {
            n.measure_dirty = true;
            n.arrange_dirty = true;
            t.markLayout(if (dimensions or position or flow) n.parent orelse id else id);
        }
    }

    pub fn ignoresSafeArea(t: *const Tree, n: *const Node) bool {
        return n.p.ignore_safe_area and n.parent == 0 and t.document.kind == .screen;
    }

    pub fn markLayout(t: *Tree, start: Index) void {
        var id = start;
        while (true) {
            const n = &t.nodes[id];
            n.measure_dirty = true;
            n.arrange_dirty = true;
            if (n.boundary() or n.parent == null) {
                if (!n.queued) {
                    n.queued = true;
                    t.layout_dirty.appendAssumeCapacity(id);
                }
                return;
            }
            id = n.parent.?;
        }
    }

    pub fn markInk(t: *Tree, start: Index) void {
        var id: ?Index = start;
        while (id) |i| : (id = t.nodes[i].parent) {
            const n = &t.nodes[i];
            if (n.ink_dirty) break;
            n.ink_dirty = true;
        }
    }

    pub fn markPaint(t: *Tree, id: Index) void {
        t.nodes[id].paint_geometry_dirty = true;
        t.queuePaint(id);
    }

    fn queuePaint(t: *Tree, id: Index) void {
        const n = &t.nodes[id];
        if (n.paint_queued) return;
        n.paint_queued = true;
        t.paint_dirty.appendAssumeCapacity(id);
    }

    pub fn clearPaint(t: *Tree) void {
        for (t.paint_dirty.items) |id| {
            t.nodes[id].paint_queued = false;
            t.nodes[id].paint_geometry_dirty = false;
            t.nodes[id].paint_subtree = false;
        }
        t.paint_dirty.clearRetainingCapacity();
        t.paint_full = false;
    }

    fn validatePaint(transform: PaintTransform) Error!void {
        if (transform.sx == 0 or transform.sy == 0) return error.InvalidValue;
        inline for (@typeInfo(PaintTransform).@"struct".field_names) |field| {
            if (@FieldType(PaintTransform, field) == f32 and !std.math.isFinite(@field(transform, field))) return error.InvalidValue;
        }
        if (transform.pivot) |pv| {
            if (!std.math.isFinite(pv[0]) or !std.math.isFinite(pv[1])) return error.InvalidValue;
        }
    }

    /// A direct write: it also cancels the motions bound to this node's paint targets.
    pub fn setPaintTransform(t: *Tree, node_id: Id, transform: PaintTransform) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        try validatePaint(transform);
        t.cancelPaintBinds(node_id);
        clip.release(t, node_id, clip.all_paint_bits, null);
        t.storePaint(id, transform);
    }

    /// The paint channels a write takes: the scale (both axes), the translation, the rotation, the tint, the paint pivot,
    /// and whether the scale follows the parent's axes (`PaintTransform.parent_axes`).
    pub const PaintChannels = struct { scale: bool = false, offset: bool = false, rotation: bool = false, tint: bool = false, pivot: bool = false, parent_axes: bool = false };

    /// A direct write of only the `channels` of the node's paint transform: the other fields keep their values and the
    /// motions bound to them keep running; the motions bound to the written channels are cancelled. Allocation-free.
    pub fn setPaintChannels(t: *Tree, node_id: Id, channels: PaintChannels, transform: PaintTransform) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        var p = t.nodes[id].paint;
        if (channels.scale) {
            p.sx = transform.sx;
            p.sy = transform.sy;
        }
        if (channels.offset) {
            p.dx = transform.dx;
            p.dy = transform.dy;
        }
        if (channels.rotation) p.rotation = transform.rotation;
        if (channels.tint) p.tint = transform.tint;
        if (channels.pivot) p.pivot = transform.pivot;
        if (channels.parent_axes) p.parent_axes = transform.parent_axes;
        try validatePaint(p);
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            const hit = b.node == node_id and switch (b.target) {
                .scale, .scale_uniform => channels.scale,
                .paint_offset => channels.offset,
                .paint_rotation => channels.rotation,
                .paint_tint => channels.tint,
                .property, .material_param => false,
            };
            if (hit) {
                endBind(b, .cancel);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
        clip.release(t, node_id, clip.paintBits(channels), null);
        t.storePaint(id, p);
    }

    fn storePaint(t: *Tree, id: Index, transform: PaintTransform) void {
        const n = &t.nodes[id];
        if (schema.equal(n.paint, transform)) return;
        var old_geometry = n.paint;
        old_geometry.tint = transform.tint;
        const moved = !schema.equal(old_geometry, transform);
        n.paint = transform;
        t.revision +%= 1;
        t.queuePaint(id);
        n.paint_subtree = true;
        if (moved) {
            if (n.parent) |parent| t.markInk(parent);
        }
    }

    /// Clip playback writes a property through the ordinary path (layout and paint invalidation as for `set`) without
    /// taking it over from itself. A value the property refuses (a ring that overshoots a size) is skipped.
    pub fn clipWriteProperty(t: *Tree, index: Index, prop: schema.Property, value: schema.Value) void {
        if (prop == .alpha) {
            // Any byte is a valid alpha and it changes nothing but paint: what `commit` does for it, without the
            // node-wide validation and comparison (a fade writes it every frame).
            const n = &t.nodes[index];
            if (n.p.alpha == value.byte) return;
            n.p.alpha = value.byte;
            t.revision +%= 1;
            t.markPaint(index);
            return;
        }
        if (!schema.validValue(prop, value)) return;
        t.setResolvedValue(index, prop, value) catch {};
    }

    /// Clip playback writes a paint transform without taking it over from itself. A transform `setPaintTransform` would
    /// refuse (a zero or non-finite value) is skipped.
    pub fn clipWritePaint(t: *Tree, index: Index, transform: PaintTransform) void {
        validatePaint(transform) catch return;
        t.storePaint(index, transform);
    }

    /// A clip starting on node `node` takes the values `bits` (of `target`) from every other writer: a running state
    /// transition, the motions bound to them and other clips.
    pub fn clipClaim(t: *Tree, node: Id, target: schema.ClipTarget, bits: u32, player: usize) void {
        switch (target) {
            .alpha => t.cancelTransition(node, .alpha),
            .visible => t.cancelTransition(node, .visible),
            .fill_amount => t.cancelTransition(node, .fill_amount),
            .tile_offset => t.cancelTransition(node, .tile_offset),
            .w => t.cancelTransition(node, .w),
            .h => t.cancelTransition(node, .h),
            else => {},
        }
        var keep: usize = 0;
        for (0..t.bind_len) |i| {
            const b = t.binds[i];
            if (b.node == node and clip.bindBits(b.target.channel()) & bits != 0) {
                endBind(b, .cancel);
                continue;
            }
            t.binds[keep] = b;
            keep += 1;
        }
        t.bind_len = keep;
        clip.release(t, node, bits, player);
    }

    pub fn setDynamicPaint(t: *Tree, node_id: Id, hint: schema.DynamicPaint) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        if (schema.equal(t.nodes[id].p.dynamic, hint)) return;
        t.nodes[id].p.dynamic = hint;
        t.revision +%= 1;
        t.markPaint(id);
        t.paint_full = true;
    }

    /// Translate a subtree in canvas pixels without changing measurement or stack placement.
    pub fn setPositionOffset(t: *Tree, node_id: Id, offset: [2]f32) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        if (!std.math.isFinite(offset[0]) or !std.math.isFinite(offset[1])) return error.InvalidValue;
        if (schema.equal(t.nodes[id].position_offset, offset)) return;
        t.nodes[id].position_offset = offset;
        t.revision +%= 1;
        t.queuePaint(id);
        t.nodes[id].paint_subtree = true;
        if (t.nodes[id].parent) |parent| t.markInk(parent);
    }

    /// Draws `items` (canvas pixels from the node's top-left, cut to its rect) over the node's sprite and under its text,
    /// as one display-list command: the bars of a plot without a node per bar. The node borrows `items` until the next
    /// `setRects` or its removal. To show new contents, write them and call `setRects` again: only this node is emitted
    /// again, and no layout runs. Not carried over a hot reload.
    pub fn setRects(t: *Tree, node_id: Id, items: []const draw.RectFill) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        t.nodes[id].rects = items;
        t.revision +%= 1;
        t.markPaint(id);
    }

    /// Sets one parameter of the node's material (docs/ui-stack.md, "Materials"): `value` at byte `offset` of the shader's
    /// block, usually `@offsetOf(shader.Params, "name")` of the module `addMaterialShader` made. `value` is an `f32`, `i32`
    /// or `u32`, or an array or `@Vector` of 2 to 4 of one (checked at compile time); `offset` is a multiple of 4 and, for a
    /// built-in material, the start of a member of that type (asserted). Only this node changes; the screen's other nodes
    /// keep the preset's values. A clip animating the same bytes stops writing them, and a motion bound to them
    /// (`bindMotion` with `.material_param`) is cancelled, as for any property write. Fails with
    /// `error.InvalidProperty` for a node without a material and `error.InvalidValue` past the block. Not carried over a
    /// hot reload.
    pub fn setMaterialParam(t: *Tree, node_id: Id, offset: usize, value: anytype) Error!void {
        const id = t.slot(node_id) orelse return error.UnknownNode;
        try node_material.writeValue(t, id, offset, value);
        const lanes = comptime node_material.kindOf(@TypeOf(value)).lanes();
        const param = uib.materialParam(@intCast(offset), lanes);
        t.cancelMaterialBinds(node_id, param);
        clip.releaseParam(t, node_id, clip.claimBits(.material), param, null);
    }

    pub fn markSubtreePaint(t: *Tree, id: Index) void {
        t.markPaint(id);
        t.nodes[id].paint_subtree = true;
    }

    /// The locale tag and lookup context must stay valid until the next locale change.
    pub fn setLocale(t: *Tree, language: []const u8, localize: ?Localize) void {
        t.language = language;
        t.localize = localize;
        t.refreshText();
    }

    pub fn refreshText(t: *Tree) void {
        for (t.nodes, 0..) |*n, i| {
            if (n.p.text == null or (i >= t.static_count and n.item_root == null)) continue;
            t.invalidateText(n);
            const id: Index = @intCast(i);
            t.markPaint(id);
            t.markInk(id);
            if (n.p.size.w == .fit or n.p.size.h == .fit) t.markLayout(id);
        }
        t.revision +%= 1;
    }

    pub fn invalidateText(t: *Tree, n: *Node) void {
        n.text_dirty = true;
        t.setFxState(n, .none);
        n.fx_started = false;
        n.text_block = null;
        for (&n.text_cache) |*cached| {
            if (cached.*) |entry| t.engine.?.release(entry.layout.id);
            cached.* = null;
        }
    }

    pub fn textLayout(t: *Tree, n: *Node, wrap_width: ?f32) text.Error!?text.Layout {
        const style = n.p.text orelse return null;
        const shrink = shrinkForWidth(n.p);
        const width = if (style.wrap == .word or shrink != null) wrap_width else null;

        for (&n.text_cache, 0..) |*cached, i| {
            if (cached.*) |entry| {
                if (entry.width != width) continue;
                if (i != 0) std.mem.swap(?Node.TextEntry, &n.text_cache[0], cached);
                return entry.layout;
            }
        }
        const result = switch (style.str) {
            .literal => |bytes| try t.shapeText(n, style, width, shrink, bytes, null),
            .key => |key| try t.shapeText(n, style, width, shrink, if (t.localize) |loc| loc.lookup(loc.ptr, key) else key, null),
            .baked_rich => |b| try t.shapeRich(n, style, width, shrink, b),
            .rich, .rich_key => return error.InvalidAttributes,
        } orelse return null;
        n.text_cache[1] = n.text_cache[0];
        n.text_cache[0] = result;
        return result.layout;
    }

    fn shapeRich(t: *Tree, n: *Node, style: schema.Text, width: ?f32, shrink: ?schema.Shrink, baked: schema.String.BakedRich) text.Error!?Node.TextEntry {
        const args = if (n.text_args) |storage| &storage.table else null;
        const form = if (n.text_args) |storage| storage.form else default_text_form;
        if (baked.key) |key| if (t.localize) |loc| if (loc.lookupRich) |lookup| {
            const found = if (form != default_text_form and loc.lookupRichForm != null) loc.lookupRichForm.?(loc.ptr, key, form) else lookup(loc.ptr, key);
            if (found) |wire| {
                if (t.shapeRichWire(n, style, width, shrink, wire, args, t.model.rich_catalog)) |result| {
                    return result;
                } else |err| switch (err) {
                    // `inline` makes the error comptime-known, so its name is a literal and no table of every error name is linked
                    // (a hardened build keeps none: docs/host.md "Hardened builds").
                    inline error.InvalidAttributes, error.UnknownStyle, error.FontLoad => |known| std.log.scoped(.gk_ui).warn(
                        "lookupRich for '{s}' failed with {s}; using baked source",
                        .{ key, @errorName(known) },
                    ),
                    else => return err,
                }
            }
        };
        return t.shapeRichWire(n, style, width, shrink, baked.wire, args, null);
    }

    fn shapeRichWire(t: *Tree, n: *Node, style: schema.Text, width: ?f32, shrink: ?schema.Shrink, wire: []const u8, args: ?*const text.rich.Arguments, catalog: ?uib.RichCatalog) text.Error!?Node.TextEntry {
        const attributed = try t.decodeRich(wire, args, catalog);
        var result = (try t.shapeText(n, style, width, shrink, attributed.text, attributed.attrs)) orelse return null;
        result.rich_wire = wire;
        return result;
    }

    fn shapeText(t: *Tree, n: *Node, style: schema.Text, width: ?f32, shrink: ?schema.Shrink, bytes: []const u8, attrs: ?text.Attributes) text.Error!?Node.TextEntry {
        if (bytes.len == 0) return null;
        const engine = t.engine orelse return error.UnknownStyle;
        if (n.style == null) n.style = try engine.style(style.style);
        if (n.text_cache[1]) |entry| engine.release(entry.layout.id);
        n.text_cache[1] = null;
        const result = try engine.layout(&.{
            .style = n.style.?,
            .text = bytes,
            .max_width = if (style.wrap == .word) width else null,
            .shrink = if (shrink != null and width != null) .{
                .width = @max(0, width.? - 2 * shrinkOutline(n.p)),
                .min_scale = shrink.?.min_scale,
            } else null,
            .wrap = style.wrap,
            .max_lines = style.max_lines,
            .halign = style.halign,
            .line_height = style.line_height,
            .scale = t.scale,
            .lang = t.language,
            .direction = if (t.view) |view| view.textDirection() else null,
            .rich = attrs,
            .use_reserved_layout = n.reserved_text != null,
            .reserve_layout = n.reserved_text,
        });
        return .{ .width = width, .layout = result };
    }

    pub fn linkName(t: *Tree, node: Id, link: u16) ?[]const u8 {
        const n = t.readNode(node) orelse return null;
        const block = n.text_block orelse return null;
        const wire = block.rich_wire orelse return null;
        const capacity = text.rich_wire.capacity(wire) catch return null;
        if (link == 0 or link > capacity.links) return null;
        // Layout already reserved these buffers for this wire.
        const buffers = t.rich_decode.buffers(.failing, capacity, false) catch return null;
        const parsed = text.rich_wire.decode(wire, buffers) catch return null;
        return parsed.links[link - 1];
    }

    fn decodeRich(t: *Tree, wire: []const u8, args: ?*const text.rich.Arguments, catalog: ?uib.RichCatalog) text.Error!text.rich.Attributed {
        var capacity = text.rich_wire.capacity(wire) catch return error.InvalidAttributes;
        const parsed = text.rich_wire.decode(wire, try t.rich_decode.buffers(t.a, capacity, false)) catch return error.InvalidAttributes;
        for (parsed.attrs.objects) |object| {
            if (object.icon.id >= t.model.textures.len) return error.InvalidAttributes;
        }
        if (catalog) |ids| if (!ids.accepts(parsed.attrs.styles)) return error.InvalidAttributes;
        if (args == null or parsed.slots.len == 0) return parsed;
        capacity.text = parsed.text.len;
        for (parsed.slots) |arg_slot| {
            if (args.?[arg_slot.index]) |arg| capacity.text = std.math.add(usize, capacity.text, arg.len) catch return error.OutOfMemory;
        }
        return text.rich.substitute(parsed, args.?.*, try t.rich_substitute.buffers(t.a, capacity, true)) catch return error.InvalidAttributes;
    }
};

fn shrinkForWidth(p: schema.Node) ?schema.Shrink {
    const style = p.text orelse return null;
    if ((p.size.w == .fit and p.max.w == null) or (p.size.w == .aspect and p.size.h == .fit)) return null;
    return style.shrink;
}

pub fn shrinkOutline(p: schema.Node) f32 {
    if (shrinkForWidth(p) == null) return 0;
    const outline = p.text.?.outline orelse return 0;
    return outline.width;
}

fn textChanged(a: ?schema.Text, b: ?schema.Text) bool {
    var first = a orelse return b != null;
    const second = b orelse return true;
    first.tint = second.tint;
    first.outline = second.outline;
    return !schema.equal(first, second);
}

fn textureId(model: uib.Model, runtime: []const ?RuntimeTexture, p: schema.Node) ?draw.TextureId {
    const value = schema.property(p, .tex) orelse return null;
    return findTexture(model, runtime, value.string);
}

fn findTexture(model: uib.Model, runtime: []const ?RuntimeTexture, name: []const u8) ?draw.TextureId {
    if (name.len == 0) return null;
    for (model.textures, 0..) |texture, i| {
        if (schema.eql(texture.path, name)) return @intCast(i);
    }
    for (runtime, model.textures.len..) |slot, i| {
        const texture = slot orelse continue;
        if (schema.eql(texture.name, name)) return @intCast(i);
    }
    return null;
}

fn textureBounds(model: uib.Model, runtime: []const ?RuntimeTexture, id: ?draw.TextureId) ?[4]u32 {
    const index = id orelse return null;
    if (index < model.textures.len) {
        const baked = model.textures[index];
        return .{ 0, 0, baked.width, baked.height };
    }
    return runtime[index - model.textures.len].?.bounds;
}

/// Masks on the path from the root to `index`, `index` included.
fn maskDepth(nodes: []const Node, index: Index) u32 {
    var depth: u32 = 0;
    var at: ?Index = index;
    while (at) |i| : (at = nodes[i].parent) depth += @intFromBool(nodes[i].p.mask);
    return depth;
}

fn maskTooDeep(name: []const u8) Error {
    std.log.scoped(.gk_ui).warn("soft masks nest deeper than {d} at node '{s}': a mask inside {d} masks is not supported", .{ draw.max_mask_depth, name, draw.max_mask_depth });
    return error.MaskDepth;
}

fn isAtlasRegion(runtime: []const ?RuntimeTexture, baked: usize, id: ?draw.TextureId) bool {
    const index = id orelse return false;
    return index >= baked and runtime[index - baked].?.region;
}

fn validateProperties(p: schema.Node, bounds: ?[4]u32, atlas_region: bool) Error!void {
    if ((p.fill != null or p.flip_x or p.flip_y) and p.sprite == null and p.nine == null) return error.InvalidValue;
    if (p.tile) |tile| {
        if (p.sprite == null or !std.math.isFinite(tile.scale) or tile.scale <= 0 or atlas_region) return error.InvalidValue;
    }
    if (p.fill) |fill| {
        if (!std.math.isFinite(fill.start_angle)) return error.InvalidValue;
    }
    if (p.text) |style| {
        if (style.shrink != null and (style.wrap != .none or !schema.validValue(.shrink, .{ .shrink = style.shrink })))
            return error.InvalidValue;
    }
    if (!schema.boundsOrdered(p.min.w, p.max.w) or !schema.boundsOrdered(p.min.h, p.max.h)) return error.InvalidValue;
    if ((p.size.w == .aspect or p.size.w == .texture_aspect) and
        (p.size.h == .aspect or p.size.h == .texture_aspect)) return error.InvalidValue;
    if ((p.size.w == .texture_aspect or p.size.h == .texture_aspect) and p.sprite == null and p.nine == null)
        return error.InvalidValue;
    if (schema.property(p, .tex)) |value| {
        if (value.string.len != 0) {
            const tex = bounds orelse return error.InvalidValue;
            const region = schema.property(p, .region).?.region;
            const border = if (p.nine) |nine| nine.border else 0;
            if (schema.textureIssue(tex[2], tex[3], region, border, p.tile != null) != null) return error.InvalidValue;
        }
    }
    if (schema.property(p, .tint)) |value| {
        if (draw.Color.parse(value.string, 255) == null) return error.InvalidValue;
    }
}

fn assign(n: *schema.Node, prop: schema.Property, v: schema.Value) bool {
    switch (prop) {
        .w => n.size.w = v.size,
        .h => n.size.h = v.size,
        .min_w => n.min.w = v.limit,
        .min_h => n.min.h = v.limit,
        .max_w => n.max.w = v.limit,
        .max_h => n.max.h = v.limit,
        .x => n.offset[0] = v.number,
        .y => n.offset[1] = v.number,
        .x_percent => n.x_percent = v.limit,
        .y_percent => n.y_percent = v.limit,
        .anchor => n.anchor = v.anchor,
        .pivot => n.pivot = v.pair,
        .rotation => n.rotation = v.number,
        .padding => n.padding = v.pair,
        .hit_padding => n.hit_padding = v.pair,
        .layout => n.layout = v.layout,
        .gap => switch (n.layout) {
            .row => |*stack| stack.gap = v.number,
            .column => |*stack| stack.gap = v.number,
            .free => return false,
        },
        .ignore_layout => n.ignore_layout = v.boolean,
        .visible => n.visible = v.boolean,
        .clip => n.clip = v.boolean,
        .ignore_safe_area => n.ignore_safe_area = v.boolean,
        .mask => n.mask = v.boolean,
        .mask_show_graphic => n.mask_show_graphic = v.boolean,
        .mask_invert => n.mask_invert = v.boolean,
        .view3d => n.view3d = @intCast(v.count),
        .fill_amount => if (n.fill) |*f| {
            f.amount = v.number;
        } else return false,
        .tile_offset => if (n.tile) |*tile| {
            tile.offset = v.pair;
        } else return false,
        .flip_x => if (n.sprite != null or n.nine != null) {
            n.flip_x = v.boolean;
        } else return false,
        .flip_y => if (n.sprite != null or n.nine != null) {
            n.flip_y = v.boolean;
        } else return false,
        .alpha => n.alpha = v.byte,
        .tex => if (n.sprite) |*s| {
            s.tex = v.string;
        } else if (n.nine) |*s| {
            s.tex = v.string;
        } else return false,
        .region => if (n.sprite) |*s| {
            s.region = v.region;
        } else if (n.nine) |*s| {
            s.region = v.region;
        } else return false,
        .border => if (n.nine) |*s| {
            s.border = v.number;
        } else return false,
        .border_scale => if (n.nine) |*s| {
            s.border_scale = v.number;
        } else return false,
        .tint => if (n.sprite) |*s| {
            s.tint = v.string;
        } else if (n.nine) |*s| {
            s.tint = v.string;
        } else if (n.text) |*s| {
            s.tint = v.string;
        } else return false,
        .text => if (n.text) |*s| {
            s.str = v.text;
        } else return false,
        .style => if (n.text) |*s| {
            s.style = v.string;
        } else return false,
        .font_file => if (n.text) |*s| {
            s.font_file = v.font_file;
        } else return false,
        .halign => if (n.text) |*s| {
            s.halign = v.halign;
        } else return false,
        .valign => if (n.text) |*s| {
            s.valign = v.valign;
        } else return false,
        .wrap => if (n.text) |*s| {
            s.wrap = v.wrap;
        } else return false,
        .max_lines => if (n.text) |*s| {
            s.max_lines = v.count;
        } else return false,
        .line_height => if (n.text) |*s| {
            s.line_height = v.number;
        } else return false,
        .outline => if (n.text) |*s| {
            s.outline = v.outline;
        } else return false,
        .shrink => if (n.text) |*s| {
            s.shrink = v.shrink;
        } else return false,
        .state => return false,
    }
    return true;
}

fn remap(indices: []const Index, id: ?Index) ?Index {
    return if (id) |i| indices[i] else null;
}

fn shift(id: ?Index, offset: Index) ?Index {
    return if (id) |i| i + offset else null;
}

fn findIn(nodes: []const Node, root: Index, path: []const u8, authored_only: bool) ?Index {
    if (root >= nodes.len) return null;
    if (path.len == 0) return root;
    var cur = root;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        var runtime_match: ?Index = null;
        var child = nodes[cur].first;
        while (child) |id| : (child = nodes[id].next) {
            if (!schema.eql(nodes[id].p.name, part)) continue;
            if (nodes[id].component == null) break;
            if (!authored_only and runtime_match == null) runtime_match = id;
        }
        cur = child orelse runtime_match orelse return null;
    }
    return cur;
}

fn findState(model: uib.Model, origin: ?u32, selection: schema.Selection) ?schema.State {
    var current = origin;
    while (current) |doc| {
        const d = model.documents[doc];
        for (d.states) |group| {
            if (!schema.eql(group.name, selection.category)) continue;
            for (group.states) |state| {
                if (schema.eql(state.name, selection.name)) return state;
            }
        }
        current = d.base orelse model.nodes[d.root].component;
    }
    return null;
}

/// The selection spelled with the model's own strings, which outlive the caller's.
fn canonicalSelection(model: uib.Model, origin: ?u32, selection: schema.Selection) ?schema.Selection {
    var current = origin;
    while (current) |doc| {
        const d = model.documents[doc];
        for (d.states) |group| {
            if (!schema.eql(group.name, selection.category)) continue;
            for (group.states) |state| {
                if (schema.eql(state.name, selection.name)) return .{ .category = group.name, .name = state.name };
            }
        }
        current = d.base orelse model.nodes[d.root].component;
    }
    return null;
}

/// The transition for entering a selection's state: the state's own, else its category's.
fn findTransition(model: uib.Model, origin: ?u32, selection: schema.Selection) ?schema.Transition {
    var current = origin;
    while (current) |doc| {
        const d = model.documents[doc];
        for (d.states) |group| {
            if (!schema.eql(group.name, selection.category)) continue;
            for (group.states) |state| {
                if (schema.eql(state.name, selection.name)) return state.transition orelse group.transition;
            }
        }
        current = d.base orelse model.nodes[d.root].component;
    }
    return null;
}

const work_limit = 4_000_000;
const depth_limit = 256;
const CategoryKey = struct { scope: Index, name: []const u8 };

const BaseValues = struct {
    heads: std.AutoHashMapUnmanaged(Address, usize) = .empty,
    records: std.ArrayList(Record) = .empty,
    origins: std.ArrayList(Origin) = .empty,

    const Address = struct { id: Index, prop: schema.Property };
    const Record = struct { write: Write, prev: ?usize };
    const Origin = struct { category: CategoryKey, parent: ?usize };
    const empty: BaseValues = .{};

    fn deinit(base: *BaseValues, a: Allocator) void {
        base.heads.deinit(a);
        base.records.deinit(a);
        base.origins.deinit(a);
    }

    fn remember(base: *BaseValues, a: Allocator, id: Index, write: Write) Error!void {
        const prop = if (write.prop == .gap) .layout else write.prop;
        try base.records.ensureUnusedCapacity(a, 1);
        const head = try base.heads.getOrPut(a, .{ .id = id, .prop = prop });
        const record: Record = .{
            .write = write,
            .prev = if (head.found_existing) head.value_ptr.* else null,
        };
        head.value_ptr.* = base.records.items.len;
        base.records.appendAssumeCapacity(record);
    }

    fn includes(base: BaseValues, start: ?usize, excluded: []const CategoryKey) bool {
        var next = start;
        while (next) |index| {
            const origin = base.origins.items[index];
            for (excluded) |category| {
                if (origin.category.scope == category.scope and schema.eql(origin.category.name, category.name)) return true;
            }
            next = origin.parent;
        }
        return false;
    }

    fn property(base: BaseValues, model: uib.Model, node: *const Node, prop: schema.Property, excluded: CategoryKey) Error!?schema.Value {
        var next = base.heads.get(.{ .id = node.base_id, .prop = prop });
        var gap: ?f32 = null;
        var value: ?schema.Value = null;
        var exclusions: [depth_limit]CategoryKey = undefined;
        exclusions[0] = excluded;
        var len: usize = 1;
        while (next) |index| {
            const record = base.records.items[index];
            next = record.prev;
            const write = record.write;
            if (base.includes(write.origin, exclusions[0..len])) continue;
            // An authored reset masks earlier writes from its own category.
            if (write.restore) |category| {
                if (len == exclusions.len) return error.ExpansionLimit;
                exclusions[len] = category;
                len += 1;
            } else if (write.prop != .gap) {
                value = write.value;
                break;
            } else if (gap == null) gap = write.value.number;
        }
        var result = value orelse schema.property(model.nodes[node.base_record].local, prop) orelse return null;
        if (gap) |number| switch (result.layout) {
            .row, .column => |*stack| stack.gap = number,
            .free => {},
        };
        return result;
    }
};

const Write = struct {
    id: Index,
    prop: schema.Property,
    value: schema.Value = undefined,
    origin: ?usize = null,
    restore: ?CategoryKey = null,

    fn apply(write: Write, node: *schema.Node, model: uib.Model, target: *const Node, base: BaseValues) Error!bool {
        const excluded = write.restore orelse return assign(node, write.prop, write.value);
        if (write.prop == .gap) {
            const value = (try base.property(model, target, .layout, excluded)).?;
            const gap = switch (value.layout) {
                .free => return assign(node, .layout, value),
                .row, .column => |stack| stack.gap,
            };
            if (node.layout == .free) node.layout = value.layout;
            return assign(node, .gap, .{ .number = gap });
        }
        const value = try base.property(model, target, write.prop, excluded) orelse return false;
        return assign(node, write.prop, value);
    }
};

fn hasStateDefaults(model: uib.Model) bool {
    for (model.documents) |doc| for (doc.states) |category| for (category.states) |state| {
        if (state.reset.len != 0) return true;
    };
    return false;
}

const Collector = struct {
    a: Allocator,
    model: uib.Model,
    nodes: []const Node,
    origins: ?*std.ArrayList(BaseValues.Origin) = null,
    writes: *std.ArrayList(Write),
    budget: *usize,

    fn spend(c: Collector, n: usize, depth: usize) Error!void {
        if (depth >= depth_limit or n > c.budget.*) return error.ExpansionLimit;
        c.budget.* -= n;
    }

    fn select(c: Collector, id: Index, selection: schema.Selection, depth: usize, parent: ?usize) Error!void {
        const state = findState(c.model, c.nodes[id].state_doc, selection) orelse return error.UnknownState;
        try c.spend(state.reset.len, depth);
        const category: CategoryKey = .{ .scope = c.nodes[id].base_id, .name = selection.category };
        const origin = if (c.origins) |origins| blk: {
            const index = origins.items.len;
            try origins.append(c.a, .{ .category = category, .parent = parent });
            break :blk index;
        } else null;
        for (state.reset) |reset| {
            const target = findIn(c.nodes, id, reset.node, true) orelse return error.UnknownNode;
            try c.writes.append(c.a, .{ .id = target, .prop = reset.prop, .origin = origin, .restore = category });
        }
        try c.collect(id, state.set, depth, origin);
    }

    fn collect(c: Collector, id: Index, patches: []const schema.Patch, depth: usize, origin: ?usize) Error!void {
        try c.spend(patches.len, depth);
        for (patches) |patch| {
            if (patch.prop != .state) continue;
            const target = findIn(c.nodes, id, patch.node, true) orelse return error.UnknownNode;
            try c.spend(patch.value.state.len, depth);
            for (patch.value.state) |selection| try c.select(target, selection, depth + 1, origin);
        }
        for (patches) |patch| {
            if (patch.prop == .state) continue;
            const target = findIn(c.nodes, id, patch.node, true) orelse return error.UnknownNode;
            try c.writes.append(c.a, .{ .id = target, .prop = patch.prop, .value = patch.value, .origin = origin });
        }
    }
};

const Builder = struct {
    a: Allocator,
    model: uib.Model,
    nodes: []Node,
    len: usize = 0,
    writes: std.ArrayList(Write) = .empty,
    budget: usize = work_limit,
    base_values: *BaseValues,
    keep_base: bool,
    blocks: *std.ArrayList([16]u32),

    fn instantiate(b: *Builder, index: u32, doc: ?u32, parent: ?Index, reuse: ?Index, depth: usize) Error!Index {
        if (depth >= depth_limit or b.budget == 0) return error.ExpansionLimit;
        b.budget -= 1;
        const record = b.model.nodes[index];
        const local = record.local;
        const id = if (reuse) |id| id else blk: {
            // countInstances checks only document-root extents; an unvalidated model can disagree with it.
            if (b.len == b.nodes.len) return error.ExpansionLimit;
            const id: Index = @intCast(b.len);
            b.len += 1;
            b.nodes[id] = .{ .p = local, .parent = parent, .base_id = id };
            if (parent) |p| {
                if (b.nodes[p].last) |last| {
                    b.nodes[last].next = id;
                    b.nodes[id].prev = last;
                } else b.nodes[p].first = id;
                b.nodes[p].last = id;
            }
            break :blk id;
        };
        const prototype = record.component orelse if (doc) |d| b.model.documents[d].base else null;
        if (prototype) |base| {
            _ = try b.instantiate(b.model.documents[base].root, base, parent, id, depth + 1);
        } else {
            b.nodes[id].p = local;
            b.nodes[id].base_record = index;
            try node_material.init(&b.nodes[id], b.model, index, b.a, b.blocks);
        }
        b.nodes[id].p.name = local.name;
        if (local.dynamic.enabled()) b.nodes[id].p.dynamic = local.dynamic;
        b.nodes[id].state_doc = doc orelse record.component;

        var child = index + 1;
        while (child < record.end) : (child = b.model.nodes[child].end) {
            const mount = b.model.nodes[child].local.mount;
            const target = findIn(b.nodes[0..b.len], id, mount, true) orelse return error.UnknownNode;
            _ = try b.instantiate(child, null, target, null, depth + 1);
        }

        b.writes.clearRetainingCapacity();
        const collector: Collector = .{ .a = b.a, .model = b.model, .nodes = b.nodes[0..b.len], .origins = if (b.keep_base) &b.base_values.origins else null, .writes = &b.writes, .budget = &b.budget };
        if (local.state.len != 0) {
            const selection: schema.Patch = .{ .prop = .state, .value = .{ .state = local.state } };
            try collector.collect(id, &.{selection}, 0, null);
        }
        try collector.collect(id, local.overrides, 0, null);
        const defaults = schema.defaultPropertyBits(local) & ~local.authored_defaults;
        var touched: u64 = 0;
        for (b.writes.items) |write| {
            const node = &b.nodes[write.id];
            if (!try write.apply(&node.p, b.model, node, b.base_values.*)) return error.InvalidProperty;
            if (b.keep_base) try b.base_values.remember(b.a, node.base_id, write);
            if (write.id == id) touched |= schema.propertyBit(write.prop);
        }
        if (prototype == null and local.state.len != 0) {
            for (std.enums.values(schema.Property)) |prop| {
                if ((touched & ~defaults) & schema.propertyBit(prop) == 0) continue;
                if (schema.property(local, prop)) |value| {
                    if (!assign(&b.nodes[id].p, prop, value)) return error.InvalidProperty;
                    if (b.keep_base) try b.base_values.remember(b.a, b.nodes[id].base_id, .{ .id = id, .prop = prop, .value = value });
                }
            }
        }
        return id;
    }

    fn order(b: Builder, id: Index, indices: []Index, next: *Index, depth: usize) Error!void {
        if (depth >= depth_limit) return error.ExpansionLimit;
        const index = next.*;
        indices[id] = index;
        next.* += 1;
        var child = b.nodes[id].first;
        while (child) |i| : (child = b.nodes[i].next) try b.order(i, indices, next, depth + 1);
    }
};
