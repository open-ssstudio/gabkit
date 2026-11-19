//! Gum UI runtime exports: load a baked Gum project, instantiate a screen, set values, read the cached draw list.
//!
//! The model (docs/gum-runtime.md): a *project* is the decoded bake (`gum.data.Data`); a *tree* is one live
//! instance of a screen or component of it, with its own layout and draw-list cache. Both are `u64` handles of
//! the runtime (core.zig). A node is a `u32` id into a per-tree table, not a handle: id 0 is the tree root. All ids
//! are assigned in instance declaration order (depth-first) at creation and live as long as the tree.
//!
//! Lifetimes: a project must outlive its trees. `gk_gum_project_destroy` refuses (`invalid_argument`, nothing
//! freed) while trees of it are live; at runtime teardown every handle is destroyed in any order, so the project
//! memory is reference counted and outlives the last tree.
//!
//! Buffers owned by GabKit: texture paths live until the project is destroyed. The command buffer of
//! `gk_gum_tree_draw` lives until the next draw, set or destroy of that tree; a draw that reports `changed == 0`
//! leaves it untouched. One thread at a time, like every handle.

const std = @import("std");
const gum = @import("gk_gum");
const core = @import("core.zig");
const ui_abi = @import("ui.zig");

const gk_status = core.gk_status;
const gk_runtime = core.gk_runtime;
const gk_rect = ui_abi.gk_rect;
const Node = gum.tree.Node;

// ---- types ----------------------------------------------------------------------------------------------------------

/// A texture the draw list can name: `path` is relative to the Gum project directory. The host loads each once.
pub const gk_gum_texture = extern struct {
    /// UTF-8, not NUL-terminated; valid until the project is destroyed.
    path_ptr: ?[*]const u8,
    path_len: usize,
    w: u32,
    h: u32,
};

pub const gk_gum_color = gum.draw.Color;

pub const gk_gum_cmd_kind = enum(u8) {
    /// Textured quad: sample `src` (texture pixels) into `dst` (canvas pixels), multiplied by `tint`.
    quad = 0,
    /// 9-slice with one border on all four sides: `border` source pixels, drawn `dst_border` canvas pixels.
    nine_slice = 1,
    /// Intersect `dst` with the current scissor and push the result.
    scissor_push = 2,
    /// Pop the scissor.
    scissor_pop = 3,
};

/// One draw command. Fields a kind does not use are zero. `texture` indexes the project's texture table
/// (`gk_gum_project_texture`), not the per-list order of the Gum runtime.
pub const gk_gum_cmd = extern struct {
    kind: gk_gum_cmd_kind,
    tint: gk_gum_color,
    texture: u32,
    src: gk_rect,
    dst: gk_rect,
    border: f32,
    dst_border: f32,
    /// Quads only: the vertical scale of a text glyph (0 for other quads). Use `dst` for both dimensions after a
    /// non-uniform paint transform. A host that snaps like Gum's SpriteRenderer also uses this scale for snapping.
    glyph_scale: f32,
};

/// The result of `gk_gum_tree_draw`.
pub const gk_gum_frame = extern struct {
    /// Valid until the next draw, set or destroy of the tree. Null when `cmd_count` is 0.
    cmds_ptr: ?[*]const gk_gum_cmd,
    cmd_count: u32,
    /// 1 when the list differs from the previous draw's (the host may skip redrawing a frame that reports 0).
    changed: u8,
};

// ---- objects --------------------------------------------------------------------------------------------------------

const Project = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    data: gum.data.Data = .{},
    content_hash: u64 = 0,
    /// 1 for the project handle plus one per live tree.
    refs: u32 = 1,

    fn unref(p: *Project) void {
        p.refs -= 1;
        if (p.refs != 0) return;
        p.arena.deinit();
        p.gpa.destroy(p);
    }
};

const TreeBox = struct {
    gpa: std.mem.Allocator,
    project: *Project,
    tree: *gum.tree.Tree,
    cache: gum.emit.Cache,
    nodes: []*Node,
    cmds: std.ArrayList(gk_gum_cmd) = .empty,
    /// Project texture index of each texture id of the flattened list.
    tex_map: std.ArrayList(u32) = .empty,
    /// The canvas size of the last draw; layout queries before a draw use the project's canvas.
    canvas_w: f32,
    canvas_h: f32,
    /// True once a draw has produced a list (node command ranges are valid).
    drawn: bool = false,
};

fn destroyProject(_: std.mem.Allocator, p: *anyopaque) void {
    @as(*Project, @ptrCast(@alignCast(p))).unref();
}

fn destroyTree(_: std.mem.Allocator, p: *anyopaque) void {
    const tb: *TreeBox = @ptrCast(@alignCast(p));
    const gpa = tb.gpa;
    tb.cmds.deinit(gpa);
    tb.tex_map.deinit(gpa);
    gpa.free(tb.nodes);
    tb.cache.deinit();
    tb.tree.deinit();
    tb.project.unref();
    gpa.destroy(tb);
}

fn projectOf(rt: ?*gk_runtime, h: u64) ?*Project {
    return core.handleGet(Project, rt, .gum_project, h);
}

fn treeOf(rt: ?*gk_runtime, h: u64) ?*TreeBox {
    return core.handleGet(TreeBox, rt, .gum_tree, h);
}

/// Maps a Gum runtime error to a status and records detail `what: ErrorName`.
fn failGum(rt: ?*gk_runtime, err: anyerror, comptime what: []const u8) gk_status {
    return switch (err) {
        error.OutOfMemory => core.oom(rt),
        error.TypeMismatch, error.Cyclic, error.NameTooLong => core.fail(rt, .invalid_argument, what ++ ": {s}", .{@errorName(err)}),
        error.LimitExceeded => core.fail(rt, .capacity_exceeded, what ++ ": {s}", .{@errorName(err)}),
        error.MissingFont, error.UnknownTexture => core.fail(rt, .corrupt_data, what ++ ": {s}", .{@errorName(err)}),
        else => core.fail(rt, .not_found, what ++ ": {s}", .{@errorName(err)}),
    };
}

fn str(rt: ?*gk_runtime, ptr: ?[*]const u8, len: usize, comptime name: []const u8) ?[]const u8 {
    const s = core.bytesOf(ptr, len);
    if (s == null) _ = core.nullArg(rt, name);
    return s;
}

// ---- project --------------------------------------------------------------------------------------------------------

/// Decodes a Gum bake (gum-bake output) into a project; the bytes are read during the call only. `invalid_argument`
/// (with detail) for bytes that are not a valid bake of this runtime's format. `out_handle` is 0 on failure.
pub export fn gk_gum_project_load(rt: ?*gk_runtime, bytes_ptr: ?[*]const u8, len: usize, out_handle: ?*u64) gk_status {
    const out = out_handle orelse return core.nullArg(rt, "out_handle");
    out.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const bytes = str(rt, bytes_ptr, len, "bytes_ptr") orelse return .invalid_argument;
    const p = r.allocator.create(Project) catch return core.oom(rt);
    p.* = .{ .gpa = r.allocator, .arena = .init(r.allocator) };
    p.data = gum.data.read(p.arena.allocator(), bytes) catch |err| {
        p.arena.deinit();
        r.allocator.destroy(p);
        if (err == error.OutOfMemory) return core.oom(rt);
        return core.fail(rt, .invalid_argument, "not a valid Gum bake: {s}", .{@errorName(err)});
    };
    p.content_hash = gum.data.contentHash(bytes);
    return core.handlePublish(r, rt, .gum_project, p, destroyProject, out);
}

/// `invalid_argument` (and the project stays valid) while trees created from it are live; `stale_handle` for a
/// destroyed or unknown handle.
pub export fn gk_gum_project_destroy(rt: ?*gk_runtime, project: u64) gk_status {
    const p = projectOf(rt, project) orelse return .stale_handle;
    if (p.refs > 1) return core.fail(rt, .invalid_argument, "project still has {d} live tree(s)", .{p.refs - 1});
    return core.handleDestroy(rt, .gum_project, project);
}

/// xxHash3-64 (seed 0) of the exact bake bytes passed to `gk_gum_project_load`.
pub export fn gk_gum_project_content_hash(rt: ?*gk_runtime, project: u64, out_hash: ?*u64) gk_status {
    const out = out_hash orelse return core.nullArg(rt, "out_hash");
    const p = projectOf(rt, project) orelse return .stale_handle;
    out.* = p.content_hash;
    return .ok;
}

/// Number of textures the project's draw lists can name (`gk_gum_cmd.texture` is below it).
pub export fn gk_gum_project_texture_count(rt: ?*gk_runtime, project: u64, out_count: ?*u32) gk_status {
    const out = out_count orelse return core.nullArg(rt, "out_count");
    const p = projectOf(rt, project) orelse return .stale_handle;
    out.* = @intCast(p.data.textures.len);
    return .ok;
}

/// Texture `index` of the table: path (relative to the project directory) and pixel size. `invalid_argument` when
/// `index` is out of range.
pub export fn gk_gum_project_texture(rt: ?*gk_runtime, project: u64, index: u32, out: ?*gk_gum_texture) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const p = projectOf(rt, project) orelse return .stale_handle;
    if (index >= p.data.textures.len) return core.fail(rt, .invalid_argument, "texture index {d} out of range ({d})", .{ index, p.data.textures.len });
    const t = p.data.textures[index];
    out_p.* = .{ .path_ptr = t.path.ptr, .path_len = t.path.len, .w = t.w, .h = t.h };
    return .ok;
}

// ---- tree -----------------------------------------------------------------------------------------------------------

/// Instantiates the screen or component `name` of the project. `not_found` for an unknown element name. The
/// project cannot be destroyed until the tree is. Node ids are assigned depth-first in instance declaration order,
/// with root 0. `out_handle` is 0 on failure.
pub export fn gk_gum_tree_create(rt: ?*gk_runtime, project: u64, name_ptr: ?[*]const u8, name_len: usize, out_handle: ?*u64) gk_status {
    const out = out_handle orelse return core.nullArg(rt, "out_handle");
    out.* = 0;
    const p = projectOf(rt, project) orelse return .stale_handle;
    const name = str(rt, name_ptr, name_len, "name_ptr") orelse return .invalid_argument;
    const r = core.runtimeOf(rt).?;
    const tree = gum.tree.Tree.init(r.allocator, &p.data, name) catch |err| return failGum(rt, err, "create tree");
    const tb = r.allocator.create(TreeBox) catch {
        tree.deinit();
        return core.oom(rt);
    };
    const nodes = tree.indexNodes(r.allocator) catch {
        r.allocator.destroy(tb);
        tree.deinit();
        return core.oom(rt);
    };
    tb.* = .{
        .gpa = r.allocator,
        .project = p,
        .tree = tree,
        .nodes = nodes,
        .cache = .init(r.allocator),
        .canvas_w = p.data.canvas_w,
        .canvas_h = p.data.canvas_h,
    };
    p.refs += 1;
    return core.handlePublish(r, rt, .gum_tree, tb, destroyTree, out);
}

/// Destroys the tree and invalidates its command buffer and node ids. `stale_handle` when already gone.
pub export fn gk_gum_tree_destroy(rt: ?*gk_runtime, tree: u64) gk_status {
    return core.handleDestroy(rt, .gum_tree, tree);
}

/// Number of nodes, including the root. All ids in `[0, out_count)` are valid from tree creation.
pub export fn gk_gum_tree_node_count(rt: ?*gk_runtime, tree: u64, out_count: ?*u32) gk_status {
    const out = out_count orelse return core.nullArg(rt, "out_count");
    const tb = treeOf(rt, tree) orelse return .stale_handle;
    out.* = @intCast(tb.nodes.len);
    return .ok;
}

fn failScale(rt: ?*gk_runtime, what: []const u8, v: f32) gk_status {
    return core.fail(rt, .invalid_argument, "{s} {d} is not finite and positive", .{ what, v });
}

/// Gum text oversampling: raster text at `k` (the camera zoom, as Gum's `UseFontOversampling` sees it). A text then
/// draws from the FontCache page of size `FontSize * max(1, FontScale * k)` when the bake holds it (else its regular
/// page), laid out as before. 1 is off. A change re-emits; the same value is not a change. `invalid_argument` for a
/// value that is not finite and positive.
pub export fn gk_gum_tree_set_text_scale(rt: ?*gk_runtime, tree: u64, k: f32) gk_status {
    const tb = treeOf(rt, tree) orelse return .stale_handle;
    if (!std.math.isFinite(k) or k <= 0) return failScale(rt, "text scale", k);
    tb.tree.setTextScale(k);
    return .ok;
}

/// The camera zoom the host draws the list at (screen pixels per canvas pixel). Glyph positions snap to the screen
/// pixel grid at this zoom, as Gum's does. 1 by default. A change re-emits; the same value is not a change.
/// `invalid_argument` for a value that is not finite and positive.
pub export fn gk_gum_tree_set_zoom(rt: ?*gk_runtime, tree: u64, zoom: f32) gk_status {
    const tb = treeOf(rt, tree) orelse return .stale_handle;
    if (!std.math.isFinite(zoom) or zoom <= 0) return failScale(rt, "zoom", zoom);
    tb.tree.setZoom(zoom);
    return .ok;
}

/// Sets the paint-only scale, offset and fractional pivot of the node's subtree.
pub export fn gk_gum_tree_set_paint_transform(rt: ?*gk_runtime, tree: u64, node: u32, sx: f32, sy: f32, dx: f32, dy: f32, px: f32, py: f32) gk_status {
    var t: Target = undefined;
    const st = resolve(rt, tree, node, &t);
    if (st != .ok) return st;
    t.tb.tree.setPaintTransform(t.n, .{ .sx = sx, .sy = sy, .dx = dx, .dy = dy, .px = px, .py = py }) catch
        return core.fail(rt, .invalid_argument, "paint transform requires finite values and positive scales", .{});
    return .ok;
}

/// Resolves `path` (dotted instance names, "Row.Badge1"; empty is the root, id 0) to a node id. `not_found` when
/// no such instance.
pub export fn gk_gum_tree_find(rt: ?*gk_runtime, tree: u64, path_ptr: ?[*]const u8, path_len: usize, out_node: ?*u32) gk_status {
    const out = out_node orelse return core.nullArg(rt, "out_node");
    const tb = treeOf(rt, tree) orelse return .stale_handle;
    const path = str(rt, path_ptr, path_len, "path_ptr") orelse return .invalid_argument;
    const n = tb.tree.find(path) orelse return core.fail(rt, .not_found, "no instance at path `{s}`", .{path});
    out.* = n.id;
    return .ok;
}

const Target = struct { tb: *TreeBox, n: *Node };

fn resolve(rt: ?*gk_runtime, tree: u64, node: u32, out: *Target) gk_status {
    const tb = treeOf(rt, tree) orelse return .stale_handle;
    if (node >= tb.nodes.len) return core.fail(rt, .invalid_argument, "unknown node id {d}", .{node});
    out.* = .{ .tb = tb, .n = tb.nodes[node] };
    return .ok;
}

// ---- setters --------------------------------------------------------------------------------------------------------

fn setValue(rt: ?*gk_runtime, tree: u64, node: u32, name_ptr: ?[*]const u8, name_len: usize, value: gum.data.Value) gk_status {
    var t: Target = undefined;
    const st = resolve(rt, tree, node, &t);
    if (st != .ok) return st;
    const name = str(rt, name_ptr, name_len, "name_ptr") orelse return .invalid_argument;
    t.tb.tree.set(t.n, name, value) catch |err| return failVar(rt, err, name);
    return .ok;
}

fn failVar(rt: ?*gk_runtime, err: anyerror, name: []const u8) gk_status {
    return switch (err) {
        error.OutOfMemory => core.oom(rt),
        error.UnknownVariable => core.fail(rt, .not_found, "unknown variable `{s}`", .{name}),
        error.TypeMismatch => core.fail(rt, .invalid_argument, "variable `{s}` does not take this value type", .{name}),
        else => failGum(rt, err, "set variable"),
    };
}

/// Sets a variable by Gum name ("Width", "Inst.X", an exposed name) to a float. `not_found` for an unknown
/// variable or instance, `invalid_argument` when the variable does not take a number.
pub export fn gk_gum_set_float(rt: ?*gk_runtime, tree: u64, node: u32, name_ptr: ?[*]const u8, name_len: usize, value: f32) gk_status {
    return setValue(rt, tree, node, name_ptr, name_len, .{ .float = value });
}

/// Like `gk_gum_set_float` for an integer variable (units, origins, colour channels, enum values).
pub export fn gk_gum_set_int(rt: ?*gk_runtime, tree: u64, node: u32, name_ptr: ?[*]const u8, name_len: usize, value: i32) gk_status {
    return setValue(rt, tree, node, name_ptr, name_len, .{ .int = value });
}

/// Like `gk_gum_set_float` for a boolean variable (Visible, ClipsChildren); non-zero is true.
pub export fn gk_gum_set_bool(rt: ?*gk_runtime, tree: u64, node: u32, name_ptr: ?[*]const u8, name_len: usize, value: u8) gk_status {
    return setValue(rt, tree, node, name_ptr, name_len, .{ .boolean = value != 0 });
}

/// Like `gk_gum_set_float` for a string variable (Text, SourceFile, "<Category>State"); the value is copied.
pub export fn gk_gum_set_string(rt: ?*gk_runtime, tree: u64, node: u32, name_ptr: ?[*]const u8, name_len: usize, value_ptr: ?[*]const u8, value_len: usize) gk_status {
    var t: Target = undefined;
    const st = resolve(rt, tree, node, &t);
    if (st != .ok) return st;
    const name = str(rt, name_ptr, name_len, "name_ptr") orelse return .invalid_argument;
    const value = str(rt, value_ptr, value_len, "value_ptr") orelse return .invalid_argument;
    t.tb.tree.setString(t.n, name, value) catch |err| return failVar(rt, err, name);
    return .ok;
}

/// Applies state `state` of category `category` to the node (empty category: an uncategorized state). `not_found`
/// for an unknown category or state.
pub export fn gk_gum_set_state(rt: ?*gk_runtime, tree: u64, node: u32, category_ptr: ?[*]const u8, category_len: usize, state_ptr: ?[*]const u8, state_len: usize) gk_status {
    var t: Target = undefined;
    const st = resolve(rt, tree, node, &t);
    if (st != .ok) return st;
    const cat = str(rt, category_ptr, category_len, "category_ptr") orelse return .invalid_argument;
    const state = str(rt, state_ptr, state_len, "state_ptr") orelse return .invalid_argument;
    t.tb.tree.setState(t.n, cat, state) catch |err| switch (err) {
        error.UnknownCategory => return core.fail(rt, .not_found, "unknown category `{s}`", .{cat}),
        error.UnknownState => return core.fail(rt, .not_found, "category `{s}` has no state `{s}`", .{ cat, state }),
        else => return failGum(rt, err, "set state"),
    };
    return .ok;
}

/// Gum Forms `IsEnabled`: sets the node's enabled flag and applies its behaviours' Enabled/Disabled states.
pub export fn gk_gum_set_enabled(rt: ?*gk_runtime, tree: u64, node: u32, enabled: u8) gk_status {
    var t: Target = undefined;
    const st = resolve(rt, tree, node, &t);
    if (st != .ok) return st;
    t.tb.tree.setEnabled(t.n, enabled != 0) catch |err| return failGum(rt, err, "set enabled");
    return .ok;
}

// ---- draw -----------------------------------------------------------------------------------------------------------

fn rectOut(r: gum.draw.Rect) gk_rect {
    return .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
}

/// Replaces `tb.cmds` with `list`, translating its per-list texture ids into project texture indices.
fn flatten(tb: *TreeBox, list: gum.draw.CommandList) error{OutOfMemory}!void {
    tb.cmds.clearRetainingCapacity();
    tb.tex_map.clearRetainingCapacity();
    try tb.cmds.ensureTotalCapacity(tb.gpa, list.commands.len);
    try tb.tex_map.ensureTotalCapacity(tb.gpa, list.textures.len);
    // The emitter numbers textures by first use in each list; the host's table is the project's (`Data.textures`).
    for (list.textures) |path| tb.tex_map.appendAssumeCapacity(tb.tree.tex_index.get(path) orelse unreachable);
    for (list.commands) |c| tb.cmds.appendAssumeCapacity(cmdOut(tb, c));
}

/// Rewrites `tb.cmds[begin..end]` from a list patched in place (same length and texture numbering as the last one).
fn flattenRange(tb: *TreeBox, list: gum.draw.CommandList, begin: u32, end: u32) void {
    std.debug.assert(tb.cmds.items.len == list.commands.len and tb.tex_map.items.len == list.textures.len);
    for (list.commands[begin..end], tb.cmds.items[begin..end]) |c, *out| out.* = cmdOut(tb, c);
}

fn cmdOut(tb: *TreeBox, c: gum.draw.Command) gk_gum_cmd {
    const zero: gk_rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    const no_tint: gk_gum_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    return switch (c) {
        .quad => |q| .{
            .kind = .quad,
            .tint = q.tint,
            .texture = tb.tex_map.items[q.texture],
            .src = rectOut(q.src),
            .dst = rectOut(q.dst),
            .border = 0,
            .dst_border = 0,
            .glyph_scale = q.glyph_scale,
        },
        .nine_slice => |q| .{
            .kind = .nine_slice,
            .tint = q.tint,
            .texture = tb.tex_map.items[q.texture],
            .src = rectOut(q.src),
            .dst = rectOut(q.dst),
            .border = q.border,
            .dst_border = q.dst_border,
            .glyph_scale = 0,
        },
        .scissor_push => |r| .{ .kind = .scissor_push, .tint = no_tint, .texture = 0, .src = zero, .dst = rectOut(r), .border = 0, .dst_border = 0, .glyph_scale = 0 },
        .scissor_pop => .{ .kind = .scissor_pop, .tint = no_tint, .texture = 0, .src = zero, .dst = zero, .border = 0, .dst_border = 0, .glyph_scale = 0 },
    };
}

fn validCanvas(w: f32, h: f32) bool {
    return std.math.isFinite(w) and std.math.isFinite(h) and w > 0 and h > 0;
}

/// Lays out (when anything changed) and returns the draw list in paint order, as `gk_gum_cmd`s. `changed` is 0 when
/// nothing changed since the previous draw at the same canvas size, in which case the buffer is the previous one.
/// The buffer is valid until the next draw, set or destroy of the tree. `invalid_argument` for a canvas size that
/// is not finite and positive. `out` is zeroed on failure.
pub export fn gk_gum_tree_draw(rt: ?*gk_runtime, tree: u64, canvas_w: f32, canvas_h: f32, out: ?*gk_gum_frame) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    out_p.* = .{ .cmds_ptr = null, .cmd_count = 0, .changed = 0 };
    const tb = treeOf(rt, tree) orelse return .stale_handle;
    if (!validCanvas(canvas_w, canvas_h)) return core.fail(rt, .invalid_argument, "canvas size {d} x {d} is not finite and positive", .{ canvas_w, canvas_h });
    tb.canvas_w = canvas_w;
    tb.canvas_h = canvas_h;
    _ = gum.layout.ensure(tb.tree, canvas_w, canvas_h) catch |err| return failGum(rt, err, "layout");
    const frame = tb.cache.get(tb.tree) catch |err| return failGum(rt, err, "emit");
    if (frame.patched) |span| {
        flattenRange(tb, frame.list, span.begin, span.end);
    } else if (frame.changed) {
        flatten(tb, frame.list) catch {
            // The cache would say "unchanged" next time while the buffer is incomplete.
            tb.cache.invalidate();
            tb.cmds.clearRetainingCapacity();
            return core.oom(rt);
        };
    }
    tb.drawn = true;
    const n = tb.cmds.items.len;
    out_p.* = .{
        .cmds_ptr = if (n == 0) null else tb.cmds.items.ptr,
        .cmd_count = @intCast(n),
        .changed = @intFromBool(frame.changed),
    };
    return .ok;
}

// ---- queries --------------------------------------------------------------------------------------------------------

/// Brings the layout up to date for geometry queries (the canvas of the last draw, else the project's).
fn layoutFor(rt: ?*gk_runtime, tb: *TreeBox) gk_status {
    _ = gum.layout.ensure(tb.tree, tb.canvas_w, tb.canvas_h) catch |err| return failGum(rt, err, "layout");
    return .ok;
}

/// The node that handles a pointer at canvas point (`x`, `y`): the topmost visible node with events.
/// `not_found` when nothing handles the point.
pub export fn gk_gum_hit_test(rt: ?*gk_runtime, tree: u64, x: f32, y: f32, out_node: ?*u32) gk_status {
    const out = out_node orelse return core.nullArg(rt, "out_node");
    const tb = treeOf(rt, tree) orelse return .stale_handle;
    const st = layoutFor(rt, tb);
    if (st != .ok) return st;
    const n = gum.hit.hitTest(tb.tree.root, x, y) orelse return .not_found;
    out.* = n.id;
    return .ok;
}

/// The node's absolute rectangle in canvas pixels (`width`/`height` are its size).
pub export fn gk_gum_node_rect(rt: ?*gk_runtime, tree: u64, node: u32, out: ?*gk_rect) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    var t: Target = undefined;
    const st = resolve(rt, tree, node, &t);
    if (st != .ok) return st;
    const ls = layoutFor(rt, t.tb);
    if (ls != .ok) return ls;
    const r = gum.hit.absRect(t.n);
    out_p.* = .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
    return .ok;
}

/// The range `[begin, end)` of the last drawn list's commands (`gk_gum_tree_draw`) that the node's subtree produced: the node
/// itself, its scissor push and pop, and its descendants, in paint order. A hidden node, its descendants, and a node that draws
/// nothing have `begin == end`. A draw that reports `changed == 0` keeps the previous ranges. Valid until the next draw of the
/// tree; `invalid_argument` when the tree has never been drawn or the node id is unknown.
pub export fn gk_gum_node_cmd_range(rt: ?*gk_runtime, tree: u64, node: u32, out_begin: ?*u32, out_end: ?*u32) gk_status {
    const b = out_begin orelse return core.nullArg(rt, "out_begin");
    const e = out_end orelse return core.nullArg(rt, "out_end");
    b.* = 0;
    e.* = 0;
    var t: Target = undefined;
    const st = resolve(rt, tree, node, &t);
    if (st != .ok) return st;
    if (!t.tb.drawn) return core.fail(rt, .invalid_argument, "the tree has not been drawn", .{});
    b.* = t.n.cmd_begin;
    e.* = t.n.cmd_end;
    return .ok;
}

// ---- bindgen metadata -----------------------------------------------------------------------------------------------

pub const meta = struct {
    pub const params = .{
        .gk_gum_project_load = .{ "rt", "bytes_ptr", "len", "out_handle" },
        .gk_gum_project_destroy = .{ "rt", "project" },
        .gk_gum_project_content_hash = .{ "rt", "project", "out_hash" },
        .gk_gum_project_texture_count = .{ "rt", "project", "out_count" },
        .gk_gum_project_texture = .{ "rt", "project", "index", "out" },
        .gk_gum_tree_create = .{ "rt", "project", "name_ptr", "name_len", "out_handle" },
        .gk_gum_tree_destroy = .{ "rt", "tree" },
        .gk_gum_tree_node_count = .{ "rt", "tree", "out_count" },
        .gk_gum_tree_set_text_scale = .{ "rt", "tree", "k" },
        .gk_gum_tree_set_zoom = .{ "rt", "tree", "zoom" },
        .gk_gum_tree_set_paint_transform = .{ "rt", "tree", "node", "sx", "sy", "dx", "dy", "px", "py" },
        .gk_gum_tree_find = .{ "rt", "tree", "path_ptr", "path_len", "out_node" },
        .gk_gum_set_float = .{ "rt", "tree", "node", "name_ptr", "name_len", "value" },
        .gk_gum_set_int = .{ "rt", "tree", "node", "name_ptr", "name_len", "value" },
        .gk_gum_set_bool = .{ "rt", "tree", "node", "name_ptr", "name_len", "value" },
        .gk_gum_set_string = .{ "rt", "tree", "node", "name_ptr", "name_len", "value_ptr", "value_len" },
        .gk_gum_set_state = .{ "rt", "tree", "node", "category_ptr", "category_len", "state_ptr", "state_len" },
        .gk_gum_set_enabled = .{ "rt", "tree", "node", "enabled" },
        .gk_gum_tree_draw = .{ "rt", "tree", "canvas_w", "canvas_h", "out" },
        .gk_gum_hit_test = .{ "rt", "tree", "x", "y", "out_node" },
        .gk_gum_node_rect = .{ "rt", "tree", "node", "out" },
        .gk_gum_node_cmd_range = .{ "rt", "tree", "node", "out_begin", "out_end" },
    };
    pub const docs = .{
        .gk_gum_project_load = "Decodes a Gum bake (gum-bake output) into a project; the bytes are read during the call only. `invalid_argument` (with detail) for bytes that are not a valid bake of this runtime's format. `out_handle` is 0 on failure.",
        .gk_gum_project_destroy = "`invalid_argument` (and the project stays valid) while trees created from it are live; `stale_handle` for a destroyed or unknown handle.",
        .gk_gum_project_content_hash = "xxHash3-64 (seed 0) of the exact bake bytes passed to `gk_gum_project_load`.",
        .gk_gum_project_texture_count = "Number of textures the project's draw lists can name (`gk_gum_cmd.texture` is below it).",
        .gk_gum_project_texture = "Texture `index` of the table: path (relative to the project directory) and pixel size. `invalid_argument` when `index` is out of range.",
        .gk_gum_tree_create = "Instantiates the screen or component `name` of the project. `not_found` for an unknown element name. The project cannot be destroyed until the tree is. Node ids are assigned depth-first in instance declaration order, with root 0. `out_handle` is 0 on failure.",
        .gk_gum_tree_destroy = "Destroys the tree and invalidates its command buffer and node ids. `stale_handle` when already gone.",
        .gk_gum_tree_node_count = "Number of nodes, including the root. All ids in `[0, out_count)` are valid from tree creation.",
        .gk_gum_tree_set_text_scale = "Gum text oversampling: raster text at `k` (the camera zoom, as Gum's `UseFontOversampling` sees it). A text then draws from the FontCache page of size `FontSize * max(1, FontScale * k)` when the bake holds it, else from the smallest baked page of the same font variant above that size (compensated by `FontSize / page size`), else from its regular page; laid out as before. 1 is off. A change re-emits; the same value is not a change. `invalid_argument` for a value that is not finite and positive.",
        .gk_gum_tree_set_zoom = "The camera zoom the host draws the list at (screen pixels per canvas pixel). Glyph positions snap to the screen pixel grid at this zoom, as Gum's does. 1 by default. A change re-emits; the same value is not a change. `invalid_argument` for a value that is not finite and positive.",
        .gk_gum_tree_set_paint_transform = "Sets the node subtree's paint scale about a fractional pivot (0.5, 0.5 is its laid-out centre), then adds a canvas-space offset. Layout, hit testing and command ranges are unchanged. All values must be finite and scales must be positive.",
        .gk_gum_tree_find = "Resolves `path` (dotted instance names, \"Row.Badge1\"; empty is the root, id 0) to a node id. `not_found` when no such instance.",
        .gk_gum_set_float = "Sets a variable by Gum name (\"Width\", \"Inst.X\", an exposed name) to a float. `not_found` for an unknown variable or instance, `invalid_argument` when the variable does not take a number.",
        .gk_gum_set_int = "Like `gk_gum_set_float` for an integer variable (units, origins, colour channels, enum values).",
        .gk_gum_set_bool = "Like `gk_gum_set_float` for a boolean variable (Visible, ClipsChildren); non-zero is true.",
        .gk_gum_set_string = "Like `gk_gum_set_float` for a string variable (Text, SourceFile, \"<Category>State\"); the value is copied.",
        .gk_gum_set_state = "Applies state `state` of category `category` to the node (empty category: an uncategorized state). `not_found` for an unknown category or state.",
        .gk_gum_set_enabled = "Gum Forms `IsEnabled`: sets the node's enabled flag and applies its behaviours' Enabled/Disabled states.",
        .gk_gum_tree_draw = "Lays out (when anything changed) and returns the draw list in paint order, as `gk_gum_cmd`s. `changed` is 0 when nothing changed since the previous draw at the same canvas size, in which case the buffer is the previous one. The buffer is valid until the next draw, set or destroy of the tree. `invalid_argument` for a canvas size that is not finite and positive. `out` is zeroed on failure.",
        .gk_gum_hit_test = "The node that handles a pointer at canvas point (`x`, `y`): the topmost visible node with events. `not_found` when nothing handles the point.",
        .gk_gum_node_rect = "The node's absolute rectangle in canvas pixels (`width`/`height` are its size).",
        .gk_gum_node_cmd_range = "The command range `[begin, end)` of the last drawn list that the node's subtree produced (itself, its scissor push/pop, its descendants), in paint order; `begin == end` for a hidden or empty node. A draw reporting `changed == 0` keeps the previous ranges. `invalid_argument` when the tree has never been drawn or the node id is unknown. Both outputs are zeroed on failure.",
    };
};

// ---- tests ----------------------------------------------------------------------------------------------------------

const fixture = @import("gum_fixture.zig");

fn expectOk(s: gk_status) !void {
    try std.testing.expectEqual(gk_status.ok, s);
}

fn fixtureBytes() ![]u8 {
    var fx = fixture.Fixture.init(std.testing.allocator);
    defer fx.deinit();
    try fixture.build(&fx);
    return gum.data.write(std.testing.allocator, &fx.d);
}

fn lastError(rt: *gk_runtime, buf: []u8) []const u8 {
    return buf[0..@min(core.gk_last_error(rt, buf.ptr, buf.len), buf.len)];
}

const Loaded = struct {
    rt: *gk_runtime,
    project: u64,
    tree: u64,

    fn init() !Loaded {
        const rt = core.gk_runtime_create(null).?;
        errdefer core.gk_runtime_destroy(rt);
        const bytes = try fixtureBytes();
        defer std.testing.allocator.free(bytes);
        var l: Loaded = .{ .rt = rt, .project = 0, .tree = 0 };
        try expectOk(gk_gum_project_load(rt, bytes.ptr, bytes.len, &l.project));
        try expectOk(gk_gum_tree_create(rt, l.project, "S", 1, &l.tree));
        return l;
    }

    fn deinit(l: Loaded) void {
        core.gk_runtime_destroy(l.rt);
    }

    fn draw(l: Loaded) !gk_gum_frame {
        var f: gk_gum_frame = undefined;
        try expectOk(gk_gum_tree_draw(l.rt, l.tree, 540, 960, &f));
        return f;
    }
};

fn cmdsOf(f: gk_gum_frame) []const gk_gum_cmd {
    return if (f.cmds_ptr) |p| p[0..f.cmd_count] else &.{};
}

test "load, texture table, create, draw: first changed, second not" {
    const l = try Loaded.init();
    defer l.deinit();

    var count: u32 = 0;
    try expectOk(gk_gum_project_texture_count(l.rt, l.project, &count));
    try std.testing.expectEqual(@as(u32, 3), count);
    var tx: gk_gum_texture = undefined;
    try expectOk(gk_gum_project_texture(l.rt, l.project, 1, &tx));
    try std.testing.expectEqualStrings("Kit/n.png", tx.path_ptr.?[0..tx.path_len]);
    try std.testing.expectEqual(@as(u32, 48), tx.w);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_project_texture(l.rt, l.project, 3, &tx));

    const f1 = try l.draw();
    try std.testing.expectEqual(@as(u8, 1), f1.changed);
    const cmds = cmdsOf(f1);
    // glyph A, glyph B, sprite, nine-slice
    try std.testing.expectEqual(@as(usize, 4), cmds.len);
    try std.testing.expectEqual(gk_gum_cmd_kind.quad, cmds[0].kind);
    try std.testing.expectEqual(gk_gum_cmd_kind.quad, cmds[2].kind);
    try std.testing.expectEqual(gk_gum_cmd_kind.nine_slice, cmds[3].kind);
    // Texture ids are project table indices, not the emitter's first-use order (the font page is 0 there, 2 here).
    try std.testing.expectEqual(@as(u32, 2), cmds[0].texture);
    try std.testing.expectEqual(@as(u32, 2), cmds[1].texture);
    try std.testing.expectEqual(@as(u32, 0), cmds[2].texture);
    try std.testing.expectEqual(@as(u32, 1), cmds[3].texture);
    try std.testing.expect(cmds[3].border > 0 and cmds[3].dst_border > 0);

    const f2 = try l.draw();
    try std.testing.expectEqual(@as(u8, 0), f2.changed);
    try std.testing.expectEqual(f1.cmds_ptr, f2.cmds_ptr);
    try std.testing.expectEqual(f1.cmd_count, f2.cmd_count);

    // A different canvas size is a change.
    var f3: gk_gum_frame = undefined;
    try expectOk(gk_gum_tree_draw(l.rt, l.tree, 270, 480, &f3));
    try std.testing.expectEqual(@as(u8, 1), f3.changed);
}

test "set_string on a text node changes the glyph quads" {
    const l = try Loaded.init();
    defer l.deinit();
    var t1: u32 = 0;
    try expectOk(gk_gum_tree_find(l.rt, l.tree, "T1", 2, &t1));
    try std.testing.expect(t1 != 0);
    var again: u32 = 0;
    try expectOk(gk_gum_tree_find(l.rt, l.tree, "T1", 2, &again));
    try std.testing.expectEqual(t1, again); // deduplicated
    var root: u32 = 99;
    try expectOk(gk_gum_tree_find(l.rt, l.tree, "", 0, &root));
    try std.testing.expectEqual(@as(u32, 0), root);

    const before = cmdsOf(try l.draw());
    try std.testing.expectEqual(@as(usize, 4), before.len);
    // The buffer is rewritten in place by the next changed draw, so keep copies.
    const before_a = before[0].src.x;
    const before_b_dst = before[1].dst.x;
    try expectOk(gk_gum_set_string(l.rt, l.tree, t1, "Text", 4, "CDE", 3));
    const f = try l.draw();
    try std.testing.expectEqual(@as(u8, 1), f.changed);
    const after = cmdsOf(f);
    try std.testing.expectEqual(@as(usize, 5), after.len); // three glyphs, sprite, nine-slice
    try std.testing.expect(after[0].src.x != before_a); // C is not A
    try std.testing.expect(before_b_dst != after[2].dst.x);

    // Other setters drive the same invalidation.
    var spr: u32 = 0;
    try expectOk(gk_gum_tree_find(l.rt, l.tree, "Spr", 3, &spr));
    try expectOk(gk_gum_set_float(l.rt, l.tree, spr, "X", 1, 7));
    try expectOk(gk_gum_set_int(l.rt, l.tree, spr, "Red", 3, 10));
    try expectOk(gk_gum_set_bool(l.rt, l.tree, spr, "Visible", 7, 0));
    const hidden = try l.draw();
    try std.testing.expectEqual(@as(u8, 1), hidden.changed);
    try std.testing.expectEqual(@as(u32, 4), hidden.cmd_count); // sprite gone
    try expectOk(gk_gum_set_enabled(l.rt, l.tree, t1, 0));
}

test "text scale and zoom: validation, and a change re-emits" {
    const l = try Loaded.init();
    defer l.deinit();
    _ = try l.draw();
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_set_text_scale(l.rt, l.tree, 0));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_set_text_scale(l.rt, l.tree, -2));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_set_text_scale(l.rt, l.tree, std.math.nan(f32)));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_set_text_scale(l.rt, l.tree, std.math.inf(f32)));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_set_zoom(l.rt, l.tree, 0));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_set_zoom(l.rt, l.tree, std.math.nan(f32)));
    try std.testing.expectEqual(@as(u8, 0), (try l.draw()).changed); // rejected values change nothing
    try expectOk(gk_gum_tree_set_text_scale(l.rt, l.tree, 1)); // unchanged
    try expectOk(gk_gum_tree_set_zoom(l.rt, l.tree, 1));
    try std.testing.expectEqual(@as(u8, 0), (try l.draw()).changed);
    try expectOk(gk_gum_tree_set_text_scale(l.rt, l.tree, 3)); // no scaled page in the fixture: same glyphs, re-emitted
    try std.testing.expectEqual(@as(u8, 1), (try l.draw()).changed);
    try expectOk(gk_gum_tree_set_zoom(l.rt, l.tree, 8.0 / 3.0));
    const f = try l.draw();
    try std.testing.expectEqual(@as(u8, 1), f.changed);
    try std.testing.expectEqual(@as(f32, 1), cmdsOf(f)[0].glyph_scale);
    try std.testing.expectEqual(@as(f32, 0), cmdsOf(f)[3].glyph_scale);
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_tree_set_text_scale(l.rt, 12345, 2));
}

test "stale handles, destroyed trees and bad arguments" {
    const l = try Loaded.init();
    defer l.deinit();
    var buf: [128]u8 = undefined;
    var node: u32 = 0;
    var f: gk_gum_frame = undefined;

    // A bad element name.
    var h: u64 = 123;
    try std.testing.expectEqual(gk_status.not_found, gk_gum_tree_create(l.rt, l.project, "Nope", 4, &h));
    try std.testing.expectEqual(@as(u64, 0), h);
    try std.testing.expectEqualStrings("create tree: UnknownElement", lastError(l.rt, &buf));

    // Missing instance, unknown variable, wrong value type, unknown state, bad node id.
    try std.testing.expectEqual(gk_status.not_found, gk_gum_tree_find(l.rt, l.tree, "Nope", 4, &node));
    try std.testing.expectEqual(gk_status.not_found, gk_gum_set_float(l.rt, l.tree, 0, "Bogus", 5, 1));
    try std.testing.expectEqualStrings("unknown variable `Bogus`", lastError(l.rt, &buf));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_set_float(l.rt, l.tree, 0, "Visible", 7, 1));
    try std.testing.expectEqual(gk_status.not_found, gk_gum_set_state(l.rt, l.tree, 0, "Cat", 3, "On", 2));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_set_float(l.rt, l.tree, 77, "X", 1, 1));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_set_string(l.rt, l.tree, 0, null, 3, "x", 1));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_draw(l.rt, l.tree, 0, 960, &f));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_tree_draw(l.rt, l.tree, std.math.nan(f32), 960, &f));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_project_load(l.rt, "garbage!", 8, &h));
    try std.testing.expectEqual(@as(u64, 0), h);

    // A project with a live tree cannot be destroyed; the handle stays valid.
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_project_destroy(l.rt, l.project));
    try std.testing.expectEqualStrings("project still has 1 live tree(s)", lastError(l.rt, &buf));
    var count: u32 = 0;
    try expectOk(gk_gum_project_texture_count(l.rt, l.project, &count));

    // Destroy the tree; every call on it is stale, a second destroy too, and the project can go.
    try expectOk(gk_gum_tree_destroy(l.rt, l.tree));
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_tree_destroy(l.rt, l.tree));
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_tree_draw(l.rt, l.tree, 540, 960, &f));
    try std.testing.expectEqual(@as(u32, 0), f.cmd_count);
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_tree_find(l.rt, l.tree, "T1", 2, &node));
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_set_float(l.rt, l.tree, 0, "X", 1, 1));
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_hit_test(l.rt, l.tree, 0, 0, &node));
    try expectOk(gk_gum_project_destroy(l.rt, l.project));
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_project_destroy(l.rt, l.project));
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_project_texture_count(l.rt, l.project, &count));
    // Wrong kind: a project handle is not a tree.
    try std.testing.expectEqual(gk_status.stale_handle, gk_gum_tree_destroy(l.rt, l.project));
}

test "hit test and node rect" {
    const l = try Loaded.init();
    defer l.deinit();
    var node: u32 = 0;
    // Before any draw: layout runs on demand at the project's canvas.
    try expectOk(gk_gum_hit_test(l.rt, l.tree, 20, 20, &node));
    var btn: u32 = 0;
    try expectOk(gk_gum_tree_find(l.rt, l.tree, "Btn", 3, &btn));
    try std.testing.expectEqual(btn, node);
    try std.testing.expectEqual(gk_status.not_found, gk_gum_hit_test(l.rt, l.tree, 300, 300, &node));
    var r: gk_rect = undefined;
    try expectOk(gk_gum_node_rect(l.rt, l.tree, btn, &r));
    try std.testing.expectEqual(@as(f32, 10), r.x);
    try std.testing.expectEqual(@as(f32, 10), r.y);
    try std.testing.expectEqual(@as(f32, 50), r.width);
    try std.testing.expectEqual(@as(f32, 20), r.height);
    try expectOk(gk_gum_set_float(l.rt, l.tree, btn, "X", 1, 100));
    try expectOk(gk_gum_node_rect(l.rt, l.tree, btn, &r));
    try std.testing.expectEqual(@as(f32, 100), r.x);
}

test "runtime teardown frees a project and trees in any order" {
    const l = try Loaded.init();
    // Handle slot order is project, then tree: teardown destroys the project handle first.
    var second: u64 = 0;
    try expectOk(gk_gum_tree_create(l.rt, l.project, "S", 1, &second));
    l.deinit(); // must not touch freed project memory (run under a sanitizer or Debug allocator to see it)
}

test "node command range: invalid before a draw, per-node slices of the list, empty when hidden" {
    const l = try Loaded.init();
    defer l.deinit();
    var t1: u32 = 0;
    var spr: u32 = 0;
    const root: u32 = 0;
    try expectOk(gk_gum_tree_find(l.rt, l.tree, "T1", 2, &t1));
    try expectOk(gk_gum_tree_find(l.rt, l.tree, "Spr", 3, &spr));
    var b: u32 = 7;
    var e: u32 = 7;
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_node_cmd_range(l.rt, l.tree, t1, &b, &e));
    try std.testing.expectEqual(@as(u32, 0), b);
    const f = try l.draw();
    try expectOk(gk_gum_node_cmd_range(l.rt, l.tree, root, &b, &e));
    try std.testing.expectEqual(@as(u32, 0), b);
    try std.testing.expectEqual(f.cmd_count, e);
    try expectOk(gk_gum_node_cmd_range(l.rt, l.tree, t1, &b, &e));
    try std.testing.expectEqual(@as(u32, 0), b);
    try std.testing.expectEqual(@as(u32, 2), e); // glyph A, glyph B
    try expectOk(gk_gum_node_cmd_range(l.rt, l.tree, spr, &b, &e));
    try std.testing.expectEqual(@as(u32, 1), e - b);
    var bx: u32 = 0;
    var ex: u32 = 0;
    try std.testing.expectEqual(gk_status.invalid_argument, gk_gum_node_cmd_range(l.rt, l.tree, 999, &bx, &ex));
    // unchanged draw keeps the ranges
    _ = try l.draw();
    var b2: u32 = 0;
    var e2: u32 = 0;
    try expectOk(gk_gum_node_cmd_range(l.rt, l.tree, spr, &b2, &e2));
    try std.testing.expectEqual(b, b2);
    try std.testing.expectEqual(e, e2);
    // hidden: empty
    try expectOk(gk_gum_set_bool(l.rt, l.tree, spr, "Visible", 7, 0));
    _ = try l.draw();
    try expectOk(gk_gum_node_cmd_range(l.rt, l.tree, spr, &b, &e));
    try std.testing.expectEqual(b, e);
}

test "generated binding ids match ABI find for both fixture bakes" {
    const allocator = std.testing.allocator;
    const plain = try fixtureBytes();
    defer allocator.free(plain);
    const nested = try gum.data.write(allocator, &fixture.bindings_data);
    defer allocator.free(nested);

    const Member = struct {
        path: []const u8,
        field: []const u8,
        component: bool = false,
        relative_to: ?[]const u8 = null,
    };
    const Case = struct { bytes: []const u8, element: []const u8, members: []const Member };
    const cases: []const Case = &.{
        .{ .bytes = plain, .element = "S", .members = &.{
            .{ .path = "Btn", .field = "Btn" },
            .{ .path = "T1", .field = "T1" },
            .{ .path = "Spr", .field = "Spr" },
            .{ .path = "NS", .field = "NS" },
        } },
        .{ .bytes = nested, .element = "Bindings", .members = &.{
            .{ .path = "Card", .field = "Card", .component = true },
            .{ .path = "Card.Label", .field = "Label", .relative_to = "Card" },
            .{ .path = "Play", .field = "Play" },
        } },
    };
    for (cases) |case| {
        const rt = core.gk_runtime_create(null).?;
        defer core.gk_runtime_destroy(rt);
        var project: u64 = 0;
        var tree: u64 = 0;
        try expectOk(gk_gum_project_load(rt, case.bytes.ptr, case.bytes.len, &project));
        try expectOk(gk_gum_tree_create(rt, project, case.element.ptr, case.element.len, &tree));

        var hash: u64 = 0;
        try expectOk(gk_gum_project_content_hash(rt, project, &hash));
        try std.testing.expectEqual(std.hash.XxHash3.hash(0, case.bytes), hash);
        var count: u32 = 0;
        try expectOk(gk_gum_tree_node_count(rt, tree, &count));
        try std.testing.expectEqual(case.members.len + 1, count);
        var id: u32 = 0;
        try expectOk(gk_gum_tree_find(rt, tree, null, 0, &id));
        try std.testing.expectEqual(@as(u32, 0), id);

        var generated: std.Io.Writer.Allocating = .init(allocator);
        defer generated.deinit();
        var diagnostic = std.Io.Writer.failing;
        try gum.cs_bindings.generate(allocator, case.bytes, case.element, "Test", &generated.writer, &diagnostic);
        // Look up nodes in reverse declaration order, including a reparented instance in the nested fixture.
        var i = case.members.len;
        while (i > 0) {
            i -= 1;
            const member = case.members[i];
            try expectOk(gk_gum_tree_find(rt, tree, member.path.ptr, member.path.len, &id));
            try std.testing.expectEqual(i + 1, id);
            var buf: [128]u8 = undefined;
            const assignment = if (member.relative_to) |parent| relative: {
                var base_id: u32 = 0;
                try expectOk(gk_gum_tree_find(rt, tree, parent.ptr, parent.len, &base_id));
                break :relative try std.fmt.bufPrint(&buf, "this.{s} = global::GabKit.Mono.GumNode.FromId(id + {d}u);", .{ member.field, id - base_id });
            } else if (member.component)
                try std.fmt.bufPrint(&buf, "this.{s} = new({d}u);", .{ member.field, id })
            else
                try std.fmt.bufPrint(&buf, "this.{s} = global::GabKit.Mono.GumNode.FromId({d}u);", .{ member.field, id });
            try std.testing.expect(std.mem.indexOf(u8, generated.written(), assignment) != null);
            if (member.component) {
                try std.testing.expect(std.mem.indexOf(u8, generated.written(), "this.Node = global::GabKit.Mono.GumNode.FromId(id);") != null);
            }
        }
    }
}
