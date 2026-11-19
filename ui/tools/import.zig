const std = @import("std");
const gum = @import("gk_gum");
const ui = @import("gk_ui");
const s = ui.schema;
const input = @import("gum_source.zig");
const convert = @import("convert.zig");
const reports = @import("report.zig");
const Report = reports.Report;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const GumNode = gum.tree.Node;
const GumTree = gum.tree.Tree;

const usage = "usage: ui-import <project.gumx> -o <output-dir> [--palette p.json] [--fonts map.zon] [--summary]\n";

pub fn main(init: std.process.Init) !void {
    try @import("cli.zig").main(init, "ui-import", run);
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len < 3 or !eql(args[1], "-o")) {
        try err.writeAll(usage);
        return 2;
    }
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    var palette: ui.bake.Palette = .{};
    var font_map: ?ui.fonts.Map = null;
    var summary = false;
    var palette_seen = false;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (eql(args[i], "--palette") and !palette_seen and i + 1 < args.len) {
            i += 1;
            palette_seen = true;
            var diag: ui.zon.Diagnostics = .{ .arena = a };
            const bytes = try cwd.readFileAlloc(init.io, args[i], a, .limited(16 << 20));
            palette = try ui.bake.readPalette(&diag, args[i], bytes);
            for (diag.messages.items) |message| try err.print("{s}\n", .{message});
            if (diag.messages.items.len != 0) return 1;
        } else if (eql(args[i], "--fonts") and font_map == null and i + 1 < args.len) {
            i += 1;
            font_map = try @import("font_catalog.zig").readMap(init, args[i], err);
        } else if (eql(args[i], "--summary") and !summary) {
            summary = true;
        } else {
            try err.writeAll(usage);
            return 2;
        }
    }
    var from = try cwd.openDir(init.io, std.fs.path.dirname(args[0]) orelse ".", .{});
    defer from.close(init.io);
    const source_dir = try from.realPathFileAlloc(init.io, ".", a);
    const output_dir = try @import("cli.zig").outputPath(a, init.io, cwd, args[2]);
    if (std.mem.startsWith(u8, output_dir, source_dir) and (output_dir.len == source_dir.len or
        std.fs.path.isSep(source_dir[source_dir.len - 1]) or std.fs.path.isSep(output_dir[source_dir.len])))
        return error.OutputInsideGumProject;
    var to = try cwd.createDirPathOpen(init.io, output_dir, .{ .open_options = .{ .iterate = true } });
    defer to.close(init.io);
    const existing = try existingDocs(a, init.gpa, init.io, to, err);
    const relative = try std.fs.path.relativeAlloc(a, output_dir, init.environ_map, output_dir, source_dir);
    if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, relative, std.fs.path.sep, '/');
    var ds: gum.bake.DirSource = .{ .dir = from, .io = init.io };
    var report_file = try to.createFile(init.io, "import-report.txt", .{});
    defer report_file.close(init.io);
    var report_buf: [8192]u8 = undefined;
    var report_writer = report_file.writerStreaming(init.io, &report_buf);
    var report: Report = .{ .out = &report_writer.interface, .summary = if (summary) out else null };
    const data = input.load(a, ds.source(), std.fs.path.basename(args[0]), &report) catch |e| {
        try report_writer.interface.flush();
        try err.writeAll("Gum project load failed. See import-report.txt.\n");
        return e;
    };
    const result = importProject(a, init.gpa, &data, relative, &report, palette, font_map) catch |e| {
        try report_writer.interface.flush();
        try err.writeAll("Gum conversion failed. See import-report.txt.\n");
        return e;
    };
    try report_writer.interface.flush();
    var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (result.docs) |doc| {
        const prefix = if (doc.kind == .screen) "Screens" else "Components";
        if (!safeName(doc.name)) return error.InvalidGumDocumentName;
        const path = try std.fmt.allocPrint(a, "{s}/{s}.ui.zon", .{ prefix, doc.name });
        try paths.put(a, path, {});
    }
    var stale = false;
    for (existing) |path| {
        if (paths.contains(path)) continue;
        try err.print("{s}: existing .ui.zon has no matching Gum document\n", .{path});
        stale = true;
    }
    if (stale) return 1;
    for (result.docs, paths.keys()) |doc, path| {
        try to.createDirPath(init.io, std.fs.path.dirname(path).?);
        const bytes = try ui.zon.writeAlloc(init.gpa, doc);
        defer init.gpa.free(bytes);
        try to.writeFile(init.io, .{ .sub_path = path, .data = bytes });
    }
    try out.print("Gum: {d} components, {d} screens, {d} nodes, {d} states, {d} declared instances ({d} component instances, {d} repeated inherited declarations)\n", .{
        result.gum_counts.components, result.gum_counts.screens, result.gum_counts.nodes, result.gum_counts.states, result.gum_counts.instances, result.gum_counts.prefabs, result.gum_counts.inherited_declarations,
    });
    try out.print("ZON: {d} components, {d} screens, {d} nodes, {d} states, {d} component instances\n", .{
        result.ui_counts.components, result.ui_counts.screens, result.ui_counts.nodes, result.ui_counts.states, result.ui_counts.prefabs,
    });
    try out.writeAll("report lines by kind");
    for (std.enums.values(reports.Kind)) |kind| try out.print(" {s}={d}", .{ @tagName(kind), report.counts.get(kind) });
    try out.writeByte('\n');
    return 0;
}

fn existingDocs(a: Allocator, gpa: Allocator, io: Io, to: Io.Dir, err: *Io.Writer) ![]const []const u8 {
    var walk = try to.walk(gpa);
    defer walk.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walk.next(io)) |entry| {
        if (entry.kind == .sym_link) {
            try err.print("{s}: symbolic link in output directory\n", .{entry.path});
            return error.OutputContainsSymbolicLink;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ui.zon")) continue;
        const path = try a.dupe(u8, entry.path);
        if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        try paths.append(a, path);
    }
    return paths.items;
}

fn safeName(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |seg| {
        if (seg.len == 0 or eql(seg, ".") or eql(seg, "..") or std.mem.indexOfAny(u8, seg, "\\:\x00") != null) return false;
    }
    return true;
}

const Counts = struct { components: usize = 0, screens: usize = 0, nodes: usize = 0, inherited_declarations: usize = 0, states: usize = 0, instances: usize = 0, prefabs: usize = 0 };
const Result = struct { docs: []const s.Document, gum_counts: Counts, ui_counts: Counts };

fn import(a: Allocator, gpa: Allocator, raw: *const gum.data.Data, asset_root: []const u8, report: *Report) !Result {
    return importProject(a, gpa, raw, asset_root, report, .{}, null);
}

fn importProject(a: Allocator, gpa: Allocator, raw: *const gum.data.Data, asset_root: []const u8, report: *Report, palette: ui.bake.Palette, font_map: ?ui.fonts.Map) !Result {
    var cleaned = raw.*;
    const elements = try a.dupe(gum.data.Element, raw.elements);
    for (elements, 0..) |*element, i| {
        element.default.vars = try cleanVars(a, raw, @intCast(i), element.default.vars, true);
        const categories = try a.dupe(gum.data.Category, element.categories);
        for (categories) |*cat| {
            const states = try a.dupe(gum.data.State, cat.states);
            for (states) |*state| state.vars = try cleanVars(a, raw, @intCast(i), state.vars, false);
            cat.states = states;
        }
        element.categories = categories;
    }
    cleaned.elements = elements;
    const templates = try a.alloc(?*GumTree, elements.len);
    @memset(templates, null);
    defer for (templates) |maybe| {
        if (maybe) |t| t.deinit();
    };
    var im: Importer = .{
        .a = a,
        .gpa = gpa,
        .raw = raw,
        .data = &cleaned,
        .templates = templates,
        .c = .{ .a = a, .font_map = font_map, .data = &cleaned, .report = report, .palette = palette },
        .asset_root = asset_root,
        .none_alias = try noneAlias(a, raw.elements),
    };
    var docs: std.ArrayList(s.Document) = .empty;
    var gum_counts: Counts = .{};
    var ui_counts: Counts = .{};
    for (raw.elements, 0..) |element, i| {
        switch (element.kind) {
            .component => {
                gum_counts.components += 1;
                ui_counts.components += 1;
            },
            .screen => {
                gum_counts.screens += 1;
                ui_counts.screens += 1;
            },
            else => {
                const tree = try im.template(@intCast(i));
                try im.noteDefault(element, tree.root);
                continue;
            },
        }
        gum_counts.nodes += 1 + element.instances.len;
        gum_counts.instances += element.instances.len;
        for (element.instances) |instance| {
            if (element.base) |base| {
                if (input.instance(raw, base, instance.name) != null) {
                    gum_counts.inherited_declarations += 1;
                    continue;
                }
            }
            gum_counts.prefabs += @intFromBool(raw.elements[instance.base].kind == .component);
        }
        for (element.categories) |cat| gum_counts.states += cat.states.len;
        const doc = im.document(@intCast(i)) catch |e| {
            try report.add(.hierarchy, "{s}/Root: conversion failed with {s}", .{ element.name, @errorName(e) });
            return e;
        };
        try docs.append(a, doc);
        countNodes(doc.root, &ui_counts);
        for (doc.states) |c| ui_counts.states += c.states.len;
    }
    return .{ .docs = docs.items, .gum_counts = gum_counts, .ui_counts = ui_counts };
}

fn noneAlias(a: Allocator, elements: []const gum.data.Element) Allocator.Error![]const u8 {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(a);
    for (elements) |element| for (element.categories) |category| {
        try names.put(a, category.name, {});
    };
    var name: []const u8 = "none_";
    var suffix: usize = 2;
    while (names.contains(name)) : (suffix += 1) name = try std.fmt.allocPrint(a, "none_{d}", .{suffix});
    return name;
}

fn countNodes(node: s.Node, counts: *Counts) void {
    counts.nodes += 1;
    counts.prefabs += @intFromBool(node.instance != null);
    for (node.children) |child| countNodes(child, counts);
}

fn cleanVars(a: Allocator, data: *const gum.data.Data, ei: u32, vars: []const gum.data.Var, is_default: bool) ![]const gum.data.Var {
    var kept: std.ArrayList(gum.data.Var) = .empty;
    for (vars) |v| {
        const target = if (v.inst.len == 0) ei else input.instance(data, ei, v.inst) orelse continue;
        if (eql(v.name, "Parent")) {
            if (!is_default or inheritedInstance(data, ei, v.inst)) continue;
            const parent = v.value.asStr() orelse continue;
            if (parent.len != 0 and input.instance(data, ei, parent) == null) continue;
        } else {
            const dest = input.resolve(data, target, v.name, 0) orelse continue;
            if (dest == .selector) {
                const name = v.value.asStr() orelse continue;
                if (name.len == 0 or !input.hasState(data, dest.selector.element, dest.selector.category, name)) continue;
            }
        }
        try kept.append(a, v);
    }
    return kept.items;
}

fn inheritedInstance(data: *const gum.data.Data, ei: u32, name: []const u8) bool {
    const base = data.elements[ei].base orelse return false;
    return data.elements[base].kind == .component and input.instance(data, base, name) != null;
}

const Routed = struct { node: *const GumNode, dest: input.Destination };

fn findInst(n: *const GumNode, name: []const u8) ?*const GumNode {
    for (n.insts) |child| if (eql(child.name, name)) return child;
    return null;
}

fn route(data: *const gum.data.Data, start: *const GumNode, name: []const u8, depth: usize) ?Routed {
    if (depth == 64) return null;
    if (input.exposure(data, start.elem, name)) |x| {
        return route(data, findInst(start, x.inst) orelse return null, x.var_name, depth + 1);
    }
    if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
        return route(data, findInst(start, name[0..dot]) orelse return null, name[dot + 1 ..], depth + 1);
    }
    return .{ .node = start, .dest = input.resolve(data, start.elem, name, 0) orelse return null };
}

const Importer = struct {
    a: Allocator,
    gpa: Allocator,
    raw: *const gum.data.Data,
    data: *const gum.data.Data,
    templates: []?*GumTree,
    c: convert.Convert,
    asset_root: []const u8,
    none_alias: []const u8,

    fn categoryName(im: Importer, name: []const u8) []const u8 {
        return if (s.eql(name, "none")) im.none_alias else name;
    }

    fn template(im: *Importer, ei: u32) !*GumTree {
        if (im.templates[ei]) |t| return t;
        const t = GumTree.init(im.gpa, im.data, im.data.elements[ei].name) catch |e| {
            try im.c.report.add(.hierarchy, "{s}/Root: Gum could not instantiate the defaults ({s})", .{ im.data.elements[ei].name, @errorName(e) });
            return e;
        };
        errdefer t.deinit();
        try im.wrapDefaults(t.root);
        im.templates[ei] = t;
        return t;
    }

    // Gum's tree discards text Wrap. Replay that property on the instantiated hierarchy, in state order.
    fn wrapDefaults(im: *Importer, n: *const GumNode) !void {
        for (n.insts) |child| try im.wrapDefaults(child);
        try im.wrapElementDefaults(n, n.elem);
    }

    fn wrapElementDefaults(im: *Importer, n: *const GumNode, ei: u32) !void {
        const el = im.data.elements[ei];
        if (el.base) |base| try im.wrapElementDefaults(n, base);
        try im.wrapVars(n, el.default.vars);
    }

    fn wrapState(im: *Importer, n: *const GumNode, ei: u32, category: []const u8, name: []const u8) anyerror!void {
        const el = im.data.elements[ei];
        if (el.base) |base| try im.wrapState(n, base, category, name);
        for (el.categories) |*cat| {
            if (!eql(cat.name, category)) continue;
            if (cat.state(name)) |state_data| try im.wrapVars(n, state_data.vars);
        }
    }

    fn wrapVars(im: *Importer, root: *const GumNode, vars: []const gum.data.Var) !void {
        for ([_]bool{ true, false }) |selectors| for (vars) |v| {
            if (std.mem.endsWith(u8, v.name, "State") != selectors) continue;
            const start = if (v.inst.len == 0) root else findInst(root, v.inst) orelse continue;
            const r = route(im.data, start, v.name, 0) orelse continue;
            switch (r.dest) {
                .selector => |sel| if (v.value.asStr()) |name|
                    try im.wrapState(r.node, sel.element, sel.category, name),
                .prop => |prop| switch (prop) {
                    .Wrap => if (r.node.kind == .text) {
                        if (v.value.asBool()) |wrap| {
                            if (wrap) {
                                _ = im.c.no_wrap.remove(r.node);
                            } else {
                                try im.c.no_wrap.put(im.a, r.node, {});
                            }
                        }
                    },
                    .IsEnabled => if (v.value.asBool()) |enabled| {
                        var ei: ?u32 = r.node.elem;
                        while (ei) |index| : (ei = im.data.elements[index].base) {
                            for (im.data.elements[index].behaviors) |behavior| {
                                const suffix = "Behavior";
                                if (!std.mem.endsWith(u8, behavior, suffix)) continue;
                                var buf: [128]u8 = undefined;
                                const category = std.fmt.bufPrint(&buf, "{s}Category", .{behavior[0 .. behavior.len - suffix.len]}) catch continue;
                                try im.wrapState(r.node, r.node.elem, category, if (enabled) "Enabled" else "Disabled");
                            }
                        }
                    },
                    else => {},
                },
            }
        };
    }

    fn clearWrap(im: *Importer, n: *const GumNode) void {
        _ = im.c.no_wrap.remove(n);
        for (n.insts) |child| im.clearWrap(child);
    }

    fn document(im: *Importer, ei: u32) !s.Document {
        const el = im.raw.elements[ei];
        const tree = try im.template(ei);
        const base = if (el.base) |index| if (im.data.elements[index].kind == .component) index else null else null;
        const root = try im.makeNode(el, tree.root, tree.root, base, base);
        try im.noteDefault(el, tree.root);
        var exposures: std.ArrayList(s.Exposure) = .empty;
        for (el.exposures) |exposure| {
            if (try im.expose(el.name, tree.root, exposure)) |x| try exposures.append(im.a, x);
        }
        const categories = try im.a.alloc(s.Category, el.categories.len);
        for (categories, el.categories) |*c, source_cat| {
            const states = try im.a.alloc(s.State, source_cat.states.len);
            for (states, source_cat.states) |*out_state, raw| {
                out_state.* = .{ .name = raw.name, .set = try im.state(el, source_cat.name, raw) };
            }
            const category = im.categoryName(source_cat.name);
            if (s.eql(source_cat.name, "none"))
                try im.c.report.add(.property, "{s}/Root: state category 'none' renamed to '{s}'", .{ el.name, category });
            c.* = .{ .name = category, .states = states };
        }
        return .{
            .kind = if (el.kind == .screen) .screen else .component,
            .name = el.name,
            .extends = if (base) |index| im.data.elements[index].name else null,
            .canvas = .{ im.data.canvas_w, im.data.canvas_h },
            .asset_root = im.asset_root,
            .root = root,
            .exposes = exposures.items,
            .states = categories,
            .behaviors = el.behaviors,
        };
    }

    fn makeNode(im: *Importer, el: gum.data.Element, root: *const GumNode, n: *const GumNode, base: ?u32, reference: ?u32) !s.Node {
        const loc = try im.location(el.name, "Default", root, n);
        const converted = try im.c.node(n, loc);
        var result = converted;
        if (reference) |ei| {
            var patches: std.ArrayList(s.Patch) = .empty;
            const original = (try im.template(ei)).root;
            try im.diffAt(&patches, n, original, n, original, "", converted, try im.c.node(original, null), loc);
            result = .{
                .name = n.name,
                .instance = if (n == root) null else im.data.elements[ei].name,
                .overrides = patches.items,
            };
        }
        if (n == root) result.name = "Root";
        var children: std.ArrayList(s.Node) = .empty;
        if (n == root and base != null) {
            try im.addDerivedChildren(el, root, root, base.?, &children);
        } else {
            for (n.children.items) |child| {
                if (findInst(root, child.name) != child) continue;
                const proto = if (im.data.elements[child.elem].kind == .component) child.elem else null;
                try children.append(im.a, try im.makeNode(el, root, child, null, proto));
            }
        }
        result.children = children.items;
        return result;
    }

    fn addDerivedChildren(im: *Importer, el: gum.data.Element, root: *const GumNode, parent: *const GumNode, base: u32, children: *std.ArrayList(s.Node)) anyerror!void {
        for (parent.children.items) |child| {
            if (findInst(root, child.name) != child) continue;
            if (input.instance(im.data, base, child.name) != null) {
                try im.addDerivedChildren(el, root, child, base, children);
                continue;
            }
            const proto = if (im.data.elements[child.elem].kind == .component) child.elem else null;
            var local = try im.makeNode(el, root, child, null, proto);
            local.mount = (try nodePath(im.a, root, parent)) orelse return error.InvalidHierarchy;
            try children.append(im.a, local);
        }
    }

    fn diffAt(im: *Importer, patches: *std.ArrayList(s.Patch), target: *const GumNode, original: *const GumNode, target_root: *const GumNode, original_root: *const GumNode, path: []const u8, current: s.Node, before: s.Node, loc: []const u8) anyerror!void {
        for (std.enums.values(s.Property)) |p| {
            if (p == .gap) continue; // Included in the complete layout value.
            const value = s.property(current, p) orelse continue;
            if (s.property(before, p)) |prior| {
                if (!s.equal(value, prior)) {
                    try patches.append(im.a, .{ .node = path, .prop = p, .value = value });
                    if (p == .style) try im.c.noteStyle(current.text.?);
                }
            }
        }
        for (original.insts) |old_child| {
            const new_child = findInst(target, old_child.name) orelse continue;
            const old_path = (try nodePath(im.a, original_root, old_child)) orelse continue;
            const new_path = try nodePath(im.a, target_root, new_child);
            if (new_path == null or !eql(old_path, new_path.?))
                try im.c.report.add(.hierarchy, "{s}/{s}: Parent changed to {s}; inherited hierarchy is retained", .{ loc, old_path, if (new_child.parent) |p| p.name else "" });
            const new_node = try im.c.node(new_child, null);
            const old_node = try im.c.node(old_child, null);
            try im.diffAt(patches, new_child, old_child, target_root, original_root, old_path, new_node, old_node, loc);
        }
    }

    fn expose(im: *Importer, element: []const u8, root: *const GumNode, x: gum.data.Exposure) !?s.Exposure {
        const target = if (findInst(root, x.inst)) |n| route(im.data, n, x.var_name, 0) else null;
        if (target) |r| {
            const path = (try nodePath(im.a, root, r.node)) orelse return error.InvalidHierarchy;
            switch (r.dest) {
                .selector => |selector| if (im.data.elements[r.node.elem].kind == .component or r.node == root)
                    return .{ .name = x.name, .node = path, .prop = .state, .category = im.categoryName(selector.category) },
                .prop => |prop| if (convert.exposureProp(prop, r.node.p)) |p| {
                    const mapped = try im.c.node(r.node, null);
                    if (s.property(mapped, p) != null) {
                        if (prop != .Visible and prop != .Text and prop != .SourceFile and prop != .Alpha and prop != .X and prop != .Y and prop != .Rotation)
                            try im.c.report.note(.exposure, "{s}/{s}: {s} = {s}.{s} now addresses .{s}", .{ element, path, x.name, x.inst, x.var_name, @tagName(p) });
                        return .{ .name = x.name, .node = path, .prop = p };
                    }
                },
            }
        }
        try im.c.report.add(.exposure, "{s}/{s}: {s} = {s}.{s}; no equivalent exposure", .{ element, x.inst, x.name, x.inst, x.var_name });
        return null;
    }

    fn noteDefault(im: *Importer, el: gum.data.Element, root: *const GumNode) !void {
        for (el.default.vars) |v| {
            if (try im.routeVar(el.name, "Default", root, v)) |target| {
                if (target.dest == .selector) {
                    const path = (try nodePath(im.a, root, target.node)) orelse v.inst;
                    try im.c.report.note(.combination, "{s}/{s} [Default]: {s} = {f}; default selection evaluated into properties", .{
                        el.name, if (path.len == 0) "Root" else path, v.name, std.zon.fmt(v.value, .{ .whitespace = false }),
                    });
                    continue;
                }
                if (target.dest.prop == .Parent) {
                    const parent = v.value.asStr();
                    if (parent == null or (parent.?.len != 0 and findInst(root, parent.?) == null) or inheritedInstance(im.data, root.elem, v.inst))
                        try im.reportVar(.hierarchy, el.name, "Default", v.inst, v);
                } else {
                    try im.noteProperty(el.name, "Default", root, target, v);
                }
            }
        }
    }

    fn routeVar(im: *Importer, element: []const u8, scope: []const u8, root: *const GumNode, v: gum.data.Var) !?Routed {
        const start = if (v.inst.len == 0) root else findInst(root, v.inst);
        if (start) |n| {
            if (route(im.data, n, v.name, 0)) |target| {
                if (target.dest == .selector) {
                    const category = target.dest.selector.category;
                    if (v.value.asStr()) |name| {
                        if (name.len == 0) return null;
                        if (input.hasState(im.data, target.node.elem, category, name)) return target;
                    }
                } else return target;
            }
        }
        try im.reportVar(.property, element, scope, v.inst, v);
        return null;
    }

    fn reportVar(im: *Importer, kind: reports.Kind, element: []const u8, scope: []const u8, path: []const u8, v: gum.data.Var) !void {
        const format = "{s}/{s} [{s}]: {s} = {f}";
        const args = .{ element, if (path.len == 0) "Root" else path, scope, v.name, std.zon.fmt(v.value, .{ .whitespace = false }) };
        if (kind == .property and (eql(v.name, "HasEvents") or eql(v.name, "ExposeChildrenEvents")) and v.value.asBool() == false) {
            try im.c.report.note(kind, format, args);
        } else if (kind == .property and v.value.asStr() != null and v.value.asStr().?.len == 0) {
            try im.c.report.note(kind, format, args);
        } else {
            try im.c.report.add(kind, format, args);
        }
    }

    fn noteProperty(im: *Importer, element: []const u8, scope: []const u8, root: *const GumNode, r: Routed, v: gum.data.Var) !void {
        const prop = r.dest.prop;
        const mapped = convert.properties(prop);
        const render_only = switch (prop) {
            .Red, .Green, .Blue, .TextureAddress, .TextureLeft, .TextureTop, .TextureWidth, .TextureHeight, .SourceFile => r.node.kind == .container,
            .CustomFrameTextureCoordinateWidth, .BorderScale => r.node.kind != .nine_slice,
            .Text, .Font, .FontSize, .OutlineThickness, .IsBold, .IsItalic, .UseCustomFont, .CustomFontFile, .Wrap => r.node.kind != .text,
            else => false,
        };
        const kind: reports.Kind = switch (prop) {
            .FontScale, .UseFontSmoothing, .LineHeightMultiplier, .HorizontalAlignment, .VerticalAlignment, .MaxNumberOfLines => .font,
            else => .property,
        };
        if (mapped.len == 0 or render_only or (prop == .FontScale and r.node.p.font_scale != 1)) {
            const path = (try nodePath(im.a, root, r.node)) orelse v.inst;
            try im.reportVar(kind, element, scope, path, v);
        }
    }

    fn state(im: *Importer, el: gum.data.Element, category: []const u8, state_data: gum.data.State) ![]const s.Patch {
        const t = try GumTree.init(im.gpa, im.data, el.name);
        defer t.deinit();
        const scope = try std.fmt.allocPrint(im.a, "{s}/{s}", .{ category, state_data.name });
        t.setState(t.root, category, state_data.name) catch |err| {
            try im.c.report.add(.property, "{s}/Root [{s}]: Gum state application stopped with {s}", .{ el.name, scope, @errorName(err) });
            return err;
        };
        defer im.clearWrap(t.root);
        try im.wrapDefaults(t.root);
        try im.wrapVars(t.root, state_data.vars);
        const baseline = (try im.template(t.root.elem)).root;
        var patches: std.ArrayList(s.Patch) = .empty;
        var converted: std.AutoHashMapUnmanaged(*const GumNode, s.Node) = .empty;
        defer converted.deinit(im.gpa);
        var writes: std.AutoHashMapUnmanaged(*const GumNode, std.EnumSet(gum.data.Prop)) = .empty;
        defer writes.deinit(im.gpa);
        for (state_data.vars) |v| {
            const start = if (v.inst.len == 0) baseline else findInst(baseline, v.inst) orelse continue;
            const r = route(im.data, start, v.name, 0) orelse continue;
            if (r.dest != .prop) continue;
            const entry = try writes.getOrPut(im.gpa, r.node);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            entry.value_ptr.insert(r.dest.prop);
        }
        // Gum runs selectors before ordinary writes.
        for ([_]bool{ true, false }) |selectors| for (state_data.vars) |v| {
            if (std.mem.endsWith(u8, v.name, "State") != selectors) continue;
            const r = (try im.routeVar(el.name, scope, baseline, v)) orelse continue;
            const path = (try nodePath(im.a, baseline, r.node)) orelse return error.InvalidHierarchy;
            if (r.dest == .selector) {
                if (im.data.elements[r.node.elem].kind != .component and r.node != baseline) {
                    try im.reportVar(.property, el.name, scope, path, v);
                } else {
                    const selection = try im.a.alloc(s.Selection, 1);
                    selection[0] = .{ .category = im.categoryName(r.dest.selector.category), .name = v.value.str };
                    try addPatch(im.a, &patches, .{ .node = path, .prop = .state, .value = .{ .state = selection } });
                }
                continue;
            }
            if (r.dest.prop == .Parent) {
                try im.reportVar(.hierarchy, el.name, scope, path, v);
                continue;
            }
            const actual_start = if (v.inst.len == 0) t.root else findInst(t.root, v.inst) orelse continue;
            const actual = route(im.data, actual_start, v.name, 0) orelse continue;
            try im.noteProperty(el.name, scope, t.root, actual, v);
            const props = convert.properties(r.dest.prop);
            if (props.len == 0) continue;
            const written = writes.get(r.node).?;
            if (coupledProperty(r.dest.prop, written)) |detail| {
                try im.c.report.note(.combination, "{s}/{s} [{s}]: {s} = {f}; {s}", .{
                    el.name,                                        if (path.len == 0) "Root" else path, scope, v.name,
                    std.zon.fmt(v.value, .{ .whitespace = false }), detail,
                });
            }
            const entry = try converted.getOrPut(im.gpa, actual.node);
            if (!entry.found_existing) entry.value_ptr.* = try im.c.node(actual.node, try im.location(el.name, scope, baseline, r.node));
            for (props) |prop| {
                if (prop == .anchor and (r.dest.prop == .X or r.dest.prop == .Y)) continue;
                if (prop == .x_percent and r.dest.prop == .X and entry.value_ptr.x_percent == null) continue;
                if (prop == .y_percent and r.dest.prop == .Y and entry.value_ptr.y_percent == null) continue;
                const value = s.property(entry.value_ptr.*, prop) orelse continue;
                try addPatch(im.a, &patches, .{ .node = path, .prop = prop, .value = value });
            }
            switch (r.dest.prop) {
                .Width, .Height, .WidthUnits, .HeightUnits => {
                    if (convert.pairedAspect(r.node.p) or convert.pairedAspect(actual.node.p)) {
                        try addPatch(im.a, &patches, .{ .node = path, .prop = .w, .value = .{ .size = entry.value_ptr.size.w } });
                        try addPatch(im.a, &patches, .{ .node = path, .prop = .h, .value = .{ .size = entry.value_ptr.size.h } });
                    }
                },
                else => {},
            }
        };
        return patches.items;
    }

    fn location(im: *Importer, element: []const u8, scope: []const u8, root: *const GumNode, n: *const GumNode) ![]const u8 {
        const path = (try nodePath(im.a, root, n)) orelse return error.InvalidHierarchy;
        return std.fmt.allocPrint(im.a, "{s}/{s} [{s}]", .{ element, if (path.len == 0) "Root" else path, scope });
    }
};

fn coupledProperty(prop: gum.data.Prop, written: std.EnumSet(gum.data.Prop)) ?[]const u8 {
    return switch (prop) {
        .XOrigin => if (!written.contains(.YOrigin)) "pivot includes the effective YOrigin" else null,
        .YOrigin => if (!written.contains(.XOrigin)) "pivot includes the effective XOrigin" else null,
        .XUnits => if (!written.contains(.YUnits))
            "anchor includes the effective Y position unit"
        else
            null,
        .YUnits => if (!written.contains(.XUnits))
            "anchor includes the effective X position unit"
        else
            null,
        .Red, .Green, .Blue => if (!written.contains(.Red) or !written.contains(.Green) or !written.contains(.Blue))
            "tint includes the effective values of the other channels"
        else
            null,
        .StackSpacing => if (!written.contains(.ChildrenLayout))
            "layout includes the effective ChildrenLayout"
        else
            null,
        .WidthUnits => if (!written.contains(.Width)) "size includes the effective Width" else null,
        .HeightUnits => if (!written.contains(.Height)) "size includes the effective Height" else null,
        .Width => if (!written.contains(.WidthUnits)) "size includes the effective WidthUnits" else null,
        .Height => if (!written.contains(.HeightUnits)) "size includes the effective HeightUnits" else null,
        else => null,
    };
}

fn addPatch(a: Allocator, patches: *std.ArrayList(s.Patch), patch: s.Patch) !void {
    for (patches.items, 0..) |current, i| {
        if (patch.prop == current.prop and eql(patch.node, current.node)) {
            if (patch.prop == .state and !s.eql(current.value.state[0].category, patch.value.state[0].category)) continue;
            _ = patches.orderedRemove(i);
            break;
        }
    }
    try patches.append(a, patch);
}

fn nodePath(a: Allocator, root: *const GumNode, node: *const GumNode) Allocator.Error!?[]const u8 {
    if (node == root) return "";
    const parent = node.parent orelse return null;
    const path = (try nodePath(a, root, parent)) orelse return null;
    return if (path.len == 0) node.name else try std.fmt.allocPrint(a, "{s}/{s}", .{ path, node.name });
}

const eql = s.eql;

test "Gum fixture maps sizing, hierarchy, anchors, clipping and stack gap" {
    const gpa = std.testing.allocator;
    var fx = gum.layout.Fixture.init(gpa);
    defer fx.deinit();
    try fx.build(&.{
        .{ .name = "Stack", .vars = &.{
            .{ "ChildrenLayout", .{ .int = 2 } },
            .{ "StackSpacing", .{ .float = 8 } },
            .{ "ClipsChildren", .{ .boolean = true } },
        } },
        .{ .name = "Art", .parent = "Stack", .base = gum.layout.Fixture.sprite, .vars = &.{
            .{ "SourceFile", .{ .str = "Kit/t.png" } },
            .{ "WidthUnits", .{ .int = 7 } },
            .{ "Width", .{ .float = 3 } },
            .{ "HeightUnits", .{ .int = 2 } },
            .{ "Height", .{ .float = -10 } },
            .{ "XUnits", .{ .int = 4 } },
            .{ "XOrigin", .{ .int = 1 } },
            .{ "Rotation", .{ .float = -30 } },
            .{ "YUnits", .{ .int = 8 } },
            .{ "YOrigin", .{ .int = 2 } },
            .{ "Y", .{ .float = 2 } },
        } },
    });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var mem: gum.project.MemSource = .{ .gpa = gpa };
    defer mem.deinit();
    var buf: Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    var report: Report = .{ .out = &buf.writer };
    const result = try import(arena.allocator(), gpa, &fx.d, ".", &report);
    const stack = result.docs[0].root.children[0];
    try std.testing.expect(stack.clip);
    try std.testing.expectEqual(@as(f32, 8), stack.layout.row.gap);
    const art = stack.children[0];
    try std.testing.expectEqual(s.AxisSize{ .fill_weight = 3 }, art.size.w);
    try std.testing.expectEqual(s.AxisSize{ .parent = -10 }, art.size.h);
    try std.testing.expect(stack.layout.row.gum_positions);
    try std.testing.expectEqual(s.Anchor.end, art.anchor);
    try std.testing.expectEqual([2]f32{ 0.5, 1 }, art.pivot);
    try std.testing.expectEqual(@as(f32, -30), art.rotation);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "Rotation") == null);
    try std.testing.expectEqual([2]f32{ 0, -2 }, art.offset);
    try std.testing.expectEqualStrings("Kit/t.png", art.sprite.?.tex);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "approximated size") == null);
}

test "Gum XML bake preserves prefab, behavior, exposure and state writes equal to defaults" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var mem: gum.project.MemSource = .{ .gpa = gpa };
    defer mem.deinit();
    try mem.put("P.gumx", "<ProjectSave><ComponentReference Name=\"Kit/Button\"/><ScreenReference Name=\"Home\"/></ProjectSave>");
    for ([_][]const u8{ "Container", "Text", "Sprite", "NineSlice" }) |name| {
        const path = try std.fmt.allocPrint(a, "Standards/{s}.gutx", .{name});
        try mem.put(path, "<StandardElementSave><State><Name>Default</Name></State></StandardElementSave>");
    }
    try mem.put("Components/Kit/Button.gucx",
        \\<ComponentSave xmlns:xsi="x"><Name>Kit/Button</Name><BaseType>Container</BaseType>
        \\  <State><Name>Default</Name>
        \\    <Variable Type="string" Name="Label.Text" ExposedAsName="Title"><Value xsi:type="xsd:string">default</Value></Variable>
        \\    <Variable Name="Label.Wrap"><Value xsi:type="xsd:boolean">false</Value></Variable>
        \\    <Variable Name="Label.OutlineThickness"><Value xsi:type="xsd:int">2</Value></Variable>
        \\    <Variable Name="Label.Width"><Value xsi:type="xsd:float">80</Value></Variable>
        \\    <Variable Name="Label.Height"><Value xsi:type="xsd:float">30</Value></Variable>
        \\    <Variable Name="Label.HeightUnits"><Value xsi:type="xsd:int">5</Value></Variable>
        \\  </State>
        \\  <Category><Name>ButtonCategory</Name>
        \\    <State><Name>Rest</Name><Variable Name="Label.Visible"><Value xsi:type="xsd:boolean">true</Value></Variable>
        \\      <Variable Name="Label.WidthUnits"><Value xsi:type="xsd:int">5</Value></Variable>
        \\      <Variable Name="Label.Wrap"><Value xsi:type="xsd:boolean">true</Value></Variable>
        \\    </State>
        \\    <State><Name>Pressed</Name><Variable Name="Label.Visible"><Value xsi:type="xsd:boolean">false</Value></Variable>
        \\      <Variable Name="Label.Rotation"><Value xsi:type="xsd:float">15</Value></Variable>
        \\    </State>
        \\  </Category>
        \\  <Category><Name>none</Name><State><Name>On</Name></State></Category>
        \\  <Category><Name>none_</Name><State><Name>Other</Name></State></Category>
        \\  <Instance Name="Label" BaseType="Text"/>
        \\  <Behaviors><ElementBehaviorReference><BehaviorName>ButtonBehavior</BehaviorName></ElementBehaviorReference></Behaviors>
        \\</ComponentSave>
    );
    try mem.put("Screens/Home.gusx",
        \\<ScreenSave xmlns:xsi="x"><Name>Home</Name>
        \\  <State><Name>Default</Name>
        \\    <Variable Name="Buy.Title"><Value xsi:type="xsd:string">Buy</Value></Variable>
        \\    <Variable Name="Buy.ButtonCategoryState"><Value xsi:type="xsd:string">Deleted</Value></Variable>
        \\  </State>
        \\  <Category><Name>Page</Name><State><Name>Active</Name>
        \\    <Variable Name="Buy.noneState"><Value xsi:type="xsd:string">On</Value></Variable>
        \\  </State></Category>
        \\  <Instance Name="Buy" BaseType="Kit/Button"/>
        \\</ScreenSave>
    );
    var buf: Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    var report: Report = .{ .out = &buf.writer };
    const data = try input.load(a, mem.source(), "P.gumx", &report);
    const result = try import(a, gpa, &data, ".", &report);
    const button = result.docs[0];
    try std.testing.expectEqualStrings("Title", button.exposes[0].name);
    try std.testing.expectEqualStrings("Label", button.exposes[0].node);
    try std.testing.expectEqual(s.Property.text, button.exposes[0].prop);
    try std.testing.expectEqualStrings("ButtonBehavior", button.behaviors[0]);
    try std.testing.expectEqual(@as(usize, 2), button.states[0].states.len);
    try std.testing.expectEqual(.none, button.root.children[0].text.?.wrap);
    try std.testing.expectEqual(s.Outline{ .width = 2 }, button.root.children[0].text.?.outline.?);
    const rest = button.states[0].states[0].set;
    try std.testing.expectEqual(.word, rest[3].value.wrap);
    try std.testing.expect(rest[0].value.boolean);
    try std.testing.expectEqual(s.Property.w, rest[1].prop);
    try std.testing.expectEqual(s.AxisSize{ .px = 80 }, rest[1].value.size);
    try std.testing.expectEqual(s.Property.h, rest[2].prop);
    try std.testing.expectEqual(s.AxisSize{ .px = 30 }, rest[2].value.size);
    const pressed = button.states[0].states[1].set;
    try std.testing.expect(!pressed[0].value.boolean);
    try std.testing.expectEqual(s.Property.rotation, pressed[1].prop);
    try std.testing.expectEqual(@as(f32, 15), pressed[1].value.number);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "Rotation") == null);
    try std.testing.expectEqualStrings("none_2", button.states[1].name);
    try std.testing.expectEqualStrings("none_", button.states[2].name);
    try std.testing.expectEqualStrings("none_2", result.docs[1].states[0].states[0].set[0].value.state[0].category);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "state category 'none' renamed to 'none_2'") != null);
    const buy = result.docs[1].root.children[0];
    try std.testing.expectEqualStrings("Kit/Button", buy.instance.?);
    try std.testing.expectEqualStrings("Label", buy.overrides[0].node);
    try std.testing.expectEqualStrings("Buy", buy.overrides[0].value.text.literal);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "Deleted") != null);
}
