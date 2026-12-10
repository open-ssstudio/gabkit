//! The `scene` kind: a `*.scene.zon` file (docs/scene.md) to one `GKSC` blob (docs/formats/scene.md) and a generated
//! module. Instances (`.instance`) and variants (`.extends`) are expanded here, overrides applied by name path, and every
//! value checked against its Zig type, so the runtime (`gk_scene`) reads a flat list and never parses text.
//!
//! The component types are comptime: `sceneDef(game_components)` builds the bake for the built-in components plus a
//! game's own (`pub const components = .{ .prop = Prop }` in its types file). The stock `gk-asset-bake` knows only the
//! built-in ones; `addAssets(.., .scene_components = ..)` builds one with the game's file.

const std = @import("std");
const gabkit = @import("gabkit");
const gk_scene = gabkit.scene;
const registry = gabkit.world.registry;
const gk_assets = @import("gk_assets");
const kinds = @import("kinds.zig");
const project = @import("project.zig");
const cache = @import("cache.zig");
const Diags = @import("diag.zig").Diags;
const Zoir = std.zig.Zoir;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// A scene bake for one set of component types.
pub const SceneDef = struct {
    bake: *const fn (c: *kinds.Context) kinds.Error!cache.Object,
    /// Writes a baked scene's component rows as JSON (`gk-asset-bake scene inspect`).
    dump: *const fn (scene: gk_scene.Scene, w: *Io.Writer) anyerror!void,
    /// The component names and their layout signatures: part of every scene's cache key.
    signature: []const u8,
};

/// Only the built-in components (`mesh`, `sprite`, `light`, `particles`).
pub const builtin_only = sceneDef(.{});

/// The bake for the built-in components and `game` (a struct of component types by name, the `components` declaration
/// of a game's scene types file).
pub fn sceneDef(comptime game: anytype) SceneDef {
    const B = Baker(game);
    return .{ .bake = B.bake, .dump = B.dump, .signature = B.signature };
}

/// Object fields of the source format; a component may not take one of these names, and neither may an object (so an
/// override address is never ambiguous).
const object_fields = [_][]const u8{ "name", "position", "rotation", "scale", "active", "exported", "instance", "overrides", "mount", "children" };

/// The deepest chain of `.instance` and `.extends` a scene may use.
pub const max_depth = 8;

const isObjectRef = gk_scene.isObjectRef;

fn isAssetRef(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "gk_scene_asset_kinds");
}

fn Baker(comptime game: anytype) type {
    const B = gk_scene.builtin;
    const b_names = @typeInfo(@TypeOf(B)).@"struct".field_names;
    const g_names = @typeInfo(@TypeOf(game)).@"struct".field_names;
    const count = b_names.len + g_names.len;
    comptime var names_list: [count][]const u8 = undefined;
    comptime var types_list: [count]type = undefined;
    comptime {
        for (b_names, 0..) |n, i| {
            names_list[i] = n;
            types_list[i] = @field(B, n);
        }
        for (g_names, 0..) |n, i| {
            for (b_names) |bn| if (std.mem.eql(u8, n, bn)) @compileError("scene component '" ++ n ++ "' is a built-in component name");
            for (object_fields) |f| if (std.mem.eql(u8, n, f)) @compileError("scene component '" ++ n ++ "' is an object field name");
            names_list[b_names.len + i] = n;
            types_list[b_names.len + i] = @field(game, n);
        }
        for (types_list) |T| gk_scene.validateComponent(T);
    }
    const names_final = names_list;
    const types_final = types_list;

    return struct {
        const names = names_final;
        const types = types_final;

        const signature = blk: {
            @setEvalBranchQuota(1_000_000);
            var s: []const u8 = "";
            for (names, types) |n, T| s = s ++ n ++ ":" ++ registry.signature(T) ++ ";";
            break :blk s;
        };

        fn compIndex(name: []const u8) ?usize {
            inline for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
            return null;
        }

        const Node = struct {
            name: []const u8,
            position: [3]f32 = .{ 0, 0, 0 },
            rotation: [4]f32 = .{ 0, 0, 0, 1 },
            scale: [3]f32 = .{ 1, 1, 1 },
            active: bool = true,
            exported: bool = false,
            /// The scene file that defined the object.
            origin: []const u8,
            comps: [count]?*anyopaque = @splat(null),
            children: std.ArrayList(*Node) = .empty,

            fn child(n: *const Node, name: []const u8) ?*Node {
                for (n.children.items) |ch| if (std.mem.eql(u8, ch.name, name)) return ch;
                return null;
            }
        };

        const Doc = struct {
            path: []const u8,
            ast: Ast,
            zoir: Zoir,
        };

        const PendingRef = struct { path: []const u8, loc: []const u8 };

        /// An expanded scene file, null after errors, and how many levels of `.instance` and `.extends` it spans
        /// (1 for a file that uses none), so a cached file used deeper still counts against `max_depth`.
        const Template = struct { node: ?*Node, height: usize };

        const Invalid = error{ Invalid, OutOfMemory };

        const State = struct {
            c: *kinds.Context,
            a: Allocator,
            docs: std.StringHashMapUnmanaged(?*Doc) = .empty,
            templates: std.StringHashMapUnmanaged(Template) = .empty,
            /// The deepest `chain` length reached so far by the template being built (for `Template.height`).
            reach: usize = 0,
            /// Errors found in other scene files, not reported here: each file reports its own when it is baked.
            hidden: u32 = 0,
            chain: std.ArrayList([]const u8) = .empty,
            refs: std.ArrayList(PendingRef) = .empty,
            deps: std.ArrayList([]const u8) = .empty,
            notes: std.ArrayList(u8) = .empty,
            failed: bool = false,

            /// Reports an error in this scene's own file. One in a file it instances or extends is only counted; the
            /// reference to that file reports it once (`template`), and the file's own bake has the details.
            fn err(s: *State, loc: []const u8, comptime fmt: []const u8, args: anytype) void {
                s.failed = true;
                if (!s.isOwn(loc)) {
                    s.hidden += 1;
                    return;
                }
                s.c.diags.err(loc, fmt, args);
            }

            /// An error reported wherever it is: a cycle or a depth limit belongs to the scene being baked.
            fn errHere(s: *State, loc: []const u8, comptime fmt: []const u8, args: anytype) void {
                s.failed = true;
                s.c.diags.err(loc, fmt, args);
            }

            fn isOwn(s: *State, loc: []const u8) bool {
                const own = s.c.asset.path;
                return std.mem.startsWith(u8, loc, own) and (loc.len == own.len or loc[own.len] == ':');
            }

            fn invalid(s: *State, loc: []const u8, comptime fmt: []const u8, args: anytype) Invalid {
                s.err(loc, fmt, args);
                return error.Invalid;
            }

            fn warn(s: *State, loc: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
                // Each file reports its own warnings when it is baked; a scene that instances it would only repeat them.
                if (!s.isOwn(loc)) return;
                const msg = try std.fmt.allocPrint(s.a, fmt, args);
                s.c.diags.addMessage(.warn, loc, msg);
                try s.notes.print(s.a, "{s}: warning: {s}\n", .{ loc, msg });
            }

            fn where(s: *State, d: *const Doc, node: Zoir.Node.Index) []const u8 {
                const ast_node = node.getAstNode(&d.zoir);
                const l = d.ast.tokenLocation(0, d.ast.firstToken(ast_node));
                return std.fmt.allocPrint(s.a, "{s}:{d}:{d}", .{ d.path, l.line + 1, l.column + 1 }) catch @panic("out of memory");
            }

            // --- documents ----------------------------------------------------------------------------------------

            /// The parsed document at `path`, or null after reporting why it cannot be used (at `from`).
            fn openDoc(s: *State, path: []const u8, from: []const u8) Allocator.Error!?*Doc {
                if (s.docs.get(path)) |d| return d;
                const result = try s.loadDoc(path, from);
                try s.docs.put(s.a, path, result);
                return result;
            }

            fn loadDoc(s: *State, path: []const u8, from: []const u8) Allocator.Error!?*Doc {
                const own = std.mem.eql(u8, path, s.c.asset.path);
                if (!own) {
                    const known = for (s.c.list) |asset| {
                        if (std.mem.eql(u8, asset.path, path)) break asset;
                    } else null;
                    if (known == null) {
                        s.err(from, "'{s}' is not a scene of this asset root (missing, or skipped by an import rule)", .{path});
                        return null;
                    }
                    if (known.?.kind != .scene) {
                        s.err(from, "'{s}' is a {s} asset, not a scene (`*.scene.zon`)", .{ path, @tagName(known.?.kind) });
                        return null;
                    }
                    try s.deps.append(s.a, path);
                }
                const source = s.c.root.readFileAllocOptions(s.c.io, path, s.a, .limited(16 << 20), .of(u8), 0) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        s.err(if (own) path else from, "cannot read '{s}': {s}", .{ path, @errorName(e) });
                        return null;
                    },
                };
                const d = try s.a.create(Doc);
                d.* = .{ .path = path, .ast = try Ast.parse(s.a, source, .{ .mode = .zon }), .zoir = undefined };
                d.zoir = try std.zig.ZonGen.generate(s.a, d.ast, .{});
                if (d.zoir.hasCompileErrors()) {
                    // Let std.zon word the syntax errors with their locations.
                    var diag: std.zon.parse.Diagnostics = undefined;
                    _ = std.zon.parse.fromSlice(struct {}, .{ .gpa = s.a, .arena = s.a, .source = source, .diagnostics = &diag, .ignore_unknown_fields = true }) catch {};
                    var text: std.Io.Writer.Allocating = .init(s.a);
                    text.writer.print("{f}", .{diag.fmt(path)}) catch return error.OutOfMemory;
                    s.failed = true;
                    if (own) s.c.diags.addTextLines(path, .err, text.written()) else s.hidden += 1;
                    return null;
                }
                return d;
            }

            // --- building the expanded tree -------------------------------------------------------------------------

            /// The fully expanded tree of the scene at `path` (shared: clone it before changing it), or null after
            /// errors. `from` locates the reference for a missing file or a cycle.
            fn template(s: *State, path: []const u8, from: []const u8) Allocator.Error!?*Node {
                for (s.chain.items, 0..) |p, i| if (std.mem.eql(u8, p, path)) {
                    var w: std.Io.Writer.Allocating = .init(s.a);
                    for (s.chain.items[i..]) |q| w.writer.print("{s} -> ", .{q}) catch return error.OutOfMemory;
                    w.writer.print("{s}", .{path}) catch return error.OutOfMemory;
                    s.errHere(from, "instances and variants form a cycle: {s}", .{w.written()});
                    return null;
                };
                // The scene being baked is level 1; it may nest `max_depth` levels below it.
                const level = s.chain.items.len + 1;
                if (s.templates.get(path)) |t| {
                    if (t.node != null and level - 1 + t.height > max_depth + 1) {
                        s.errHere(from, "instances and variants nest deeper than {d} levels through '{s}'", .{ max_depth, path });
                        return null;
                    }
                    s.reach = @max(s.reach, level - 1 + t.height);
                    return t.node;
                }
                if (level > max_depth + 1) {
                    s.errHere(from, "instances and variants nest deeper than {d} levels at '{s}'", .{ max_depth, path });
                    return null;
                }
                try s.chain.append(s.a, path);
                defer _ = s.chain.pop();
                const outer_reach = s.reach;
                const hidden_before = s.hidden;
                s.reach = level;
                const result = try s.buildDoc(path, from);
                const height = s.reach - (level - 1);
                s.reach = @max(outer_reach, s.reach);
                try s.templates.put(s.a, path, .{ .node = result, .height = height });
                if (result == null and s.hidden != hidden_before and !std.mem.eql(u8, path, s.c.asset.path)) s.err(from, "'{s}' has errors; they are reported where that scene is baked", .{path});
                return result;
            }

            fn buildDoc(s: *State, path: []const u8, from: []const u8) Allocator.Error!?*Node {
                const d = (try s.openDoc(path, from)) orelse return null;
                const top = Zoir.Node.Index.root;
                const fields = switch (top.get(&d.zoir)) {
                    .struct_literal => |f| f,
                    else => {
                        s.err(s.where(d, top), "a scene file is a struct literal: `.{{ .root = .{{ ... }} }}`", .{});
                        return null;
                    },
                };
                var root_node: ?Zoir.Node.Index = null;
                var extends: ?[]const u8 = null;
                var extends_loc: []const u8 = "";
                for (fields.names, 0..) |name_nts, i| {
                    const name = name_nts.get(&d.zoir);
                    const val = fields.vals.at(@intCast(i));
                    if (std.mem.eql(u8, name, "root")) {
                        root_node = val;
                    } else if (std.mem.eql(u8, name, "extends")) {
                        extends = s.string(d, val, "extends") catch continue;
                        extends_loc = s.where(d, val);
                    } else if (std.mem.eql(u8, name, "mode")) {
                        const ok = switch (val.get(&d.zoir)) {
                            .enum_literal => |e| std.mem.eql(u8, e.get(&d.zoir), "3d") or std.mem.eql(u8, e.get(&d.zoir), "2d"),
                            else => false,
                        };
                        if (!ok) s.err(s.where(d, val), "`mode` is `.@\"3d\"` or `.@\"2d\"`", .{});
                    } else {
                        s.err(s.where(d, val), "unknown scene field '{s}' (a scene file has `root`, `extends` and `mode`)", .{name});
                    }
                }
                const root_val = root_node orelse {
                    s.err(s.where(d, top), "a scene needs a `.root` object", .{});
                    return null;
                };
                if (extends) |base_path| {
                    const base = (try s.template(base_path, extends_loc)) orelse return null;
                    const root = try s.clone(base, true);
                    s.applyVariant(d, root, root_val) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Invalid => return null,
                    };
                    return root;
                }
                return s.parseObject(d, root_val, null) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => null,
                };
            }

            fn clone(s: *State, n: *const Node, keep_exports: bool) Allocator.Error!*Node {
                const out = try s.a.create(Node);
                out.* = n.*;
                if (!keep_exports) out.exported = false;
                out.children = .empty;
                inline for (types, 0..) |T, ci| if (n.comps[ci]) |p| {
                    const copy = try s.a.create(T);
                    copy.* = @as(*const T, @ptrCast(@alignCast(p))).*;
                    out.comps[ci] = copy;
                };
                try out.children.ensureTotalCapacity(s.a, n.children.items.len);
                for (n.children.items) |ch| out.children.appendAssumeCapacity(try s.clone(ch, keep_exports));
                return out;
            }

            const Field = enum { name, position, rotation, scale, active, exported, instance, overrides, mount, children };

            /// What one object literal says, before it becomes a node.
            const Parsed = struct {
                loc: []const u8,
                name: ?[]const u8 = null,
                position: ?[3]f32 = null,
                rotation: ?[4]f32 = null,
                scale: ?[3]f32 = null,
                active: ?bool = null,
                exported: ?bool = null,
                instance: ?[]const u8 = null,
                instance_loc: []const u8 = "",
                overrides: ?Zoir.Node.Index = null,
                mount: ?[]const u8 = null,
                mount_loc: []const u8 = "",
                children: ?Zoir.Node.Index = null,
                comps: [count]?*anyopaque = @splat(null),
            };

            fn parseFields(s: *State, d: *Doc, node: Zoir.Node.Index) Invalid!Parsed {
                var p: Parsed = .{ .loc = s.where(d, node) };
                const fields = switch (node.get(&d.zoir)) {
                    .struct_literal => |f| f,
                    .empty_literal => return s.invalid(p.loc, "an object needs at least a `.name`", .{}),
                    else => return s.invalid(p.loc, "an object is a struct literal: `.{{ .name = \"...\", ... }}`", .{}),
                };
                var bad = false;
                for (fields.names, 0..) |name_nts, i| {
                    const name = name_nts.get(&d.zoir);
                    const val = fields.vals.at(@intCast(i));
                    const vloc = s.where(d, val);
                    if (std.meta.stringToEnum(Field, name)) |f| {
                        s.parseField(d, &p, f, val, vloc) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Invalid => bad = true,
                        };
                    } else if (compIndex(name)) |ci| {
                        p.comps[ci] = s.parseComp(d, ci, val) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Invalid => blk: {
                                bad = true;
                                break :blk null;
                            },
                        };
                    } else {
                        s.err(vloc, "unknown object field '{s}' (object fields: {s}; components: {s})", .{ name, comptime join(&object_fields), comptime join(&names) });
                        bad = true;
                    }
                }
                if (bad) return error.Invalid;
                return p;
            }

            fn parseField(s: *State, d: *Doc, p: *Parsed, f: Field, val: Zoir.Node.Index, vloc: []const u8) Invalid!void {
                switch (f) {
                    .name => {
                        const n = try s.string(d, val, "name");
                        try s.checkName(vloc, n);
                        p.name = n;
                    },
                    .position => p.position = try s.parseValue(d, [3]f32, val, "position"),
                    .rotation => p.rotation = gk_scene.rotationFromDegrees(try s.parseValue(d, [3]f64, val, "rotation")),
                    .scale => p.scale = try s.parseScale(d, val),
                    .active => p.active = try s.parseValue(d, bool, val, "active"),
                    .exported => p.exported = try s.parseValue(d, bool, val, "exported"),
                    .instance => {
                        p.instance = try s.string(d, val, "instance");
                        p.instance_loc = vloc;
                    },
                    .mount => {
                        p.mount = try s.string(d, val, "mount");
                        p.mount_loc = vloc;
                    },
                    .overrides => p.overrides = val,
                    .children => p.children = val,
                }
            }

            fn checkName(s: *State, loc_text: []const u8, name: []const u8) Invalid!void {
                if (name.len == 0) return s.invalid(loc_text, "an object name cannot be empty", .{});
                if (std.mem.indexOfAny(u8, name, "/.") != null) return s.invalid(loc_text, "object name '{s}' contains '/' or '.', which separate override addresses", .{name});
                if (compIndex(name) != null) return s.invalid(loc_text, "object name '{s}' is a component name; an override address would be ambiguous", .{name});
                for (object_fields) |f| if (std.mem.eql(u8, f, name)) return s.invalid(loc_text, "object name '{s}' is an object field name; an override address would be ambiguous", .{name});
            }

            fn parseScale(s: *State, d: *Doc, val: Zoir.Node.Index) Invalid![3]f32 {
                const v: [3]f32 = switch (val.get(&d.zoir)) {
                    .int_literal, .float_literal => @splat(try s.parseValue(d, f32, val, "scale")),
                    else => try s.parseValue(d, [3]f32, val, "scale"),
                };
                for (v) |x| if (x == 0) return s.invalid(s.where(d, val), "`scale` cannot be zero", .{});
                return v;
            }

            /// A plain object (no `.instance`), or the root of a scene that does not extend another.
            fn parseObject(s: *State, d: *Doc, node: Zoir.Node.Index, mount: ?*[]const u8) Invalid!*Node {
                var p = try s.parseFields(d, node);
                if (p.mount) |m| {
                    if (mount) |out| out.* = m else return s.invalid(p.mount_loc, "`mount` places a child inside an instance or a variant; this object's parent is neither", .{});
                }
                if (p.instance) |path| {
                    const base = (try s.template(path, p.instance_loc)) orelse return error.Invalid;
                    const n = try s.clone(base, false);
                    // An instance's own transform, flags and name replace the prefab root's.
                    n.position = p.position orelse .{ 0, 0, 0 };
                    n.rotation = p.rotation orelse .{ 0, 0, 0, 1 };
                    n.scale = p.scale orelse .{ 1, 1, 1 };
                    n.active = p.active orelse true;
                    n.exported = p.exported orelse false;
                    n.origin = d.path;
                    n.name = p.name orelse return s.invalid(p.loc, "an instance needs a `.name`", .{});
                    try s.finishDerived(d, n, &p);
                    return n;
                }
                if (p.overrides) |o| return s.invalid(s.where(d, o), "`overrides` change an instance or a variant; this object has no `.instance`", .{});
                const n = try s.a.create(Node);
                n.* = .{
                    .name = p.name orelse return s.invalid(p.loc, "an object needs a `.name`", .{}),
                    .position = p.position orelse .{ 0, 0, 0 },
                    .rotation = p.rotation orelse .{ 0, 0, 0, 1 },
                    .scale = p.scale orelse .{ 1, 1, 1 },
                    .active = p.active orelse true,
                    .exported = p.exported orelse false,
                    .origin = d.path,
                    .comps = p.comps,
                };
                if (p.children) |list| {
                    var bad = false;
                    for (try s.listItems(d, list)) |item| {
                        const ch = s.parseObject(d, item, null) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Invalid => {
                                bad = true;
                                continue;
                            },
                        };
                        if (n.child(ch.name) != null) {
                            s.err(s.where(d, item), "'{s}' has two children named '{s}'", .{ n.name, ch.name });
                            bad = true;
                            continue;
                        }
                        try n.children.append(s.a, ch);
                    }
                    if (bad) return error.Invalid;
                }
                return n;
            }

            /// The root of a variant (`.extends`): `n` is a clone of the base root. Only the fields the variant sets change.
            fn applyVariant(s: *State, d: *Doc, n: *Node, node: Zoir.Node.Index) Invalid!void {
                var p = try s.parseFields(d, node);
                if (p.instance != null) return s.invalid(p.instance_loc, "a variant's root extends its base; it cannot also be an `.instance`", .{});
                if (p.mount != null) return s.invalid(p.mount_loc, "the root has no parent to `mount` into", .{});
                if (p.name) |name| n.name = name;
                if (p.position) |v| n.position = v;
                if (p.rotation) |v| n.rotation = v;
                if (p.scale) |v| n.scale = v;
                if (p.active) |v| n.active = v;
                if (p.exported) |v| n.exported = v;
                try s.finishDerived(d, n, &p);
            }

            /// Components added on an instance or variant root, then its overrides, then its mounted children.
            fn finishDerived(s: *State, d: *Doc, n: *Node, p: *Parsed) Invalid!void {
                var bad = false;
                inline for (0..count) |ci| if (p.comps[ci]) |v| {
                    if (n.comps[ci] != null) {
                        s.err(p.loc, "'{s}' already has a {s} component from its prefab; change it with an override (`.overrides = .{{ .@\"{s}.<field>\" = ... }}`)", .{ n.name, names[ci], names[ci] });
                        bad = true;
                    } else n.comps[ci] = v;
                };
                if (p.overrides) |o| s.applyOverrides(d, n, o) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => bad = true,
                };
                if (p.children) |list| {
                    for (try s.listItems(d, list)) |item| {
                        var mount: []const u8 = "";
                        const ch = s.parseObject(d, item, &mount) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Invalid => {
                                bad = true;
                                continue;
                            },
                        };
                        const parent = if (mount.len == 0) n else s.resolve(n, mount) orelse {
                            s.err(s.where(d, item), "`mount` = '{s}': {s}", .{ mount, s.missing(n, mount) });
                            bad = true;
                            continue;
                        };
                        if (parent.child(ch.name) != null) {
                            s.err(s.where(d, item), "child '{s}' collides with an object of the same name in '{s}'", .{ ch.name, parent.name });
                            bad = true;
                            continue;
                        }
                        try parent.children.append(s.a, ch);
                    }
                }
                if (bad) return error.Invalid;
            }

            /// The object at `path` (names joined by '/') below `n`, or null.
            fn resolve(_: *State, n: *Node, path: []const u8) ?*Node {
                var cur = n;
                var it = std.mem.splitScalar(u8, path, '/');
                while (it.next()) |seg| cur = cur.child(seg) orelse return null;
                return cur;
            }

            /// Why `path` does not resolve below `n`: the nearest object that exists.
            fn missing(s: *State, n: *Node, path: []const u8) []const u8 {
                var cur = n;
                var it = std.mem.splitScalar(u8, path, '/');
                var reached: usize = 0;
                while (it.next()) |seg| {
                    cur = cur.child(seg) orelse break;
                    reached = it.index orelse path.len;
                }
                const near = if (reached == 0) "the root" else path[0..if (reached == path.len) path.len else reached - 1];
                return std.fmt.allocPrint(s.a, "no such object (the nearest that exists is {s})", .{near}) catch @panic("out of memory");
            }

            fn applyOverrides(s: *State, d: *Doc, root: *Node, node: Zoir.Node.Index) Invalid!void {
                const fields = switch (node.get(&d.zoir)) {
                    .struct_literal => |f| f,
                    .empty_literal => return,
                    else => return s.invalid(s.where(d, node), "`overrides` maps addresses to values: `.{{ .@\"Child.component.field\" = value }}`", .{}),
                };
                var bad = false;
                for (fields.names, 0..) |name_nts, i| {
                    s.applyOverride(d, root, name_nts.get(&d.zoir), fields.vals.at(@intCast(i))) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Invalid => bad = true,
                    };
                }
                if (bad) return error.Invalid;
            }

            fn applyOverride(s: *State, d: *Doc, root: *Node, address: []const u8, val: Zoir.Node.Index) Invalid!void {
                const vloc = s.where(d, val);
                const dot = std.mem.indexOfScalar(u8, address, '.');
                const head = address[0 .. dot orelse address.len];
                // A bare address starts with a field of the root (names never equal a field or component name).
                const bare = compIndex(head) != null or std.meta.stringToEnum(Field, head) != null;
                const target = if (bare) root else s.resolve(root, head) orelse
                    return s.invalid(vloc, "override '{s}': {s}", .{ address, s.missing(root, head) });
                const rest = if (bare) address else if (dot) |at| address[at + 1 ..] else return s.invalid(vloc, "override '{s}' names an object but no field (`{s}.active`, `{s}.<component>.<field>`)", .{ address, head, head });
                var segs: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, rest, '.');
                while (it.next()) |seg| try segs.append(s.a, seg);
                const field = segs.items[0];
                if (std.meta.stringToEnum(Field, field)) |f| {
                    if (segs.items.len != 1) return s.invalid(vloc, "override '{s}': `{s}` has no fields", .{ address, field });
                    var same = false;
                    switch (f) {
                        .active => {
                            const v = try s.parseValue(d, bool, val, address);
                            same = target.active == v;
                            target.active = v;
                        },
                        .position => {
                            const v = try s.parseValue(d, [3]f32, val, address);
                            same = std.meta.eql(target.position, v);
                            target.position = v;
                        },
                        .rotation => {
                            const v = gk_scene.rotationFromDegrees(try s.parseValue(d, [3]f64, val, address));
                            same = std.meta.eql(target.rotation, v);
                            target.rotation = v;
                        },
                        .scale => {
                            const v = try s.parseScale(d, val);
                            same = std.meta.eql(target.scale, v);
                            target.scale = v;
                        },
                        else => return s.invalid(vloc, "override '{s}': `{s}` cannot be overridden (only `active`, the transform and component fields)", .{ address, field }),
                    }
                    if (same) try s.warn(vloc, "override '{s}' sets the value the object already has", .{address});
                    return;
                }
                const ci = compIndex(field) orelse
                    return s.invalid(vloc, "override '{s}': '{s}' is not an object field or a component (components: {s})", .{ address, field, comptime join(&names) });
                inline for (types, 0..) |T, i| if (i == ci) {
                    const p: *T = @ptrCast(@alignCast(target.comps[ci] orelse
                        return s.invalid(vloc, "override '{s}': '{s}' has no {s} component; an override changes a component the object has (add it in the prefab)", .{ address, target.name, field })));
                    const before = p.*;
                    try s.setPath(d, T, p, segs.items[1..], val, address);
                    try s.checkRequired(T, p, field, vloc);
                    if (try s.sameValue(T, &before, p)) try s.warn(vloc, "override '{s}' sets the value the object already has", .{address});
                };
            }

            fn sameValue(s: *State, comptime T: type, x: *const T, y: *const T) Allocator.Error!bool {
                const n = gk_scene.maxEncodedSize(T);
                const bx = try s.a.alloc(u8, n);
                const by = try s.a.alloc(u8, n);
                gk_scene.encodeRow(T, x, bx);
                gk_scene.encodeRow(T, y, by);
                return std.mem.eql(u8, bx, by);
            }

            /// Sets the field at `segs` inside `p` (all of `p` when `segs` is empty) to the value at `val`.
            fn setPath(s: *State, d: *Doc, comptime T: type, p: *T, segs: []const []const u8, val: Zoir.Node.Index, what: []const u8) Invalid!void {
                if (segs.len == 0) {
                    p.* = try s.parseValue(d, T, val, what);
                    return;
                }
                const vloc = s.where(d, val);
                switch (@typeInfo(T)) {
                    .@"struct" => |info| if (!isAssetRef(T) and !isObjectRef(T) and !registry.isText(T)) {
                        inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attr| {
                            if (attr.@"comptime") continue;
                            if (std.mem.eql(u8, name, segs[0])) {
                                var tmp: FT = @field(p.*, name);
                                try s.setPath(d, FT, &tmp, segs[1..], val, what);
                                @field(p.*, name) = tmp;
                                return;
                            }
                        }
                        return s.invalid(vloc, "'{s}': no field '{s}' in {s} (fields: {s})", .{ what, segs[0], comptime registry.shortName(@typeName(T)), comptime join(info.field_names) });
                    },
                    .optional => |o| if (p.*) |*inner| {
                        return s.setPath(d, o.child, inner, segs, val, what);
                    } else return s.invalid(vloc, "'{s}': the optional value is null here; set it whole first", .{what}),
                    else => {},
                }
                return s.invalid(vloc, "'{s}': cannot address '.{s}' inside a {s}", .{ what, segs[0], @typeName(T) });
            }

            /// The `scene_required` asset fields of a component are set.
            fn checkRequired(s: *State, comptime T: type, p: *const T, name: []const u8, loc: []const u8) Invalid!void {
                if (@hasDecl(T, "scene_required")) inline for (T.scene_required) |field| {
                    if (@field(p.*, field).id == 0) return s.invalid(loc, "{s}.{s} is required", .{ name, field });
                };
            }

            fn parseComp(s: *State, d: *Doc, ci: usize, val: Zoir.Node.Index) Invalid!*anyopaque {
                inline for (types, 0..) |T, i| if (i == ci) {
                    const p = try s.a.create(T);
                    p.* = try s.parseValue(d, T, val, names[i]);
                    try s.checkRequired(T, p, names[i], s.where(d, val));
                    return p;
                };
                unreachable;
            }

            // --- values ----------------------------------------------------------------------------------------------

            fn string(s: *State, d: *Doc, val: Zoir.Node.Index, what: []const u8) Invalid![]const u8 {
                return switch (val.get(&d.zoir)) {
                    .string_literal => |str| str,
                    else => s.invalid(s.where(d, val), "'{s}' takes a string", .{what}),
                };
            }

            fn listItems(s: *State, d: *Doc, val: Zoir.Node.Index) Invalid![]const Zoir.Node.Index {
                return switch (val.get(&d.zoir)) {
                    .empty_literal => &.{},
                    .array_literal => |r| blk: {
                        const out = try s.a.alloc(Zoir.Node.Index, r.len);
                        for (out, 0..) |*o, i| o.* = r.at(@intCast(i));
                        break :blk out;
                    },
                    else => s.invalid(s.where(d, val), "`children` is a list of objects: `.{{ .{{ .name = ... }}, ... }}`", .{}),
                };
            }

            /// The value at `val` as a `T`. Strings become asset and object references and text; struct fields left out
            /// take the type's defaults (std.zon's rule).
            fn parseValue(s: *State, d: *Doc, comptime T: type, val: Zoir.Node.Index, what: []const u8) Invalid!T {
                const node = val.get(&d.zoir);
                const vloc = s.where(d, val);
                if (comptime isObjectRef(T)) {
                    const path = try s.string(d, val, what);
                    if (path.len == 0) return s.invalid(vloc, "'{s}': an object reference cannot be empty", .{what});
                    try s.refs.append(s.a, .{ .path = path, .loc = vloc });
                    return .{ .index = @intCast(s.refs.items.len - 1) };
                }
                if (comptime isAssetRef(T)) {
                    const path = try s.string(d, val, what);
                    return s.assetRef(T, path, vloc, what);
                }
                if (comptime registry.isText(T)) {
                    const str = try s.string(d, val, what);
                    var t: T = .{};
                    t.set(str) catch return s.invalid(vloc, "'{s}': {d} bytes do not fit the text's capacity of {d}", .{ what, str.len, T.capacity });
                    return t;
                }
                switch (@typeInfo(T)) {
                    .void => return {},
                    .bool => return switch (node) {
                        .true => true,
                        .false => false,
                        else => s.invalid(vloc, "'{s}' takes `true` or `false`", .{what}),
                    },
                    .int => {
                        const v: ?T = switch (node) {
                            .int_literal => |lit| switch (lit) {
                                .small => |x| std.math.cast(T, x),
                                .big => |x| x.toInt(T) catch null,
                            },
                            .char_literal => |c| std.math.cast(T, c),
                            else => return s.invalid(vloc, "'{s}' takes an integer", .{what}),
                        };
                        return v orelse s.invalid(vloc, "'{s}': out of range for {s}", .{ what, @typeName(T) });
                    },
                    .float => {
                        const v: f64 = switch (node) {
                            .int_literal => |lit| switch (lit) {
                                .small => |x| @floatFromInt(x),
                                .big => return s.invalid(vloc, "'{s}': number too large", .{what}),
                            },
                            .float_literal => |x| @floatCast(x),
                            .pos_inf, .neg_inf, .nan => return s.invalid(vloc, "'{s}' must be a finite number", .{what}),
                            else => return s.invalid(vloc, "'{s}' takes a number", .{what}),
                        };
                        const out: T = @floatCast(v);
                        if (!std.math.isFinite(out)) return s.invalid(vloc, "'{s}': out of range for {s}", .{ what, @typeName(T) });
                        return out;
                    },
                    .@"enum" => |info| {
                        const name = switch (node) {
                            .enum_literal => |e| e.get(&d.zoir),
                            else => return s.invalid(vloc, "'{s}' takes one of: {s}", .{ what, comptime join(info.field_names) }),
                        };
                        return std.meta.stringToEnum(T, name) orelse s.invalid(vloc, "'{s}': '{s}' is not one of: {s}", .{ what, name, comptime join(info.field_names) });
                    },
                    .optional => |o| return if (node == .null) null else try s.parseValue(d, o.child, val, what),
                    .array => |info| {
                        var out: T = undefined;
                        try s.parseItems(d, info.child, info.len, &out, val, what);
                        return out;
                    },
                    .vector => |info| {
                        var arr: [info.len]info.child = undefined;
                        try s.parseItems(d, info.child, info.len, &arr, val, what);
                        return arr;
                    },
                    .@"struct" => |info| {
                        var out: T = .{};
                        const fields = switch (node) {
                            .empty_literal => return out,
                            .struct_literal => |f| f,
                            else => return s.invalid(vloc, "'{s}' takes a struct literal `.{{ ... }}` of {s}", .{ what, comptime registry.shortName(@typeName(T)) }),
                        };
                        var bad = false;
                        for (fields.names, 0..) |name_nts, i| {
                            const name = name_nts.get(&d.zoir);
                            const fval = fields.vals.at(@intCast(i));
                            const found = inline for (info.field_names, info.field_types, info.field_attrs) |fname, FT, attr| {
                                if (!attr.@"comptime" and std.mem.eql(u8, fname, name)) {
                                    const sub = try std.fmt.allocPrint(s.a, "{s}.{s}", .{ what, fname });
                                    if (s.parseValue(d, FT, fval, sub)) |v| {
                                        @field(out, fname) = v;
                                    } else |e| switch (e) {
                                        error.OutOfMemory => return error.OutOfMemory,
                                        error.Invalid => bad = true,
                                    }
                                    break true;
                                }
                            } else false;
                            if (!found) {
                                s.err(s.where(d, fval), "'{s}': no field '{s}' in {s} (fields: {s})", .{ what, name, comptime registry.shortName(@typeName(T)), comptime join(info.field_names) });
                                bad = true;
                            }
                        }
                        if (bad) return error.Invalid;
                        return out;
                    },
                    .@"union" => |info| {
                        const Tag = info.tag_type.?;
                        switch (node) {
                            .enum_literal => |e| {
                                const name = e.get(&d.zoir);
                                inline for (info.field_names, info.field_types) |fname, FT| {
                                    if (FT == void and std.mem.eql(u8, fname, name)) return @unionInit(T, fname, {});
                                }
                                return s.invalid(vloc, "'{s}': '{s}' is not a variant without a value", .{ what, name });
                            },
                            .struct_literal => |f| {
                                if (f.names.len != 1) return s.invalid(vloc, "'{s}' takes one variant: `.{{ .variant = value }}`", .{what});
                                const name = f.names[0].get(&d.zoir);
                                const tag = std.meta.stringToEnum(Tag, name) orelse
                                    return s.invalid(vloc, "'{s}': '{s}' is not one of: {s}", .{ what, name, comptime join(info.field_names) });
                                inline for (info.field_names, info.field_types) |fname, FT| {
                                    if (tag == @field(Tag, fname)) return @unionInit(T, fname, try s.parseValue(d, FT, f.vals.at(0), what));
                                }
                                unreachable;
                            },
                            else => return s.invalid(vloc, "'{s}' takes `.{{ .variant = value }}`", .{what}),
                        }
                    },
                    else => @compileError("scene values of type " ++ @typeName(T) ++ " are not supported"),
                }
            }

            fn parseItems(s: *State, d: *Doc, comptime E: type, comptime n: usize, out: *[n]E, val: Zoir.Node.Index, what: []const u8) Invalid!void {
                const r = switch (val.get(&d.zoir)) {
                    .array_literal => |r| r,
                    .empty_literal => Zoir.Node.Index.Range{ .start = val, .len = 0 },
                    else => return s.invalid(s.where(d, val), "'{s}' takes a list of {d}: `.{{ ... }}`", .{ what, n }),
                };
                if (r.len != n) return s.invalid(s.where(d, val), "'{s}' takes {d} values, found {d}", .{ what, n, r.len });
                for (out, 0..) |*o, i| o.* = try s.parseValue(d, E, r.at(@intCast(i)), what);
            }

            fn assetRef(s: *State, comptime T: type, path: []const u8, vloc: []const u8, what: []const u8) Invalid!T {
                const allowed = T.gk_scene_asset_kinds;
                const asset = for (s.c.list) |a| {
                    if (std.mem.eql(u8, a.path, path)) break a;
                } else return s.invalid(vloc, "'{s}': '{s}' is not an asset of this root (missing, or skipped by an import rule)", .{ what, path });
                const kind = std.meta.stringToEnum(gk_assets.Kind, @tagName(asset.kind)) orelse
                    return s.invalid(vloc, "'{s}': '{s}' is a {s} asset", .{ what, path, @tagName(asset.kind) });
                inline for (allowed) |k| if (k == kind) return .{ .id = asset.id, .kind = @backingInt(kind) };
                return s.invalid(vloc, "'{s}': '{s}' is a {s} asset; this field takes {s}", .{ what, path, @tagName(asset.kind), comptime kindList(allowed) });
            }
        };

        fn kindList(comptime allowed: []const gk_assets.Kind) []const u8 {
            var out: []const u8 = "";
            for (allowed, 0..) |k, i| out = out ++ (if (i == 0) "" else " or ") ++ "a " ++ @tagName(k);
            return out;
        }

        // --- flattening and writing ---------------------------------------------------------------------------------

        const Flat = struct {
            node: *Node,
            parent: u32,
            subtree_end: u32,
            path: []const u8,
        };

        fn flatten(s: *State, n: *Node, parent: u32, path: []const u8, out: *std.ArrayList(Flat)) Allocator.Error!void {
            const index: u32 = @intCast(out.items.len);
            try out.append(s.a, .{ .node = n, .parent = parent, .subtree_end = 0, .path = path });
            for (n.children.items) |ch| {
                const child_path = if (path.len == 0) ch.name else try std.fmt.allocPrint(s.a, "{s}/{s}", .{ path, ch.name });
                try flatten(s, ch, index, child_path, out);
            }
            out.items[index].subtree_end = @intCast(out.items.len);
        }

        /// Resolves the object references and collects the asset ids of every value below `p`.
        fn visit(s: *State, comptime T: type, p: *T, flat: []const Flat, owner: u32, ids: *std.ArrayList(u64)) Allocator.Error!void {
            if (comptime isObjectRef(T)) {
                if (p.index == gk_scene.ObjectRef.none) return;
                const ref = s.refs.items[p.index];
                p.index = resolveRef(flat, owner, ref.path) orelse {
                    s.errHere(ref.loc, "object reference '{s}' points nowhere from '{s}'", .{ ref.path, flat[owner].path });
                    return;
                };
                return;
            }
            if (comptime isAssetRef(T)) {
                if (p.id != 0) try ids.append(s.a, p.id);
                return;
            }
            if (comptime registry.isText(T)) return;
            switch (@typeInfo(T)) {
                .@"struct" => |info| inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attr| {
                    if (attr.@"comptime") continue;
                    var tmp: FT = @field(p.*, name);
                    try visit(s, FT, &tmp, flat, owner, ids);
                    @field(p.*, name) = tmp;
                },
                .array => |info| for (p) |*e| try visit(s, info.child, e, flat, owner, ids),
                .optional => |o| if (p.*) |*inner| try visit(s, o.child, inner, flat, owner, ids),
                .@"union" => switch (p.*) {
                    inline else => |*payload| try visit(s, @TypeOf(payload.*), payload, flat, owner, ids),
                },
                else => {},
            }
        }

        fn resolveRef(flat: []const Flat, owner: u32, path: []const u8) ?u32 {
            var cur = owner;
            var it = std.mem.splitScalar(u8, path, '/');
            while (it.next()) |seg| {
                if (seg.len == 0) return null;
                if (std.mem.eql(u8, seg, ".")) continue;
                if (std.mem.eql(u8, seg, "..")) {
                    if (cur == 0) return null;
                    cur = flat[cur].parent;
                    continue;
                }
                var ch = cur + 1;
                const end = flat[cur].subtree_end;
                cur = while (ch < end) : (ch = flat[ch].subtree_end) {
                    if (std.mem.eql(u8, flat[ch].node.name, seg)) break ch;
                } else return null;
            }
            return cur;
        }

        pub fn bake(c: *kinds.Context) kinds.Error!cache.Object {
            var s: State = .{ .c = c, .a = c.a };
            const root = (try s.template(c.asset.path, c.asset.path)) orelse return error.BakeFailed;
            if (s.failed) return error.BakeFailed;

            var flat: std.ArrayList(Flat) = .empty;
            try flatten(&s, root, gk_scene.format.no_parent, "", &flat);
            if (c.scene_outline) |o| {
                const object_names = try s.a.alloc([]const u8, flat.items.len);
                const paths = try s.a.alloc([]const u8, flat.items.len);
                for (flat.items, object_names, paths) |f, *n, *p| {
                    n.* = f.node.name;
                    p.* = f.path;
                }
                o.* = .{ .names = object_names, .paths = paths };
            }

            // Object references and asset ids, on each object's own copy of its values.
            var ids: std.ArrayList(u64) = .empty;
            for (flat.items, 0..) |f, i| {
                inline for (types, 0..) |T, ci| if (f.node.comps[ci]) |p| {
                    const copy = try s.a.create(T);
                    copy.* = @as(*const T, @ptrCast(@alignCast(p))).*;
                    try visit(&s, T, copy, flat.items, @intCast(i), &ids);
                    f.node.comps[ci] = copy;
                };
            }

            // Keys are 64-bit hashes of the paths: two paths with one key cannot be told apart at run time.
            var by_key: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
            for (flat.items) |f| {
                const got = try by_key.getOrPut(s.a, gk_scene.keyOf(f.path));
                if (got.found_existing) {
                    s.err(c.asset.path, "objects '{s}' and '{s}' have the same key (a 64-bit hash collision); rename one", .{ got.value_ptr.*, f.path });
                } else got.value_ptr.* = f.path;
            }

            // Exported names, unique.
            const Export = struct { name: []const u8, index: u32, key: u64 };
            var exports: std.ArrayList(Export) = .empty;
            for (flat.items, 0..) |f, i| {
                if (!f.node.exported) continue;
                // The generated `Exported` enum has these two functions.
                if (std.mem.eql(u8, f.node.name, "index") or std.mem.eql(u8, f.node.name, "key"))
                    s.err(c.asset.path, "'{s}' cannot be exported under the name '{s}', which the generated `Exported` enum uses for a function; rename it", .{ f.path, f.node.name });
                for (exports.items) |e| if (std.mem.eql(u8, e.name, f.node.name)) {
                    s.err(c.asset.path, "two exported objects are named '{s}' ('{s}' and '{s}'); exported names must be unique", .{ f.node.name, flat.items[e.index].path, f.path });
                };
                try exports.append(s.a, .{ .name = f.node.name, .index = @intCast(i), .key = gk_scene.keyOf(f.path) });
            }
            if (s.failed) return error.BakeFailed;

            // Records, origins and the structure hash.
            var origins: std.ArrayList([]const u8) = .empty;
            const records = try s.a.alloc(gk_scene.format.ObjectRecord, flat.items.len);
            var structure = std.hash.XxHash3.init(0);
            for (flat.items, records) |f, *r| {
                const origin = for (origins.items, 0..) |o, k| {
                    if (std.mem.eql(u8, o, f.node.origin)) break k;
                } else blk: {
                    try origins.append(s.a, f.node.origin);
                    break :blk origins.items.len - 1;
                };
                r.* = .{
                    .parent = f.parent,
                    .subtree_end = f.subtree_end,
                    .key = gk_scene.keyOf(f.path),
                    .position = f.node.position,
                    .rotation = f.node.rotation,
                    .scale = f.node.scale,
                    .flags = (if (f.node.active) gk_scene.format.flag_active else 0) | (if (f.node.exported) gk_scene.format.flag_exported else 0),
                    .origin = @intCast(origin),
                };
                hashInt(&structure, r.key);
                hashInt(&structure, r.flags & gk_scene.format.flag_exported);
            }
            for (exports.items) |e| {
                hashInt(&structure, @as(u64, e.name.len));
                structure.update(e.name);
                hashInt(&structure, @as(u64, e.index));
            }
            const origin_ids = try s.a.alloc(u64, origins.items.len);
            for (origins.items, origin_ids) |o, *id| id.* = gk_assets.idOfPath(o);

            var tables: std.ArrayList(gk_scene.format.TableInput) = .empty;
            var present: std.ArrayList([]const u8) = .empty;
            inline for (types, 0..) |T, ci| {
                var owners: std.ArrayList(u32) = .empty;
                var rows: std.ArrayList(u8) = .empty;
                const stride = gk_scene.maxEncodedSize(T);
                for (flat.items, 0..) |f, i| if (f.node.comps[ci]) |p| {
                    try owners.append(s.a, @intCast(i));
                    const at = rows.items.len;
                    try rows.resize(s.a, at + stride);
                    gk_scene.encodeRow(T, @ptrCast(@alignCast(p)), rows.items[at..][0..stride]);
                };
                if (owners.items.len != 0) {
                    try tables.append(s.a, .{ .name_id = gk_scene.nameId(names[ci]), .schema_id = gk_scene.schemaId(T), .stride = @intCast(stride), .owners = owners.items, .rows = rows.items });
                    try present.append(s.a, names[ci]);
                    hashInt(&structure, gk_scene.nameId(names[ci]));
                    hashInt(&structure, gk_scene.schemaId(T));
                }
            }
            const structure_hash = structure.final();
            const blob = try gk_scene.format.write(s.a, records, origin_ids, tables.items, structure_hash);

            std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));
            var unique: std.ArrayList(u64) = .empty;
            for (ids.items) |id| if (unique.items.len == 0 or unique.items[unique.items.len - 1] != id) try unique.append(s.a, id);

            var src: std.Io.Writer.Allocating = .init(s.a);
            renderModule(&src.writer, c.asset.path, c.asset.id, structure_hash, exports.items, unique.items, present.items) catch return error.OutOfMemory;

            const entries = try s.a.alloc(cache.ObjEntry, 1);
            entries[0] = .{ .id = c.asset.id, .kind = .scene, .flags = 0, .payload = blob };
            const gens = try s.a.alloc(cache.ObjGen, 1);
            gens[0] = .{ .name = try std.fmt.allocPrint(s.a, "gen/scene_{s}.zig", .{c.asset.name}), .bytes = src.written() };
            return .{ .entries = entries, .gens = gens, .notes = s.notes.items, .deps = try cache.normalizeDeps(s.a, s.deps.items) };
        }

        fn hashInt(h: *std.hash.XxHash3, v: u64) void {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, v, .little);
            h.update(&b);
        }

        fn renderModule(w: *Io.Writer, path: []const u8, id: u64, structure_hash: u64, exports: anytype, ids: []const u64, present: []const []const u8) Io.Writer.Error!void {
            try w.print("// Generated by gk-asset-bake from {s}. Do not edit.\n\n", .{path});
            try w.print("/// The scene's asset id (`gk_assets.idOfPath`).\npub const id: u64 = 0x{x:0>16};\n", .{id});
            try w.print("/// Compare with `Scene.structureHash()`: a blob from another bake of the scene may index other objects.\npub const structure_hash: u64 = 0x{x:0>16};\n\n", .{structure_hash});
            try w.writeAll("/// The objects marked `.exported = true`: their index in the scene and their key.\npub const Exported = enum(u32) {\n");
            for (exports) |e| try w.print("    {f} = {d},\n", .{ std.zig.fmtId(e.name), e.index });
            try w.writeAll("\n    pub fn index(e: Exported) u32 {\n        return @intFromEnum(e);\n    }\n\n    pub fn key(e: Exported) u64 {\n");
            if (exports.len == 0) {
                try w.writeAll("        _ = e;\n        unreachable;\n");
            } else {
                try w.writeAll("        return switch (e) {\n");
                for (exports) |e| try w.print("            .{f} => 0x{x:0>16},\n", .{ std.zig.fmtId(e.name), e.key });
                try w.writeAll("        };\n");
            }
            try w.writeAll("    }\n};\n\n/// The asset ids the scene's components name, sorted: load their packs before using the scene.\npub const assets = [_]u64{");
            for (ids) |a| try w.print(" 0x{x:0>16},", .{a});
            try w.writeAll(" };\n\n/// The component tables the scene has.\npub const components = [_][]const u8{");
            for (present) |n| try w.print(" \"{s}\",", .{n});
            try w.writeAll(" };\n");
        }

        pub fn dump(scene: gk_scene.Scene, w: *Io.Writer) anyerror!void {
            try w.writeAll("{");
            var first = true;
            inline for (types, 0..) |T, ci| {
                var it = try scene.componentsOf(T, names[ci]);
                if (it.len() != 0) {
                    try w.print("{s}\"{s}\":[", .{ if (first) "" else ",", names[ci] });
                    first = false;
                    var i: u32 = 0;
                    while (it.next()) |row| : (i += 1) {
                        try w.print("{s}{{\"object\":{d},\"value\":{f}}}", .{ if (i == 0) "" else ",", row.object, std.json.fmt(row.value, .{ .emit_strings_as_arrays = true }) });
                    }
                    try w.writeAll("]");
                }
            }
            try w.writeAll("}");
        }
    };
}

fn join(comptime list: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (list, 0..) |n, i| out = out ++ (if (i == 0) "" else ", ") ++ n;
        return out;
    }
}

// --- agent tools (gk-asset-bake scene ...) ---------------------------------------------------------------------------

/// `gk-asset-bake scene validate SOURCE [SCENE...]`: runs the scene bake's checks on the listed scenes (every scene of
/// the root when none is listed) without writing anything, and prints the diagnostics as JSON. True when there is no
/// error.
pub fn validate(gpa: Allocator, io: Io, def: *const SceneDef, source: []const u8, scenes: []const []const u8, out: *Io.Writer) !bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diags = Diags.init(a);
    blk: {
        var root = Io.Dir.cwd().openDir(io, source, .{ .iterate = true }) catch |e| {
            diags.err(source, "cannot open the asset root: {s}", .{@errorName(e)});
            break :blk;
        };
        defer root.close(io);
        const proj = try project.scan(a, io, root, &diags);
        for (scenes) |want| {
            if (findScene(proj.assets, want) == null) diags.err(want, "not a scene of this asset root", .{});
        }
        for (proj.assets) |*asset| {
            if (asset.kind != .scene) continue;
            if (scenes.len != 0) {
                const listed = for (scenes) |want| {
                    if (std.mem.eql(u8, asset.path, want)) break true;
                } else false;
                if (!listed) continue;
            }
            _ = try bakeOne(a, gpa, io, def, root, source, proj.assets, asset, &diags, null);
        }
    }
    try writeDiags(&diags, out);
    try out.writeAll("}\n");
    return diags.errors == 0;
}

fn findScene(list: []const project.Asset, path: []const u8) ?*const project.Asset {
    for (list) |*asset| if (asset.kind == .scene and std.mem.eql(u8, asset.path, path)) return asset;
    return null;
}

/// Bakes one scene in memory; null after errors (they are in `diags`).
fn bakeOne(a: Allocator, gpa: Allocator, io: Io, def: *const SceneDef, root: Io.Dir, source: []const u8, list: []const project.Asset, asset: *const project.Asset, diags: *Diags, names: ?*Outline) Allocator.Error!?cache.Object {
    var ctx: kinds.Context = .{
        .a = a,
        .gpa = gpa,
        .io = io,
        .root = root,
        .root_path = source,
        .tmp_dir = "",
        .asset = asset,
        .diags = diags,
        .ui_bake = null,
        .tables = &.{},
        .list = list,
        .scenes = def,
        .scene_outline = names,
    };
    return def.bake(&ctx) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BakeFailed => null,
    };
}

/// Writes `{"ok", "errors", "warnings", "diagnostics": [...]` without the closing brace.
fn writeDiags(diags: *Diags, out: *Io.Writer) !void {
    diags.sort();
    try out.print("{{\"ok\":{},\"errors\":{d},\"warnings\":{d},\"diagnostics\":[", .{ diags.errors == 0, diags.errors, diags.warnings });
    for (diags.list.items, 0..) |d, i| {
        try out.print("{s}{{\"severity\":\"{s}\",\"location\":{f},\"message\":{f}}}", .{
            if (i == 0) "" else ",",
            if (d.severity == .err) "error" else "warning",
            std.json.fmt(d.location, .{}),
            std.json.fmt(d.message, .{}),
        });
    }
    try out.writeAll("]");
}

/// The names of a scene's flattened objects, in pre-order: what `outline` adds to the blob's keys.
pub const Outline = struct {
    names: []const []const u8 = &.{},
    /// Each object's name path below the root (`"Keep1/Glow"`; the root's is empty): the text its key hashes.
    paths: []const []const u8 = &.{},
};

/// `gk-asset-bake scene outline SOURCE SCENE`: bakes one scene in memory, writing nothing, and prints the diagnostics and,
/// when it bakes, its flattened objects with their names, paths, local transforms and the scene file each came from, and
/// its component rows, as JSON. The scene editor shows a scene from this. True when there is no error.
pub fn outline(gpa: Allocator, io: Io, def: *const SceneDef, source: []const u8, scene_path: []const u8, out: *Io.Writer) !bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diags = Diags.init(a);
    var names: Outline = .{};
    var baked: ?cache.Object = null;
    var list: []const project.Asset = &.{};
    blk: {
        var root = Io.Dir.cwd().openDir(io, source, .{ .iterate = true }) catch |e| {
            diags.err(source, "cannot open the asset root: {s}", .{@errorName(e)});
            break :blk;
        };
        defer root.close(io);
        const proj = try project.scan(a, io, root, &diags);
        list = proj.assets;
        const asset = findScene(proj.assets, scene_path) orelse {
            diags.err(scene_path, "not a scene of this asset root", .{});
            break :blk;
        };
        baked = try bakeOne(a, gpa, io, def, root, source, proj.assets, asset, &diags, &names);
    }
    try writeDiags(&diags, out);
    try out.print(",\"scene\":{f}", .{std.json.fmt(scene_path, .{})});
    const obj = baked orelse {
        try out.writeAll("}\n");
        return false;
    };
    // The blob is arena memory at the arena's alignment; parse wants 8.
    const bytes = try a.alignedAlloc(u8, .@"16", obj.entries[0].payload.len);
    @memcpy(bytes, obj.entries[0].payload);
    const scene = gk_scene.Scene.parse(bytes) catch unreachable;
    try out.print(",\"structure_hash\":\"{x:0>16}\",\"objects\":[", .{scene.structureHash()});
    for (0..scene.len()) |i| {
        const o = scene.object(@intCast(i));
        const t = o.local;
        const origin = for (list) |asset| {
            if (asset.id == o.origin) break asset.path;
        } else "";
        try out.print("{s}{{\"index\":{d},\"parent\":{?d},\"name\":{f},\"path\":{f},\"key\":\"{x:0>16}\",\"position\":[{d},{d},{d}],\"rotation\":[{d},{d},{d},{d}],\"scale\":[{d},{d},{d}],\"active\":{},\"exported\":{},\"origin\":{f}}}", .{
            if (i == 0) "" else ",",            i,                                 o.parent,
            std.json.fmt(names.names[i], .{}), std.json.fmt(names.paths[i], .{}), o.key,
            t.translation.x,                   t.translation.y,                   t.translation.z,
            t.rotation.x,                      t.rotation.y,                      t.rotation.z,
            t.rotation.w,                      t.scale.x,                         t.scale.y,
            t.scale.z,                         o.active,                          o.exported,
            std.json.fmt(origin, .{}),
        });
    }
    try out.writeAll("],\"components\":");
    try def.dump(scene, out);
    try out.writeAll("}\n");
    return true;
}

/// `gk-asset-bake scene inspect PACK SCENE`: prints a baked scene's objects and component rows as JSON. `scene` is the
/// scene's path in the asset root (its id is the path hash).
pub fn inspect(gpa: Allocator, io: Io, def: *const SceneDef, pack_path: []const u8, scene_path: []const u8, out: *Io.Writer) !void {
    const bytes = try Io.Dir.cwd().readFileAllocOptions(io, pack_path, gpa, .limited(1 << 31), .fromByteUnits(gk_assets.alignment), null);
    defer gpa.free(bytes);
    const pack = try gk_assets.Pack.parse(bytes);
    const entry = pack.findKind(gk_assets.idOfPath(scene_path), .scene) orelse return error.SceneNotInPack;
    const scene = try gk_scene.Scene.parse(entry.payload);
    try scene.verify();
    try out.print("{{\"scene\":{f},\"content_hash\":\"{x:0>16}\",\"structure_hash\":\"{x:0>16}\",\"objects\":[", .{ std.json.fmt(scene_path, .{}), scene.contentHash(), scene.structureHash() });
    for (0..scene.len()) |i| {
        const o = scene.object(@intCast(i));
        const t = o.local;
        try out.print("{s}{{\"index\":{d},\"parent\":{?d},\"key\":\"{x:0>16}\",\"position\":[{d},{d},{d}],\"rotation\":[{d},{d},{d},{d}],\"scale\":[{d},{d},{d}],\"active\":{},\"exported\":{},\"origin\":\"{x:0>16}\"}}", .{
            if (i == 0) "" else ",", i,               o.parent,        o.key,
            t.translation.x,         t.translation.y, t.translation.z, t.rotation.x,
            t.rotation.y,            t.rotation.z,    t.rotation.w,    t.scale.x,
            t.scale.y,               t.scale.z,       o.active,        o.exported,
            o.origin,
        });
    }
    try out.writeAll("],\"components\":");
    try def.dump(scene, out);
    try out.writeAll("}\n");
}
