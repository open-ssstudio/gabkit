//! Source validation and deterministic flattening for ui-bake.
const std = @import("std");
const schema = @import("schema.zig");
const zon = @import("zon.zig");
const uib = @import("uib.zig");
const rich = @import("gk_ui_text_api").rich;
const rich_wire = @import("gk_ui_text_api").rich_wire;
const text = @import("gk_ui_text_api");
const Tree = @import("tree.zig").Tree;
const clip_bake = @import("clip_bake.zig");
const material_bake = @import("material_bake.zig");
const material_layout = @import("material_layout.zig");
const draw = @import("draw.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Input = struct {
    path: []const u8,
    document: schema.Document,
};

pub const Palette = std.json.ArrayHashMap([]const u8);

pub fn readPalette(d: *zon.Diagnostics, path: []const u8, source: []const u8) !Palette {
    const palette = std.json.parseFromSliceLeaky(Palette, d.arena, source, .{ .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return err;
        try d.add("{s}: invalid palette object ({s})", .{ path, @errorName(err) });
        return .{};
    };
    for (palette.map.keys(), palette.map.values()) |key, value| {
        if (key.len == 0 or std.mem.startsWith(u8, key, "#") or hex(value) == null)
            try d.add("{s}: invalid palette entry '{s}' = '{s}'", .{ path, key, value });
    }
    return palette;
}

fn hex(value: []const u8) ?u24 {
    const digits = if (std.mem.startsWith(u8, value, "#")) value[1..] else value;
    if (digits.len != 6) return null;
    for (digits) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(u24, digits, 16) catch null;
}

pub fn rgb(arena: Allocator, color: u24) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "#{X:0>6}", .{color});
}

pub const RichNames = struct {
    styles: []const rich.Named(text.StyleId) = &.{},
    /// PNG paths relative to the bake directory, with one-em baseline metrics.
    icons: []const Icon = &.{},
    fx: []const rich.Named(u16) = &.{},

    pub const Icon = struct {
        name: []const u8,
        value: []const u8,
        inherit_tint: bool = false,
    };
};

/// Builds a model in the diagnostics arena. Existing diagnostics also cause BakeFailed.
pub fn build(gpa: Allocator, diag: *zon.Diagnostics, io: Io, project: Io.Dir, inputs: []const Input, palette: Palette) !uib.Model {
    return buildWithRichNames(gpa, diag, io, project, inputs, palette, .{});
}

pub fn buildWithRichNames(gpa: Allocator, diag: *zon.Diagnostics, io: Io, project: Io.Dir, inputs: []const Input, palette: Palette, names: RichNames) !uib.Model {
    return buildWithReads(gpa, diag, io, project, inputs, palette, names, null);
}

/// Paths (relative to the project directory, as the baker opened them) of the font and texture files a bake read.
pub const Reads = std.ArrayList([]const u8);

/// Like `buildWithRichNames`; when `reads` is set, every font and texture file the bake opened is appended to it, so a
/// build system can tell what else the result depends on.
pub fn buildWithReads(gpa: Allocator, diag: *zon.Diagnostics, io: Io, project: Io.Dir, inputs: []const Input, palette: Palette, names: RichNames, reads: ?*Reads) !uib.Model {
    return buildWithMaterials(gpa, diag, io, project, inputs, palette, names, reads, &.{});
}

/// Like `buildWithReads`, with the layouts of the game's material shaders (`material_layout.readAll` of the layout files), so
/// a document's `.materials` may name them. The built-in materials need none. A layout that `Layout.problem` refuses, or one
/// that takes a built-in's name or another layout's, fails the bake with a diagnostic.
pub fn buildWithMaterials(gpa: Allocator, diag: *zon.Diagnostics, io: Io, project: Io.Dir, inputs: []const Input, palette: Palette, names: RichNames, reads: ?*Reads, material_layouts: []const material_layout.Layout) !uib.Model {
    for (material_layouts, 0..) |l, i| {
        var why = l.problem();
        if (material_layout.builtin(l.name) != null) why = "the name of a built-in material";
        for (material_layouts[0..i]) |other| {
            if (std.mem.eql(u8, other.name, l.name)) why = "a second layout for the same shader";
        }
        if (why) |message| try diag.add("material layout '{s}': {s}", .{ l.name, message });
    }
    if (diag.messages.items.len != 0) return error.BakeFailed;
    var b: Baker = .{
        .reads = reads,
        .a = diag.arena,
        .diag = diag,
        .io = io,
        .project = project,
        .inputs = try diag.arena.dupe(Input, inputs),
        .palette = palette,
    };
    const colors = try b.a.alloc(rich.Named(text.Tint), palette.map.count());
    var color_count: usize = 0;
    for (palette.map.keys(), palette.map.values()) |name, value| {
        const rgb_value = hex(value) orelse continue;
        colors[color_count] = .{ .name = name, .value = .{ @truncate(rgb_value >> 16), @truncate(rgb_value >> 8), @truncate(rgb_value), 255 } };
        color_count += 1;
    }
    const icons = try b.a.alloc(rich.Named(text.Icon), names.icons.len);
    var icon_count: usize = 0;
    for (names.icons) |icon| {
        const loc: Location = .{ .file = "<rich names>", .field = ".icons" };
        if (!rich.validName(icon.name) or icon.value.len == 0 or iconNameExists(icons[0..icon_count], icon.name)) {
            try b.problem(loc, "", "invalid or duplicate icon '{s}'", .{icon.name});
            continue;
        }
        const path = try b.texture(loc, ".", "", icon.value);
        const id = b.texture_index.get(path) orelse continue;
        icons[icon_count] = .{ .name = icon.name, .value = .{ .id = id, .inherit_tint = icon.inherit_tint } };
        icon_count += 1;
    }
    b.rich_names = .{ .styles = names.styles, .palette = colors[0..color_count], .icons = icons[0..icon_count], .fx = names.fx };
    std.mem.sort(Input, b.inputs, {}, lessThan);
    if (inputs.len == 0 and diag.messages.items.len == 0) try diag.add("no .ui.zon documents", .{});
    for (b.inputs, 0..) |in, i| {
        if (!validString(in.document.name, false)) try diag.add("{s}: invalid document name", .{in.path});
        const entry = try b.names.getOrPut(b.a, in.document.name);
        if (entry.found_existing) {
            try diag.add("{s}: duplicate document '{s}' (first in {s})", .{ in.path, in.document.name, b.inputs[entry.value_ptr.*].path });
        } else entry.value_ptr.* = @intCast(i);
    }

    const docs = try b.a.alloc(uib.Document, b.inputs.len);
    // Each preset's second texture, in document then preset order (`material_bake.run`).
    var preset_textures: std.ArrayList(u32) = .empty;
    for (b.inputs, docs) |*in, *out| {
        const doc = in.document;
        const loc: Location = .{ .file = in.path, .field = ".root" };
        if (doc.extends != null and (doc.kind != .component or doc.root.instance != null))
            try b.problem(loc, ".extends", "only a component root without an instance can extend", .{});
        if (doc.canvas) |canvas| for (canvas) |v| {
            if (!std.math.isFinite(v) or v <= 0) try b.problem(loc, ".canvas", "expected positive finite extents", .{});
        };
        if (!schema.assetPath(doc.asset_root)) try b.problem(loc, ".asset_root", "expected a relative directory", .{});
        if (!doc.scaler.valid()) try b.problem(loc, ".scaler", "expected positive finite scales, extents and DPI, and match between 0 and 1", .{});
        const base = try b.reference(loc, ".extends", doc.extends);
        const root: u32 = @intCast(b.nodes.items.len);
        if (doc.root.mount.len != 0) try b.problem(loc, "mount", "a document root cannot be mounted", .{});
        try b.flatten(&in.document.root, loc, base, doc.asset_root, 2);
        for (doc.materials) |preset| {
            const path = if (preset.texture) |tex| try b.texture(loc, doc.asset_root, try std.fmt.allocPrint(b.a, "{s}.texture", .{try zon.mapField(b.a, ".materials", preset.name)}), tex) else "";
            try preset_textures.append(b.a, if (path.len == 0) uib.no_index else b.texture_index.get(path) orelse uib.no_index);
        }
        try b.unique(schema.Exposure, loc, ".exposes", doc.exposes, false);
        try b.unique(schema.Category, loc, ".states", doc.states, true);
        for (doc.behaviors, 0..) |name, i| {
            if (!validString(name, false)) try b.problem(loc, ".behaviors", "invalid behavior name", .{});
            for (doc.behaviors[0..i]) |prev| if (eql(prev, name)) {
                try b.problem(loc, ".behaviors", "duplicate behavior '{s}'", .{name});
                break;
            };
        }
        for (doc.exposes) |exposure| {
            if (!schema.nodePath(exposure.node) or
                (if (exposure.prop == .state) !validString(exposure.category, true) or eql(exposure.category, "none") else exposure.category.len != 0))
            {
                const field = try zon.mapField(b.a, ".exposes", exposure.name);
                try b.problem(loc, field, "invalid exposure address; use a bare state address for an uncategorized exposure (.none)", .{});
            }
        }
        const categories = try b.a.dupe(schema.Category, doc.states);
        for (categories) |*category| {
            if (eql(category.name, "none")) try b.problem(loc, ".states", "'none' is reserved for uncategorized states", .{});
            try b.unique(schema.State, loc, "state", category.states, false);
            const states = try b.a.dupe(schema.State, category.states);
            for (states) |*state| {
                const field = try stateField(b.a, category.name, state.name);
                state.set = try b.patches(loc, doc.asset_root, state.set, field, true);
                state.reset = &.{};
            }
            category.states = states;
        }
        try b.transitions(loc, doc.transitions, categories);
        out.* = .{
            .name = doc.name,
            .kind = doc.kind,
            .canvas = doc.canvas,
            .scaler = doc.scaler,
            .base = base,
            .root = root,
            .states = categories,
            .exposes = doc.exposes,
            .behaviors = doc.behaviors,
        };
    }
    var model: uib.Model = .{
        .documents = docs,
        .nodes = b.nodes.items,
        .textures = b.textures.items,
        .rich_catalog = .{
            .styles = try catalogIds(text.StyleId, b.a, names.styles),
            .fx = try catalogIds(u16, b.a, names.fx),
        },
    };
    for (try uib.cycles(b.a, model)) |edge| {
        const field = if (edge.node == null) ".extends" else "instance";
        const loc: Location = if (edge.node) |node| b.locations.items[node] else .{ .file = b.inputs[edge.from].path, .field = ".root" };
        try b.problem(loc, field, "cyclic instance/extends reference '{s}' → '{s}'", .{ docs[edge.from].name, docs[edge.to].name });
        // Remove the back edge so validation can continue through independent assignments.
        if (edge.node) |node| b.nodes.items[node].component = null else docs[edge.from].base = null;
    }
    var normalization_error: ?uib.ReadError = null;
    if (diag.messages.items.len == 0) {
        uib.bakeStateDefaults(gpa, b.a, model, b.issueSink()) catch |err| {
            if (err == error.OutOfMemory) return err;
            normalization_error = err;
        };
    }
    const runtime_checks = try gpa.alloc(bool, model.nodes.len);
    defer gpa.free(runtime_checks);
    @memset(runtime_checks, false);
    try uib.checkBaked(gpa, model, b.issueSink(), runtime_checks);
    if (diag.messages.items.len != 0) return error.BakeFailed;
    if (normalization_error) |err| return err;
    try b.checkStateDefaults(gpa, model, runtime_checks);
    try b.checkMaskDepth(gpa, model);
    if (diag.messages.items.len != 0) return error.BakeFailed;
    try material_bake.run(diag, b.inputs, docs, &model, material_layouts, palette, b.locations.items, preset_textures.items);
    if (diag.messages.items.len != 0) return error.BakeFailed;
    try clip_bake.run(gpa, diag, b.inputs, docs, &model, palette, material_layouts);
    try b.transitionClips(docs);
    if (diag.messages.items.len != 0) return error.BakeFailed;
    return model;
}

fn catalogIds(comptime T: type, a: Allocator, names: []const rich.Named(T)) Allocator.Error![]const T {
    const ids = try a.alloc(T, names.len);
    for (names, ids) |name, *id| id.* = name.value;
    std.mem.sort(T, ids, {}, std.sort.asc(T));
    var count: usize = 0;
    for (ids) |id| {
        if (count != 0 and ids[count - 1] == id) continue;
        ids[count] = id;
        count += 1;
    }
    return ids[0..count];
}

fn iconNameExists(icons: []const rich.Named(text.Icon), name: []const u8) bool {
    for (icons) |icon| if (eql(icon.name, name)) return true;
    return false;
}

fn categoryKey(name: []const u8) []const u8 {
    return if (name.len == 0) "none" else name;
}

fn stateField(a: Allocator, category: []const u8, state: []const u8) Allocator.Error![]const u8 {
    const group = try zon.mapField(a, ".states", categoryKey(category));
    return zon.mapField(a, group, state);
}

fn lessThan(_: void, a: Input, b: Input) bool {
    return switch (std.mem.order(u8, a.document.name, b.document.name)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a.path, b.path),
    };
}

/// Where a node or a problem is in the source: the file and the field path.
pub const Location = struct { file: []const u8, field: []const u8 };

const Baker = struct {
    a: Allocator,
    diag: *zon.Diagnostics,
    io: Io,
    project: Io.Dir,
    inputs: []Input,
    palette: Palette,
    rich_names: rich.Names = .{},
    rich_sources: std.StringHashMapUnmanaged([]const u8) = .empty,
    names: std.StringHashMapUnmanaged(u32) = .empty,
    texture_index: std.StringHashMapUnmanaged(u32) = .empty,
    textures: std.ArrayList(uib.Texture) = .empty,
    nodes: std.ArrayList(uib.Node) = .empty,
    locations: std.ArrayList(Location) = .empty,
    reads: ?*Reads = null,

    fn checkStateDefaults(b: *Baker, gpa: Allocator, model: uib.Model, runtime_checks: []const bool) !void {
        var budget = @max(65_536, model.nodes.len *| 64);
        for (model.documents, 0..) |doc, i| {
            if (std.mem.indexOfScalar(bool, runtime_checks[doc.root..model.nodes[doc.root].end], true) == null) continue;
            const loc = b.locations.items[doc.root];
            const count = try uib.countInstances(gpa, model, @intCast(i), null);
            const cost = count +| model.documents.len;
            if (cost > budget) {
                try b.problem(loc, "", "state defaults exceed the validation budget", .{});
                return;
            }
            budget -= cost;
            var instance = Tree.init(gpa, model, doc.name, null) catch |err| {
                if (err == error.OutOfMemory) return err;
                try b.problem(loc, "", "cannot instantiate document defaults: {s}", .{@errorName(err)});
                continue;
            };
            defer instance.deinit();
            for (doc.states) |group| for (group.states) |state| {
                instance.validateRootState(group.name, state.name) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    const field = try stateField(b.a, group.name, state.name);
                    if (err == error.MaskDepth) {
                        try b.problem(loc, field, "this state nests soft masks deeper than {d}", .{draw.max_mask_depth});
                        continue;
                    }
                    try b.problem(loc, field, "state writes conflict with restored base properties: {s}", .{@errorName(err)});
                };
            };
        }
    }

    /// Soft masks nest at most `draw.max_mask_depth` deep, counting the masks a component instance brings in, which only
    /// an instantiated document shows. A model without a mask node skips this.
    fn checkMaskDepth(b: *Baker, gpa: Allocator, model: uib.Model) !void {
        if (!uib.usesMask(model)) return;
        var budget = @max(65_536, model.nodes.len *| 64);
        for (model.documents, 0..) |doc, i| {
            const loc = b.locations.items[doc.root];
            const cost = (try uib.countInstances(gpa, model, @intCast(i), null)) +| model.documents.len;
            if (cost > budget) {
                try b.problem(loc, "", "soft-mask depth check exceeds the validation budget", .{});
                return;
            }
            budget -= cost;
            var instance = Tree.init(gpa, model, doc.name, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.MaskDepth => {
                    try b.problem(loc, "", "soft masks nest deeper than {d} (a mask inside {d} masks is not supported)", .{ draw.max_mask_depth, draw.max_mask_depth });
                    continue;
                },
                // Other instantiation problems are reported by their own checks.
                else => continue,
            };
            defer instance.deinit();
            instance.checkStateMasks() catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.MaskDepth => try b.problem(loc, "", "soft masks nest deeper than {d} once states turn masks on", .{draw.max_mask_depth}),
                else => {},
            };
        }
    }

    fn problem(b: *Baker, loc: Location, field: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const path = if (field.len == 0) loc.field else if (field[0] == '.') field else try std.fmt.allocPrint(b.a, "{s}.{s}", .{ loc.field, field });
        const at = b.diag.locate(loc.file, path, loc.field);
        try b.diag.add("{s}:{d}:{d}: {s}: " ++ fmt, .{ loc.file, at.line, at.column, path } ++ args);
    }

    fn unique(b: *Baker, comptime T: type, loc: Location, field: []const u8, items: []const T, empty: bool) !void {
        for (items, 0..) |item, i| {
            if (!validString(item.name, empty)) try b.problem(loc, field, "invalid name '{s}'", .{item.name});
            for (items[0..i]) |prev| if (eql(prev.name, item.name)) {
                try b.problem(loc, field, "duplicate name '{s}'", .{item.name});
                break;
            };
        }
    }

    /// Moves the source transitions onto the matching categories and states.
    fn transitions(b: *Baker, loc: Location, entries: []const schema.CategoryTransition, categories: []schema.Category) !void {
        for (entries, 0..) |entry, i| {
            const group = try zon.mapField(b.a, ".transitions", categoryKey(entry.category));
            if (!validString(entry.category, true) or eql(entry.category, "none")) {
                try b.problem(loc, group, "invalid category name", .{});
                continue;
            }
            for (entries[0..i]) |prev| if (eql(prev.category, entry.category)) {
                try b.problem(loc, group, "duplicate category '{s}'", .{categoryKey(entry.category)});
                break;
            };
            const category = for (categories) |*c| {
                if (eql(c.name, entry.category)) break c;
            } else {
                try b.problem(loc, group, "no state category '{s}'", .{categoryKey(entry.category)});
                continue;
            };
            const default_field = try zon.mapField(b.a, group, "default");
            if (try b.transition(loc, default_field, entry.default) and !entry.default.instant()) category.transition = entry.default;
            const group_states = try zon.mapField(b.a, group, "states");
            const states = try b.a.dupe(schema.State, category.states);
            category.states = states;
            for (entry.states, 0..) |declared, j| {
                const field = try zon.mapField(b.a, group_states, declared.name);
                for (entry.states[0..j]) |prev| if (eql(prev.name, declared.name)) {
                    try b.problem(loc, field, "duplicate state '{s}'", .{declared.name});
                    break;
                };
                const state = for (states) |*s| {
                    if (eql(s.name, declared.name)) break s;
                } else {
                    try b.problem(loc, field, "no state '{s}' in category '{s}'", .{ declared.name, categoryKey(entry.category) });
                    continue;
                };
                if (try b.transition(loc, field, declared.transition)) state.transition = declared.transition;
            }
        }
    }

    fn transition(b: *Baker, loc: Location, field: []const u8, t: schema.Transition) !bool {
        if (t.valid()) return true;
        if (t.clip.len != 0)
            try b.problem(loc, field, "a transition with a clip takes no duration_ms, delay_ms or ease", .{})
        else
            try b.problem(loc, field, "expected finite non-negative duration_ms and delay_ms and a named ease other than unset and custom_curve", .{});
        return false;
    }

    /// A transition's clip names a clip of its own document that plays on its own (a used-only clip has no id).
    fn transitionClips(b: *Baker, docs: []const uib.Document) !void {
        for (b.inputs, docs) |in, doc| for (in.document.transitions) |entry| {
            const group = try zon.mapField(b.a, ".transitions", categoryKey(entry.category));
            const loc: Location = .{ .file = in.path, .field = ".root" };
            if (entry.default.clip.len != 0 and !hasClip(doc, entry.default.clip))
                try b.problem(loc, try zon.mapField(b.a, group, "default"), "no clip '{s}' that plays on its own in this document", .{entry.default.clip});
            for (entry.states) |state| if (state.transition.clip.len != 0 and !hasClip(doc, state.transition.clip)) {
                const field = try zon.mapField(b.a, try zon.mapField(b.a, group, "states"), state.name);
                try b.problem(loc, field, "no clip '{s}' that plays on its own in this document", .{state.transition.clip});
            };
        };
    }

    fn hasClip(doc: uib.Document, name: []const u8) bool {
        for (doc.clip_names) |n| if (eql(n, name)) return true;
        return false;
    }

    fn reference(b: *Baker, loc: Location, field: []const u8, name: ?[]const u8) !?u32 {
        const target = name orelse return null;
        if (b.names.get(target)) |i| if (b.inputs[i].document.kind == .component) return i;
        try b.problem(loc, field, "'{s}' is not a project component", .{target});
        return null;
    }

    fn issueSink(b: *Baker) uib.IssueSink {
        return .{ .context = b, .report = graphProblem };
    }

    fn graphProblem(context: *anyopaque, issue: uib.Issue) Allocator.Error!void {
        const b: *Baker = @ptrCast(@alignCast(context));
        const site = issue.site;
        const loc = b.locations.items[site.scope];
        const node = b.nodes.items[site.scope].local;
        const field = switch (site.kind) {
            .node => return b.problem(loc, issue.path, "{s}", .{issue.message}),
            .mount => "mount",
            .child => "name",
            .exposure => try zon.mapField(b.a, ".exposes", site.name),
            .category => try zon.mapField(b.a, ".states", categoryKey(site.category)),
            .state => blk: {
                const state = try stateField(b.a, site.category, site.name);
                break :blk if (site.patch) |i| try std.fmt.allocPrint(b.a, "{s}[{d}]", .{ state, i }) else state;
            },
            .override => if (site.patch) |i| blk: {
                if (i == 0 and node.state.len != 0) break :blk "state";
                const patch = node.overrides[i - @intFromBool(node.state.len != 0)];
                break :blk try overrideField(b.a, patch);
            } else "overrides",
        };
        if (issue.selection) |selection| {
            const group = categoryKey(selection.category);
            const selection_field = if (site.kind == .state or issue.nested) field else try zon.mapField(b.a, field, group);
            try b.problem(loc, selection_field, "'{s}' state '{s}' in category '{s}': {s}", .{
                issue.path, selection.name, group, issue.message,
            });
        } else if (issue.property) |prop| {
            try b.problem(loc, field, "'{s}' property .{s}: {s}", .{ issue.path, @tagName(prop), issue.message });
        } else if (issue.path.len != 0) {
            try b.problem(loc, field, "'{s}': {s}", .{ issue.path, issue.message });
        } else try b.problem(loc, field, "{s}", .{issue.message});
    }

    fn overrideField(a: Allocator, patch: schema.Patch) Allocator.Error![]const u8 {
        return if (patch.node.len == 0)
            std.fmt.allocPrint(a, "overrides.{s}", .{@tagName(patch.prop)})
        else
            std.fmt.allocPrint(a, "overrides.{s}.{s}", .{ patch.node, @tagName(patch.prop) });
    }

    fn patches(b: *Baker, loc: Location, asset_root: []const u8, values: []const schema.Patch, field: []const u8, is_state: bool) ![]const schema.Patch {
        const out = try b.a.dupe(schema.Patch, values);
        for (out, 0..) |*patch, i| {
            const label = if (is_state) try std.fmt.allocPrint(b.a, "{s}[{d}]", .{ field, i }) else try overrideField(b.a, patch.*);
            if (!schema.nodePath(patch.node)) try b.problem(loc, label, "invalid node path '{s}'", .{patch.node});
            const expected = schema.propertyType(patch.prop);
            if (patch.value != expected) {
                try b.problem(loc, label, "'{s}' .{s} needs .{s}, found .{s}", .{ patch.node, @tagName(patch.prop), @tagName(expected), @tagName(patch.value) });
                continue;
            }
            patch.value = try b.value(loc, asset_root, label, patch.prop, patch.value);
        }
        return out;
    }

    fn flatten(b: *Baker, node: *const schema.Node, loc: Location, base: ?u32, asset_root: []const u8, depth: usize) !void {
        const at = b.nodes.items.len;
        const component = try b.reference(loc, "instance", node.instance);
        var local = node.*;
        local.children = &.{};
        local.instance = null;
        // Source only: the editor reads it from the file, the binary does not carry it.
        local.generated = false;
        for ([_]schema.Property{ .tex, .tint, .font_file, .text }) |prop| {
            if (schema.property(node.*, prop)) |v| {
                const normalized = try b.value(loc, asset_root, schema.nodeField(node.*, prop), prop, v);
                switch (prop) {
                    .tex => {
                        if (local.sprite) |*sprite| sprite.tex = normalized.string;
                        if (local.nine) |*nine| nine.tex = normalized.string;
                    },
                    .tint => {
                        if (local.sprite) |*sprite| sprite.tint = normalized.string;
                        if (local.nine) |*nine| nine.tint = normalized.string;
                        if (local.text) |*t| t.tint = normalized.string;
                    },
                    .text => local.text.?.str = normalized.text,
                    .font_file => if (local.text) |*t| {
                        t.font_file = normalized.font_file;
                    },
                    else => unreachable,
                }
            }
        }
        if (local.state.len != 0)
            local.authored_defaults |= schema.defaultPropertyBits(local) & ~schema.defaultPropertyBits(node.*);
        const node_texture = if (schema.property(local, .tex)) |tex| if (b.texture_index.get(tex.string)) |i| b.textures.items[i] else null else null;
        local.overrides = try b.patches(loc, asset_root, node.overrides, "", false);
        try b.nodes.append(b.a, .{ .end = undefined, .component = component, .local = local });
        try b.locations.append(b.a, loc);
        try uib.validateNode(local, node.instance != null or base != null, node_texture, null, @intCast(at), b.issueSink());
        if (depth >= zon.max_depth and node.children.len != 0)
            try b.problem(loc, "children", "nesting exceeds 256 braces", .{});
        for (if (depth >= zon.max_depth) &.{} else node.children, 0..) |*n, i| {
            const path = try std.fmt.allocPrint(b.a, "{s}.children[{d}]", .{ loc.field, i });
            try b.flatten(n, .{ .file = loc.file, .field = path }, null, asset_root, depth + 2);
        }
        b.nodes.items[at].end = @intCast(b.nodes.items.len);
    }

    fn value(b: *Baker, loc: Location, asset_root: []const u8, field: []const u8, prop: schema.Property, v: schema.Value) !schema.Value {
        switch (prop) {
            .tex => return .{ .string = try b.texture(loc, asset_root, field, v.string) },
            .text => return .{ .text = try b.bakeString(loc, field, v.text) },
            .tint => {
                const s = v.string;
                const parsed = if (std.mem.startsWith(u8, s, "#")) hex(s) else if (b.palette.map.get(s)) |color| hex(color) else null;
                if (parsed) |color| return .{ .string = try rgb(b.a, color) };
                try b.problem(loc, field, "invalid color or unknown palette token '{s}'", .{s});
            },
            .font_file => if (v.font_file) |path| return .{ .font_file = try b.font(loc, asset_root, field, path) },
            else => if (!schema.validValue(prop, v)) try b.problem(loc, field, "invalid .{s} value", .{@tagName(prop)}),
        }
        return v;
    }

    fn bakeString(b: *Baker, loc: Location, field: []const u8, source_value: schema.String) !schema.String {
        if (!schema.validValue(.text, .{ .text = source_value }) or source_value == .baked_rich) {
            try b.problem(loc, field, "invalid .text value", .{});
            return .{ .literal = "" };
        }
        const markup, const key = switch (source_value) {
            .rich => |source| .{ source, @as(?[]const u8, null) },
            .rich_key => |source| .{ source.source, @as(?[]const u8, source.key) },
            else => return source_value,
        };
        if (key) |name| {
            const entry = try b.rich_sources.getOrPut(b.a, name);
            if (!entry.found_existing) {
                entry.value_ptr.* = markup;
            } else if (!eql(entry.value_ptr.*, markup)) {
                try b.problem(loc, field, "conflicting source markup for rich localization key '{s}'", .{name});
            }
        }
        const args: rich.Arguments = @splat(null);
        const capacity = try rich.Capacity.markup(markup, args);
        const buffers = try capacity.alloc(b.a);
        var diag: rich.Diagnostic = undefined;
        const parsed = rich.parse(markup, b.rich_names, args, buffers, &diag) catch |err| switch (err) {
            error.NoSpace => return err,
            error.InvalidMarkup => {
                try b.problem(loc, field, "rich text byte {d}: {s}", .{ diag.offset, @tagName(diag.reason) });
                return .{ .literal = "" };
            },
        };
        const wire = try rich_wire.encode(parsed, try b.a.alloc(u8, try rich_wire.encodedSize(parsed)));
        return .{ .baked_rich = .{ .key = key, .wire = wire } };
    }

    fn asset(b: *Baker, loc: Location, root: []const u8, field: []const u8, path: []const u8) ![]const u8 {
        if (!schema.assetPath(path) or !schema.assetPath(root)) {
            try b.problem(loc, field, "invalid relative asset path '{s}'", .{path});
            return path;
        }
        return std.fs.path.resolveAllocPosix(b.a, &.{ root, path });
    }

    fn font(b: *Baker, loc: Location, root: []const u8, field: []const u8, path: []const u8) ![]const u8 {
        const joined = try b.asset(loc, root, field, path);
        if (!schema.assetPath(path) or !schema.assetPath(root)) return joined;
        const file = b.project.openFile(b.io, joined, .{ .allow_directory = false }) catch |err| {
            try b.problem(loc, field, "font '{s}': {s}", .{ joined, @errorName(err) });
            return joined;
        };
        file.close(b.io);
        if (b.reads) |list| try list.append(b.a, joined);
        return joined;
    }

    fn texture(b: *Baker, loc: Location, root: []const u8, field: []const u8, path: []const u8) ![]const u8 {
        if (path.len == 0) return path;
        const joined = try b.asset(loc, root, field, path);
        if (!schema.assetPath(joined) or !schema.assetPath(root)) return joined;
        if (!b.texture_index.contains(joined)) {
            const file = b.project.openFile(b.io, joined, .{}) catch |err| {
                try b.problem(loc, field, "texture '{s}': {s}", .{ joined, @errorName(err) });
                return joined;
            };
            defer file.close(b.io);
            if (b.reads) |list| try list.append(b.a, joined);
            var header: [24]u8 = undefined;
            const len = file.readPositionalAll(b.io, &header, 0) catch |err| {
                try b.problem(loc, field, "texture '{s}': {s}", .{ joined, @errorName(err) });
                return joined;
            };
            const size = pngSize(header[0..len]) orelse {
                try b.problem(loc, field, "texture '{s}': invalid PNG dimensions or header", .{joined});
                return joined;
            };
            try b.texture_index.put(b.a, joined, @intCast(b.textures.items.len));
            try b.textures.append(b.a, .{ .path = joined, .width = size[0], .height = size[1] });
        }
        return joined;
    }
};

fn pngSize(bytes: []const u8) ?[2]u32 {
    if (bytes.len < 24 or !eql(bytes[0..8], "\x89PNG\r\n\x1a\n") or !eql(bytes[12..16], "IHDR") or
        std.mem.readInt(u32, bytes[8..12], .big) != 13) return null;
    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    if (width == 0 or height == 0 or width > 0x7fffffff or height > 0x7fffffff) return null;
    return .{ width, height };
}

const eql = schema.eql;

const validString = schema.validString;

pub fn readDir(gpa: Allocator, diag: *zon.Diagnostics, io: Io, dir: Io.Dir, verify: bool) ![]const Input {
    var walk = try dir.walk(gpa);
    defer walk.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walk.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".ui.zon"))
            try paths.append(diag.arena, try diag.arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var inputs: std.ArrayList(Input) = .empty;
    for (paths.items) |path| {
        const source = dir.readFileAllocOptions(io, path, gpa, .limited(16 << 20), .of(u8), 0) catch |err| {
            if (err == error.OutOfMemory) return err;
            try diag.add("{s}: {s}", .{ path, @errorName(err) });
            continue;
        };
        defer gpa.free(source);
        const document = zon.parse(gpa, path, source, diag) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ParseZon => continue,
        };
        if (verify) {
            const canonical = try zon.writeAlloc(gpa, document);
            defer gpa.free(canonical);
            if (!eql(canonical, source)) try diag.add("{s}: canonical ZON differs", .{path});
        }
        try inputs.append(diag.arena, .{ .document = document, .path = path });
    }
    return inputs.items;
}

test "checks independent reference, type, texture and palette failures together" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const docs: []const Input = &.{
        .{ .path = "cycle-one.ui.zon", .document = .{
            .name = "Cycle1",
            .kind = .component,
            .extends = "Cycle1",
            .root = .{ .name = "Root" },
        } },
        .{ .path = "cycle-two.ui.zon", .document = .{
            .name = "Cycle2",
            .kind = .component,
            .root = .{ .name = "Root", .children = &.{.{ .name = "Loop", .instance = "Cycle2" }} },
        } },
        .{ .path = "Invalid.ui.zon", .document = .{
            .kind = .screen,
            .name = "Invalid",
            .root = .{ .name = "Root", .children = &.{
                .{ .name = "Bad", .instance = "NoSuchComponent", .overrides = &.{
                    .{ .node = "Missing", .prop = .visible, .value = .{ .number = 40 } },
                } },
                .{ .name = "Image", .sprite = .{ .tex = "absent.png", .tint = "unknown_token" } },
            } },
            .exposes = &.{.{ .name = "wrong", .node = "Image", .prop = .text }},
            .states = &.{.{ .name = "button", .states = &.{.{
                .name = "pressed",
                .set = &.{.{ .node = "never", .prop = .visible, .value = .{ .boolean = false } }},
            }} }},
        } },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.BakeFailed, build(std.testing.allocator, &diag, std.testing.io, tmp.dir, docs, .{}));
    var errors: std.Io.Writer.Allocating = .init(arena.allocator());
    for (diag.messages.items) |msg| try errors.writer.print("{s}\n", .{msg});
    for ([_][]const u8{ "Cycle1' → 'Cycle1", "Cycle2' → 'Cycle2", "NoSuchComponent", "Missing", "needs .boolean", "absent.png", "unknown_token", "property .text", "'never'" }) |expected| {
        try std.testing.expect(std.mem.indexOf(u8, errors.written(), expected) != null);
    }
}

test "bake resolves inherited paths, mounted children and assets, then reads the same model" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: zon.Diagnostics = .{ .arena = a };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x18" });
    const palette = try readPalette(&diag, "palette.json", "{\"iron\":\"aabbcc\"}");
    const base: Input = .{ .path = "Button.ui.zon", .document = .{
        .name = "Button",
        .kind = .component,
        .root = .{ .name = "Root", .children = &.{.{
            .name = "Content",
            .children = &.{.{ .name = "Image", .sprite = .{ .tex = "sheet.png", .tint = "iron" } }},
        }} },
    } };
    const derived: Input = .{ .path = "Variant.ui.zon", .document = .{
        .name = "Variant",
        .kind = .component,
        .extends = "Button",
        .root = .{
            .name = "Root",
            .children = &.{.{ .name = "Caption", .mount = "Content", .text = .{ .style = "button" } }},
            .overrides = &.{.{ .node = "Content/Image", .prop = .tint, .value = .{ .string = "#FF0011" } }},
        },
        .states = &.{.{ .name = "button", .states = &.{.{
            .name = "pressed",
            .set = &.{.{ .node = "Content/Caption", .prop = .text, .value = .{ .text = .{ .key = "ready" } } }},
        }} }},
    } };
    const screen: Input = .{ .path = "View.ui.zon", .document = .{
        .name = "View",
        .kind = .screen,
        .root = .{ .name = "Variant", .instance = "Variant", .overrides = &.{
            .{ .node = "Content/Caption", .prop = .style, .value = .{ .string = "title" } },
            .{ .prop = .state, .value = .{ .state = &.{.{ .category = "button", .name = "pressed" }} } },
        } },
    } };
    const model = try build(std.testing.allocator, &diag, io, tmp.dir, &.{ screen, derived, base }, palette);
    try std.testing.expectEqual(@as(usize, 1), model.textures.len);
    try std.testing.expectEqual(@as(u32, 32), model.textures[0].width);
    try std.testing.expectEqual(@as(u32, 24), model.textures[0].height);
    try std.testing.expectEqualStrings("#AABBCC", model.nodes[2].local.sprite.?.tint);
    try std.testing.expectEqual(@as(u32, 3), model.nodes[0].end);
    try std.testing.expectEqual(@as(?u32, 0), model.documents[1].base);
    try std.testing.expectEqual(@as(?u32, 1), model.nodes[5].component);

    const bytes = try uib.write(gpa, model);
    defer gpa.free(bytes);
    const decoded = try uib.read(std.testing.allocator, a, bytes);
    try std.testing.expectEqualDeep(model, decoded);
    try std.testing.expect(decoded.nodes[2].local.sprite.?.tex.ptr == decoded.textures[0].path.ptr);
    const other = try uib.write(gpa, try build(std.testing.allocator, &diag, io, tmp.dir, &.{ base, screen, derived }, palette));
    defer gpa.free(other);
    try std.testing.expectEqualSlices(u8, bytes, other);
    try std.testing.expectError(error.BadUiBinary, uib.read(std.testing.allocator, a, bytes[0 .. bytes.len - 1]));
    bytes[bytes.len - 1] ^= 1;
    try std.testing.expectError(error.BadUiBinary, uib.read(std.testing.allocator, a, bytes));
}

test "checks final patch bounds and texture geometry and interns normalized paths" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "art.png", .data = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x10\x00\x00\x00\x08" });
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const base: Input = .{ .path = "Base.ui.zon", .document = .{
        .kind = .component,
        .name = "Base",
        .root = .{
            .name = "Base",
            .min = .{ .w = 5 },
            .max = .{ .w = 10 },
            .nine = .{ .tex = "a/../art.png", .border = 2 },
        },
        .states = &.{.{ .name = "button" }},
    } };
    var derived: Input = .{ .path = "Derived.ui.zon", .document = .{
        .kind = .component,
        .name = "Derived",
        .extends = "Base",
        .root = .{ .name = "Derived", .overrides = &.{
            .{ .prop = .tex, .value = .{ .string = "art.png" } },
            .{ .prop = .min_w, .value = .{ .limit = 11 } },
            .{ .prop = .max_w, .value = .{ .limit = 12 } },
        } },
    } };
    const valid = try build(std.testing.allocator, &diag, io, tmp.dir, &.{ base, derived }, .{});
    try std.testing.expectEqual(@as(usize, 1), valid.textures.len);
    try std.testing.expectEqualStrings("art.png", valid.textures[0].path);
    derived.document.root.overrides = &.{
        .{ .prop = .min_w, .value = .{ .limit = 11 } },
        .{ .prop = .region, .value = .{ .region = .{ 0xffffffff, 0, 2, 8 } } },
    };
    derived.document.states = &.{
        .{ .name = "button" },
        .{ .name = "extra", .states = &.{.{ .name = "bad", .set = &.{
            .{ .prop = .max_w, .value = .{ .limit = 2 } },
            .{ .prop = .region, .value = .{ .region = .{ 0, 0, 3, 8 } } },
        } }} },
    };
    try std.testing.expectError(error.BakeFailed, build(std.testing.allocator, &diag, io, tmp.dir, &.{ base, derived }, .{}));
    try std.testing.expectEqual(@as(usize, 5), diag.messages.items.len);
    for ([_][]const u8{ ".root.overrides", ".states.extra.bad", "also declared in a base", "outside", "nine-slice border" }) |part| {
        for (diag.messages.items) |message| {
            if (std.mem.indexOf(u8, message, part) != null) break;
        } else return error.TestExpectedEqual;
    }
}

test "a selected state changes the bounds checked by later assignments" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const document = try zon.parse(gpa, "cascade.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Example", .root = .{ .name = "Root" },
        \\    .states = .{
        \\        .sizes = .{ .large = .{ .{ "", .min_w, 50 } } },
        \\        .combinations = .{ .broken = .{
        \\            .{ "", .state, .{ .sizes = "large" } },
        \\            .{ "", .max_w, 40 },
        \\        } },
        \\    },
        \\}
    , &diag);
    try std.testing.expectError(error.BakeFailed, build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), &.{.{ .path = "cascade.ui.zon", .document = document }}, .{}));
    try std.testing.expectEqualStrings("cascade.ui.zon:7:13: .states.combinations.broken[1]: '' property .max_w: min_w exceeds max_w", diag.messages.items[0]);
}

test "state selection maps round trip and use authored order" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: zon.Diagnostics = .{ .arena = a };
    const button = try zon.parse(gpa, "Button.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Button", .root = .{ .name = "Root" },
        \\    .states = .{
        \\        .button = .{ .pressed = .{ .{ "", .min_w, 20 }, .{ "", .min_h, 12 } } },
        \\        .size = .{ .large = .{ .{ "", .min_w, 50 } } },
        \\    },
        \\}
    , &diag);
    const panel = try zon.parse(gpa, "Panel.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Panel", .root = .{
        \\        .name = "Root", .children = .{ .{ .name = "Buy", .instance = "Button" } },
        \\    },
        \\    .states = .{
        \\        .look = .{ .on = .{
        \\            .{ "Buy", .state, .{ .size = "large" } },
        \\            .{ "Buy", .state, .{ .button = "pressed" } },
        \\            .{ "Buy", .max_w, 25 },
        \\        } },
        \\    },
        \\}
    , &diag);
    var screen = try zon.parse(gpa, "Screen.ui.zon",
        \\.{
        \\    .kind = .screen, .name = "Screen", .root = .{
        \\        .name = "Root", .instance = "Panel", .overrides = .{
        \\            .@"Buy.state" = .{ .size = "large", .button = "pressed" },
        \\            .state = .{ .look = "on" },
        \\            .@"Buy.max_w" = 25,
        \\            .@"Buy.max_h" = 13,
        \\        },
        \\        .children = .{ .{
        \\            .name = "Other", .instance = "Button", .state = .{ .size = "large" },
        \\            .overrides = .{ .state = .{ .button = "pressed" }, .max_w = 25 },
        \\        } },
        \\    },
        \\}
    , &diag);
    var inputs = [_]Input{
        .{ .path = "Button.ui.zon", .document = button },
        .{ .path = "Panel.ui.zon", .document = panel },
        .{ .path = "Screen.ui.zon", .document = screen },
    };
    const model = try build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), &inputs, .{});
    const bytes = try uib.write(gpa, model);
    defer gpa.free(bytes);
    const decoded = try uib.read(std.testing.allocator, a, bytes);
    try std.testing.expectEqualDeep(model, decoded);
    const rewritten = try uib.write(gpa, decoded);
    defer gpa.free(rewritten);
    try std.testing.expectEqualSlices(u8, bytes, rewritten);

    const overrides = try a.dupe(schema.Patch, screen.root.overrides);
    overrides[3].value = .{ .limit = 11 };
    screen.root.overrides = overrides;
    inputs[2].document = screen;
    try std.testing.expectError(error.BakeFailed, build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), &inputs, .{}));
    try std.testing.expectEqual(@as(usize, 1), diag.messages.items.len);
    try std.testing.expect(std.mem.endsWith(u8, diag.messages.items[0], "min_h exceeds max_h"));
}

test "graph reports independent failures at each source assignment" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const doc = try zon.parse(gpa, "issues.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Issues",
        \\    .root = .{ .name = "Root", .state = .{
        \\        .missing = "one",
        \\        .other = "two",
        \\    } },
        \\    .exposes = .{ .bad = "Label.text" },
        \\    .states = .{ .none = .{ .bad = .{
        \\        .{ "A", .x, 1 },
        \\        .{ "B", .visible, false },
        \\        .{ "", .min_w, 10 },
        \\        .{ "", .max_w, 3 },
        \\    } } },
        \\}
    , &diag);
    try std.testing.expectError(error.BakeFailed, build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), &.{.{ .path = "issues.ui.zon", .document = doc }}, .{}));
    const prefix = [_][]const u8{
        "issues.ui.zon:4:10: .root.state.missing:",
        "issues.ui.zon:5:10: .root.state.other:",
        "issues.ui.zon:7:20: .exposes.bad:",
        "issues.ui.zon:9:9: .states.none.bad[0]:",
        "issues.ui.zon:10:9: .states.none.bad[1]:",
        "issues.ui.zon:12:9: .states.none.bad[3]:",
    };
    try std.testing.expectEqual(prefix.len, diag.messages.items.len);
    for (prefix, diag.messages.items) |expected, message| {
        try std.testing.expectStringStartsWith(message, expected);
    }
}

test "repeated interned long paths have the same bake and read budget" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: zon.Diagnostics = .{ .arena = a };
    const segment: [4000]u8 = @splat('A');
    const path = segment ++ "/B";
    const overrides: []const schema.Patch = &.{
        .{ .node = path, .prop = .x, .value = .{ .number = 1 } },
        .{ .node = path, .prop = .y, .value = .{ .number = 2 } },
        .{ .node = path, .prop = .alpha, .value = .{ .byte = 128 } },
        .{ .node = path, .prop = .visible, .value = .{ .boolean = true } },
        .{ .node = path, .prop = .clip, .value = .{ .boolean = false } },
        .{ .node = path, .prop = .ignore_layout, .value = .{ .boolean = true } },
        .{ .node = path, .prop = .style, .value = .{ .string = "title" } },
        .{ .node = path, .prop = .tint, .value = .{ .string = "#FFFFFF" } },
    };
    var instances: [50]schema.Node = undefined;
    for (&instances, 0..) |*node, i| {
        node.* = .{ .name = try std.fmt.allocPrint(a, "I{d}", .{i}), .instance = "Component", .overrides = overrides };
    }
    const docs: []const Input = &.{
        .{ .path = "C.ui.zon", .document = .{
            .name = "Component",
            .kind = .component,
            .root = .{ .name = "Root", .children = &.{.{
                .name = &segment,
                .children = &.{.{ .name = "B", .text = .{ .style = "body" } }},
            }} },
        } },
        .{ .path = "S.ui.zon", .document = .{
            .name = "Screen",
            .kind = .screen,
            .root = .{ .name = "Root", .children = &instances },
        } },
    };
    const model = try build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), docs, .{});
    const bytes = try uib.write(gpa, model);
    defer gpa.free(bytes);
    const decoded = try uib.read(std.testing.allocator, a, bytes);
    try std.testing.expectEqualDeep(model, decoded);
}

test "nested default selections retain their expanded paths across override scopes" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: zon.Diagnostics = .{ .arena = a };
    const inner: Input = .{ .path = "Inner.ui.zon", .document = .{
        .kind = .component,
        .name = "Inner",
        .root = .{ .name = "Root" },
        .states = &.{.{ .name = "look", .states = &.{.{
            .name = "on",
            .set = &.{.{ .prop = .min_w, .value = .{ .limit = 20 } }},
        }} }},
    } };
    const outer: Input = .{ .path = "Outer.ui.zon", .document = .{
        .kind = .component,
        .name = "Outer",
        .root = .{ .name = "Root", .children = &.{.{ .name = "Nested", .instance = "Inner" }} },
        .states = &.{.{ .name = "outer", .states = &.{.{
            .name = "on",
            .set = &.{.{ .node = "Nested", .prop = .state, .value = .{ .state = &.{.{ .category = "look", .name = "on" }} } }},
        }} }},
    } };
    const plate: Input = .{ .path = "Plate.ui.zon", .document = .{
        .kind = .component,
        .name = "Plate",
        .root = .{ .name = "Root", .children = &.{.{ .name = "Outer", .instance = "Outer" }} },
    } };
    const selector: schema.Patch = .{ .node = "Outer", .prop = .state, .value = .{ .state = &.{.{ .category = "outer", .name = "on" }} } };
    var screen: Input = .{ .path = "Screen.ui.zon", .document = .{
        .kind = .screen,
        .name = "Screen",
        .root = .{
            .name = "Root",
            .instance = "Plate",
            .overrides = &.{selector},
            .children = &.{.{ .name = "Again", .instance = "Plate", .overrides = &.{selector} }},
        },
    } };
    const model = try build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), &.{ inner, outer, plate, screen }, .{});
    const bytes = try uib.write(gpa, model);
    defer gpa.free(bytes);
    try std.testing.expectEqualDeep(model, try uib.read(std.testing.allocator, a, bytes));
    screen.document.states = &.{.{ .name = "check", .states = &.{.{
        .name = "small",
        .set = &.{.{ .node = "Outer/Nested", .prop = .max_w, .value = .{ .limit = 15 } }},
    }} }};
    try std.testing.expectError(error.BakeFailed, build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), &.{ inner, outer, plate, screen }, .{}));
    try std.testing.expectEqual(@as(usize, 1), diag.messages.items.len);
    try std.testing.expect(std.mem.endsWith(u8, diag.messages.items[0], "min_w exceeds max_w"));
}

test "precedence keeps source locations for reordered selectors and quoted state names" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const doc = try zon.parse(gpa, "precedence.ui.zon",
        \\.{
        \\    .kind = .component, .name = "Precedence", .root = .{ .name = "Root" },
        \\    .states = .{
        \\        .early = .{ .s = .{ .{ "", .min_w, 10 } } },
        \\        .late = .{ .s = .{ .{ "", .max_w, 5 } } },
        \\        .@"a.b" = .{ .s = .{
        \\            .{ "", .state, .{ .late = "s" } },
        \\            .{ "", .state, .{ .early = "s" } },
        \\        } },
        \\        .a = .{ .@"b.s" = .{ .{ "Missing", .alpha, 1 } } },
        \\    },
        \\}
    , &diag);
    try std.testing.expectError(error.BakeFailed, build(std.testing.allocator, &diag, std.testing.io, Io.Dir.cwd(), &.{.{ .path = "precedence.ui.zon", .document = doc }}, .{}));
    try std.testing.expectEqual(@as(usize, 2), diag.messages.items.len);
    try std.testing.expectStringStartsWith(diag.messages.items[0], "precedence.ui.zon:7:13: .states.@\"a.b\".s[0]:");
    try std.testing.expectStringStartsWith(diag.messages.items[1], "precedence.ui.zon:10:30: .states.a.@\"b.s\"[0]:");
}

test "ordinary writes win on both sides of a state selection" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const button = try zon.parse(gpa, "Button.ui.zon",
        \\.{ .kind = .component, .name = "Button", .root = .{ .name = "Root" },
        \\   .states = .{ .button = .{ .pressed = .{ .{ "", .min_w, 50 } } } } }
    , &diag);
    const screen = try zon.parse(gpa, "Screen.ui.zon",
        \\.{ .kind = .screen, .name = "Screen", .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "A", .instance = "Button",
        \\       .overrides = .{ .min_w = 5, .state = .{ .button = "pressed" }, .max_w = 30 } },
        \\    .{ .name = "B", .instance = "Button",
        \\       .overrides = .{ .state = .{ .button = "pressed" }, .min_w = 5, .max_w = 30 } },
        \\} }, .states = .{ .look = .{ .narrow = .{ .{ "A", .max_w, 5 }, .{ "B", .max_w, 5 } } } } }
    , &diag);
    const model = try build(gpa, &diag, std.testing.io, Io.Dir.cwd(), &.{
        .{ .path = "Button.ui.zon", .document = button },
        .{ .path = "Screen.ui.zon", .document = screen },
    }, .{});
    const bytes = try uib.write(gpa, model);
    defer gpa.free(bytes);
    try std.testing.expectEqualDeep(model, try uib.read(gpa, arena.allocator(), bytes));
}

test "node fields and duplicate selections use source locations" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const doc = try zon.parse(gpa, "locations.ui.zon",
        \\.{ .kind = .component, .name = "X",
        \\    .root = .{ .name = "R", .size = .{ .w = -1 } },
        \\    .states = .{ .look = .{ .on = .{}, .off = .{} }, .a = .{ .s = .{
        \\        .{ "", .state, .{ .look = "on" } },
        \\        .{ "", .state, .{ .look = "off" } },
        \\    } } },
        \\}
    , &diag);
    try std.testing.expectError(error.BakeFailed, build(gpa, &diag, std.testing.io, Io.Dir.cwd(), &.{
        .{ .path = "locations.ui.zon", .document = doc },
    }, .{}));
    try std.testing.expectEqual(@as(usize, 2), diag.messages.items.len);
    try std.testing.expectStringStartsWith(diag.messages.items[0], "locations.ui.zon:2:41: .root.size.w:");
    try std.testing.expectStringStartsWith(diag.messages.items[1], "locations.ui.zon:5:9: .states.a.s[1]:");
    try std.testing.expect(std.mem.endsWith(u8, diag.messages.items[1], "duplicate state selection"));
}

test "node fields win over selections including an explicitly written default" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const head =
        \\.{ .kind = .component, .name = "Button",
        \\   .states = .{ .button = .{ .pressed = .{ .{ "", .min_w, 50 }, .{ "", .max_w, 60 }, .{ "", .x_percent, 50 } } } },
        \\   .root = .{ .name = "Root", .max = .{ .w = 30 }, .x_percent = null, .state = .{ .button = "pressed" },
    ;
    for ([_][:0]const u8{
        head ++ " .min = .{ .w = 5 } } }",
        head ++ " .min = .{ .w = null } } }",
    }) |source| {
        const doc = try zon.parse(gpa, "Button.ui.zon", source, &diag);
        const canonical = try zon.writeAlloc(gpa, doc);
        defer gpa.free(canonical);
        const terminated = try gpa.dupeSentinel(u8, canonical, 0);
        defer gpa.free(terminated);
        const reparsed = try zon.parse(gpa, "Button.ui.zon", terminated, &diag);
        try std.testing.expectEqualDeep(doc, reparsed);
        try std.testing.expect(reparsed.root.authored_defaults & schema.propertyBit(.x_percent) != 0);
        const model = try build(gpa, &diag, std.testing.io, Io.Dir.cwd(), &.{
            .{ .path = "Button.ui.zon", .document = reparsed },
        }, .{});
        const bytes = try uib.write(gpa, model);
        defer gpa.free(bytes);
        try std.testing.expectEqualDeep(model, try uib.read(gpa, arena.allocator(), bytes));
    }
    const omitted = try zon.parse(gpa, "Button.ui.zon", head ++ " } }", &diag);
    try std.testing.expectError(error.BakeFailed, build(gpa, &diag, std.testing.io, Io.Dir.cwd(), &.{
        .{ .path = "Button.ui.zon", .document = omitted },
    }, .{}));
    try std.testing.expect(std.mem.endsWith(u8, diag.messages.items[0], "min_w exceeds max_w"));
}

test "bad rich markup reports file, node, and byte offset" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const document = try zon.parse(a, "Broken.ui.zon",
        \\.{ .name = "Broken", .kind = .screen, .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "Label", .text = .{ .style = "body", .str = .{ .rich = "Hi <b>there</i>" } } },
        \\} } }
    , &diag);
    try std.testing.expectError(error.BakeFailed, build(a, &diag, .failing, Io.Dir.cwd(), &.{.{ .path = "Broken.ui.zon", .document = document }}, .{}));
    try std.testing.expectEqual(1, diag.messages.items.len);
    try std.testing.expect(std.mem.startsWith(u8, diag.messages.items[0], "Broken.ui.zon:"));
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], ".root.children[0].text.str") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], "rich text byte 11: mismatched_close") != null);
}

test "shrink validates its scale and effective wrap across state patches" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const source =
        \\.{
        \\    .kind = .screen, .name = "InvalidShrink",
        \\    .root = .{ .name = "Root", .children = .{
        \\        .{ .name = "Wrapped", .text = .{ .style = "body", .wrap = .word, .shrink = .{} } },
        \\        .{ .name = "InvalidScale", .text = .{ .style = "body", .wrap = .none, .shrink = .{ .min_scale = 0 } } },
        \\    } },
        \\}
    ;
    const document = try zon.parse(gpa, "InvalidShrink.ui.zon", source, &diag);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.BakeFailed, build(gpa, &diag, std.testing.io, tmp.dir, &.{
        .{ .path = "InvalidShrink.ui.zon", .document = document },
    }, .{}));
    try std.testing.expectEqual(2, diag.messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], "shrink requires wrap = .none") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[1], "min_scale must be in (0, 1]") != null);

    diag.messages.clearRetainingCapacity();
    const state_source =
        \\.{
        \\    .kind = .screen, .name = "WrapState",
        \\    .root = .{ .name = "Root", .text = .{ .style = "body", .wrap = .none, .shrink = .{} } },
        \\    .states = .{ .none = .{ .wrapped = .{ .{ "", .wrap, .word } } } },
        \\}
    ;
    const state_document = try zon.parse(gpa, "WrapState.ui.zon", state_source, &diag);
    try std.testing.expectError(error.BakeFailed, build(gpa, &diag, std.testing.io, tmp.dir, &.{
        .{ .path = "WrapState.ui.zon", .document = state_document },
    }, .{}));
    try std.testing.expectEqual(1, diag.messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, diag.messages.items[0], "shrink requires wrap = .none") != null);
}
