//! The baker: loads a Gum project (project.zig), checks every variable against the supported subset, and fills the
//! texture and font tables of the baked data (see data.zig for the binary format).
//!
//! Policy: nothing is silently ignored. A variable the runtime does not implement, or one set to a value that
//! would need an unimplemented feature (rotation, wrapped stacks, dropshadow, ...), is reported with its element,
//! instance and name, and the bake fails once every problem has been listed.
//!
//! Tables
//! * Textures: every `SourceFile` value reachable in the baked elements plus every font page. Sizes come from the
//!   PNG IHDR. A runtime `SourceFile` must name a texture of this table.
//! * Fonts: Gum names BMFont caches after the font settings (`tree.fontKey`). The baker cannot know which
//!   combination a runtime variable will pick, so it takes the cross product of every font name, size, outline,
//!   bold, italic and smoothing value found in the data and bakes those whose `.fnt` exists in the project.
//!   `CustomFontFile` values are baked as named.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const data = @import("data.zig");
const project = @import("project.zig");
const font_mod = @import("font.zig");
const tree = @import("tree.zig");

pub const Error = project.Error;

/// Directory-backed project source (paths are relative to `dir`).
pub const DirSource = struct {
    dir: Io.Dir,
    io: Io,

    pub fn source(s: *DirSource) project.Source {
        return .{ .ctx = s, .readFn = readImpl };
    }

    fn readImpl(ctx: *anyopaque, gpa: Allocator, path: []const u8) anyerror![]u8 {
        const s: *DirSource = @ptrCast(@alignCast(ctx));
        return s.dir.readFileAlloc(s.io, path, gpa, .limited(256 << 20));
    }
};

/// Width and height from a PNG header, or null when `bytes` is not a PNG.
pub fn pngSize(bytes: []const u8) ?struct { w: u32, h: u32 } {
    const sig = "\x89PNG\r\n\x1a\n";
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], sig) or !std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    return .{
        .w = std.mem.readInt(u32, bytes[16..20], .big),
        .h = std.mem.readInt(u32, bytes[20..24], .big),
    };
}

const Loc = struct {
    element: []const u8,
    inst: []const u8,
    name: []const u8,
};

const FontUse = struct {
    names: std.StringArrayHashMapUnmanaged(void) = .empty,
    custom: std.StringArrayHashMapUnmanaged(void) = .empty,
    sizes: std.ArrayList(f32) = .empty,
    outlines: std.ArrayList(i32) = .empty,
    bold: bool = false,
    italic: bool = false,
    unsmoothed: bool = false,
};

const Baker = struct {
    arena: Allocator,
    src: project.Source,
    diag: *project.Diag,
    d: *const data.Data,
    /// texture path -> first place that references it
    tex_refs: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    fonts: FontUse = .{},
    out_of_memory: bool = false,

    fn fail(b: *Baker, loc: Loc, comptime fmt: []const u8, args: anytype) void {
        const target = if (loc.inst.len != 0) loc.inst else "(element)";
        b.diag.add("{s} / {s}: variable '{s}': " ++ fmt, .{ loc.element, target, loc.name } ++ args);
    }

    fn findInstance(b: *const Baker, ei: u32, name: []const u8) ?data.Instance {
        for (b.d.elements[ei].instances) |i| if (std.mem.eql(u8, i.name, name)) return i;
        return null;
    }

    const Exp = struct { decl: u32, x: data.Exposure };

    fn findExposure(b: *const Baker, ei: u32, name: []const u8) ?Exp {
        const el = &b.d.elements[ei];
        for (el.exposures) |x| if (std.mem.eql(u8, x.name, name)) return .{ .decl = ei, .x = x };
        if (el.base) |base| return b.findExposure(base, name);
        return null;
    }

    const CatRes = enum { none, no_state, ok };

    fn findCategory(b: *const Baker, ei: u32, name: []const u8, state: []const u8) CatRes {
        const el = &b.d.elements[ei];
        var res: CatRes = .none;
        if (el.base) |base| res = b.findCategory(base, name, state);
        for (el.categories) |c| {
            if (!std.mem.eql(u8, c.name, name)) continue;
            if (c.state(state) != null) return .ok;
            if (res == .none) res = .no_state;
        }
        return res;
    }

    /// Checks `name = value` applied to an element `ei` (or a node instantiated from it), following exposures and
    /// dotted instance paths the way `Tree.set` does.
    fn checkVar(b: *Baker, ei: u32, name: []const u8, value: data.Value, loc: Loc, depth: u32) void {
        if (value == .none) return;
        if (depth > 16) return b.fail(loc, "exposure chain too deep", .{});
        if (b.findExposure(ei, name)) |e| {
            const inst = b.findInstance(e.decl, e.x.inst) orelse
                return b.fail(loc, "exposure '{s}' targets missing instance '{s}'", .{ name, e.x.inst });
            return b.checkVar(inst.base, e.x.var_name, value, loc, depth + 1);
        }
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            const inst = b.findInstance(ei, name[0..dot]) orelse
                return b.fail(loc, "unknown instance '{s}'", .{name[0..dot]});
            return b.checkVar(inst.base, name[dot + 1 ..], value, loc, depth + 1);
        }
        if (data.Prop.parse(name)) |p| return b.checkProp(p, value, loc);
        if (std.mem.endsWith(u8, name, "State")) {
            const s = value.asStr() orelse return b.fail(loc, "state name must be a string", .{});
            switch (b.findCategory(ei, name[0 .. name.len - 5], s)) {
                .ok => {},
                .none => b.fail(loc, "no category '{s}' on the target element", .{name[0 .. name.len - 5]}),
                .no_state => b.fail(loc, "category '{s}' has no state '{s}'", .{ name[0 .. name.len - 5], s }),
            }
            return;
        }
        b.fail(loc, "unsupported variable", .{});
    }

    const Ty = enum { num, int, boolean, str, any };

    fn typeOf(p: data.Prop) Ty {
        return switch (p) {
            .X, .Y, .Width, .Height, .MinWidth, .MaxWidth, .MinHeight, .MaxHeight, .StackSpacing, .TextureWidthScale, .TextureHeightScale, .BorderScale, .CustomFrameTextureCoordinateWidth, .FontSize, .FontScale, .LineHeightMultiplier => .num,
            .XUnits, .YUnits, .WidthUnits, .HeightUnits, .XOrigin, .YOrigin, .ChildrenLayout, .Red, .Green, .Blue, .Alpha, .TextureAddress, .TextureLeft, .TextureTop, .TextureWidth, .TextureHeight, .OutlineThickness, .HorizontalAlignment, .VerticalAlignment, .MaxNumberOfLines => .int,
            .IgnoredByParentSize, .ClipsChildren, .Visible, .IsBold, .IsItalic, .UseCustomFont, .UseFontSmoothing => .boolean,
            .SourceFile, .Text, .Font, .CustomFontFile, .Parent => .str,
            else => .any,
        };
    }

    fn checkProp(b: *Baker, p: data.Prop, v: data.Value, loc: Loc) void {
        const ok_type = switch (typeOf(p)) {
            .num => v.asFloat() != null,
            .int => v.asInt() != null,
            .boolean => v.asBool() != null,
            .str => v.asStr() != null,
            .any => true,
        };
        if (!ok_type) return b.fail(loc, "wrong value type", .{});
        const iv = v.asInt() orelse 0;
        switch (p) {
            .WidthUnits, .HeightUnits => if (!((iv >= 0 and iv <= 7) or iv == 10))
                b.fail(loc, "unsupported dimension unit {d}", .{iv}),
            .XUnits, .YUnits => if (iv < 0 or iv > 9) b.fail(loc, "unsupported position unit {d}", .{iv}),
            .XOrigin => if (iv < 0 or iv > 2) b.fail(loc, "unsupported origin {d}", .{iv}),
            .YOrigin => if (iv < 0 or iv > 3) b.fail(loc, "unsupported origin {d}", .{iv}),
            .ChildrenLayout => if (iv < 0 or iv > 2) b.fail(loc, "unsupported ChildrenLayout {d} (wrapping and auto grids are not implemented)", .{iv}),
            .TextureAddress => if (iv < 0 or iv > 2) b.fail(loc, "unsupported TextureAddress {d}", .{iv}),
            .HorizontalAlignment => if (iv < 0 or iv > 2) b.fail(loc, "unsupported alignment {d}", .{iv}),
            .VerticalAlignment => if (iv < 0 or iv > 3) b.fail(loc, "unsupported alignment {d}", .{iv}),
            // neutral-only features
            .WrapsChildren, .Wrap, .IsTilingMiddleSections, .FlipHorizontal, .FlipVertical, .IsRenderTarget, .HasDropshadow => if (v.asBool() orelse false)
                b.fail(loc, "feature not implemented (only false is accepted)", .{}),
            .Rotation => if ((v.asFloat() orelse 0) != 0) b.fail(loc, "rotation is not implemented", .{}),
            .Blend => if (!isNeutralBlend(v)) b.fail(loc, "blend modes are not implemented", .{}),
            .TextOverflowHorizontalMode, .TextOverflowVerticalMode => if (!isZeroOrNormal(v))
                b.fail(loc, "text overflow modes are not implemented", .{}),
            .MaxLettersToShow => if (v.asInt() != null and iv >= 0) b.fail(loc, "MaxLettersToShow is not implemented", .{}),
            // collected for the tables
            .SourceFile => b.noteTexture(v.asStr().?, loc),
            .Font => b.fonts.names.put(b.arena, v.asStr().?, {}) catch b.oom(),
            .CustomFontFile => if (v.asStr().?.len != 0) b.fonts.custom.put(b.arena, v.asStr().?, {}) catch b.oom(),
            .FontSize => b.addUnique(f32, &b.fonts.sizes, v.asFloat().?),
            .OutlineThickness => b.addUnique(i32, &b.fonts.outlines, iv),
            .IsBold => if (v.asBool().?) {
                b.fonts.bold = true;
            },
            .IsItalic => if (v.asBool().?) {
                b.fonts.italic = true;
            },
            .UseFontSmoothing => if (!v.asBool().?) {
                b.fonts.unsmoothed = true;
            },
            else => {},
        }
    }

    fn isNeutralBlend(v: data.Value) bool {
        if (v.asStr()) |s| return std.mem.eql(u8, s, "Normal");
        return (v.asInt() orelse 0) == 0;
    }

    fn isZeroOrNormal(v: data.Value) bool {
        if (v.asStr()) |s| return std.mem.eql(u8, s, "Normal") or std.mem.eql(u8, s, "TruncateLine");
        return (v.asInt() orelse 0) == 0;
    }

    fn oom(b: *Baker) void {
        b.out_of_memory = true;
    }

    fn addUnique(b: *Baker, comptime T: type, list: *std.ArrayList(T), v: T) void {
        for (list.items) |x| if (x == v) return;
        list.append(b.arena, v) catch b.oom();
    }

    fn noteTexture(b: *Baker, path: []const u8, loc: Loc) void {
        if (path.len == 0) return;
        const gop = b.tex_refs.getOrPut(b.arena, path) catch return b.oom();
        if (!gop.found_existing) {
            gop.value_ptr.* = std.fmt.allocPrint(b.arena, "{s} / {s}", .{ loc.element, if (loc.inst.len != 0) loc.inst else "(element)" }) catch "";
        }
    }

    fn checkStates(b: *Baker) void {
        for (b.d.elements, 0..) |*el, i| {
            const ei: u32 = @intCast(i);
            b.checkState(ei, el, &el.default);
            for (el.categories) |c| for (c.states) |*s| b.checkState(ei, el, s);
        }
    }

    fn checkState(b: *Baker, ei: u32, el: *const data.Element, s: *const data.State) void {
        for (s.vars) |v| {
            const loc: Loc = .{ .element = el.name, .inst = v.inst, .name = v.name };
            var target = ei;
            if (v.inst.len != 0) {
                const inst = b.findInstance(ei, v.inst) orelse {
                    b.fail(loc, "unknown instance '{s}'", .{v.inst});
                    continue;
                };
                target = inst.base;
            }
            if (std.mem.eql(u8, v.name, "Parent")) {
                const ps = v.value.asStr() orelse {
                    b.fail(loc, "wrong value type", .{});
                    continue;
                };
                if (ps.len != 0 and b.findInstance(ei, ps) == null) b.fail(loc, "unknown parent instance '{s}'", .{ps});
                continue;
            }
            b.checkVar(target, v.name, v.value, loc, 0);
        }
    }

    // ── tables ───────────────────────────────────────────────────────────────────────────────

    const PendingFont = struct { font: data.Font, pages: []const []const u8 };

    fn dirOf(path: []const u8) []const u8 {
        const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
        return path[0..i];
    }

    fn tryLoadFont(b: *Baker, name: []const u8, out: *std.ArrayList(PendingFont)) !void {
        for (out.items) |f| if (std.mem.eql(u8, f.font.name, name)) return;
        const bytes = b.src.read(b.arena, name) catch return;
        const parsed = font_mod.parse(b.arena, name, bytes) catch {
            b.diag.add("font '{s}': not a valid BMFont text file", .{name});
            return;
        };
        const dir = dirOf(name);
        const pages = try b.arena.alloc([]const u8, parsed.page_files.len);
        for (parsed.page_files, 0..) |pf, i| {
            pages[i] = if (dir.len == 0) pf else try std.fmt.allocPrint(b.arena, "{s}/{s}", .{ dir, pf });
        }
        try out.append(b.arena, .{ .font = parsed.font, .pages = pages });
    }

    fn enumerateFonts(b: *Baker) !std.ArrayList(PendingFont) {
        var out: std.ArrayList(PendingFont) = .empty;
        const u = &b.fonts;
        var has0 = false;
        for (u.outlines.items) |o| has0 = has0 or o == 0;
        if (!has0) try u.outlines.append(b.arena, 0);
        const flags = [_]bool{ false, true };
        var buf: [512]u8 = undefined;
        for (u.names.keys()) |fname| {
            for (u.sizes.items) |size| for (u.outlines.items) |outline| {
                for (flags) |bold| for (flags) |italic| for (flags) |nosmooth| {
                    if (bold and !u.bold) continue;
                    if (italic and !u.italic) continue;
                    if (nosmooth and !u.unsmoothed) continue;
                    const props: tree.Props = .{
                        .font = fname,
                        .font_size = size,
                        .outline = outline,
                        .bold = bold,
                        .italic = italic,
                        .smooth = !nosmooth,
                    };
                    const key = tree.fontKey(&props, &buf) catch continue;
                    try b.tryLoadFont(try b.arena.dupe(u8, key), &out);
                };
            };
        }
        for (u.custom.keys()) |c| try b.tryLoadFont(c, &out);
        return out;
    }

    fn buildTables(b: *Baker, out: *data.Data) !void {
        const fonts = try b.enumerateFonts();
        for (fonts.items) |f| for (f.pages) |p| try b.tex_refs.put(b.arena, p, try std.fmt.allocPrint(b.arena, "font {s}", .{f.font.name}));

        const paths = try b.arena.dupe([]const u8, b.tex_refs.keys());
        std.mem.sort([]const u8, paths, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        var textures: std.ArrayList(data.Texture) = .empty;
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        for (paths) |p| {
            const bytes = b.src.read(b.arena, p) catch {
                b.diag.add("texture '{s}' (used by {s}): file not found", .{ p, b.tex_refs.get(p).? });
                continue;
            };
            const sz = pngSize(bytes) orelse {
                b.diag.add("texture '{s}' (used by {s}): not a PNG", .{ p, b.tex_refs.get(p).? });
                continue;
            };
            try index.put(b.arena, p, @intCast(textures.items.len));
            try textures.append(b.arena, .{ .path = p, .w = sz.w, .h = sz.h });
        }
        std.mem.sort(PendingFont, fonts.items, {}, struct {
            fn lt(_: void, x: PendingFont, y: PendingFont) bool {
                return std.mem.lessThan(u8, x.font.name, y.font.name);
            }
        }.lt);
        var baked: std.ArrayList(data.Font) = .empty;
        for (fonts.items) |f| {
            var ok = true;
            const pages = try b.arena.alloc(u32, f.pages.len);
            for (f.pages, 0..) |p, i| {
                if (index.get(p)) |ti| pages[i] = ti else ok = false;
            }
            if (!ok) continue;
            var nf = f.font;
            nf.pages = pages;
            try baked.append(b.arena, nf);
        }
        out.textures = textures.items;
        out.fonts = baked.items;
    }
};

/// Loads, validates and bakes the project. `roots` selects screens and components (see `project.load`). Problems
/// go to `diag`; `error.LoadFailed` means the bake produced nothing usable. Everything is allocated in `arena`.
pub fn bake(arena: Allocator, src: project.Source, diag: *project.Diag, gumx_path: []const u8, roots: []const []const u8) Error!data.Data {
    var d = try project.load(arena, src, diag, gumx_path, roots);
    var b: Baker = .{ .arena = arena, .src = src, .diag = diag, .d = &d };
    b.checkStates();
    if (b.out_of_memory) return error.OutOfMemory;
    b.buildTables(&d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (diag.failed()) return error.LoadFailed;
    return d;
}

/// `bake` followed by serialization. The caller owns the returned bytes.
pub fn bakeToBytes(gpa: Allocator, arena: Allocator, src: project.Source, diag: *project.Diag, gumx_path: []const u8, roots: []const []const u8) Error![]u8 {
    const d = try bake(arena, src, diag, gumx_path, roots);
    return data.write(gpa, &d);
}

// ── tests ────────────────────────────────────────────────────────────────────────────────────

test "png header size" {
    const hdr = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x01\x00\x00\x00\x00\x40rest";
    const s = pngSize(hdr).?;
    try std.testing.expectEqual(@as(u32, 256), s.w);
    try std.testing.expectEqual(@as(u32, 64), s.h);
    try std.testing.expect(pngSize("nope") == null);
}
