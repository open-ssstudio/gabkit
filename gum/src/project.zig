//! Gum project loader: reads a `.gumx` and the standards (`.gutx`), components (`.gucx`) and screens (`.gusx`) it
//! references into a `data.Data` (unbaked: no texture or font tables yet; see bake.zig).
//!
//! File formats follow Gum's XML serializers (ElementSave / StateSave / InstanceSave). Behaviors and
//! `VariableReferences` lists are not modelled: Gum writes the materialized values into the state variables, which
//! are what the runtime applies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml.zig");
const data = @import("data.zig");

/// Read access to project files by project-relative path using `/` separators.
pub const Source = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, gpa: Allocator, path: []const u8) anyerror![]u8,

    pub fn read(s: Source, gpa: Allocator, path: []const u8) ![]u8 {
        return s.readFn(s.ctx, gpa, path);
    }
};

/// In-memory source for tests: path -> contents.
pub const MemSource = struct {
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    gpa: Allocator,

    pub fn put(m: *MemSource, path: []const u8, contents: []const u8) !void {
        try m.files.put(m.gpa, path, contents);
    }
    pub fn deinit(m: *MemSource) void {
        m.files.deinit(m.gpa);
    }
    pub fn source(m: *MemSource) Source {
        return .{ .ctx = m, .readFn = readImpl };
    }
    fn readImpl(ctx: *anyopaque, gpa: Allocator, path: []const u8) anyerror![]u8 {
        const m: *MemSource = @ptrCast(@alignCast(ctx));
        const v = m.files.get(path) orelse return error.FileNotFound;
        return gpa.dupe(u8, v);
    }
};

/// Human-readable problems found while loading or baking. Allocated from `arena`.
pub const Diag = struct {
    arena: Allocator,
    msgs: std.ArrayList([]const u8) = .empty,
    /// Findings that do not fail the load or bake (a state variable naming a deleted instance, ...).
    warnings: std.ArrayList([]const u8) = .empty,

    pub fn warn(d: *Diag, comptime fmt: []const u8, args: anytype) void {
        const m = std.fmt.allocPrint(d.arena, fmt, args) catch return;
        d.warnings.append(d.arena, m) catch {};
    }

    pub fn add(d: *Diag, comptime fmt: []const u8, args: anytype) void {
        const m = std.fmt.allocPrint(d.arena, fmt, args) catch return;
        d.msgs.append(d.arena, m) catch {};
    }
    pub fn failed(d: *const Diag) bool {
        return d.msgs.items.len != 0;
    }
};

pub const Error = error{ LoadFailed, OutOfMemory };

const standard_names = [_]struct { name: []const u8, kind: data.Kind }{
    .{ .name = "Container", .kind = .container },
    .{ .name = "Text", .kind = .text },
    .{ .name = "Sprite", .kind = .sprite },
    .{ .name = "NineSlice", .kind = .nine_slice },
};

const Loader = struct {
    arena: Allocator,
    src: Source,
    diag: *Diag,
    comps: std.StringHashMapUnmanaged(void) = .empty,
    screens: std.StringHashMapUnmanaged(void) = .empty,
    elements: std.ArrayList(data.Element) = .empty,
    loading: std.ArrayList(bool) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,

    fn readXml(l: *Loader, path: []const u8) Error!xml.Node {
        const bytes = l.src.read(l.arena, path) catch |e| {
            l.diag.add("cannot read {s}: {s}", .{ path, @errorName(e) });
            return error.LoadFailed;
        };
        return xml.parse(l.arena, bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                l.diag.add("XML syntax error in {s}", .{path});
                return error.LoadFailed;
            },
        };
    }

    fn ensure(l: *Loader, name: []const u8) Error!u32 {
        if (l.index.get(name)) |i| {
            if (l.loading.items[i]) {
                l.diag.add("element {s} contains or derives from itself", .{name});
                return error.LoadFailed;
            }
            return i;
        }
        const idx: u32 = @intCast(l.elements.items.len);
        try l.elements.append(l.arena, .{ .name = name, .kind = .container });
        try l.loading.append(l.arena, true);
        try l.index.put(l.arena, name, idx);
        defer l.loading.items[idx] = false;

        for (standard_names) |s| {
            if (std.mem.eql(u8, s.name, name)) {
                const path = try std.fmt.allocPrint(l.arena, "Standards/{s}.gutx", .{name});
                const root = try l.readXml(path);
                const el = try l.parseElement(root, name, s.kind, path);
                l.elements.items[idx] = el;
                return idx;
            }
        }
        if (l.comps.contains(name)) {
            const path = try std.fmt.allocPrint(l.arena, "Components/{s}.gucx", .{name});
            const root = try l.readXml(path);
            const el = try l.parseElement(root, name, .component, path);
            l.elements.items[idx] = el;
            return idx;
        }
        if (l.screens.contains(name)) {
            const path = try std.fmt.allocPrint(l.arena, "Screens/{s}.gusx", .{name});
            const root = try l.readXml(path);
            const el = try l.parseElement(root, name, .screen, path);
            l.elements.items[idx] = el;
            return idx;
        }
        l.diag.add("unsupported or unknown element type {s} (supported standards: Container, Text, Sprite, NineSlice)", .{name});
        return error.LoadFailed;
    }

    fn parseElement(l: *Loader, root: xml.Node, name: []const u8, kind: data.Kind, path: []const u8) Error!data.Element {
        var el: data.Element = .{ .name = name, .kind = kind };
        switch (kind) {
            .component => {
                const bt = root.childText("BaseType") orelse {
                    l.diag.add("{s}: component has no BaseType", .{path});
                    return error.LoadFailed;
                };
                const b = try l.ensure(bt);
                el.base = b;
                el.root_kind = l.elements.items[b].root_kind;
            },
            .screen => el.root_kind = .container,
            else => el.root_kind = kind,
        }

        var exposures: std.ArrayList(data.Exposure) = .empty;
        var cats: std.ArrayList(data.Category) = .empty;
        var loose: std.ArrayList(data.State) = .empty;
        var it = root.iter("State");
        while (it.next()) |s| {
            const sname = s.childText("Name") orelse "Default";
            if (std.mem.eql(u8, sname, "Default")) {
                el.default = try l.parseState(s.*, sname, &exposures, name);
            } else try loose.append(l.arena, try l.parseState(s.*, sname, null, name));
        }
        if (loose.items.len != 0) try cats.append(l.arena, .{ .name = "", .states = loose.items });
        var cit = root.iter("Category");
        while (cit.next()) |c| {
            var states: std.ArrayList(data.State) = .empty;
            var sit = c.iter("State");
            while (sit.next()) |s| {
                try states.append(l.arena, try l.parseState(s.*, s.childText("Name") orelse "", null, name));
            }
            try cats.append(l.arena, .{ .name = c.childText("Name") orelse "", .states = states.items });
        }
        el.categories = cats.items;
        el.exposures = exposures.items;
        var behaviors: std.ArrayList([]const u8) = .empty;
        if (root.child("Behaviors")) |bs| {
            var bit = bs.iter("ElementBehaviorReference");
            while (bit.next()) |br| if (br.childText("BehaviorName")) |bn| try behaviors.append(l.arena, bn);
        }
        el.behaviors = behaviors.items;

        var insts: std.ArrayList(data.Instance) = .empty;
        var iit = root.iter("Instance");
        while (iit.next()) |i| {
            const iname = i.attr("Name") orelse {
                l.diag.add("{s}: instance without Name", .{name});
                return error.LoadFailed;
            };
            const bt = i.attr("BaseType") orelse {
                l.diag.add("{s}: instance {s} has no BaseType", .{ name, iname });
                return error.LoadFailed;
            };
            const b = l.ensure(bt) catch |e| {
                if (e == error.LoadFailed) l.diag.add("  (needed by instance {s} of element {s})", .{ iname, name });
                return e;
            };
            try insts.append(l.arena, .{ .name = iname, .base = b });
        }
        el.instances = insts.items;
        return el;
    }

    fn parseState(l: *Loader, s: xml.Node, sname: []const u8, exposures: ?*std.ArrayList(data.Exposure), element: []const u8) Error!data.State {
        var vars: std.ArrayList(data.Var) = .empty;
        var it = s.iter("Variable");
        while (it.next()) |v| {
            if (v.attr("SetsValue")) |sv| if (std.mem.eql(u8, sv, "false")) continue;
            const full = v.attr("Name") orelse continue;
            var inst: []const u8 = "";
            var vname = full;
            if (std.mem.indexOfScalar(u8, full, '.')) |dot| {
                inst = full[0..dot];
                vname = full[dot + 1 ..];
            }
            if (v.attr("ExposedAsName")) |exp| {
                if (exposures) |ex| {
                    if (inst.len == 0) {
                        l.diag.add("{s}: exposing own variable {s} as {s} is unsupported", .{ element, full, exp });
                    } else try ex.append(l.arena, .{ .name = exp, .inst = inst, .var_name = vname });
                }
            }
            const value = try l.parseValue(v.child("Value"), element, full);
            if (value == .none) continue;
            try vars.append(l.arena, .{
                .inst = inst,
                .name = vname,
                .prop = if (std.mem.indexOfScalar(u8, vname, '.') == null) data.Prop.parse(vname) else null,
                .value = value,
            });
        }
        return .{ .name = sname, .vars = vars.items };
    }

    fn parseValue(l: *Loader, vnode: ?*const xml.Node, element: []const u8, full: []const u8) Error!data.Value {
        const n = vnode orelse return .none;
        const ty = n.attr("xsi:type") orelse "xsd:string";
        const t = n.text;
        if (std.mem.eql(u8, ty, "xsd:string")) return .{ .str = t };
        if (std.mem.eql(u8, ty, "xsd:int") or std.mem.eql(u8, ty, "xsd:long") or std.mem.eql(u8, ty, "xsd:short")) {
            return .{ .int = std.fmt.parseInt(i32, t, 10) catch return l.badValue(element, full, t) };
        }
        if (std.mem.eql(u8, ty, "xsd:float") or std.mem.eql(u8, ty, "xsd:double") or std.mem.eql(u8, ty, "xsd:decimal")) {
            const f = std.fmt.parseFloat(f32, t) catch return l.badValue(element, full, t);
            if (!std.math.isFinite(f)) return l.badValue(element, full, t);
            return .{ .float = f };
        }
        if (std.mem.eql(u8, ty, "xsd:boolean")) {
            if (std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "1")) return .{ .boolean = true };
            if (std.mem.eql(u8, t, "false") or std.mem.eql(u8, t, "0")) return .{ .boolean = false };
            return l.badValue(element, full, t);
        }
        l.diag.add("{s}: variable {s} has unsupported value type {s}", .{ element, full, ty });
        return error.LoadFailed;
    }

    fn badValue(l: *Loader, element: []const u8, full: []const u8, text: []const u8) Error {
        l.diag.add("{s}: variable {s} has malformed value '{s}'", .{ element, full, text });
        return error.LoadFailed;
    }
};

fn matchesRoot(name: []const u8, roots: []const []const u8) bool {
    if (roots.len == 0) return true;
    for (roots) |r| {
        if (r.len != 0 and r[r.len - 1] == '/') {
            if (std.mem.startsWith(u8, name, r)) return true;
        } else if (std.mem.eql(u8, name, r)) return true;
    }
    return false;
}

/// Loads the project `gumx_path` (relative to the source) and every element reachable from the screens and
/// components selected by `roots` (exact names, or prefixes ending in `/`; empty selects everything).
/// Problems are appended to `diag`; on `error.LoadFailed` the diagnostics explain why.
pub fn load(arena: Allocator, src: Source, diag: *Diag, gumx_path: []const u8, roots: []const []const u8) Error!data.Data {
    var l: Loader = .{ .arena = arena, .src = src, .diag = diag };
    const proj = try l.readXml(gumx_path);

    var d: data.Data = .{};
    if (proj.childText("DefaultCanvasWidth")) |t| d.canvas_w = finiteOr(t, d.canvas_w);
    if (proj.childText("DefaultCanvasHeight")) |t| d.canvas_h = finiteOr(t, d.canvas_h);

    var comp_order: std.ArrayList([]const u8) = .empty;
    var screen_order: std.ArrayList([]const u8) = .empty;
    var it = proj.iter("ComponentReference");
    while (it.next()) |c| if (c.attr("Name")) |n| {
        try l.comps.put(arena, n, {});
        try comp_order.append(arena, n);
    };
    var sit = proj.iter("ScreenReference");
    while (sit.next()) |c| if (c.attr("Name")) |n| {
        try l.screens.put(arena, n, {});
        try screen_order.append(arena, n);
    };

    // Standards first so their indices are stable and small.
    for (standard_names) |s| _ = try l.ensure(s.name);
    for ([_][]const []const u8{ comp_order.items, screen_order.items }) |names| {
        for (names) |n| {
            if (!matchesRoot(n, roots)) continue;
            _ = l.ensure(n) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.LoadFailed => {},
            };
        }
    }
    if (diag.failed()) return error.LoadFailed;
    d.elements = l.elements.items;
    return d;
}

test "load mini project" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ms: MemSource = .{ .gpa = std.testing.allocator };
    defer ms.deinit();
    try ms.put("P.gumx",
        \\<ProjectSave><DefaultCanvasWidth>100</DefaultCanvasWidth><DefaultCanvasHeight>200</DefaultCanvasHeight>
        \\<ComponentReference Name="Kit/Box"/><ScreenReference Name="Home"/></ProjectSave>
    );
    try ms.put("Standards/Container.gutx",
        \\<StandardElementSave xmlns:xsi="x"><Name>Container</Name><State><Name>Default</Name>
        \\<Variable Type="float" Name="Width" SetsValue="true"><Value xsi:type="xsd:float">150</Value></Variable>
        \\<Variable Type="string" Name="Parent" SetsValue="true" /></State></StandardElementSave>
    );
    for ([_][]const u8{ "Text", "Sprite", "NineSlice" }) |n| {
        const p = try std.fmt.allocPrint(a, "Standards/{s}.gutx", .{n});
        const body = try std.fmt.allocPrint(a, "<StandardElementSave><Name>{s}</Name><State><Name>Default</Name></State></StandardElementSave>", .{n});
        try ms.put(p, body);
    }
    try ms.put("Components/Kit/Box.gucx",
        \\<ComponentSave xmlns:xsi="x"><Name>Kit/Box</Name><BaseType>Container</BaseType>
        \\<State><Name>Default</Name>
        \\<Variable Type="string" Name="L.Text" ExposedAsName="Label" SetsValue="true"><Value xsi:type="xsd:string">a &amp; b</Value></Variable>
        \\<Variable Type="SelCategory" Name="SelCategoryState" SetsValue="true" />
        \\</State>
        \\<Category><Name>SelCategory</Name><State><Name>On</Name>
        \\<Variable Type="float" Name="Width" SetsValue="true"><Value xsi:type="xsd:int">7</Value></Variable></State></Category>
        \\<Instance Name="L" BaseType="Text" /></ComponentSave>
    );
    try ms.put("Screens/Home.gusx",
        \\<ScreenSave xmlns:xsi="x"><Name>Home</Name><State><Name>Default</Name></State>
        \\<Instance Name="B1" BaseType="Kit/Box" /></ScreenSave>
    );
    var diag: Diag = .{ .arena = a };
    const d = try load(a, ms.source(), &diag, "P.gumx", &.{});
    try std.testing.expectEqual(@as(f32, 100), d.canvas_w);
    try std.testing.expectEqual(@as(usize, 6), d.elements.len);
    const box = d.elements[d.findElement("Kit/Box").?];
    try std.testing.expectEqual(data.Kind.component, box.kind);
    try std.testing.expectEqualStrings("L", box.exposures[0].inst);
    try std.testing.expectEqualStrings("Label", box.exposures[0].name);
    try std.testing.expectEqualStrings("a & b", box.default.vars[0].value.str);
    try std.testing.expectEqual(@as(usize, 1), box.default.vars.len); // valueless state var dropped
    try std.testing.expectEqual(@as(i32, 7), box.categories[0].states[0].vars[0].value.int);
    const screen = d.elements[d.findElement("Home").?];
    try std.testing.expectEqual(data.Kind.container, screen.root_kind);
    try std.testing.expectEqual(d.findElement("Kit/Box").?, screen.instances[0].base);
}

test "load reports missing element types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ms: MemSource = .{ .gpa = std.testing.allocator };
    defer ms.deinit();
    try ms.put("P.gumx", "<ProjectSave><ScreenReference Name=\"Home\"/></ProjectSave>");
    for ([_][]const u8{ "Container", "Text", "Sprite", "NineSlice" }) |n| {
        const p = try std.fmt.allocPrint(a, "Standards/{s}.gutx", .{n});
        const body = try std.fmt.allocPrint(a, "<StandardElementSave><Name>{s}</Name><State><Name>Default</Name></State></StandardElementSave>", .{n});
        try ms.put(p, body);
    }
    try ms.put("Screens/Home.gusx", "<ScreenSave><Name>Home</Name><Instance Name=\"R\" BaseType=\"Rectangle\"/></ScreenSave>");
    var diag: Diag = .{ .arena = a };
    try std.testing.expectError(error.LoadFailed, load(a, ms.source(), &diag, "P.gumx", &.{}));
    try std.testing.expect(diag.failed());
}

fn finiteOr(text: []const u8, fallback: f32) f32 {
    const f = std.fmt.parseFloat(f32, text) catch return fallback;
    return if (std.math.isFinite(f)) f else fallback;
}
