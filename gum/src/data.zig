//! Baked Gum data: the in-memory model shared by the project loader, the baker and the runtime, plus its binary
//! form (`write` / `read`).
//!
//! # Binary format, version 1 (little endian, no alignment)
//!
//! ```
//! file    := "GUMB" u32(version=1) f32(canvas_w) f32(canvas_h)
//!            u32(n_textures) texture*          -- path table: image files the draw list may reference
//!            u32(n_fonts)    font*             -- path table: BMFont files, parsed
//!            u32(n_elements) element*          -- standards (Container, Text, Sprite, NineSlice) come first
//! texture := str(path) u32(width) u32(height)  -- path is project-relative; size read from the PNG IHDR
//! font    := str(name) i32(line_height) i32(base) i32(outline)
//!            u32(n_pages) u32(texture_index)*  -- a page is an entry of the texture table
//!            u32(n_chars) char*                -- sorted by id
//! char    := u32(id) u16(x) u16(y) u16(w) u16(h) i16(xoffset) i16(yoffset) i16(xadvance) u8(page)
//! element := str(name) u8(kind) i32(base index or -1) u8(root_kind)
//!            state(default)
//!            u32(n_categories) (str(name) u32(n_states) state*)*
//!            u32(n_instances)  (str(name) u32(element index))*
//!            u32(n_exposures)  (str(exposed name) str(instance) str(variable on that instance))*
//!            u32(n_behaviors)  str(behavior name)*
//! state   := str(name) u32(n_vars) var*
//! var     := str(instance or "") str(name) u8(prop id, 255 = custom) u8(tag) payload
//!            tag 0 none, 1 i32, 2 f32, 3 u8 bool, 4 str
//! str     := u32(len) bytes
//! ```
//!
//! `kind`: 0 container, 1 text, 2 sprite, 3 nine_slice, 4 component, 5 screen. `root_kind` is the renderable kind
//! at the end of the base chain (0..3; screens are 0). `prop id` is the `Prop` enum ordinal. A variable with an
//! empty instance applies to the element itself, otherwise to the named instance. Strings are UTF-8.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// xxHash3-64 (seed 0) of the exact bytes of a bake.
pub fn contentHash(bytes: []const u8) u64 {
    return @import("gk_hash").XxHash3.hash(0, bytes);
}

pub const magic = "GUMB";
pub const version: u32 = 1;

pub const Value = union(enum) {
    none,
    int: i32,
    float: f32,
    boolean: bool,
    str: []const u8,

    pub fn asFloat(v: Value) ?f32 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => null,
        };
    }

    pub fn asInt(v: Value) ?i32 {
        return switch (v) {
            .int => |i| i,
            .float => |f| sat(i32, @round(f), 1e9),
            else => null,
        };
    }

    pub fn asBool(v: Value) ?bool {
        return switch (v) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn asStr(v: Value) ?[]const u8 {
        return switch (v) {
            .str => |s| s,
            else => null,
        };
    }
};

/// Every variable name the runtime understands on a standard element. Field names are the Gum variable names.
pub const Prop = enum(u8) {
    // placement and size
    X,
    Y,
    Width,
    Height,
    XUnits,
    YUnits,
    WidthUnits,
    HeightUnits,
    XOrigin,
    YOrigin,
    MinWidth,
    MaxWidth,
    MinHeight,
    MaxHeight,
    IgnoredByParentSize,
    StackSpacing,
    ChildrenLayout,
    ClipsChildren,
    Visible,
    Parent,
    // colour
    Red,
    Green,
    Blue,
    Alpha,
    // sprite / nine slice
    SourceFile,
    TextureAddress,
    TextureLeft,
    TextureTop,
    TextureWidth,
    TextureHeight,
    TextureWidthScale,
    TextureHeightScale,
    BorderScale,
    CustomFrameTextureCoordinateWidth,
    // text
    Text,
    Font,
    FontSize,
    FontScale,
    IsBold,
    IsItalic,
    UseCustomFont,
    CustomFontFile,
    OutlineThickness,
    LineHeightMultiplier,
    HorizontalAlignment,
    VerticalAlignment,
    MaxNumberOfLines,
    UseFontSmoothing,
    // accepted, must hold their neutral value (checked by the baker)
    WrapsChildren,
    Wrap,
    IsTilingMiddleSections,
    Rotation,
    Blend,
    FlipHorizontal,
    FlipVertical,
    IsRenderTarget,
    HasDropshadow,
    MaxLettersToShow,
    TextOverflowHorizontalMode,
    TextOverflowVerticalMode,
    // accepted and ignored (no rendering effect)
    HasEvents,
    ExposeChildrenEvents,
    SourceShaderFile,
    Animate,
    CurrentChainName,
    RenderTargetTextureSource,
    AutoGridHorizontalCells,
    AutoGridVerticalCells,
    ContainedType,
    LocalizeText,
    State,
    DropshadowAlpha,
    DropshadowBlue,
    DropshadowBlur,
    DropshadowGreen,
    DropshadowOffsetX,
    DropshadowOffsetY,
    DropshadowRed,
    // Gum Forms: false applies the `Disabled` state of the element's behavior category (tree.zig)
    IsEnabled,

    pub fn parse(name: []const u8) ?Prop {
        return std.meta.stringToEnum(Prop, name);
    }
};

pub const custom_prop: u8 = 255;

pub const Var = struct {
    /// Instance this variable targets, or "" for the element itself.
    inst: []const u8,
    /// Variable name without the instance prefix.
    name: []const u8,
    /// `name` as a built-in property, or null for a custom variable. Only a hint: when the target has an exposed
    /// variable called `name`, the exposure wins.
    prop: ?Prop,
    value: Value,
};

pub const State = struct {
    name: []const u8 = "Default",
    vars: []const Var = &.{},
};

pub const Category = struct {
    name: []const u8,
    states: []const State,

    pub fn state(c: Category, name: []const u8) ?*const State {
        for (c.states) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }
};

pub const Instance = struct { name: []const u8, base: u32 };

pub const Exposure = struct {
    name: []const u8,
    inst: []const u8,
    var_name: []const u8,
};

pub const Kind = enum(u8) { container, text, sprite, nine_slice, component, screen };

pub const Element = struct {
    name: []const u8,
    kind: Kind,
    base: ?u32 = null,
    /// Renderable kind at the end of the base chain: container, text, sprite or nine_slice.
    root_kind: Kind = .container,
    default: State = .{},
    categories: []const Category = &.{},
    instances: []const Instance = &.{},
    exposures: []const Exposure = &.{},
    /// Behavior names (`ButtonBehavior`), data only. `XBehavior` drives the state category `XCategory`.
    behaviors: []const []const u8 = &.{},
};

pub const Texture = struct { path: []const u8, w: u32, h: u32 };

pub const Char = struct {
    id: u32,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    xoffset: i16,
    yoffset: i16,
    xadvance: i16,
    page: u8,
};

pub const Font = struct {
    name: []const u8,
    line_height: i32,
    base: i32,
    outline: i32,
    pages: []const u32,
    chars: []const Char,

    pub fn char(f: Font, id: u32) ?*const Char {
        var lo: usize = 0;
        var hi: usize = f.chars.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (f.chars[mid].id < id) {
                lo = mid + 1;
            } else hi = mid;
        }
        if (lo < f.chars.len and f.chars[lo].id == id) return &f.chars[lo];
        return null;
    }
};

pub const Data = struct {
    canvas_w: f32 = 1080,
    canvas_h: f32 = 2160,
    textures: []const Texture = &.{},
    fonts: []const Font = &.{},
    elements: []const Element = &.{},

    pub fn findElement(d: *const Data, name: []const u8) ?u32 {
        for (d.elements, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) return @intCast(i);
        return null;
    }

    pub fn findTexture(d: *const Data, path: []const u8) ?u32 {
        for (d.textures, 0..) |t, i| if (std.mem.eql(u8, t.path, path)) return @intCast(i);
        return null;
    }

    pub fn findFont(d: *const Data, name: []const u8) ?u32 {
        for (d.fonts, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        return null;
    }
};

// ── serialization ────────────────────────────────────────────────────────────────────────────

/// Float to integer without a safety panic: NaN gives 0, everything else clamps to `[-lim, lim]` (and `T`'s range).
pub fn sat(comptime T: type, f: f32, lim: f32) T {
    if (std.math.isNan(f)) return 0;
    return std.math.lossyCast(T, std.math.clamp(f, -lim, lim));
}

/// `BadBake`: truncated or not a bake. `CorruptData`: well-formed bytes whose references or sizes are invalid.
pub const ReadError = error{ BadBake, CorruptData, OutOfMemory };

const Writer = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn raw(w: *Writer, bytes: []const u8) !void {
        try w.buf.appendSlice(w.gpa, bytes);
    }
    fn int(w: *Writer, comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try w.raw(&b);
    }
    fn f32_(w: *Writer, v: f32) !void {
        try w.int(u32, @bitCast(v));
    }
    fn str(w: *Writer, s: []const u8) !void {
        try w.int(u32, @intCast(s.len));
        try w.raw(s);
    }
    fn state(w: *Writer, s: State) !void {
        try w.str(s.name);
        try w.int(u32, @intCast(s.vars.len));
        for (s.vars) |v| {
            try w.str(v.inst);
            try w.str(v.name);
            try w.int(u8, if (v.prop) |p| @backingInt(p) else custom_prop);
            switch (v.value) {
                .none => try w.int(u8, 0),
                .int => |i| {
                    try w.int(u8, 1);
                    try w.int(i32, i);
                },
                .float => |f| {
                    try w.int(u8, 2);
                    try w.f32_(f);
                },
                .boolean => |b| {
                    try w.int(u8, 3);
                    try w.int(u8, @intFromBool(b));
                },
                .str => |s2| {
                    try w.int(u8, 4);
                    try w.str(s2);
                },
            }
        }
    }
};

/// Serializes `d`. The caller owns the returned bytes.
pub fn write(gpa: Allocator, d: *const Data) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    errdefer w.buf.deinit(gpa);
    try w.raw(magic);
    try w.int(u32, version);
    try w.f32_(d.canvas_w);
    try w.f32_(d.canvas_h);
    try w.int(u32, @intCast(d.textures.len));
    for (d.textures) |t| {
        try w.str(t.path);
        try w.int(u32, t.w);
        try w.int(u32, t.h);
    }
    try w.int(u32, @intCast(d.fonts.len));
    for (d.fonts) |f| {
        try w.str(f.name);
        try w.int(i32, f.line_height);
        try w.int(i32, f.base);
        try w.int(i32, f.outline);
        try w.int(u32, @intCast(f.pages.len));
        for (f.pages) |p| try w.int(u32, p);
        try w.int(u32, @intCast(f.chars.len));
        for (f.chars) |c| {
            try w.int(u32, c.id);
            try w.int(u16, c.x);
            try w.int(u16, c.y);
            try w.int(u16, c.w);
            try w.int(u16, c.h);
            try w.int(i16, c.xoffset);
            try w.int(i16, c.yoffset);
            try w.int(i16, c.xadvance);
            try w.int(u8, c.page);
        }
    }
    try w.int(u32, @intCast(d.elements.len));
    for (d.elements) |e| {
        try w.str(e.name);
        try w.int(u8, @backingInt(e.kind));
        try w.int(i32, if (e.base) |b| @intCast(b) else -1);
        try w.int(u8, @backingInt(e.root_kind));
        try w.state(e.default);
        try w.int(u32, @intCast(e.categories.len));
        for (e.categories) |c| {
            try w.str(c.name);
            try w.int(u32, @intCast(c.states.len));
            for (c.states) |s| try w.state(s);
        }
        try w.int(u32, @intCast(e.instances.len));
        for (e.instances) |i| {
            try w.str(i.name);
            try w.int(u32, i.base);
        }
        try w.int(u32, @intCast(e.exposures.len));
        for (e.exposures) |x| {
            try w.str(x.name);
            try w.str(x.inst);
            try w.str(x.var_name);
        }
        try w.int(u32, @intCast(e.behaviors.len));
        for (e.behaviors) |bn| try w.str(bn);
    }
    return w.buf.toOwnedSlice(gpa);
}

const Reader = struct {
    arena: Allocator,
    bytes: []const u8,
    pos: usize = 0,

    fn take(r: *Reader, n: usize) ReadError![]const u8 {
        if (n > r.bytes.len - r.pos) return error.BadBake;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }
    fn int(r: *Reader, comptime T: type) ReadError!T {
        const b = try r.take(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
    }
    fn f32_(r: *Reader) ReadError!f32 {
        return @bitCast(try r.int(u32));
    }
    fn count(r: *Reader, min_item_bytes: usize) ReadError!usize {
        const n = try r.int(u32);
        // each item needs at least min_item_bytes: rejects absurd counts before allocating
        if (n > (r.bytes.len - r.pos) / min_item_bytes) return error.BadBake;
        return n;
    }
    fn str(r: *Reader) ReadError![]const u8 {
        const n = try r.int(u32);
        return r.arena.dupe(u8, try r.take(n));
    }
    fn state(r: *Reader) ReadError!State {
        const name = try r.str();
        const n = try r.count(10);
        const vars = try r.arena.alloc(Var, n);
        for (vars) |*v| {
            const inst = try r.str();
            const vname = try r.str();
            const pid = try r.int(u8);
            var prop: ?Prop = null;
            if (pid != custom_prop) {
                prop = std.enums.fromInt(Prop, pid) orelse return error.BadBake;
            }
            const tag = try r.int(u8);
            const value: Value = switch (tag) {
                0 => .none,
                1 => .{ .int = try r.int(i32) },
                2 => .{ .float = try r.f32_() },
                3 => .{ .boolean = (try r.int(u8)) != 0 },
                4 => .{ .str = try r.str() },
                else => return error.BadBake,
            };
            v.* = .{ .inst = inst, .name = vname, .prop = prop, .value = value };
        }
        return .{ .name = name, .vars = vars };
    }
};

/// Parses a baked file. Everything is allocated in `arena`; `bytes` need not outlive the result.
fn instKnown(elements: []const Element, ei: u32, name: []const u8) bool {
    var cur: ?u32 = ei;
    while (cur) |e| : (cur = elements[e].base) {
        for (elements[e].instances) |i| if (std.mem.eql(u8, i.name, name)) return true;
    }
    return false;
}

fn checkVars(d: *const Data, ei: u32, vars: []const Var) ReadError!void {
    for (vars) |v| {
        if (v.inst.len != 0 and !instKnown(d.elements, ei, v.inst)) return error.CorruptData;
        const prop = v.prop orelse continue;
        switch (prop) {
            .Parent => if (v.value.asStr()) |p| {
                if (p.len != 0 and !instKnown(d.elements, ei, p)) return error.CorruptData;
            },
            .SourceFile => if (v.value.asStr()) |p| {
                if (p.len != 0 and d.findTexture(p) == null) return error.CorruptData;
            },
            else => {},
        }
    }
}

/// Checks every index and name reference of a freshly read bake against its table, and rejects cycles through
/// element bases and instances, so the tree, layout and emit never index out of range or recurse forever.
fn validate(arena: Allocator, d: *const Data) ReadError!void {
    const max_metric = 65535;
    for (d.fonts) |f| {
        if (f.pages.len == 0) return error.CorruptData;
        for (f.pages) |pg| if (pg >= d.textures.len) return error.CorruptData;
        for (f.chars) |c| if (c.page >= f.pages.len) return error.CorruptData;
        for ([_]i32{ f.line_height, f.base, f.outline }) |m| if (m < 0 or m > max_metric) return error.CorruptData;
    }
    const n = d.elements.len;
    for (d.elements) |e| {
        if (e.base) |b| if (b >= n) return error.CorruptData;
        for (e.instances) |i| if (i.base >= n) return error.CorruptData;
    }
    // DFS over base + instance edges with an explicit stack: 0 = unvisited, 1 = on the stack, 2 = done
    const mark = try arena.alloc(u8, n);
    defer arena.free(mark);
    @memset(mark, 0);
    const Frame = struct { e: u32, edge: usize };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(arena);
    for (0..n) |root| {
        if (mark[root] != 0) continue;
        try stack.append(arena, .{ .e = @intCast(root), .edge = 0 });
        mark[root] = 1;
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const el = &d.elements[top.e];
            const has_base: usize = if (el.base != null) 1 else 0;
            if (top.edge >= has_base + el.instances.len) {
                mark[top.e] = 2;
                _ = stack.pop();
                continue;
            }
            const to: u32 = if (top.edge < has_base) el.base.? else el.instances[top.edge - has_base].base;
            top.edge += 1;
            switch (mark[to]) {
                1 => return error.CorruptData,
                0 => {
                    mark[to] = 1;
                    try stack.append(arena, .{ .e = to, .edge = 0 });
                },
                else => {},
            }
        }
    }
    for (d.elements, 0..) |e, i| {
        const ei: u32 = @intCast(i);
        try checkVars(d, ei, e.default.vars);
        for (e.categories) |c| for (c.states) |s| try checkVars(d, ei, s.vars);
        for (e.exposures) |x| if (!instKnown(d.elements, ei, x.inst)) return error.CorruptData;
    }
}

pub fn read(arena: Allocator, bytes: []const u8) ReadError!Data {
    var r: Reader = .{ .arena = arena, .bytes = bytes };
    if (!std.mem.eql(u8, try r.take(4), magic)) return error.BadBake;
    if ((try r.int(u32)) != version) return error.BadBake;
    var d: Data = .{};
    d.canvas_w = try r.f32_();
    d.canvas_h = try r.f32_();

    const textures = try arena.alloc(Texture, try r.count(12));
    for (textures) |*t| t.* = .{ .path = try r.str(), .w = try r.int(u32), .h = try r.int(u32) };
    d.textures = textures;

    const fonts = try arena.alloc(Font, try r.count(24));
    for (fonts) |*f| {
        f.name = try r.str();
        f.line_height = try r.int(i32);
        f.base = try r.int(i32);
        f.outline = try r.int(i32);
        const pages = try arena.alloc(u32, try r.count(4));
        for (pages) |*p| p.* = try r.int(u32);
        f.pages = pages;
        const chars = try arena.alloc(Char, try r.count(19));
        for (chars) |*c| c.* = .{
            .id = try r.int(u32),
            .x = try r.int(u16),
            .y = try r.int(u16),
            .w = try r.int(u16),
            .h = try r.int(u16),
            .xoffset = try r.int(i16),
            .yoffset = try r.int(i16),
            .xadvance = try r.int(i16),
            .page = try r.int(u8),
        };
        f.chars = chars;
    }
    d.fonts = fonts;

    const elements = try arena.alloc(Element, try r.count(20));
    for (elements) |*e| {
        e.* = .{ .name = try r.str(), .kind = undefined };
        e.kind = std.enums.fromInt(Kind, try r.int(u8)) orelse return error.BadBake;
        const base = try r.int(i32);
        if (base >= 0) e.base = @intCast(base);
        e.root_kind = std.enums.fromInt(Kind, try r.int(u8)) orelse return error.BadBake;
        e.default = try r.state();
        const cats = try arena.alloc(Category, try r.count(8));
        for (cats) |*c| {
            c.name = try r.str();
            const states = try arena.alloc(State, try r.count(8));
            for (states) |*s| s.* = try r.state();
            c.states = states;
        }
        e.categories = cats;
        const insts = try arena.alloc(Instance, try r.count(8));
        for (insts) |*i| i.* = .{ .name = try r.str(), .base = try r.int(u32) };
        e.instances = insts;
        const exps = try arena.alloc(Exposure, try r.count(12));
        for (exps) |*x| x.* = .{ .name = try r.str(), .inst = try r.str(), .var_name = try r.str() };
        e.exposures = exps;
        const behaviors = try arena.alloc([]const u8, try r.count(4));
        for (behaviors) |*bn| bn.* = try r.str();
        e.behaviors = behaviors;
    }
    d.elements = elements;
    try validate(arena, &d);
    return d;
}

test "binary round trip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const vars = [_]Var{
        .{ .inst = "", .name = "Width", .prop = .Width, .value = .{ .float = 12.5 } },
        .{ .inst = "Lbl", .name = "Text", .prop = .Text, .value = .{ .str = "hi" } },
        .{ .inst = "", .name = "StyleCategoryState", .prop = null, .value = .none },
        .{ .inst = "", .name = "Visible", .prop = .Visible, .value = .{ .boolean = true } },
    };
    const states = [_]State{.{ .name = "On", .vars = vars[0..1] }};
    const cats = [_]Category{.{ .name = "SelCategory", .states = &states }};
    const chars = [_]Char{.{ .id = 65, .x = 1, .y = 2, .w = 3, .h = 4, .xoffset = -1, .yoffset = 5, .xadvance = 6, .page = 0 }};
    const d: Data = .{
        .textures = &.{.{ .path = "Kit/a.png", .w = 8, .h = 9 }},
        .fonts = &.{.{ .name = "F", .line_height = 19, .base = 15, .outline = 1, .pages = &.{0}, .chars = &chars }},
        .elements = &.{
            .{ .name = "Container", .kind = .container },
            .{ .name = "Comp", .kind = .component, .base = 0, .default = .{ .vars = &vars }, .categories = &cats, .instances = &.{.{ .name = "Lbl", .base = 0 }}, .exposures = &.{.{ .name = "Text", .inst = "Lbl", .var_name = "Text" }}, .behaviors = &.{"ButtonBehavior"} },
        },
    };
    const bytes = try write(std.testing.allocator, &d);
    defer std.testing.allocator.free(bytes);
    const back = try read(a, bytes);
    const bytes2 = try write(std.testing.allocator, &back);
    defer std.testing.allocator.free(bytes2);
    try std.testing.expectEqualSlices(u8, bytes, bytes2);
    try std.testing.expectEqual(@as(usize, 2), back.elements.len);
    try std.testing.expectEqualStrings("hi", back.elements[1].default.vars[1].value.str);
    try std.testing.expectEqualStrings("ButtonBehavior", back.elements[1].behaviors[0]);
    try std.testing.expectEqual(@as(u32, 65), back.fonts[0].char(65).?.id);
    try std.testing.expect(back.fonts[0].char(66) == null);
    try std.testing.expectError(error.BadBake, read(a, bytes[0 .. bytes.len - 3]));
    try std.testing.expectError(error.BadBake, read(a, "NOPE0000"));
}
