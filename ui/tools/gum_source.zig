//! Gum's runtime bake is strict about unsupported visual features. Import can retain the rest of those projects.
const std = @import("std");
const gum = @import("gk_gum");
const Report = @import("report.zig").Report;
const Allocator = std.mem.Allocator;
const eql = @import("gk_ui").schema.eql;

pub fn load(a: Allocator, source: gum.project.Source, path: []const u8, report: *Report) !gum.data.Data {
    var diag: gum.project.Diag = .{ .arena = a };
    const strict = gum.bake.bakeForUiImport(a, source, &diag, path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.LoadFailed => null,
    };
    for (diag.msgs.items) |msg| try report.add(.gum_bake, "{s}", .{msg});
    for (diag.warnings.items) |msg| try report.add(.gum_bake, "{s}", .{msg});

    // Even on success, keep the source variables Gum's renderer discarded so the report can account for them.
    var adapter: Adapter = .{ .a = a, .original = source, .report = report };
    diag = .{ .arena = a };
    var data = gum.project.load(a, adapter.source(), &diag, path, &.{}) catch |err| {
        for (diag.msgs.items) |msg| try report.add(.gum_bake, "{s}", .{msg});
        return err;
    };
    if (strict) |baked| {
        data.textures = baked.textures;
        data.fonts = baked.fonts;
    } else {
        var textures: std.StringArrayHashMapUnmanaged(gum.data.Texture) = .empty;
        for (data.elements, 0..) |element, i| {
            try collectTextures(a, source, &data, @intCast(i), element.default.vars, &textures);
            for (element.categories) |cat| for (cat.states) |state| {
                try collectTextures(a, source, &data, @intCast(i), state.vars, &textures);
            };
        }
        data.textures = textures.values();
    }
    return data;
}

fn collectTextures(a: Allocator, source: gum.project.Source, data: *const gum.data.Data, ei: u32, vars: []const gum.data.Var, textures: *std.StringArrayHashMapUnmanaged(gum.data.Texture)) !void {
    for (vars) |v| {
        const target = if (v.inst.len == 0) ei else instance(data, ei, v.inst) orelse continue;
        const res = resolve(data, target, v.name, 0) orelse continue;
        if (res != .prop or res.prop != .SourceFile) continue;
        const path = v.value.asStr() orelse continue;
        if (path.len == 0 or textures.contains(path)) continue;
        const bytes = source.read(a, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Keep the path for UI bake to diagnose with all other asset errors.
            else => "",
        };
        const size = gum.bake.pngSize(bytes);
        try textures.put(a, path, .{ .path = path, .w = if (size) |s| s.w else 0, .h = if (size) |s| s.h else 0 });
        if (bytes.len != 0) a.free(bytes);
    }
}

pub const Destination = union(enum) {
    prop: gum.data.Prop,
    selector: struct { category: []const u8, element: u32 },
};

pub fn instance(data: *const gum.data.Data, element: u32, name: []const u8) ?u32 {
    const e = data.elements[element];
    if (e.base) |b| if (instance(data, b, name)) |i| return i;
    for (e.instances) |i| if (eql(i.name, name)) return i.base;
    return null;
}

pub fn exposure(data: *const gum.data.Data, element: u32, name: []const u8) ?gum.data.Exposure {
    var ei: ?u32 = element;
    while (ei) |i| : (ei = data.elements[i].base) {
        for (data.elements[i].exposures) |x| if (eql(x.name, name)) return x;
    }
    return null;
}

pub fn hasState(data: *const gum.data.Data, element: u32, category: []const u8, name: ?[]const u8) bool {
    var ei: ?u32 = element;
    while (ei) |i| : (ei = data.elements[i].base) {
        for (data.elements[i].categories) |c| {
            if (eql(category, c.name) and (name == null or c.state(name.?) != null)) return true;
        }
    }
    return false;
}

pub fn resolve(data: *const gum.data.Data, element: u32, name: []const u8, depth: usize) ?Destination {
    if (depth == 64) return null;
    if (exposure(data, element, name)) |x| {
        const child = instance(data, element, x.inst) orelse return null;
        return resolve(data, child, x.var_name, depth + 1);
    }
    if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
        const child = instance(data, element, name[0..dot]) orelse return null;
        return resolve(data, child, name[dot + 1 ..], depth + 1);
    }
    if (gum.data.Prop.parse(name)) |p| return .{ .prop = p };
    if (std.mem.endsWith(u8, name, "State")) {
        const category = name[0 .. name.len - "State".len];
        if (hasState(data, element, category, null)) return .{ .selector = .{ .category = category, .element = element } };
    }
    return null;
}

const Adapter = struct {
    a: Allocator,
    original: gum.project.Source,
    report: *Report,

    fn source(s: *Adapter) gum.project.Source {
        return .{ .ctx = s, .readFn = read };
    }

    fn read(ctx: *anyopaque, a: Allocator, path: []const u8) anyerror![]u8 {
        const s: *Adapter = @ptrCast(@alignCast(ctx));
        const bytes = try s.original.read(a, path);
        errdefer a.free(bytes);
        const root = try gum.xml.parse(s.a, bytes);
        var modified = false;
        const children = try s.a.dupe(gum.xml.Node, root.children);
        const element = root.childText("Name") orelse path;
        for (children) |*c| {
            if (eql(c.name, "Instance")) {
                const kind = c.attr("BaseType") orelse continue;
                if (!shape(kind)) continue;
                const attrs = try s.a.dupe(gum.xml.Attr, c.attrs);
                for (attrs) |*attr| if (eql(attr.name, "BaseType")) {
                    attr.value = "Container";
                };
                c.attrs = attrs;
                modified = true;
                try s.report.add(.standard, "{s}/{s}: BaseType = {s}; imported as a container", .{ element, c.attr("Name") orelse "?", kind });
            } else if (eql(c.name, "BaseType") and shape(c.text)) {
                try s.report.add(.standard, "{s}/Root: BaseType = {s}; imported as a container", .{ element, c.text });
                c.text = "Container";
                modified = true;
            }
        }
        try reportLists(a, s.report, element, root);
        if (!modified) return bytes;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var adapted = root;
        adapted.children = children;
        try xmlWrite(&out.writer, adapted);
        const rewritten = try out.toOwnedSlice();
        a.free(bytes);
        return rewritten;
    }
};

fn shape(name: []const u8) bool {
    for ([_][]const u8{ "Rectangle", "Circle", "Polygon" }) |known| if (eql(name, known)) return true;
    return false;
}

fn reportLists(a: Allocator, report: *Report, element: []const u8, node: gum.xml.Node) !void {
    if (eql(node.name, "VariableList")) {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try xmlWrite(&out.writer, node);
        const value = node.child("Value");
        if (value != null and value.?.children.len == 0 and value.?.text.len == 0) {
            try report.note(.property, "{s}: VariableList = {s}", .{ element, out.written() });
        } else {
            try report.add(.property, "{s}: VariableList = {s}", .{ element, out.written() });
        }
        return;
    }
    for (node.children) |child| try reportLists(a, report, element, child);
}

fn xmlWrite(out: *std.Io.Writer, node: gum.xml.Node) std.Io.Writer.Error!void {
    try out.print("<{s}", .{node.name});
    for (node.attrs) |attr| {
        try out.print(" {s}=\"", .{attr.name});
        try escape(out, attr.value);
        try out.writeByte('"');
    }
    try out.writeByte('>');
    try escape(out, node.text);
    for (node.children) |c| try xmlWrite(out, c);
    try out.print("</{s}>", .{node.name});
}

fn escape(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.writeAll("&amp;"),
        '<' => try out.writeAll("&lt;"),
        '>' => try out.writeAll("&gt;"),
        '"' => try out.writeAll("&quot;"),
        else => try out.writeByte(c),
    };
}
