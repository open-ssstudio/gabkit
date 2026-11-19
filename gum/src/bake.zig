//! The baker: loads a Gum project (project.zig), checks every variable against the supported subset, and fills the
//! texture and font tables of the baked data (see data.zig for the binary format).
//!
//! Policy: nothing is silently ignored. A variable the runtime does not implement, or one set to a value that
//! would need an unimplemented feature (rotation, wrapped stacks, dropshadow, ...), is reported with its element,
//! instance and name, and the bake fails once every problem has been listed.
//!
//! Three kinds of variable are dropped from the baked data instead (the runtime never sees them):
//! * a variable whose target instance no longer exists (a state naming a deleted instance): Gum's
//!   `SetPropertyCore` finds no child and skips it, so the baker skips it too and records a warning
//!   (`Diag.warnings`);
//! * a standard-element variable newer than the runtime that has no visual effect while it holds Gum's default
//!   (`ColorOperation` 3 = Modulate, `ShaderParameters` and `SourceShaderFile` empty); any other value is rejected;
//! * `Wrap` on a text or container element, which Gum ignores (it is a sprite texture-address setting).
//!
//! Tables
//! * Textures: every `SourceFile` value reachable in the baked elements plus every font page. Sizes come from the
//!   PNG IHDR. A runtime `SourceFile` must name a texture of this table.
//! * Fonts: Gum names BMFont caches after the font settings (`tree.fontKey`). The baker cannot know which
//!   combination a runtime variable will pick, so it takes the cross product of every font name, size, outline,
//!   bold, italic and smoothing value found in the data and bakes those whose `.fnt` exists in the project.
//!   `CustomFontFile` values are baked as named. A text scale `k` (`Options.text_scales`, `gum-bake --text-scale k`,
//!   repeatable) adds the raster sizes Gum's oversampling asks for, `FontSize * max(1, FontScale * k)` for every
//!   size and every `FontScale` found (and 1), so `Tree.setTextScale(k)` finds its pages. Each raster size R adds the
//!   page of exactly R (Gum's own choice) and the whole-number page `ceil(R - 1e-4)`, the size gumcli can generate:
//!   at runtime a text without an exact page draws from the smallest baked page at or above R (`Tree.rasterFor`).
//!   Only pages that exist are baked: with none at or above R the text draws from its regular page, as Gum does.
//! * Extra textures: `Options.textures` (`gum-bake --texture PATH`, repeatable) adds PNGs no baked variable names, so a
//!   host that sets `SourceFile` at runtime (a profile picture, a map) can name them. Paths are relative to the
//!   project directory, spelled as `SourceFile` values are; a missing file or a non-PNG fails the bake.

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

/// Records successful reads by their project-relative spelling.
pub const Dependencies = struct {
    upstream: project.Source,
    arena: Allocator,
    hashes: std.StringHashMapUnmanaged(u64) = .empty,
    failed: bool = false,

    pub fn source(d: *Dependencies) project.Source {
        return .{ .ctx = d, .readFn = readImpl };
    }

    fn readImpl(ctx: *anyopaque, gpa: Allocator, path: []const u8) anyerror![]u8 {
        const d: *Dependencies = @ptrCast(@alignCast(ctx));
        const bytes = try d.upstream.read(gpa, path);
        errdefer gpa.free(bytes);
        errdefer d.failed = true;
        const hash = @import("gk_hash").XxHash3.hash(0, bytes);
        if (d.hashes.getPtr(path)) |prev| {
            if (prev.* != hash) {
                return error.InputChanged;
            }
        } else {
            const key = try d.arena.dupe(u8, path);
            try d.hashes.put(d.arena, key, hash);
        }
        return bytes;
    }

    pub fn write(d: *const Dependencies, writer: *Io.Writer, opts: Options) !void {
        if (d.failed) return error.DependencyRecordingFailed;
        try writer.writeAll("# gum-bake");
        for (opts.roots) |root| {
            try writer.writeAll(" --root ");
            try std.json.Stringify.value(root, .{}, writer);
        }
        for (opts.text_scales) |k| try writer.print(" --text-scale {d}", .{k});
        for (opts.textures) |path| {
            try writer.writeAll(" --texture ");
            try std.json.Stringify.value(path, .{}, writer);
        }
        try writer.writeByte('\n');
        const paths = try d.arena.alloc([]const u8, d.hashes.count());
        var keys = d.hashes.keyIterator();
        for (paths) |*path| path.* = keys.next().?.*;
        std.mem.sort([]const u8, paths, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (paths) |path| try writer.print("{x:0>16}  {s}\n", .{ d.hashes.get(path).?, path });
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
    /// `FontScale` values (the raster size of a scaled text depends on it).
    scales: std.ArrayList(f32) = .empty,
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
    text_scales: []const f32 = &.{},
    textures: []const []const u8 = &.{},
    out_of_memory: bool = false,
    for_ui_import: bool = false,

    fn fail(b: *Baker, loc: Loc, comptime fmt: []const u8, args: anytype) void {
        const target = if (loc.inst.len != 0) loc.inst else "(element)";
        b.diag.add("{s} / {s}: variable '{s}': " ++ fmt, .{ loc.element, target, loc.name } ++ args);
    }

    /// An instance of the element or of its base chain (a derived component owns its base's instances too).
    fn findInstance(b: *const Baker, ei: u32, name: []const u8) ?data.Instance {
        const el = &b.d.elements[ei];
        for (el.instances) |i| if (std.mem.eql(u8, i.name, name)) return i;
        if (el.base) |base| return b.findInstance(base, name);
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

    fn skip(b: *Baker, loc: Loc, comptime fmt: []const u8, args: anytype) void {
        const target = if (loc.inst.len != 0) loc.inst else "(element)";
        b.diag.warn("{s} / {s}: variable '{s}' skipped: " ++ fmt, .{ loc.element, target, loc.name } ++ args);
    }

    /// Standard variables newer than the runtime whose Gum default has no visual effect. Returns true when `name`
    /// is one of them (so the caller drops it); a non-default value is a failure.
    fn checkIgnoredDefault(b: *Baker, name: []const u8, value: data.Value, loc: Loc) bool {
        if (std.mem.eql(u8, name, "ColorOperation")) {
            // ColorOperation.Modulate
            if (value.asInt() == null) b.fail(loc, "wrong value type", .{}) else if (value.asInt().? != 3)
                b.fail(loc, "color operations other than Modulate are not implemented", .{});
            return true;
        }
        if (std.mem.eql(u8, name, "ShaderParameters") or std.mem.eql(u8, name, "SourceShaderFile")) {
            if (value.asStr()) |s| {
                if (s.len != 0) b.fail(loc, "shaders are not implemented (only an empty value is accepted)", .{});
            } else b.fail(loc, "wrong value type", .{});
            return true;
        }
        return false;
    }

    const Verdict = enum { keep, skip };

    /// Checks `name = value` applied to an element `ei` (or a node instantiated from it), following exposures and
    /// dotted instance paths the way `Tree.set` does. `.skip` means the variable has no target and is dropped.
    fn checkVar(b: *Baker, ei: u32, name: []const u8, value: data.Value, loc: Loc, depth: u32) Verdict {
        if (value == .none) return .keep;
        if (depth > 16) {
            b.fail(loc, "exposure chain too deep", .{});
            return .keep;
        }
        if (b.findExposure(ei, name)) |e| {
            const inst = b.findInstance(e.decl, e.x.inst) orelse {
                b.skip(loc, "exposure '{s}' targets missing instance '{s}'", .{ name, e.x.inst });
                return .skip;
            };
            return b.checkVar(inst.base, e.x.var_name, value, loc, depth + 1);
        }
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            const inst = b.findInstance(ei, name[0..dot]) orelse {
                b.skip(loc, "unknown instance '{s}'", .{name[0..dot]});
                return .skip;
            };
            return b.checkVar(inst.base, name[dot + 1 ..], value, loc, depth + 1);
        }
        if (b.checkIgnoredDefault(name, value, loc)) return .skip;
        // `Wrap` is the texture-address wrap of sprites; Gum's text and container renderables ignore it (Text.Wrap and
        // RenderableBase.Wrap are constant false), so any value is harmless there.
        if (std.mem.eql(u8, name, "Wrap")) switch (b.d.elements[ei].root_kind) {
            .text, .container => return .skip,
            else => {},
        };
        if (data.Prop.parse(name)) |p| {
            b.checkProp(p, value, loc);
            return .keep;
        }
        if (std.mem.endsWith(u8, name, "State")) {
            const s = value.asStr() orelse {
                b.fail(loc, "state name must be a string", .{});
                return .keep;
            };
            switch (b.findCategory(ei, name[0 .. name.len - 5], s)) {
                .ok => {},
                .none => b.fail(loc, "no category '{s}' on the target element", .{name[0 .. name.len - 5]}),
                .no_state => b.fail(loc, "category '{s}' has no state '{s}'", .{ name[0 .. name.len - 5], s }),
            }
            return .keep;
        }
        b.fail(loc, "unsupported variable", .{});
        return .keep;
    }

    const Ty = enum { num, int, boolean, str, any };

    fn typeOf(p: data.Prop) Ty {
        return switch (p) {
            .X, .Y, .Width, .Height, .MinWidth, .MaxWidth, .MinHeight, .MaxHeight, .StackSpacing, .TextureWidthScale, .TextureHeightScale, .BorderScale, .CustomFrameTextureCoordinateWidth, .FontSize, .FontScale, .LineHeightMultiplier, .Rotation => .num,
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
            .Rotation => if (!b.for_ui_import and v.asFloat().? != 0) b.fail(loc, "rotation is not implemented", .{}),
            .Blend => if (!isNeutralBlend(v)) b.fail(loc, "blend modes are not implemented", .{}),
            .TextOverflowHorizontalMode, .TextOverflowVerticalMode => if (!isZeroOrNormal(v))
                b.fail(loc, "text overflow modes are not implemented", .{}),
            .MaxLettersToShow => if (v.asInt() != null and iv >= 0) b.fail(loc, "MaxLettersToShow is not implemented", .{}),
            // collected for the tables
            .SourceFile => b.noteTexture(v.asStr().?, loc),
            .Font => b.fonts.names.put(b.arena, v.asStr().?, {}) catch b.oom(),
            .CustomFontFile => if (v.asStr().?.len != 0) b.fonts.custom.put(b.arena, v.asStr().?, {}) catch b.oom(),
            .FontSize => b.addUnique(f32, &b.fonts.sizes, v.asFloat().?),
            .FontScale => b.addUnique(f32, &b.fonts.scales, v.asFloat().?),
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

    /// Checks every state and returns the elements with unreachable and ignorable variables removed.
    fn checkStates(b: *Baker) ![]data.Element {
        const out = try b.arena.alloc(data.Element, b.d.elements.len);
        for (b.d.elements, out, 0..) |el, *o, i| {
            const ei: u32 = @intCast(i);
            o.* = el;
            o.default.vars = try b.checkState(ei, &el, &el.default);
            const cats = try b.arena.alloc(data.Category, el.categories.len);
            for (el.categories, cats) |c, *oc| {
                const states = try b.arena.alloc(data.State, c.states.len);
                for (c.states, states) |*s, *os| {
                    os.* = s.*;
                    os.vars = try b.checkState(ei, &el, s);
                }
                oc.* = .{ .name = c.name, .states = states };
            }
            o.categories = cats;
        }
        return out;
    }

    fn checkState(b: *Baker, ei: u32, el: *const data.Element, s: *const data.State) ![]const data.Var {
        var kept: std.ArrayList(data.Var) = .empty;
        for (s.vars) |v| {
            const loc: Loc = .{ .element = el.name, .inst = v.inst, .name = v.name };
            var target = ei;
            if (v.inst.len != 0) {
                const inst = b.findInstance(ei, v.inst) orelse {
                    b.skip(loc, "unknown instance '{s}'", .{v.inst});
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
                try kept.append(b.arena, v);
                continue;
            }
            if (b.checkVar(target, v.name, v.value, loc, 0) == .keep) try kept.append(b.arena, v);
        }
        return kept.items;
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
        // Regular sizes, then the raster sizes of each text scale (the same arithmetic as `Tree.rasterFor`).
        var sizes: std.ArrayList(f32) = .empty;
        try sizes.appendSlice(b.arena, u.sizes.items);
        if (b.text_scales.len != 0) {
            var scales: std.ArrayList(f32) = .empty;
            try scales.append(b.arena, 1);
            for (u.scales.items) |fsc| if (std.mem.indexOfScalar(f32, scales.items, fsc) == null) try scales.append(b.arena, fsc);
            for (u.sizes.items) |size| for (scales.items) |fsc| for (b.text_scales) |k| {
                const raster = size * @max(@as(f32, 1), fsc * k);
                if (!(raster > 0) or !std.math.isFinite(raster)) continue;
                // the exact page (Gum's choice), and the whole-number page gumcli can generate for it
                const whole = @ceil(raster - 1e-4);
                for ([_]f32{ raster, whole }) |sz| {
                    if (sz > 0 and std.mem.indexOfScalar(f32, sizes.items, sz) == null) try sizes.append(b.arena, sz);
                }
            };
        }
        for (u.names.keys()) |fname| {
            for (sizes.items) |size| for (u.outlines.items) |outline| {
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
        for (b.textures) |p| {
            const e = try b.tex_refs.getOrPut(b.arena, p);
            if (!e.found_existing) e.value_ptr.* = "--texture";
        }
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
    return bakeWith(arena, src, diag, gumx_path, .{ .roots = roots });
}

pub const Options = struct {
    /// Screens and components to bake (see `project.load`); empty bakes everything.
    roots: []const []const u8 = &.{},
    /// Text scales `k` whose raster sizes join the font table (see the header).
    text_scales: []const f32 = &.{},
    /// Extra PNGs for the texture table (see the header), relative to the project directory.
    textures: []const []const u8 = &.{},
};

pub fn bakeWith(arena: Allocator, src: project.Source, diag: *project.Diag, gumx_path: []const u8, opts: Options) Error!data.Data {
    return bakeProject(arena, src, diag, gumx_path, opts, false);
}

/// Collects migration inputs with rotation enabled. The result is consumed by the GabKit UI importer.
pub fn bakeForUiImport(arena: Allocator, src: project.Source, diag: *project.Diag, gumx_path: []const u8) Error!data.Data {
    return bakeProject(arena, src, diag, gumx_path, .{}, true);
}

fn bakeProject(arena: Allocator, src: project.Source, diag: *project.Diag, gumx_path: []const u8, opts: Options, for_ui_import: bool) Error!data.Data {
    var d = try project.load(arena, src, diag, gumx_path, opts.roots);
    var b: Baker = .{
        .arena = arena,
        .src = src,
        .diag = diag,
        .d = &d,
        .text_scales = opts.text_scales,
        .textures = opts.textures,
        .for_ui_import = for_ui_import,
    };
    d.elements = try b.checkStates();
    if (b.out_of_memory) return error.OutOfMemory;
    b.buildTables(&d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (diag.failed()) return error.LoadFailed;
    return d;
}

/// `bake` followed by serialization. The caller owns the returned bytes.
pub fn bakeToBytes(gpa: Allocator, arena: Allocator, src: project.Source, diag: *project.Diag, gumx_path: []const u8, roots: []const []const u8) Error![]u8 {
    return bakeToBytesWith(gpa, arena, src, diag, gumx_path, .{ .roots = roots });
}

pub fn bakeToBytesWith(gpa: Allocator, arena: Allocator, src: project.Source, diag: *project.Diag, gumx_path: []const u8, opts: Options) Error![]u8 {
    const d = try bakeWith(arena, src, diag, gumx_path, opts);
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
