const std = @import("std");
const anim = @import("gk_anim");
const pack = @import("pack.zig");
const png = @import("png.zig");
const diagnostics = @import("diagnostics.zig");
const Scale = @import("scale.zig").Scale;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Format = enum { png, caelus, aseprite };
const Point = [2]f32;
const Size = struct { w: u16, h: u16 };
const Rect = struct { x: u16, y: u16, w: u16, h: u16 };
const JsonPoint = struct { x: f32, y: f32 };

pub const AuthorEvent = struct { frame: u16, name: []const u8 };
pub const FramePivot = struct { frame: []const u8, pivot: Point };
pub const AuthorClip = struct {
    name: []const u8,
    frames: ?[]const []const u8 = null,
    ms: ?u32 = null,
    durations_ms: ?[]const u32 = null,
    loop: ?anim.Loop = null,
    events: []const AuthorEvent = &.{},
};
pub fn Manifest(ScaleType: type) type {
    return struct {
        scale: ?ScaleType = null,
        default_pivot: ?Point = null,
        default_ms: ?u32 = null,
        pivots: []const FramePivot = &.{},
        clips: []const AuthorClip = &.{},
    };
}

pub const Clip = struct {
    name: []const u8,
    frames: []const u16,
    ms: ?u32 = null,
    durations_ms: ?[]const u32 = null,
    loop: anim.Loop = .loop,
    events: []const AuthorEvent = &.{},
};

pub const Result = struct {
    sources: []const pack.Source,
    clips: []const Clip,
    default_ms: ?u32,
    scale: Scale = .{},
};

pub const Options = struct {
    format: Format = .png,
    manifest: ?[]const u8 = null,
    descriptor: []const u8 = "sheet.json",
    image: ?[]const u8 = null,
    scale: ?Scale = null,
};

const JsonFrame = struct {
    frame: Rect,
    rotated: bool = false,
    trimmed: bool = false,
    spriteSourceSize: ?Rect = null,
    sourceSize: ?Size = null,
    pivot: ?JsonPoint = null,
    duration: ?u32 = null,
    page: u32 = 0,
};

const Tag = struct {
    name: []const u8,
    from: usize,
    to: usize,
    direction: enum { forward, reverse, pingpong, pingpong_reverse } = .forward,
};

const Slice = struct { keys: []const Key };
const Key = struct {
    frame: usize,
    bounds: struct { x: i32, y: i32 },
    pivot: ?struct { x: i32, y: i32 } = null,
};
const Meta = struct {
    size: ?Size = null,
    image: ?[]const u8 = null,
    frameTags: []const Tag = &.{},
    slices: []const Slice = &.{},
};

const Context = struct {
    a: Allocator,
    io: Io,
    dir: Io.Dir,

    fn read(ctx: Context, path: []const u8, limit: usize) ![]u8 {
        if (!validFile(path)) return error.InvalidInputFilename;
        return ctx.dir.readFileAlloc(ctx.io, path, ctx.a, .limited(limit));
    }

    fn image(ctx: Context, path: []const u8) !png.Image {
        return png.decode(ctx.a, try ctx.read(path, 256 << 20));
    }
};

fn validFile(path: []const u8) bool {
    return path.len != 0 and !std.mem.eql(u8, path, ".") and !std.mem.eql(u8, path, "..") and
        std.mem.findAny(u8, path, "/\\:\x00") == null;
}

pub fn load(a: Allocator, io: Io, dir: Io.Dir, opts: Options) !Result {
    const ctx: Context = .{ .a = a, .io = io, .dir = dir };
    const manifest_path = opts.manifest orelse "sprites.anim.zon";
    const manifest = readManifest(ctx, manifest_path) catch |err| blk: {
        if (err == error.FileNotFound and opts.format == .aseprite and opts.manifest == null)
            break :blk Manifest(Scale){};
        switch (err) {
            error.ParseZon => {},
            error.InvalidScale => diagnostics.err("manifest '{s}': {s}", .{ manifest_path, Scale.diagnostic }),
            else => diagnostics.err("manifest '{s}': {s}", .{ manifest_path, @errorName(err) }),
        }
        return err;
    };
    return loadWith(a, io, dir, opts, manifest);
}

/// Reads and validates a manifest file for tools that edit it in memory (the animation editor).
pub fn readManifestFile(a: Allocator, io: Io, dir: Io.Dir, path: []const u8) !Manifest(Scale) {
    return readManifest(.{ .a = a, .io = io, .dir = dir }, path);
}

/// `load` with an already parsed manifest, so an editor can bake unsaved edits.
pub fn loadWith(a: Allocator, io: Io, dir: Io.Dir, opts: Options, manifest: Manifest(Scale)) !Result {
    const ctx: Context = .{ .a = a, .io = io, .dir = dir };
    const default_pivot = manifest.default_pivot orelse Point{ 0.5, 1 };
    var sources: std.ArrayList(pack.Source) = .empty;
    var clips: std.ArrayList(Clip) = .empty;
    if (opts.format == .png) {
        try loadPngs(ctx, default_pivot, &sources);
    } else {
        try loadSheet(ctx, opts, default_pivot, &sources, &clips);
    }
    if (sources.items.len == 0) return error.NoFrames;
    if (sources.items.len > @as(usize, std.math.maxInt(u16)) + 1) return error.TooManyRegions;

    var names: std.StringHashMapUnmanaged(u16) = .empty;
    for (sources.items, 0..) |source, i| {
        if ((try names.fetchPut(a, source.name, @intCast(i))) != null) return error.DuplicateFrameName;
    }
    for (manifest.pivots) |override| {
        const index = names.get(override.frame) orelse return unknownFrame(override.frame);
        const source = &sources.items[index];
        source.pivot_x = override.pivot[0] * @as(f32, @floatFromInt(source.source_w));
        source.pivot_y = override.pivot[1] * @as(f32, @floatFromInt(source.source_h));
    }

    const tagged_count = clips.items.len;
    var overrides: std.StringHashMapUnmanaged(void) = .empty;
    for (manifest.clips) |authored| {
        if ((try overrides.fetchPut(a, authored.name, {})) != null) return error.DuplicateClipName;
        for (clips.items[0..tagged_count]) |*clip| {
            if (!std.mem.eql(u8, authored.name, clip.name)) continue;
            try applyClip(a, sources.items, names, authored, clip);
            break;
        } else {
            var clip: Clip = .{ .name = authored.name, .frames = &.{} };
            try applyClip(a, sources.items, names, authored, &clip);
            try clips.append(a, clip);
        }
    }
    if (clips.items.len == 0) return error.NoClips;
    return .{
        .sources = sources.items,
        .clips = clips.items,
        .default_ms = manifest.default_ms,
        .scale = opts.scale orelse manifest.scale orelse .{},
    };
}

fn readManifest(ctx: Context, path: []const u8) !Manifest(Scale) {
    const source = try ctx.read(path, 8 << 20);
    const normalized = try normalizeNames(ctx.a, source);
    var ast = try std.zig.Ast.parse(ctx.a, normalized, .{ .mode = .zon });
    defer ast.deinit(ctx.a);
    var zoir = try std.zig.ZonGen.generate(ctx.a, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(ctx.a);
    var diagnostic: std.zon.parse.Diagnostics = undefined;
    const options: std.zon.parse.FromZoirOptions = .{
        .arena = ctx.a,
        .ast = &ast,
        .zoir = &zoir,
        .diagnostics = &diagnostic,
    };
    // The ZON parser requires a concrete field type. Select it from the
    // top-level scale node, then let the parser validate the whole manifest.
    const use_string = blk: {
        if (zoir.hasCompileErrors()) break :blk false;
        const root = std.zig.Zoir.Node.Index.root.get(&zoir);
        if (root != .struct_literal) break :blk false;
        const fields = root.struct_literal;
        for (fields.names, 0..) |name, index| {
            if (std.mem.eql(u8, name.get(&zoir), "scale"))
                break :blk fields.vals.at(@intCast(index)).get(&zoir) == .string_literal;
        }
        break :blk false;
    };
    const result = if (use_string) parseManifest([]const u8, options) else parseManifest(f64, options);
    return result catch |err| {
        if (err == error.ParseZon) diagnostics.err("{f}", .{diagnostic.fmt(path)});
        return err;
    };
}

fn parseManifest(T: type, options: std.zon.parse.FromZoirOptions) !Manifest(Scale) {
    const manifest = try std.zon.parse.fromZoir(Manifest(T), options);
    return .{
        .scale = if (manifest.scale) |value|
            if (T == f64) try Scale.fromDecimal(value) else try Scale.parse(value)
        else
            null,
        .default_pivot = manifest.default_pivot,
        .default_ms = manifest.default_ms,
        .pivots = manifest.pivots,
        .clips = manifest.clips,
    };
}

/// Permit arbitrary names spelled as ZON enum literals alongside normal strings.
fn normalizeNames(a: Allocator, source: []const u8) ![:0]const u8 {
    const terminated = try a.dupeSentinel(u8, source, 0);
    var tokens: std.zig.Tokenizer = .init(terminated);
    var previous: [4]std.zig.Token = @splat(.{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } });
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    while (true) {
        const token = tokens.next();
        if (token.tag == .eof) break;
        if (token.tag == .identifier and previous[0].tag == .period and previous[1].tag == .identifier and
            std.mem.eql(u8, source[previous[1].loc.start..previous[1].loc.end], "name") and
            previous[2].tag == .equal and previous[3].tag == .period)
        {
            try out.appendSlice(a, source[copied..previous[3].loc.start]);
            const name = source[token.loc.start..token.loc.end];
            if (std.mem.startsWith(u8, name, "@\"")) {
                try out.appendSlice(a, name[1..]);
            } else {
                try out.append(a, '"');
                try out.appendSlice(a, name);
                try out.append(a, '"');
            }
            copied = token.loc.end;
        }
        previous = .{ previous[1], previous[2], previous[3], token };
    }
    try out.appendSlice(a, source[copied..]);
    return out.toOwnedSliceSentinel(a, 0);
}

fn loadPngs(ctx: Context, pivot: Point, sources: *std.ArrayList(pack.Source)) !void {
    var files: std.ArrayList([]const u8) = .empty;
    var it = ctx.dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".png")) continue;
        try files.append(ctx.a, try ctx.a.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, files.items, {}, lexical);
    for (files.items) |name| {
        const image = ctx.image(name) catch |err| {
            diagnostics.err("PNG frame '{s}': {s}", .{ name, @errorName(err) });
            return err;
        };
        try sources.append(ctx.a, .{
            .name = name,
            .image = image,
            .source_w = image.width,
            .source_h = image.height,
            .pivot_x = pivot[0] * @as(f32, @floatFromInt(image.width)),
            .pivot_y = pivot[1] * @as(f32, @floatFromInt(image.height)),
        });
    }
}

fn lexical(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn loadSheet(ctx: Context, opts: Options, pivot: Point, sources: *std.ArrayList(pack.Source), clips: *std.ArrayList(Clip)) !void {
    const a = ctx.a;
    const json = try ctx.read(opts.descriptor, 32 << 20);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (root != .object) return error.ExpectedJsonObject;
    const entries = root.object.get("frames") orelse return error.MissingFrames;
    if (entries != .object) return error.ExpectedJsonHash;
    if (entries.object.count() > @as(usize, std.math.maxInt(u16)) + 1) return error.TooManyRegions;
    const meta: Meta = if (root.object.get("meta")) |value|
        try std.json.parseFromValueLeaky(Meta, a, value, .{ .ignore_unknown_fields = true })
    else
        .{};
    const image_name = opts.image orelse meta.image orelse try std.fmt.allocPrint(a, "{s}.png", .{fileStem(opts.descriptor)});
    const image = ctx.image(image_name) catch |err| {
        diagnostics.err("sheet PNG '{s}': {s}", .{ image_name, @errorName(err) });
        return err;
    };
    if (meta.size) |size| {
        if (size.w != image.width or size.h != image.height) return error.SheetSizeMismatch;
    }
    if (opts.format == .aseprite) {
        for (meta.slices) |slice| {
            for (slice.keys, 0..) |key, i| {
                if (key.frame >= entries.object.count() or (i > 0 and key.frame <= slice.keys[i - 1].frame))
                    return error.InvalidSliceKeys;
            }
        }
    }
    var occupied = try std.DynamicBitSetUnmanaged.initEmpty(a, image.pixels.len);
    defer occupied.deinit(a);
    var it = entries.object.iterator();
    var index: usize = 0;
    while (it.next()) |entry| : (index += 1) {
        const frame = std.json.parseFromValueLeaky(JsonFrame, a, entry.value_ptr.*, .{ .ignore_unknown_fields = true }) catch |err| {
            diagnostics.err("descriptor frame '{s}': {s}", .{ entry.key_ptr.*, @errorName(err) });
            return err;
        };
        const imported = importFrame(a, opts.format, pivot, frame, entry.key_ptr.*, image, meta, index, &occupied) catch |err| {
            const reason = switch (err) {
                error.RotatedFrame => "turn packer rotation off and export again",
                error.OverlappingSheetRects => "overlapping frame rectangles; export one sheet page per descriptor",
                else => @errorName(err),
            };
            diagnostics.err("descriptor frame '{s}': {s}", .{ entry.key_ptr.*, reason });
            return err;
        };
        try sources.append(a, imported);
    }
    if (opts.format != .aseprite) return;
    for (meta.frameTags) |tag| {
        if (tag.from > tag.to or tag.to >= sources.items.len or tag.to - tag.from >= std.math.maxInt(u16))
            return error.InvalidTagRange;
        const frames = try a.alloc(u16, tag.to - tag.from + 1);
        const reverse = tag.direction == .reverse or tag.direction == .pingpong_reverse;
        for (frames, 0..) |*frame, i| frame.* = @intCast(if (reverse) tag.to - i else tag.from + i);
        for (clips.items) |clip| {
            if (std.mem.eql(u8, clip.name, tag.name)) return error.DuplicateClipName;
        }
        try clips.append(a, .{
            .name = tag.name,
            .frames = frames,
            .loop = if (tag.direction == .pingpong or tag.direction == .pingpong_reverse) .ping_pong else .loop,
        });
    }
}

fn importFrame(a: Allocator, format: Format, pivot: Point, frame: JsonFrame, name: []const u8, image: png.Image, meta: Meta, index: usize, occupied: *std.DynamicBitSetUnmanaged) !pack.Source {
    if (frame.rotated) return error.RotatedFrame;
    if (frame.page != 0) return error.MultiImageDescriptor;
    const r = frame.frame;
    const w = r.w;
    const h = r.h;
    if (frame.trimmed and (frame.spriteSourceSize == null or frame.sourceSize == null))
        return error.MissingTrimGeometry;
    const tight = frame.spriteSourceSize orelse Rect{ .x = 0, .y = 0, .w = w, .h = h };
    const size = frame.sourceSize orelse Size{ .w = w, .h = h };
    if (w == 0 or h == 0 or tight.w != w or tight.h != h or
        @as(u32, r.x) + r.w > image.width or @as(u32, r.y) + r.h > image.height or
        @as(u32, tight.x) + w > size.w or @as(u32, tight.y) + h > size.h or
        (!frame.trimmed and (tight.x != 0 or tight.y != 0 or w != size.w or h != size.h)))
        return error.InvalidSheetRect;

    const pixels = try a.alloc(png.Pixel, @as(usize, w) * h);
    for (0..h) |y| {
        const start = (@as(usize, r.y) + y) * image.width + r.x;
        for (start..start + w) |pixel| {
            if (occupied.isSet(pixel)) return error.OverlappingSheetRects;
            occupied.set(pixel);
        }
        @memcpy(pixels[y * w ..][0..w], image.pixels[start..][0..w]);
    }
    var px = pivot[0] * @as(f32, @floatFromInt(size.w));
    var py = pivot[1] * @as(f32, @floatFromInt(size.h));
    if (format == .caelus) {
        if (frame.pivot) |p| {
            px = p.x * @as(f32, @floatFromInt(size.w));
            py = (1 - p.y) * @as(f32, @floatFromInt(size.h));
        }
    } else {
        var found = false;
        for (meta.slices) |slice| {
            var active: ?Key = null;
            for (slice.keys) |key| {
                if (key.frame > index) break;
                active = key;
            }
            if (active) |key| if (key.pivot) |p| {
                if (found) return error.AmbiguousSlicePivot;
                found = true;
                px = @floatFromInt(@as(i64, key.bounds.x) + p.x);
                py = @floatFromInt(@as(i64, key.bounds.y) + p.y);
            };
        }
    }
    return .{
        .name = name,
        .image = .{ .width = w, .height = h, .pixels = pixels },
        .source_w = size.w,
        .source_h = size.h,
        .trim_x = tight.x,
        .trim_y = tight.y,
        .pivot_x = px,
        .pivot_y = py,
        .duration_ms = frame.duration,
    };
}

fn applyClip(a: Allocator, sources: []const pack.Source, names: std.StringHashMapUnmanaged(u16), authored: AuthorClip, clip: *Clip) !void {
    if (authored.frames) |patterns| {
        var ids: std.ArrayList(u16) = .empty;
        for (patterns) |pattern| {
            if (std.mem.endsWith(u8, pattern, "*")) {
                const start = ids.items.len;
                const prefix = pattern[0 .. pattern.len - 1];
                for (sources, 0..) |source, i| {
                    if (numericSuffix(source.name, prefix) != null) try ids.append(a, @intCast(i));
                }
                if (start == ids.items.len) return unknownFrame(pattern);
                const Order = struct {
                    all: []const pack.Source,
                    prefix: []const u8,
                    fn less(order: @This(), l: u16, r: u16) bool {
                        const lhs = order.all[l].name;
                        const rhs = order.all[r].name;
                        const ln = std.mem.trimStart(u8, numericSuffix(lhs, order.prefix).?, "0");
                        const rn = std.mem.trimStart(u8, numericSuffix(rhs, order.prefix).?, "0");
                        if (ln.len != rn.len) return ln.len < rn.len;
                        return switch (std.mem.order(u8, ln, rn)) {
                            .lt => true,
                            .gt => false,
                            .eq => std.mem.lessThan(u8, lhs, rhs),
                        };
                    }
                };
                std.mem.sortUnstable(u16, ids.items[start..], Order{ .all = sources, .prefix = prefix }, Order.less);
            } else {
                try ids.append(a, names.get(pattern) orelse return unknownFrame(pattern));
            }
        }
        clip.frames = ids.items;
    }
    if (clip.frames.len == 0 or clip.frames.len > std.math.maxInt(u16)) return error.InvalidClipLength;
    if (authored.ms != null and authored.durations_ms != null) return error.ConflictingDurations;
    if (authored.durations_ms) |durations| {
        if (durations.len != clip.frames.len) return error.DurationCountMismatch;
    }
    clip.ms = authored.ms;
    clip.durations_ms = authored.durations_ms;
    clip.events = authored.events;
    clip.loop = authored.loop orelse clip.loop;
}

/// Whether a manifest frame pattern (exact name, or `prefix*` followed by digits) selects the file `name`.
pub fn patternMatches(pattern: []const u8, name: []const u8) bool {
    if (!std.mem.endsWith(u8, pattern, "*")) return std.mem.eql(u8, pattern, name);
    return numericSuffix(name, pattern[0 .. pattern.len - 1]) != null;
}

fn numericSuffix(name: []const u8, prefix: []const u8) ?[]const u8 {
    const stem = fileStem(name);
    if (!std.mem.startsWith(u8, stem, prefix) or stem.len == prefix.len) return null;
    const suffix = stem[prefix.len..];
    for (suffix) |byte| if (!std.ascii.isDigit(byte)) return null;
    return suffix;
}

fn fileStem(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    return if (dot == 0) name else name[0..dot];
}

fn unknownFrame(name: []const u8) error{UnknownFrame} {
    diagnostics.err("no frame matches '{s}'", .{name});
    return error.UnknownFrame;
}
