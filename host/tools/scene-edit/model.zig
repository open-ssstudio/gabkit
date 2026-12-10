//! In-memory editor objects and reversible edits. IDs never get reused, including after an undo.
const std = @import("std");
const CommandError = @import("command-error.zig").CommandError;
const g3 = @import("gk_scene3d");
const Allocator = std.mem.Allocator;

pub const Id = u32;
pub const Mode = enum { @"2d", @"3d" };
pub const Components = struct {
    mesh: ?Mesh = null,
    // SE3 can add sprite data here; the render and pick lists dispatch by component.
};
pub const AssetPath = struct { root: u32, relative: []const u8 };
pub const Mesh = struct { asset_path: AssetPath, metallic: ?f32 = null, roughness: ?f32 = null };
pub const Object = struct {
    id: Id,
    name: []const u8,
    parent: ?Id = null,
    transform: g3.Trs = .{},
    rotation_hint: ?[3]f32 = null,
    components: Components = .{},
};

const Change = struct { id: Id, before: ?Object, after: ?Object };
const Command = struct {
    changes: []Change,
    before_selection: ?Id,
    after_selection: ?Id,
};

pub const Model = struct {
    a: Allocator,
    mode: Mode,
    objects: std.ArrayList(?Object) = .empty,
    history: std.ArrayList(Command) = .empty,
    cursor: usize = 0,
    selection: ?Id = null,
    names: std.heap.ArenaAllocator,

    pub fn init(a: Allocator, mode: Mode) Model {
        return .{ .a = a, .mode = mode, .names = .init(a) };
    }

    pub fn deinit(m: *Model) void {
        for (m.history.items) |cmd| m.a.free(cmd.changes);
        m.history.deinit(m.a);
        m.objects.deinit(m.a);
        m.names.deinit();
    }

    /// Replaces every object with `objects` (ids 1 to n, in order) and drops the undo history: an open scene file was
    /// baked again, and its undo history is the file's (`document.zig`). A selection past the new objects is cleared.
    pub fn replace(m: *Model, objects: []const Object) !void {
        for (m.history.items) |cmd| m.a.free(cmd.changes);
        m.history.clearRetainingCapacity();
        m.cursor = 0;
        m.objects.clearRetainingCapacity();
        _ = m.names.reset(.retain_capacity);
        try m.objects.ensureTotalCapacity(m.a, objects.len);
        const na = m.names.allocator();
        for (objects, 1..) |o, id| {
            std.debug.assert(o.id == id);
            var copy = o;
            copy.name = try na.dupe(u8, o.name);
            if (copy.components.mesh) |*mesh| mesh.asset_path.relative = try na.dupe(u8, mesh.asset_path.relative);
            m.objects.appendAssumeCapacity(copy);
        }
        if (m.selection) |s| if (s > objects.len) {
            m.selection = null;
        };
    }

    pub fn get(m: *const Model, id: Id) ?Object {
        if (id == 0 or id > m.objects.items.len) return null;
        return m.objects.items[id - 1];
    }

    fn apply(m: *Model, cmd: Command, forward: bool) void {
        for (cmd.changes) |c| m.objects.items[c.id - 1] = if (forward) c.after else c.before;
        m.selection = if (forward) cmd.after_selection else cmd.before_selection;
    }

    fn record(m: *Model, changes: []const Change, selected: ?Id) !void {
        try m.history.ensureTotalCapacity(m.a, m.cursor + 1);
        const owned = try m.a.dupe(Change, changes);
        for (m.history.items[m.cursor..]) |cmd| m.a.free(cmd.changes);
        m.history.shrinkRetainingCapacity(m.cursor);
        const cmd: Command = .{ .changes = owned, .before_selection = m.selection, .after_selection = selected };
        m.history.appendAssumeCapacity(cmd);
        m.cursor += 1;
        m.apply(cmd, true);
    }

    pub fn undo(m: *Model) bool {
        if (m.cursor == 0) return false;
        m.cursor -= 1;
        m.apply(m.history.items[m.cursor], false);
        return true;
    }

    pub fn redo(m: *Model) bool {
        if (m.cursor == m.history.items.len) return false;
        m.apply(m.history.items[m.cursor], true);
        m.cursor += 1;
        return true;
    }

    pub fn add(m: *Model, name: []const u8, parent: ?Id, asset_path: AssetPath, transform: g3.Trs) !Id {
        if (parent) |id| _ = m.get(id) orelse return CommandError.NoSuchObject;
        if (!validName(name) or !validTransform(transform)) return CommandError.InvalidObject;
        const id = std.math.cast(Id, m.objects.items.len + 1) orelse return CommandError.TooManyObjects;
        try m.objects.append(m.a, null);
        errdefer _ = m.objects.pop();
        const a = m.names.allocator();
        const obj: Object = .{
            .id = id,
            .name = try a.dupe(u8, name),
            .parent = parent,
            .transform = transform,
            .components = .{ .mesh = .{ .asset_path = .{ .root = asset_path.root, .relative = try a.dupe(u8, asset_path.relative) } } },
        };
        try m.record(&.{.{ .id = id, .before = null, .after = obj }}, id);
        return id;
    }

    fn validName(name: []const u8) bool {
        return name.len != 0 and std.mem.indexOfScalar(u8, name, '/') == null and std.unicode.utf8ValidateSlice(name);
    }

    pub fn rename(m: *Model, id: Id, name: []const u8) !void {
        const before = m.get(id) orelse return CommandError.NoSuchObject;
        if (!validName(name)) return CommandError.InvalidName;
        if (std.mem.eql(u8, before.name, name)) return;
        var after = before;
        after.name = try m.names.allocator().dupe(u8, name);
        try m.record(&.{.{ .id = id, .before = before, .after = after }}, m.selection);
    }

    pub fn belongsTo(m: *const Model, id: Id, ancestor: Id) bool {
        var next: ?Id = id;
        while (next) |i| {
            if (i == ancestor) return true;
            next = (m.get(i) orelse return false).parent;
        }
        return false;
    }

    pub fn reparent(m: *Model, id: Id, parent: ?Id) !void {
        const before = m.get(id) orelse return CommandError.NoSuchObject;
        if (before.parent == parent) return;
        if (parent) |p| {
            _ = m.get(p) orelse return CommandError.NoSuchObject;
            if (m.belongsTo(p, id)) return CommandError.ParentCycle;
        }
        var after = before;
        after.parent = parent;
        try m.record(&.{.{ .id = id, .before = before, .after = after }}, m.selection);
    }

    pub fn remove(m: *Model, id: Id) !void {
        _ = m.get(id) orelse return CommandError.NoSuchObject;
        var changes: std.ArrayList(Change) = .empty;
        defer changes.deinit(m.a);
        for (m.objects.items) |slot| if (slot) |obj| {
            if (m.belongsTo(obj.id, id)) try changes.append(m.a, .{ .id = obj.id, .before = obj, .after = null });
        };
        const selected = if (m.selection) |s| if (m.belongsTo(s, id)) null else s else null;
        try m.record(changes.items, selected);
    }

    pub fn duplicate(m: *Model, id: Id) !Id {
        _ = m.get(id) orelse return CommandError.NoSuchObject;
        const old_len = m.objects.items.len;
        var remap = std.AutoHashMap(Id, Id).init(m.a);
        defer remap.deinit();
        for (m.objects.items) |slot| if (slot) |obj| {
            if (!m.belongsTo(obj.id, id)) continue;
            const new_id = std.math.cast(Id, old_len + remap.count() + 1) orelse return CommandError.TooManyObjects;
            try remap.put(obj.id, new_id);
        };
        const changes = try m.a.alloc(Change, remap.count());
        defer m.a.free(changes);
        const copy_id = remap.get(id).?;
        var it = remap.iterator();
        while (it.next()) |entry| {
            var obj = m.get(entry.key_ptr.*).?;
            obj.id = entry.value_ptr.*;
            if (entry.key_ptr.* == id) {
                obj.name = try std.fmt.allocPrint(m.names.allocator(), "{s} Copy", .{obj.name});
            } else {
                obj.parent = remap.get(obj.parent.?).?;
            }
            changes[obj.id - old_len - 1] = .{ .id = obj.id, .before = null, .after = obj };
        }
        try m.objects.appendNTimes(m.a, null, changes.len);
        errdefer m.objects.shrinkRetainingCapacity(old_len);
        try m.record(changes, copy_id);
        return copy_id;
    }

    pub fn validTransform(value: g3.Trs) bool {
        return value.isFinite() and value.rotation.dot(value.rotation) > 1e-12 and
            std.math.isFinite(value.rotation.dot(value.rotation));
    }

    pub fn setTransform(m: *Model, id: Id, value: g3.Trs, rotation_hint: ?[3]f32) !void {
        const before = m.get(id) orelse return CommandError.NoSuchObject;
        if (!validTransform(value)) return CommandError.InvalidTransform;
        if (rotation_hint) |degrees| for (degrees) |angle| {
            if (!std.math.isFinite(angle)) return CommandError.InvalidTransform;
        };
        var after = before;
        after.transform = value;
        if (!std.meta.eql(value.rotation, before.transform.rotation))
            after.transform.rotation = value.rotation.normalize();
        after.rotation_hint = rotation_hint;
        if (std.meta.eql(before.transform, after.transform) and std.meta.eql(before.rotation_hint, after.rotation_hint)) return;
        try m.record(&.{.{ .id = id, .before = before, .after = after }}, m.selection);
    }

    /// A live edit owns its starting transform and display hint until release.
    pub fn previewTransform(m: *Model, id: Id, value: g3.Trs, rotation_hint: ?[3]f32) void {
        std.debug.assert(validTransform(value));
        const obj = &m.objects.items[id - 1].?;
        obj.transform = value;
        obj.rotation_hint = rotation_hint;
    }

    pub fn commitTransform(m: *Model, start: Object) !void {
        const end = m.get(start.id) orelse return CommandError.NoSuchObject;
        m.previewTransform(start.id, start.transform, start.rotation_hint);
        try m.setTransform(start.id, end.transform, end.rotation_hint);
    }

    pub fn world(m: *const Model, obj: Object) g3.Mat4 {
        var matrix = obj.transform.toMat4();
        var next = obj.parent;
        while (next) |id| {
            const parent = m.get(id).?;
            matrix = parent.transform.toMat4().mul(matrix);
            next = parent.parent;
        }
        return matrix;
    }

    pub fn worldRotation(m: *const Model, obj: Object) g3.Quat {
        var rotation = obj.transform.rotation;
        var next = obj.parent;
        while (next) |id| {
            const parent = m.get(id).?;
            rotation = parent.transform.rotation.mul(rotation);
            next = parent.parent;
        }
        return rotation.normalize();
    }

    /// Resolve an object ID, absolute hierarchy path, relative hierarchy suffix, or unique name.
    pub fn resolve(m: *const Model, ref: []const u8) !Id {
        if (ref.len == 0 or !std.unicode.utf8ValidateSlice(ref)) return CommandError.InvalidArg;
        if (ref[0] == '#') {
            if (ref.len == 1) return CommandError.InvalidArg;
            const id = std.fmt.parseInt(Id, ref[1..], 10) catch |err| switch (err) {
                error.Overflow => return CommandError.InvalidArg,
                error.InvalidCharacter => {
                    var named: ?Id = null;
                    for (m.objects.items) |slot| {
                        const obj = slot orelse continue;
                        if (!std.mem.eql(u8, obj.name, ref)) continue;
                        if (named != null) return CommandError.AmbiguousObject;
                        named = obj.id;
                    }
                    return named orelse CommandError.InvalidArg;
                },
            };
            if (m.get(id) == null) return CommandError.NoSuchObject;
            return id;
        }

        if (std.mem.indexOfScalar(u8, ref, '/') != null) {
            const absolute = ref[0] == '/';
            const ref_path = if (absolute) ref[1..] else ref;
            if (ref_path.len == 0 or ref_path[ref_path.len - 1] == '/') return CommandError.InvalidArg;
            var names = std.mem.splitScalar(u8, ref_path, '/');
            var count: usize = 0;
            while (names.next()) |name| {
                if (name.len == 0) return CommandError.InvalidArg;
                count += 1;
            }

            var found: ?Id = null;
            for (m.objects.items) |slot| {
                const leaf = slot orelse continue;
                var current: ?Object = leaf;
                var matched = true;
                var remaining = count;
                var end = ref_path.len;
                while (remaining != 0) : (remaining -= 1) {
                    var start = end;
                    while (start != 0 and ref_path[start - 1] != '/') start -= 1;
                    const expected = ref_path[start..end];
                    const obj = current orelse {
                        matched = false;
                        break;
                    };
                    if (!std.mem.eql(u8, obj.name, expected)) {
                        matched = false;
                        break;
                    }
                    current = if (obj.parent) |parent| m.get(parent) else null;
                    end = if (start == 0) 0 else start - 1;
                }
                if (!matched or (absolute and current != null)) continue;
                if (found != null) return CommandError.AmbiguousObject;
                found = leaf.id;
            }
            return found orelse CommandError.NoSuchObject;
        }

        var found: ?Id = null;
        for (m.objects.items) |slot| {
            const obj = slot orelse continue;
            if (!std.mem.eql(u8, obj.name, ref)) continue;
            if (found != null) return CommandError.AmbiguousObject;
            found = obj.id;
        }
        return found orelse CommandError.NoSuchObject;
    }

    /// Return the canonical absolute hierarchy path of `obj`.
    pub fn path(m: *const Model, a: Allocator, obj: Object) ![]const u8 {
        var current: ?Object = m.get(obj.id) orelse return CommandError.NoSuchObject;
        var len: usize = 0;
        while (current) |node| {
            len = try std.math.add(usize, len, node.name.len + 1);
            current = if (node.parent) |parent| m.get(parent) orelse return CommandError.NoSuchObject else null;
        }
        const result = try a.alloc(u8, len);
        var at = len;
        current = m.get(obj.id).?;
        while (current) |node| {
            at -= node.name.len;
            @memcpy(result[at..][0..node.name.len], node.name);
            at -= 1;
            result[at] = '/';
            current = if (node.parent) |parent| m.get(parent) else null;
        }
        return result;
    }

    /// Accept `#id` or a slash-separated hierarchy path.
    pub fn find(m: *const Model, query_path: []const u8) ?Id {
        var parts = std.mem.splitScalar(u8, query_path, '/');
        var parent: ?Id = null;
        while (parts.next()) |name| {
            for (m.objects.items) |slot| {
                const obj = slot orelse continue;
                if (obj.parent == parent and std.mem.eql(u8, obj.name, name)) {
                    parent = obj.id;
                    break;
                }
            } else {
                if (std.mem.startsWith(u8, query_path, "#")) {
                    const id = std.fmt.parseInt(Id, query_path[1..], 10) catch return null;
                    return if (m.get(id) != null) id else null;
                }
                return null;
            }
        }
        return parent;
    }
};

test "undo restores tree edits and a whole drag atomically, and redo keeps IDs" {
    var m: Model = .init(std.testing.allocator, .@"3d");
    defer m.deinit();
    const path_a: AssetPath = .{ .root = 2, .relative = "a.glb" };
    const path_b: AssetPath = .{ .root = 4, .relative = "b.glb" };
    const a = try m.add("A", null, path_a, .{});
    const b = try m.add("B", a, path_b, .{});
    try std.testing.expectError(CommandError.ParentCycle, m.reparent(a, b));
    try m.rename(b, "Child");
    const copy = try m.duplicate(a);
    const child_copy = m.find("A Copy/Child").?;
    try m.reparent(child_copy, a);
    try m.remove(a);
    try std.testing.expect(m.get(child_copy) == null);
    try std.testing.expect(m.undo());
    try std.testing.expectEqual(@as(?Id, a), if (m.get(child_copy)) |obj| obj.parent else null);
    try std.testing.expect(m.undo());
    try std.testing.expectEqual(copy, m.get(child_copy).?.parent.?);
    try std.testing.expect(m.undo());
    try std.testing.expect(m.get(copy) == null);
    try std.testing.expect(m.redo());
    try std.testing.expectEqual(child_copy, m.find("A Copy/Child").?);
    const start = m.get(b).?;
    m.previewTransform(b, .{ .translation = .unit_x }, null);
    m.previewTransform(b, .{ .translation = .unit_y }, null);
    try m.commitTransform(start);
    try std.testing.expect(!m.redo());
    try std.testing.expectEqual(g3.Vec3.unit_y, m.get(b).?.transform.translation);
    try std.testing.expect(m.undo());
    try std.testing.expectEqual(g3.Vec3.zero, m.get(b).?.transform.translation);
    try std.testing.expect(m.redo());
    try std.testing.expectEqual(g3.Vec3.unit_y, m.get(b).?.transform.translation);
}

test "numeric object names remain names and numeric IDs use explicit syntax" {
    var m: Model = .init(std.testing.allocator, .@"3d");
    defer m.deinit();
    const id = try m.add("3", null, .{ .root = 0, .relative = "three.glb" }, .{});
    try std.testing.expectEqual(id, m.find("3"));
    try std.testing.expectEqual(id, m.find("#1"));
    const tagged = try m.add("#3 Copy", null, .{ .root = 0, .relative = "copy.glb" }, .{});
    try std.testing.expectEqual(tagged, m.find("#3 Copy"));
    try std.testing.expectEqual(tagged, try m.resolve("#3 Copy"));
    try std.testing.expectEqual(@as(?Id, null), m.find("#not-an-id"));
}

test "resolve supports IDs and absolute or relative paths, and rejects ambiguous names" {
    var m: Model = .init(std.testing.allocator, .@"3d");
    defer m.deinit();
    const root_a = try m.add("A", null, .{ .root = 0, .relative = "a.glb" }, .{});
    const parent = try m.add("Parent", root_a, .{ .root = 0, .relative = "a.glb" }, .{});
    const child = try m.add("Leaf", parent, .{ .root = 0, .relative = "a.glb" }, .{});
    const root_b = try m.add("B", null, .{ .root = 0, .relative = "b.glb" }, .{});
    _ = try m.add("Leaf", root_b, .{ .root = 0, .relative = "b.glb" }, .{});

    try std.testing.expectEqual(child, try m.resolve("#3"));
    try std.testing.expectEqual(child, try m.resolve("A/Parent/Leaf"));
    try std.testing.expectEqual(child, try m.resolve("/A/Parent/Leaf"));
    try std.testing.expectError(CommandError.AmbiguousObject, m.resolve("Leaf"));
    try std.testing.expectError(CommandError.NoSuchObject, m.resolve("/Parent/Leaf"));
    try std.testing.expectError(CommandError.InvalidArg, m.resolve("A//Leaf"));
    const child_path = try m.path(std.testing.allocator, m.get(child).?);
    defer std.testing.allocator.free(child_path);
    try std.testing.expectEqualStrings("/A/Parent/Leaf", child_path);
}
