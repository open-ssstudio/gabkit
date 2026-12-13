//! Little-endian GKUI v4 to v13. See docs/formats/ui-bin.md.
const std = @import("std");
const schema = @import("schema.zig");
const Hash = @import("gk_hash").XxHash3;
const Allocator = std.mem.Allocator;

pub const magic = "GKUI";
const scaler_version: u16 = 5;
const dynamic_version: u16 = 6;
pub const transition_version: u16 = 7;
pub const mask_version: u16 = 8;
const particles_version: u16 = 9;
pub const hit_padding_version: u16 = 10;
pub const view3d_version: u16 = 11;
/// The wire version that adds the node fields `fill`, `filter` and `tile` and the properties `fill_amount` and `tile_offset`.
pub const fill_version: u16 = 12;
/// The wire version that adds clips (`Model.clips` and the records they index, `Document.clip_names` and `events`) and the
/// node fields and properties `flip_x` and `flip_y`.
pub const clip_version: u16 = 13;
/// Latest supported version. wireVersion chooses the lowest version that can represent the model.
pub const version: u16 = clip_version;
const letterbox_version: u16 = 4;
const letterbox_schema_id: u64 = 0xfd3b53c3ff3fc2ff;
const text = @import("gk_ui_text_api");
const motion = @import("gk_motion");
const tree = @import("tree.zig");
const rich_wire = text.rich_wire;
const header_size = 32;

pub const Texture = struct {
    path: []const u8,
    width: u32,
    height: u32,
};

pub const Document = struct {
    name: []const u8,
    kind: schema.Kind,
    canvas: ?[2]f32,
    base: ?u32,
    root: u32,
    exposes: []const schema.Exposure,
    states: []const schema.Category,
    behaviors: []const []const u8,
    scaler: schema.CanvasScaler = .letterbox,
    /// The names of this document's clips in id order: clip `i` is `Model.clips[first_clip + i]`. v13.
    clip_names: []const []const u8 = &.{},
    /// Index of the document's first clip in `Model.clips`. The documents' clips follow each other in document order.
    first_clip: u32 = 0,
    /// The names of the events its clip keys report, in id order. v13.
    events: []const []const u8 = &.{},

    /// This document's clips, indexed by clip id.
    pub fn clips(d: Document, model: Model) []const Clip {
        return model.clips[d.first_clip..][0..d.clip_names.len];
    }
};

/// Marks an absent index in a clip record (`Clip.then`, `Clip.reduced`, `Block.curve`, `ClipKey.burst`).
pub const no_index: u32 = std.math.maxInt(u32);

/// A run of records in one of the model's flat arrays.
pub const Range = struct {
    /// Index of the first record.
    start: u32 = 0,
    /// Number of records.
    len: u32 = 0,

    /// The records of `items` the range covers.
    pub fn of(r: Range, comptime T: type, items: []const T) []const T {
        return items[r.start..][0..r.len];
    }

    fn end(r: Range) u64 {
        return @as(u64, r.start) + r.len;
    }
};

/// A baked clip (docs/ui-stack.md, "Clips"): marks are resolved to seconds and `uses` are expanded into plain tracks.
pub const Clip = struct {
    /// Seconds.
    length: f32,
    /// Plays again from the start when it ends.
    loop: bool,
    /// Index in `Model.clips` of the clip that starts when this one ends, or `no_index`. Always a clip of the same document.
    then: u32,
    /// Index in `Model.clips` of the clip played instead when reduced motion is on, or `no_index`.
    reduced: u32,
    /// In `Model.tracks`, sorted by node then target, one track per pair.
    tracks: Range,
    /// In `Model.clip_keys`, sorted by time.
    keys: Range,
    /// In `Model.pivots`, sorted by node.
    pivots: Range,
};

/// What a track animates.
pub const ClipTarget = schema.ClipTarget;

/// The blocks that animate one target of one node.
pub const Track = struct {
    /// The node's index in an instance of the document (the index the generated bindings use), 0 being its root.
    node: u32,
    target: ClipTarget,
    /// A `.material` track's parameter: its byte offset and float lanes, packed by `materialParam`. Zero for every other
    /// target.
    param: u32 = 0,
    /// In `Model.blocks`, sorted by start; at least one.
    blocks: Range,
};

/// What a block does: a tween sets the value, and a ring, shake or wobble adds an oscillation on top.
pub const BlockKind = enum { tween, ring, shake, wobble };

/// One block of a track. Values use the target's lanes: one for a number, two for a pair, four for a colour (RGBA from 0
/// to 1), and a flag as 0 or 1. Unused lanes and fields are zero.
pub const Block = struct {
    kind: BlockKind,
    /// Seconds from the clip's start.
    start: f32,
    /// Seconds; zero for a step, which jumps to `to` at `start`.
    duration: f32,
    /// Tween: the value at `start`, unless `capture`.
    from: [4]f32,
    /// Tween: the value at the end, held afterwards. Ring, shake and wobble: the amount per lane.
    to: [4]f32,
    /// Tween: its ease; `custom_curve` when `curve` is set.
    ease: motion.Ease,
    /// Tween: index in `Model.curves`, or `no_index`.
    curve: u32,
    /// Tween: start from the node's value when the clip starts, not from `from`. Only the first tween of a track.
    capture: bool,
    /// Ring, shake, wobble: swings, samples or cycles per second.
    hz: f32,
    /// Ring: seconds for the swing to shrink to 1/e.
    decay: f32,
    /// Shake: the noise seed.
    seed: u32,
    /// Wobble: how its amount fades over the block.
    fade: schema.ClipWobble.Fade,
};

/// A baked key: a moment that reports an event and can raise particles, a sound or a haptic.
pub const ClipKey = struct {
    /// Seconds from the clip's start.
    time: f32,
    /// The event id: an index into the document's `events`.
    event: u32,
    /// The particle node to burst (an index like `Track.node`), or `no_index`.
    burst: u32,
    /// The sound id raised as a clip cue when the key is played, zero for none.
    sound: u32 = 0,
    /// The haptic id raised with it, zero for none.
    haptic: u32 = 0,
};

/// The point a node's scale, squash and rotation turn about during a clip.
pub const Pivot = struct {
    /// The node's index, like `Track.node`.
    node: u32,
    /// 0 to 1 from the left and top of the node.
    pivot: [2]f32,
};

/// A custom easing curve a tween block uses (`Block.curve`).
pub const Curve = struct {
    /// In `Model.curve_keys`; a valid `gk_motion.Curve`.
    keys: Range,
};

pub const Node = struct {
    /// Index after this subtree, including the node itself.
    end: u32,
    component: ?u32,
    /// Local properties and assignments. Topology is stored in the enclosing record.
    local: schema.Node,
    /// The node's material: an index in `Model.materials`, or `no_index`. v13.
    material: u32 = no_index,
    /// The node's own parameter block, when it changes any preset value: an index in `Model.material_blocks`, or
    /// `no_index` to start from the preset's. v13.
    material_block: u32 = no_index,
};

/// A material preset (docs/ui-stack.md, "Materials"): the shader a node draws its sprite with and the values it starts from.
/// No parameter name reaches the runtime; clips and code write by byte offset.
pub const Material = struct {
    /// The preset's name, for tools and messages.
    name: []const u8,
    /// The shader's name: a built-in's, or `MaterialDesc.name` of a shader the game registers.
    shader: []const u8,
    /// `material_layout.hash` of the shader's layout when the screen was baked; the host refuses a shader whose layout
    /// differs.
    layout_hash: u64,
    /// Bytes of the shader's block that are its own (the rest of `block` is zero).
    size: u32,
    /// Texels of room around the sprite. A built-in outline or glow works out its own.
    pad: u32,
    /// The second texture: an index in `Model.textures`, or `no_index`.
    texture: u32,
    /// Byte offset of the block's `node_size` (`vec2`) member, which the runtime fills, or `no_index`.
    node_size: u32,
    /// Byte offset of the block's `time` (`float`) member, which the runtime fills, or `no_index`.
    time: u32,
    /// The preset's parameter block: 64 bytes in little-endian 32-bit words, laid out as the shader's std140 block.
    block: [16]u32,
};

/// The byte offset and lane count `Track.param` packs for a `.material` track: the offset in the low 16 bits and the lanes
/// (1 to 4 floats) in the next 8.
pub fn materialParam(offset: u16, lanes: u8) u32 {
    return @as(u32, offset) | @as(u32, lanes) << 16;
}

/// A material parameter of a `.material` track, unpacked from `Track.param`.
pub const MaterialParam = struct {
    /// Byte offset in the 64-byte block, a multiple of 4.
    offset: u16,
    /// Floats the parameter has: 1 to 4.
    lanes: u8,

    /// The parameter of a `.material` track's `param`, or null when it is not one (out of the 64-byte block, not on a
    /// word, or not 1 to 4 lanes).
    pub fn of(param: u32) ?MaterialParam {
        const offset: u16 = @truncate(param);
        const lanes: u8 = @truncate(param >> 16);
        if (param >> 24 != 0 or lanes == 0 or lanes > 4 or offset % 4 != 0 or @as(u32, offset) + 4 * @as(u32, lanes) > 64) return null;
        return .{ .offset = offset, .lanes = lanes };
    }
};

// ---- compact block records (docs/formats/ui-bin.md, "v13 clips") ------------------------------------------------------
//
// A block record keeps only what its kind uses: a header word (kind, ease, capture, fade, and whether it is a step), its
// start, its duration unless it is a step, a tween's `from` unless it is a step or captures, `to`, and then a tween's
// curve when its ease is `custom_curve`, an oscillation's `hz`, a ring's `decay` and a shake's `seed`. Values take only
// the lanes of the block's track, which comes before the blocks in the file. The reader fills the rest as the baker
// leaves it: zero lanes, `from = to` on a step, `curve = no_index`.

// Written by hand, so it does not follow `Block` by itself: a new field must change it, which re-pins the schema id.
comptime {
    const fields = @typeInfo(Block).@"struct".field_names;
    const known = [_][]const u8{ "kind", "start", "duration", "from", "to", "ease", "curve", "capture", "hz", "decay", "seed", "fade" };
    std.debug.assert(fields.len == known.len);
    for (fields, known) |field, name| std.debug.assert(std.mem.eql(u8, field, name));
}
const block_signature = "block{header:u32;start:f32;duration:?f32;from:?[lanes]f32;to:[lanes]f32;curve:?u32;hz:?f32;decay:?f32;seed:?u32;}";
/// Header bits: kind 0..1, ease 2..9, capture 10, fade 11..12, step 13. The others are zero.
const header_bits: u32 = (1 << 14) - 1;
/// A block record has at least a header, a start and one lane of `to`.
const min_block_size = 12;

/// The lanes a track's values take: 1, 2 or 4, or a material parameter's own. Null for a `param` that names none.
fn blockLanes(track: Track) ?usize {
    if (track.target == .material) return (MaterialParam.of(track.param) orelse return null).lanes;
    return switch (track.target.valueKind()) {
        .pair => 2,
        .color, .numbers => 4,
        .number, .boolean => 1,
    };
}

fn isStep(b: Block) bool {
    return b.kind == .tween and b.duration == 0;
}

/// The block as a compact record keeps it: what `Decoder.block` gives back.
fn keptBlock(b: Block, lanes: usize) Block {
    var kept: Block = .{
        .kind = b.kind,
        .start = b.start,
        .duration = b.duration,
        .from = @splat(0),
        .to = @splat(0),
        .ease = b.ease,
        .curve = if (b.kind == .tween and b.ease == .custom_curve) b.curve else no_index,
        .capture = b.capture,
        .hz = if (b.kind == .tween) 0 else b.hz,
        .decay = if (b.kind == .ring) b.decay else 0,
        .seed = if (b.kind == .shake) b.seed else 0,
        .fade = b.fade,
    };
    @memcpy(kept.to[0..lanes], b.to[0..lanes]);
    if (isStep(b)) {
        kept.from = kept.to;
    } else if (b.kind == .tween and !b.capture) @memcpy(kept.from[0..lanes], b.from[0..lanes]);
    return kept;
}

/// Writes `blocks` in the order and lanes of the tracks that own them, which tile them. A block with a value the record
/// would drop (a lane past its track's, a field its kind does not use) is refused.
fn encodeBlocks(w: anytype, tracks: []const Track, blocks: []const Block) Encoder.Error!void {
    try w.count(blocks.len);
    var next: u64 = 0;
    for (tracks) |track| {
        if (track.blocks.start != next or track.blocks.end() > blocks.len) return error.InvalidModel;
        next = track.blocks.end();
        const lanes = blockLanes(track) orelse return error.InvalidModel;
        for (track.blocks.of(Block, blocks)) |b| try encodeBlock(w, b, lanes);
    }
    if (next != blocks.len) return error.InvalidModel;
}

fn encodeBlock(w: anytype, b: Block, lanes: usize) Encoder.Error!void {
    if (!std.meta.eql(keptBlock(b, lanes), b)) return error.InvalidModel;
    const step = isStep(b);
    try w.word(@as(u32, @intFromEnum(b.kind)) | @as(u32, @intFromEnum(b.ease)) << 2 | @as(u32, @intFromBool(b.capture)) << 10 |
        @as(u32, @intFromEnum(b.fade)) << 11 | @as(u32, @intFromBool(step)) << 13);
    try w.word(@bitCast(b.start));
    if (!step) try w.word(@bitCast(b.duration));
    if (b.kind == .tween and !step and !b.capture) for (b.from[0..lanes]) |v| try w.word(@bitCast(v));
    for (b.to[0..lanes]) |v| try w.word(@bitCast(v));
    switch (b.kind) {
        .tween => if (b.ease == .custom_curve) try w.word(b.curve),
        .ring => {
            try w.word(@bitCast(b.hz));
            try w.word(@bitCast(b.decay));
        },
        .shake => {
            try w.word(@bitCast(b.hz));
            try w.word(b.seed);
        },
        .wobble => try w.word(@bitCast(b.hz)),
    }
}

/// The bytes the blocks of `tracks` take in a file, for size reports (`ui-bake --stats`). `error.InvalidModel` for a
/// block the file cannot hold.
pub fn blockBytes(model: Model, tracks: []const Track) Encoder.Error!usize {
    var size: RecordSize = .{ .wire_version = clip_version };
    for (tracks) |track| {
        if (track.blocks.end() > model.blocks.len) return error.InvalidModel;
        const lanes = blockLanes(track) orelse return error.InvalidModel;
        for (track.blocks.of(Block, model.blocks)) |b| try encodeBlock(&size, b, lanes);
    }
    return size.bytes;
}

pub const RichCatalog = struct {
    styles: []const text.StyleId = &.{},
    fx: []const u16 = &.{},

    pub fn accepts(catalog: RichCatalog, styles: []const text.RichStyle) bool {
        for (styles) |style| {
            if (style.font_style) |id| if (!hasId(text.StyleId, catalog.styles, id)) return false;
            if (style.fx != 0 and !hasId(u16, catalog.fx, style.fx)) return false;
        }
        return true;
    }

    fn hasId(comptime T: type, ids: []const T, id: T) bool {
        return std.sort.binarySearch(T, ids, id, struct {
            fn order(key: T, value: T) std.math.Order {
                return std.math.order(key, value);
            }
        }.order) != null;
    }

    fn ordered(catalog: RichCatalog) bool {
        return strictlyIncreasing(text.StyleId, catalog.styles) and strictlyIncreasing(u16, catalog.fx);
    }

    fn strictlyIncreasing(comptime T: type, ids: []const T) bool {
        for (ids, 0..) |id, i| if (i != 0 and ids[i - 1] >= id) return false;
        return true;
    }
};

pub const Model = struct {
    textures: []const Texture,
    documents: []const Document,
    nodes: []const Node,
    rich_catalog: RichCatalog = .{},
    /// v13: every document's clips, in document order (`Document.first_clip`).
    clips: []const Clip = &.{},
    tracks: []const Track = &.{},
    blocks: []const Block = &.{},
    clip_keys: []const ClipKey = &.{},
    pivots: []const Pivot = &.{},
    curves: []const Curve = &.{},
    curve_keys: []const motion.Key = &.{},
    /// v13: every document's material presets, in document order.
    materials: []const Material = &.{},
    /// v13: the parameter blocks of nodes that change a preset's values (`Node.material_block`).
    material_blocks: []const [16]u32 = &.{},
};

fn put(comptime Int: type, bytes: []u8, offset: usize, value: Int) void {
    std.mem.writeInt(Int, bytes[offset..][0..@sizeOf(Int)], value, .little);
}

fn get(comptime Int: type, bytes: []const u8, offset: usize) Int {
    return std.mem.readInt(Int, bytes[offset..][0..@sizeOf(Int)], .little);
}

const StrRef = struct { offset: u32, len: u32 };

const Encoder = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    pool: std.ArrayList(u8) = .empty,
    strings: std.StringHashMapUnmanaged(StrRef) = .empty,

    wire_version: u16,

    const Error = error{ OutOfMemory, TooLarge, InvalidModel };

    fn word(w: *Encoder, n: u32) Error!void {
        var b: [4]u8 = undefined;
        put(u32, &b, 0, n);
        try w.bytes.appendSlice(w.arena, &b);
    }

    fn blob(w: *Encoder, bytes: []const u8) Error!void {
        try w.count(bytes.len);
        try w.bytes.appendSlice(w.arena, bytes);
        const padding = (4 - bytes.len % 4) % 4;
        try w.bytes.appendSlice(w.arena, (&[_]u8{ 0, 0, 0 })[0..padding]);
    }

    fn count(w: *Encoder, n: usize) Error!void {
        try w.word(std.math.cast(u32, n) orelse return error.TooLarge);
    }

    fn string(w: *Encoder, s: []const u8) Error!void {
        if (s.len == 0) {
            try w.word(0);
            return w.word(0);
        }
        if (w.strings.get(s)) |ref| return encodeValue(w, ref);
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidModel;
        const end = std.math.add(usize, w.pool.items.len, s.len) catch return error.TooLarge;
        if (end > std.math.maxInt(u32)) return error.TooLarge;
        const ref: StrRef = .{ .offset = @intCast(w.pool.items.len), .len = @intCast(s.len) };
        try w.pool.appendSlice(w.arena, s);
        try w.strings.put(w.arena, s, ref);
        try encodeValue(w, ref);
    }
};

fn encodeValue(w: anytype, v: anytype) Encoder.Error!void {
    const T = @TypeOf(v);
    if (T == []const u8) return w.string(v);
    if (T == schema.String and (v == .rich or v == .rich_key)) return error.InvalidModel;
    if (T == schema.String.BakedRich) {
        try encodeValue(w, v.key);
        return w.blob(v.wire);
    }
    switch (@typeInfo(T)) {
        .void => {},
        .int => if (T == u64) {
            try w.word(@truncate(v));
            try w.word(@intCast(v >> 32));
        } else try w.word(v),
        .float => try w.word(@bitCast(v)),
        .bool => try w.word(@intFromBool(v)),
        .@"enum" => try w.word(@intCast(@backingInt(v))),
        .optional => {
            try w.word(@intFromBool(v != null));
            if (v) |payload| try encodeValue(w, payload);
        },
        .array => for (v) |item| try encodeValue(w, item),
        .pointer => {
            try w.count(v.len);
            for (v) |item| try encodeValue(w, item);
        },
        .@"struct" => |info| {
            if (T == schema.Node and (v.children.len != 0 or v.instance != null)) return error.InvalidModel;
            inline for (info.field_names) |field| {
                if ((T != schema.Node or !skipNodeField(field)) and
                    (T != Model or !std.mem.eql(u8, field, "rich_catalog")) and
                    w.wire_version >= fieldVersion(T, field))
                {
                    if (T == Model and comptime std.mem.eql(u8, field, "blocks"))
                        try encodeBlocks(w, v.tracks, v.blocks)
                    else
                        try encodeValue(w, @field(v, field));
                }
            }
        },
        .@"union" => switch (v) {
            inline else => |payload, tag| {
                try encodeValue(w, tag);
                try encodeValue(w, payload);
            },
        },
        else => @compileError("unsupported GKUI field type"),
    }
}
const DecodedSize = struct {
    bytes: usize = header_size,
    wire_version: u16,

    fn blob(size: *DecodedSize, bytes: []const u8) Encoder.Error!void {
        size.bytes +|= 4 +| bytes.len +| ((4 - bytes.len % 4) % 4);
    }

    fn word(size: *DecodedSize, _: u32) Encoder.Error!void {
        size.bytes +|= 4;
    }

    fn count(size: *DecodedSize, _: usize) Encoder.Error!void {
        size.bytes +|= 4;
    }

    fn string(size: *DecodedSize, value: []const u8) Encoder.Error!void {
        size.bytes +|= 8 +| value.len;
    }
};

/// Counts the record bytes a value takes in a file, each string as its 8-byte reference (the pool is shared).
const RecordSize = struct {
    bytes: usize = 0,
    wire_version: u16,

    fn blob(size: *RecordSize, bytes: []const u8) Encoder.Error!void {
        size.bytes += 4 + bytes.len + (4 - bytes.len % 4) % 4;
    }

    fn word(size: *RecordSize, _: u32) Encoder.Error!void {
        size.bytes += 4;
    }

    fn count(size: *RecordSize, _: usize) Encoder.Error!void {
        size.bytes += 4;
    }

    fn string(size: *RecordSize, _: []const u8) Encoder.Error!void {
        size.bytes += 8;
    }
};

/// The bytes the records of one of the model's arrays take in a file of `wire_version` (`fileVersion`), without the
/// count before them and without the string pool. For size reports (`ui-bake --stats`).
pub fn recordBytes(items: anytype, wire_version: u16) Encoder.Error!usize {
    var size: RecordSize = .{ .wire_version = wire_version };
    for (items) |item| try encodeValue(&size, item);
    return size.bytes;
}

fn fieldVersion(comptime T: type, comptime name: []const u8) u16 {
    if (T == schema.Transition and std.mem.eql(u8, name, "clip")) return clip_version;
    if ((T == schema.State or T == schema.Category) and std.mem.eql(u8, name, "transition")) return transition_version;
    if (T == schema.Node and std.mem.eql(u8, name, "dynamic")) return dynamic_version;
    if (T == schema.Node and isMaskField(name)) return mask_version;
    if (T == schema.Node and std.mem.eql(u8, name, "particles")) return particles_version;
    if (T == schema.Node and std.mem.eql(u8, name, "hit_padding")) return hit_padding_version;
    if (T == schema.Node and std.mem.eql(u8, name, "view3d")) return view3d_version;
    if (T == schema.Node and isFillField(name)) return fill_version;
    if (T == schema.Node and isFlipField(name)) return clip_version;
    if (T == Node and (std.mem.eql(u8, name, "material") or std.mem.eql(u8, name, "material_block"))) return clip_version;
    if (T == Model and isClipModelField(name)) return clip_version;
    if (T == Document and (std.mem.eql(u8, name, "clip_names") or std.mem.eql(u8, name, "first_clip") or std.mem.eql(u8, name, "events")))
        return clip_version;
    if ((T == Document and std.mem.eql(u8, name, "scaler")) or
        (T == schema.Node and std.mem.eql(u8, name, "ignore_safe_area"))) return scaler_version;
    return 1;
}

fn isMaskField(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "mask") or std.mem.eql(u8, name, "mask_show_graphic") or std.mem.eql(u8, name, "mask_invert");
}

fn isFillField(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "fill") or std.mem.eql(u8, name, "filter") or std.mem.eql(u8, name, "tile");
}

fn isClipModelField(comptime name: []const u8) bool {
    for ([_][]const u8{ "clips", "tracks", "blocks", "clip_keys", "pivots", "curves", "curve_keys", "materials", "material_blocks" }) |field| {
        if (std.mem.eql(u8, name, field)) return true;
    }
    return false;
}

fn isFlipField(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "flip_x") or std.mem.eql(u8, name, "flip_y");
}

fn isFlipProperty(prop: schema.Property) bool {
    return prop == .flip_x or prop == .flip_y;
}

fn flipBits() u64 {
    return schema.propertyBit(.flip_x) | schema.propertyBit(.flip_y);
}

fn isFillProperty(prop: schema.Property) bool {
    return prop == .fill_amount or prop == .tile_offset;
}

fn isMaskProperty(prop: schema.Property) bool {
    return prop == .mask or prop == .mask_show_graphic or prop == .mask_invert;
}

fn skipNodeField(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "instance") or std.mem.eql(u8, name, "children") or std.mem.eql(u8, name, "generated") or
        std.mem.eql(u8, name, "material");
}

/// Includes only fields written by Encoder, in wire order.
fn signature(comptime T: type, comptime wire_version: u16) []const u8 {
    if (T == schema.String.BakedRich) return "{key:?string;wire:blob;}";

    if (T == []const u8) return "string;";
    if (T == Block) return block_signature;
    // The ease tag list grows with gk_motion. A blob stores the numeric value and the reader checks it is named.
    if (T == motion.Ease) return "u8;";
    return switch (@typeInfo(T)) {
        .void => "void;",
        .int => @typeName(T) ++ ";",
        .float => @typeName(T) ++ ";",
        .bool => "bool;",
        .optional => |info| "?" ++ signature(info.child, wire_version),
        .array => |info| std.fmt.comptimePrint("[{d}]", .{info.len}) ++ signature(info.child, wire_version),
        .pointer => |info| "[]" ++ signature(info.child, wire_version),
        .@"struct" => |info| blk: {
            var fields: []const u8 = "{";
            for (info.field_names, info.field_types) |name, Field| {
                if ((T != schema.Node or !skipNodeField(name)) and
                    (T != Model or !std.mem.eql(u8, name, "rich_catalog")) and
                    wire_version >= fieldVersion(T, name))
                    fields = fields ++ name ++ ":" ++ signature(Field, wire_version);
            }
            break :blk fields ++ "}";
        },
        .@"enum" => |info| blk: {
            var tags: []const u8 = "enum{";
            for (info.field_names) |name| {
                if (wire_version < scaler_version and T == schema.Property and std.mem.eql(u8, name, "ignore_safe_area")) continue;
                if (wire_version < mask_version and T == schema.Property and isMaskField(name)) continue;
                if (wire_version < hit_padding_version and T == schema.Property and std.mem.eql(u8, name, "hit_padding")) continue;
                if (wire_version < view3d_version and T == schema.Property and std.mem.eql(u8, name, "view3d")) continue;
                if (wire_version < fill_version and T == schema.Property and (std.mem.eql(u8, name, "fill_amount") or std.mem.eql(u8, name, "tile_offset"))) continue;
                if (wire_version < clip_version and T == schema.Property and isFlipField(name)) continue;
                tags = tags ++ std.fmt.comptimePrint("{s}={d};", .{ name, @backingInt(@field(T, name)) });
            }
            break :blk tags ++ "}";
        },
        .@"union" => |info| blk: {
            var tags: []const u8 = "union" ++ signature(info.tag_type.?, wire_version) ++ "{";
            for (info.field_names, info.field_types) |name, Field| tags = tags ++ name ++ ":" ++ signature(Field, wire_version);
            break :blk tags ++ "}";
        },
        else => @compileError("unsupported GKUI field type"),
    };
}

fn schemaId(comptime wire_version: u16) u64 {
    @setEvalBranchQuota(250_000);
    return Hash.hash(0, signature(RichCatalog, wire_version) ++ signature(Model, wire_version));
}

const particles_schema_id: u64 = 0x8cbe1ee5859f6713;
const hit_padding_schema_id: u64 = 0x33d9ddab93ad7caf;
comptime {
    if (schemaId(particles_version) != particles_schema_id)
        @compileError("GKUI v9 schema changed");
}
const mask_schema_id: u64 = 0xe49465153f3ef9ee;
const view3d_schema_id: u64 = 0x132195791c8b3edd;
const fill_schema_id: u64 = 0x4e52df830a198fa3;
const clip_schema_id: u64 = 0xbc35c3a73d9a58d3;
comptime {
    if (version != clip_version) @compileError("pin the schema id of the new wire version");
}
comptime {
    @setEvalBranchQuota(400_000);
    if (schemaId(clip_version) != clip_schema_id)
        @compileError(std.fmt.comptimePrint("GKUI v13 schema changed: 0x{x}", .{schemaId(clip_version)}));
}
comptime {
    if (schemaId(fill_version) != fill_schema_id)
        @compileError("GKUI v12 schema changed");
}
comptime {
    if (schemaId(view3d_version) != view3d_schema_id)
        @compileError("GKUI v11 schema changed");
}
comptime {
    if (schemaId(hit_padding_version) != hit_padding_schema_id)
        @compileError("GKUI v10 schema changed");
}
comptime {
    if (schemaId(mask_version) != mask_schema_id)
        @compileError("GKUI v8 schema changed");
}
fn hitPaddingBits() u64 {
    return schema.propertyBit(.hit_padding);
}

/// True when the model needs a v10 field or property tag anywhere a property can be named.
pub fn usesHitPadding(model: Model) bool {
    for (model.documents) |doc| {
        for (doc.exposes) |exposure| if (exposure.prop == .hit_padding) return true;
        for (doc.states) |category| for (category.states) |state| {
            for (state.set) |patch| if (patch.prop == .hit_padding) return true;
            for (state.reset) |reset| if (reset.prop == .hit_padding) return true;
        };
    }
    for (model.nodes) |node| {
        const local = node.local;
        if (local.hit_padding[0] != 0 or local.hit_padding[1] != 0 or local.authored_defaults & hitPaddingBits() != 0) return true;
        for (local.overrides) |patch| if (patch.prop == .hit_padding) return true;
    }
    return false;
}
const dynamic_schema_id: u64 = 0xa918da2db9bfb51a;
const transition_schema_id: u64 = 0xcf3a0152aa676314;
comptime {
    if (schemaId(transition_version) != transition_schema_id)
        @compileError("GKUI v7 schema changed");
}
const scaler_schema_id: u64 = 0xf786e9c9109ba708;
comptime {
    if (schemaId(dynamic_version) != dynamic_schema_id)
        @compileError("GKUI v6 schema changed");
}
comptime {
    if (schemaId(scaler_version) != scaler_schema_id)
        @compileError("GKUI v5 schema changed");
}
comptime {
    if (schemaId(letterbox_version) != letterbox_schema_id)
        @compileError("GKUI v4 schema changed");
}

fn minimumSize(comptime T: type, comptime wire_version: u16) comptime_int {
    @setEvalBranchQuota(20_000);
    if (T == []const u8) return 8;
    return switch (@typeInfo(T)) {
        .void => 0,
        .int => if (T == u64) 8 else 4,
        .float, .bool, .@"enum", .optional, .pointer => 4,
        .array => |info| info.len * minimumSize(info.child, wire_version),
        .@"struct" => |info| blk: {
            var bytes = 0;
            for (info.field_names, info.field_types) |name, Field| {
                if (T == schema.Node and (skipNodeField(name) or
                    (wire_version < 4 and std.mem.eql(u8, name, "rotation")))) continue;
                if (T == schema.Text and wire_version < 3 and std.mem.eql(u8, name, "shrink")) continue;
                if (wire_version < fieldVersion(T, name)) continue;
                bytes += minimumSize(Field, wire_version);
            }
            break :blk bytes;
        },
        .@"union" => |info| blk: {
            var bytes = std.math.maxInt(u32);
            for (info.field_types) |Field| bytes = @min(bytes, minimumSize(Field, wire_version));
            break :blk 4 + bytes;
        },
        else => @compileError("unsupported GKUI field type"),
    };
}

fn maskBits() u64 {
    return schema.propertyBit(.mask) | schema.propertyBit(.mask_show_graphic) | schema.propertyBit(.mask_invert);
}

/// True when the model needs a v8 field or property tag anywhere a property can be named.
pub fn usesMask(model: Model) bool {
    for (model.documents) |doc| {
        for (doc.exposes) |exposure| if (isMaskProperty(exposure.prop)) return true;
        for (doc.states) |category| for (category.states) |state| {
            for (state.set) |patch| if (isMaskProperty(patch.prop)) return true;
            for (state.reset) |reset| if (isMaskProperty(reset.prop)) return true;
        };
    }
    for (model.nodes) |node| {
        const local = node.local;
        if (local.mask or local.mask_show_graphic or local.mask_invert or local.authored_defaults & maskBits() != 0) return true;
        for (local.overrides) |patch| if (isMaskProperty(patch.prop)) return true;
    }
    return false;
}

/// True when a node carries a UI particle effect, the one thing that needs v9.
pub fn usesParticles(model: Model) bool {
    for (model.nodes) |node| if (node.local.particles != null) return true;
    return false;
}

/// True when the model needs the v11 field or property tag anywhere a property can be named.
pub fn usesView3d(model: Model) bool {
    for (model.documents) |doc| {
        for (doc.exposes) |exposure| if (exposure.prop == .view3d) return true;
        for (doc.states) |category| for (category.states) |state| {
            for (state.set) |patch| if (patch.prop == .view3d) return true;
            for (state.reset) |reset| if (reset.prop == .view3d) return true;
        };
    }
    for (model.nodes) |node| {
        const local = node.local;
        if (local.view3d != 0 or local.authored_defaults & schema.propertyBit(.view3d) != 0) return true;
        for (local.overrides) |patch| if (patch.prop == .view3d) return true;
    }
    return false;
}

/// True when the model needs the v12 fields (`fill`, `filter`, `tile`) or property tags anywhere a property can be named.
pub fn usesFill(model: Model) bool {
    for (model.documents) |doc| {
        for (doc.exposes) |exposure| if (isFillProperty(exposure.prop)) return true;
        for (doc.states) |category| for (category.states) |state| {
            for (state.set) |patch| if (isFillProperty(patch.prop)) return true;
            for (state.reset) |reset| if (isFillProperty(reset.prop)) return true;
        };
    }
    const bits = schema.propertyBit(.fill_amount) | schema.propertyBit(.tile_offset);
    for (model.nodes) |node| {
        const local = node.local;
        if (local.fill != null or local.filter != null or local.tile != null or local.authored_defaults & bits != 0) return true;
        for (local.overrides) |patch| if (isFillProperty(patch.prop)) return true;
    }
    return false;
}

/// True when the model needs v13: a document has clips, events, curves or materials, or a node, override, exposure, state patch,
/// state reset or authored-default bit uses `flip_x` or `flip_y`.
pub fn usesClipVersion(model: Model) bool {
    if (model.clips.len != 0 or model.curves.len != 0 or model.materials.len != 0) return true;
    for (model.documents) |doc| {
        if (doc.events.len != 0) return true;
        for (doc.exposes) |exposure| if (isFlipProperty(exposure.prop)) return true;
        for (doc.states) |category| for (category.states) |state| {
            for (state.set) |patch| if (isFlipProperty(patch.prop)) return true;
            for (state.reset) |reset| if (isFlipProperty(reset.prop)) return true;
        };
    }
    for (model.nodes) |node| {
        const local = node.local;
        if (local.flip_x or local.flip_y or local.authored_defaults & flipBits() != 0) return true;
        for (local.overrides) |patch| if (isFlipProperty(patch.prop)) return true;
    }
    return false;
}

fn wireVersion(model: Model) u16 {
    if (usesClipVersion(model)) return clip_version;
    if (usesFill(model)) return fill_version;
    if (usesView3d(model)) return view3d_version;
    if (usesHitPadding(model)) return hit_padding_version;
    if (usesParticles(model)) return particles_version;
    if (usesMask(model)) return mask_version;
    for (model.documents) |doc| for (doc.states) |category| {
        if (category.transition != null) return transition_version;
        for (category.states) |state| if (state.transition != null) return transition_version;
    };
    for (model.nodes) |node| if (node.local.dynamic.enabled()) return dynamic_version;
    for (model.documents) |doc| {
        if (doc.scaler != .letterbox) return scaler_version;
        for (doc.exposes) |exposure| if (exposure.prop == .ignore_safe_area) return scaler_version;
        for (doc.states) |category| for (category.states) |state| {
            for (state.set) |patch| if (patch.prop == .ignore_safe_area) return scaler_version;
            for (state.reset) |reset| if (reset.prop == .ignore_safe_area) return scaler_version;
        };
    }
    for (model.nodes) |node| {
        if (node.local.ignore_safe_area or node.local.authored_defaults & schema.propertyBit(.ignore_safe_area) != 0)
            return scaler_version;
        for (node.local.overrides) |patch| if (patch.prop == .ignore_safe_area) return scaler_version;
    }
    return letterbox_version;
}

/// Returns owned deterministic bytes.
pub fn write(gpa: Allocator, model: Model) Encoder.Error![]align(8) u8 {
    return writeAt(gpa, model, wireVersion(model));
}

fn writeAt(gpa: Allocator, model: Model, wire_version: u16) Encoder.Error![]align(8) u8 {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    for (model.documents) |doc| {
        if (!doc.scaler.valid()) return error.InvalidModel;
    }
    var w: Encoder = .{ .arena = scratch.allocator(), .wire_version = wire_version };
    if (!model.rich_catalog.ordered()) return error.InvalidModel;
    try encodeValue(&w, model.rich_catalog);
    try encodeValue(&w, model);
    const pool_off = std.math.add(usize, header_size, w.bytes.items.len) catch return error.TooLarge;
    const size = std.math.add(usize, pool_off, w.pool.items.len) catch return error.TooLarge;
    if (size > std.math.maxInt(u32)) return error.TooLarge;
    const bytes = try gpa.alignedAlloc(u8, .@"8", size);
    @memset(bytes[0..header_size], 0);
    @memcpy(bytes[0..4], magic);
    put(u16, bytes, 4, wire_version);
    put(u16, bytes, 6, header_size);
    put(u32, bytes, 16, @intCast(size));
    put(u32, bytes, 20, @intCast(pool_off));
    put(u64, bytes, 24, switch (wire_version) {
        letterbox_version => letterbox_schema_id,
        scaler_version => scaler_schema_id,
        dynamic_version => dynamic_schema_id,
        transition_version => transition_schema_id,
        mask_version => mask_schema_id,
        particles_version => particles_schema_id,
        hit_padding_version => hit_padding_schema_id,
        view3d_version => view3d_schema_id,
        fill_version => fill_schema_id,
        clip_version => clip_schema_id,
        else => unreachable,
    });
    @memcpy(bytes[header_size..pool_off], w.bytes.items);
    @memcpy(bytes[pool_off..], w.pool.items);
    put(u64, bytes, 8, Hash.hash(0, bytes[16..]));
    return bytes;
}

pub const ReadError = error{ BadUiBinary, SchemaMismatch, ValidationLimit, OutOfMemory };

const StringTable = struct {
    values: StringMap(Facts) = .empty,

    const Facts = struct {
        len: usize,
        path: bool,
        node_name: bool,
        asset: bool,
    };

    fn inspect(s: []const u8) Facts {
        var asset = s.len != 0 and s[0] != '/';
        var path = s.len != 0;
        var ordinary = false;
        var segments = std.mem.splitScalar(u8, s, '/');
        while (segments.next()) |segment| {
            asset = asset and segment.len != 0 and !schema.eql(segment, ".") and
                (!ordinary or !schema.eql(segment, ".."));
            ordinary = ordinary or !schema.eql(segment, "..");
            path = path and segment.len != 0 and std.mem.indexOfScalar(u8, segment, '.') == null;
        }
        return .{
            .len = s.len,
            .path = path,
            .node_name = path and std.mem.indexOfScalar(u8, s, '/') == null,
            .asset = asset and std.mem.indexOfAny(u8, s, "\\:") == null,
        };
    }

    fn get(table: StringTable, s: []const u8) Facts {
        return table.values.get(s.ptr).?;
    }
};

fn StringMap(comptime T: type) type {
    return std.AutoHashMapUnmanaged([*]const u8, T);
}

const Decoder = struct {
    arena: Allocator,
    records: []const u8,
    pool: []const u8,
    scratch: Allocator,
    strings: StringTable = .{},
    interned: std.StringHashMapUnmanaged(void) = .empty,
    interning_allocator: Allocator,
    pool_end: usize = 0,
    referenced_bytes: usize = 0,
    pos: usize = 0,
    wire_version: u16,
    rich_catalog: RichCatalog = .{},
    required_textures: u64 = 0,

    fn word(r: *Decoder) ReadError!u32 {
        if (r.records.len - r.pos < 4) return error.BadUiBinary;
        defer r.pos += 4;
        return get(u32, r.records, r.pos);
    }

    fn flag(r: *Decoder) ReadError!bool {
        const n = try r.word();
        if (n > 1) return error.BadUiBinary;
        return n == 1;
    }

    fn string(r: *Decoder) ReadError![]const u8 {
        const ref = try r.value(StrRef);
        if (ref.offset > r.pool.len or ref.len > r.pool.len - ref.offset) return error.BadUiBinary;
        r.referenced_bytes +|= ref.len;
        const s = r.pool[ref.offset..][0..ref.len];
        if (ref.len == 0) {
            if (ref.offset != 0) return error.BadUiBinary;
            return "";
        }
        if (r.strings.values.get(s.ptr)) |facts| {
            if (facts.len != ref.len) return error.BadUiBinary;
            return s;
        }
        if (ref.offset != r.pool_end or !schema.validString(s, false) or
            (try r.interned.getOrPut(r.interning_allocator, s)).found_existing) return error.BadUiBinary;
        try r.strings.values.put(r.scratch, s.ptr, StringTable.inspect(s));
        r.pool_end += ref.len;
        return s;
    }

    /// The model's blocks, read in the order and lanes of `tracks`, which must tile them.
    fn blocks(r: *Decoder, tracks: []const Track) ReadError![]const Block {
        const n = try r.word();
        if (n > (r.records.len - r.pos) / min_block_size) return error.BadUiBinary;
        const out = try r.arena.alloc(Block, n);
        var next: u64 = 0;
        for (tracks) |track| {
            if (track.blocks.start != next or track.blocks.end() > n) return error.BadUiBinary;
            next = track.blocks.end();
            const lanes = blockLanes(track) orelse return error.BadUiBinary;
            for (out[track.blocks.start..][0..track.blocks.len]) |*b| b.* = try r.block(lanes);
        }
        if (next != n) return error.BadUiBinary;
        return out;
    }

    fn block(r: *Decoder, lanes: usize) ReadError!Block {
        const header = try r.word();
        if (header & ~header_bits != 0) return error.BadUiBinary;
        const kind: BlockKind = @enumFromInt(header & 3);
        const step = header >> 13 & 1 != 0;
        if (step and kind != .tween) return error.BadUiBinary;
        var b: Block = .{
            .kind = kind,
            .start = try r.value(f32),
            .duration = 0,
            .from = @splat(0),
            .to = @splat(0),
            .ease = @enumFromInt(@as(u8, @truncate(header >> 2))),
            .curve = no_index,
            .capture = header >> 10 & 1 != 0,
            .hz = 0,
            .decay = 0,
            .seed = 0,
            .fade = std.enums.fromInt(schema.ClipWobble.Fade, header >> 11 & 3) orelse return error.BadUiBinary,
        };
        if (!step) {
            b.duration = try r.value(f32);
            // A zero-length tween is written as a step.
            if (kind == .tween and b.duration == 0) return error.BadUiBinary;
        }
        if (kind == .tween and !step and !b.capture) for (b.from[0..lanes]) |*v| {
            v.* = try r.value(f32);
        };
        for (b.to[0..lanes]) |*v| v.* = try r.value(f32);
        if (step) b.from = b.to;
        switch (kind) {
            .tween => if (b.ease == .custom_curve) {
                b.curve = try r.word();
            },
            .ring => {
                b.hz = try r.value(f32);
                b.decay = try r.value(f32);
            },
            .shake => {
                b.hz = try r.value(f32);
                b.seed = try r.word();
            },
            .wobble => b.hz = try r.value(f32),
        }
        return b;
    }

    fn value(r: *Decoder, comptime T: type) ReadError!T {
        if (T == []const u8) return r.string();
        if (T == schema.String) {
            return switch (try r.value(std.meta.Tag(T))) {
                .literal => .{ .literal = try r.string() },
                .key => .{ .key = try r.string() },
                .baked_rich => if (r.wire_version == 1) error.BadUiBinary else .{ .baked_rich = try r.value(schema.String.BakedRich) },
                .rich, .rich_key => error.BadUiBinary,
            };
        }
        if (T == schema.String.BakedRich) {
            const key = try r.value(?[]const u8);
            const len = try r.word();
            const padding = (4 - len % 4) % 4;
            if (@as(u64, len) + padding > r.records.len - r.pos) return error.BadUiBinary;
            const bytes = r.records[r.pos..][0..len];
            r.pos += len + padding;
            for (r.records[r.pos - padding .. r.pos]) |byte| if (byte != 0) return error.BadUiBinary;
            const wire = try r.arena.dupe(u8, bytes);
            const capacity = rich_wire.capacity(wire) catch return error.BadUiBinary;
            var scratch = std.heap.ArenaAllocator.init(r.interning_allocator);
            defer scratch.deinit();
            const parsed = rich_wire.decode(wire, try capacity.alloc(scratch.allocator())) catch return error.BadUiBinary;
            if (!r.rich_catalog.accepts(parsed.attrs.styles)) return error.BadUiBinary;
            for (parsed.attrs.objects) |object|
                r.required_textures = @max(r.required_textures, @as(u64, object.icon.id) + 1);
            return .{ .key = key, .wire = wire };
        }
        return switch (@typeInfo(T)) {
            .void => {},
            .int => if (T == u64) blk: {
                const low = try r.word();
                const high = try r.word();
                break :blk @as(u64, high) << 32 | low;
            } else std.math.cast(T, try r.word()) orelse error.BadUiBinary,
            .float => blk: {
                const number: T = @bitCast(try r.word());
                if (!std.math.isFinite(number)) return error.BadUiBinary;
                break :blk number;
            },
            .bool => r.flag(),
            .@"enum" => blk: {
                const tag = std.enums.fromInt(T, try r.word()) orelse return error.BadUiBinary;
                if ((T == schema.Property or T == std.meta.Tag(schema.Value)) and
                    tag == .shrink and r.wire_version < 3) return error.BadUiBinary;
                if (T == schema.Property and tag == .rotation and r.wire_version < 4) return error.BadUiBinary;
                if (T == schema.Property and tag == .ignore_safe_area and r.wire_version < scaler_version) return error.BadUiBinary;
                if (T == schema.Property and isMaskProperty(tag) and r.wire_version < mask_version) return error.BadUiBinary;
                if (T == schema.Property and tag == .hit_padding and r.wire_version < hit_padding_version) return error.BadUiBinary;
                if (T == schema.Property and tag == .view3d and r.wire_version < view3d_version) return error.BadUiBinary;
                if (T == schema.Property and isFillProperty(tag) and r.wire_version < fill_version) return error.BadUiBinary;
                if (T == schema.Property and isFlipProperty(tag) and r.wire_version < clip_version) return error.BadUiBinary;
                break :blk tag;
            },
            .optional => |info| if (try r.flag()) try r.value(info.child) else null,
            .array => |info| blk: {
                var out: T = undefined;
                for (&out) |*v| v.* = try r.value(info.child);
                break :blk out;
            },
            .pointer => |info| blk: {
                const n = try r.word();
                const minimum: usize = switch (r.wire_version) {
                    1, 2 => comptime minimumSize(info.child, 2),
                    3 => comptime minimumSize(info.child, 3),
                    4 => comptime minimumSize(info.child, 4),
                    5 => comptime minimumSize(info.child, scaler_version),
                    6 => comptime minimumSize(info.child, dynamic_version),
                    7 => comptime minimumSize(info.child, transition_version),
                    8 => comptime minimumSize(info.child, mask_version),
                    particles_version => comptime minimumSize(info.child, particles_version),
                    hit_padding_version => comptime minimumSize(info.child, hit_padding_version),
                    view3d_version => comptime minimumSize(info.child, view3d_version),
                    fill_version => comptime minimumSize(info.child, fill_version),
                    clip_version => comptime minimumSize(info.child, clip_version),
                    else => unreachable,
                };
                if (n > (r.records.len - r.pos) / minimum) return error.BadUiBinary;
                const out = try r.arena.alloc(info.child, n);
                for (out) |*v| v.* = try r.value(info.child);
                break :blk out;
            },
            .@"struct" => |info| blk: {
                var out: T = undefined;
                inline for (info.field_names, info.field_types) |field, Field| {
                    @field(out, field) = if (T == schema.Node and skipNodeField(field))
                        info.field_attrs[std.meta.fieldIndex(T, field).?].defaultValue(Field).?
                    else if (comptime T == Model and std.mem.eql(u8, field, "blocks"))
                        if (r.wire_version < clip_version) &.{} else try r.blocks(out.tracks)
                    else if (comptime T == schema.Node and std.mem.eql(u8, field, "rotation"))
                        if (r.wire_version < 4) 0 else try r.value(Field)
                    else if (comptime T == schema.Text and std.mem.eql(u8, field, "shrink"))
                        if (r.wire_version < 3) null else try r.value(Field)
                    else if (comptime fieldVersion(T, field) > 1)
                        if (r.wire_version < comptime fieldVersion(T, field))
                            info.field_attrs[std.meta.fieldIndex(T, field).?].defaultValue(Field).?
                        else
                            try r.value(Field)
                    else if (comptime T == Model and std.mem.eql(u8, field, "rich_catalog"))
                        r.rich_catalog
                    else
                        try r.value(Field);
                }
                if (T == schema.Node and r.wire_version < 3 and
                    out.authored_defaults & schema.propertyBit(.shrink) != 0) return error.BadUiBinary;
                if (T == schema.Node and r.wire_version < 4 and
                    out.authored_defaults & schema.propertyBit(.rotation) != 0) return error.BadUiBinary;
                if (T == schema.Node and r.wire_version < scaler_version and
                    out.authored_defaults & schema.propertyBit(.ignore_safe_area) != 0) return error.BadUiBinary;
                if (T == schema.Node and r.wire_version < mask_version and out.authored_defaults & maskBits() != 0)
                    return error.BadUiBinary;
                if (T == schema.Node and r.wire_version < hit_padding_version and out.authored_defaults & hitPaddingBits() != 0)
                    return error.BadUiBinary;
                if (T == schema.Node and r.wire_version < view3d_version and out.authored_defaults & schema.propertyBit(.view3d) != 0)
                    return error.BadUiBinary;
                if (T == schema.Node and r.wire_version < fill_version and
                    out.authored_defaults & (schema.propertyBit(.fill_amount) | schema.propertyBit(.tile_offset)) != 0) return error.BadUiBinary;
                if (T == schema.Node and r.wire_version < clip_version and out.authored_defaults & flipBits() != 0) return error.BadUiBinary;
                break :blk out;
            },
            .@"union" => |info| switch (try r.value(info.tag_type.?)) {
                inline else => |tag| @unionInit(T, @tagName(tag), try r.value(@FieldType(T, @tagName(tag)))),
            },
            else => @compileError("unsupported GKUI field type"),
        };
    }
};

/// Hash of a validated blob, including its format and schema.
pub fn bindingHash(bytes: []const u8) u64 {
    return Hash.hash(0, bytes);
}

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    model: Model,
    pool: []const u8,

    pub fn deinit(loaded: *Loaded) void {
        loaded.arena.child_allocator.free(loaded.pool);
        loaded.arena.deinit();
    }
};

/// Read a file and retain only the typed records and their string pool.
pub fn load(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Loaded {
    const bytes = try dir.readFileAlloc(io, path, gpa, .limited(1 << 30));
    var owned: WireOwnership = .{ .blob = bytes };
    defer if (owned.blob) |blob| gpa.free(blob);
    errdefer gpa.free(owned.pool);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const model = try decode(gpa, arena.allocator(), bytes, &owned);
    return .{ .arena = arena, .model = model, .pool = owned.pool };
}

const WireOwnership = struct { blob: ?[]const u8, pool: []const u8 = &.{} };

/// Record arrays live in `arena` and strings borrow `bytes`. Temporary memory is freed through `gpa` before returning.
pub fn read(gpa: Allocator, arena: Allocator, bytes: []const u8) ReadError!Model {
    return decode(gpa, arena, bytes, null);
}

fn decode(gpa: Allocator, arena: Allocator, bytes: []const u8, owned: ?*WireOwnership) ReadError!Model {
    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], magic) or
        get(u16, bytes, 6) != header_size or
        get(u32, bytes, 16) != bytes.len)
        return error.BadUiBinary;
    const wire_version = get(u16, bytes, 4);
    const expected_schema = switch (wire_version) {
        1 => 0x9e04b74f72d718dd,
        2 => 0x9bd39271b17f4dc3,
        3 => 0xe220aee60a552ff2,
        letterbox_version => letterbox_schema_id,
        scaler_version => scaler_schema_id,
        dynamic_version => dynamic_schema_id,
        transition_version => transition_schema_id,
        mask_version => mask_schema_id,
        particles_version => particles_schema_id,
        hit_padding_version => hit_padding_schema_id,
        view3d_version => view3d_schema_id,
        fill_version => fill_schema_id,
        clip_version => clip_schema_id,
        else => return error.BadUiBinary,
    };
    const pool_off = get(u32, bytes, 20);
    if (pool_off < header_size or pool_off > bytes.len or pool_off % 4 != 0 or
        get(u64, bytes, 8) != Hash.hash(0, bytes[16..]))
        return error.BadUiBinary;
    if (get(u64, bytes, 24) != expected_schema) return error.SchemaMismatch;
    const pool = if (owned) |out| blk: {
        out.pool = try gpa.dupe(u8, bytes[pool_off..]);
        break :blk out.pool;
    } else bytes[pool_off..];
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var r: Decoder = .{
        .arena = arena,
        .records = bytes[header_size..pool_off],
        .pool = pool,
        .scratch = scratch.allocator(),
        .interning_allocator = gpa,
        .wire_version = wire_version,
    };
    errdefer r.interned.deinit(gpa);
    if (wire_version >= 2) r.rich_catalog = try r.value(RichCatalog);
    if (!r.rich_catalog.ordered()) return error.BadUiBinary;
    const model = try r.value(Model);
    r.interned.deinit(gpa);
    r.interned = .empty;
    if (r.pos != r.records.len or r.pool_end != r.pool.len or r.required_textures > model.textures.len) return error.BadUiBinary;
    if (owned) |out| {
        gpa.free(bytes);
        out.blob = null;
    }
    try validate(scratch.allocator(), gpa, model, r.strings, header_size +| r.pos +| r.referenced_bytes);
    return model;
}

fn validate(arena: Allocator, graph_allocator: Allocator, model: Model, strings: StringTable, decoded_size: usize) ReadError!void {
    if (model.documents.len == 0) return error.BadUiBinary;
    var textures: StringMap(Texture) = .empty;
    defer textures.deinit(arena);
    for (model.textures) |t| {
        if ((t.path.len == 0 or !strings.get(t.path).asset) or t.width == 0 or t.height == 0 or t.width > 0x7fffffff or t.height > 0x7fffffff)
            return error.BadUiBinary;
        const entry = try textures.getOrPut(arena, t.path.ptr);
        if (entry.found_existing) return error.BadUiBinary;
        entry.value_ptr.* = t;
    }
    var previous_name: []const u8 = "";
    var root: u32 = 0;
    var ancestors: std.ArrayList(u32) = .empty;
    defer ancestors.deinit(arena);
    for (model.documents) |d| {
        if (std.mem.order(u8, previous_name, d.name) != .lt or
            (d.base != null and d.kind != .component)) return error.BadUiBinary;
        previous_name = d.name;
        if (d.canvas) |canvas| for (canvas) |extent| {
            if (!std.math.isFinite(extent) or extent <= 0) return error.BadUiBinary;
        };
        if (!d.scaler.valid()) return error.BadUiBinary;
        try validateDocument(arena, d, textures, strings);
        if (d.root != root or root >= model.nodes.len or !componentIndex(model, d.base)) return error.BadUiBinary;
        if (model.nodes[root].local.mount.len != 0 or (d.base != null and model.nodes[root].component != null))
            return error.BadUiBinary;
        const end = model.nodes[root].end;
        if (end <= root or end > model.nodes.len) return error.BadUiBinary;
        for (model.nodes[root..end], root..) |n, i| {
            while (ancestors.getLastOrNull() == @as(u32, @intCast(i))) _ = ancestors.pop();
            if (n.end <= i or n.end > (ancestors.getLastOrNull() orelse end) or !componentIndex(model, n.component))
                return error.BadUiBinary;
            const texture = if (schema.property(n.local, .tex)) |tex| textures.get(tex.string.ptr) else null;
            try validateNode(n.local, n.component != null or (i == root and d.base != null), texture, .{ .textures = textures, .strings = strings }, 0, null);
            try validatePatches(n.local.overrides, textures, strings);
            if (n.end > i + 1) try ancestors.append(arena, n.end);
        }
        ancestors.clearRetainingCapacity();
        root = end;
    }
    if (root != model.nodes.len) return error.BadUiBinary;
    try validateMaterials(model);
    const bad_edges = try cycles(arena, model);
    defer arena.free(bad_edges);
    if (bad_edges.len != 0) return error.BadUiBinary;
    _ = try countInstances(graph_allocator, model, null, null);
    try checkGraph(graph_allocator, model, .{ .decoded = textures }, decoded_size, .{ .sink = null });
    try validateClips(arena, graph_allocator, model);
}

/// The v13 material records: presets in range, and nodes pointing at presets and blocks that exist.
fn validateMaterials(model: Model) ReadError!void {
    if (model.materials.len > std.math.maxInt(u16)) return error.BadUiBinary;
    for (model.materials) |m| {
        if (m.name.len == 0 or m.shader.len == 0 or m.size > 64 or m.size % 4 != 0 or m.pad > 16) return error.BadUiBinary;
        if (m.texture != no_index and m.texture >= model.textures.len) return error.BadUiBinary;
        // u64 sums: a forged offset near the top of u32 must not wrap past the size check.
        if (m.node_size != no_index and (m.node_size % 4 != 0 or @as(u64, m.node_size) + 8 > m.size)) return error.BadUiBinary;
        if (m.time != no_index and (m.time % 4 != 0 or @as(u64, m.time) + 4 > m.size)) return error.BadUiBinary;
    }
    for (model.nodes) |n| {
        if (n.material == no_index) {
            if (n.material_block != no_index) return error.BadUiBinary;
            continue;
        }
        if (n.material >= model.materials.len) return error.BadUiBinary;
        // The bake puts a material only on a node with a sprite, a nine-slice or text to draw it on.
        if (n.local.sprite == null and n.local.nine == null and n.local.text == null) return error.BadUiBinary;
        if (n.material_block != no_index and n.material_block >= model.material_blocks.len) return error.BadUiBinary;
    }
}

/// The v13 clip records: every range in bounds and owned by one parent in order, indices pointing where they may, blocks
/// and keys inside their clip and sorted, and the values each block kind needs.
fn validateClips(arena: Allocator, graph_allocator: Allocator, model: Model) ReadError!void {
    var names: StringMap(void) = .empty;
    defer names.deinit(arena);
    var next: Cursors = .{};
    var first_clip: u64 = 0;
    var instances: usize = 0;
    for (model.documents, 0..) |d, i| {
        for ([_][]const []const u8{ d.clip_names, d.events }) |list| {
            names.clearRetainingCapacity();
            for (list) |name| {
                if (name.len == 0 or (try names.getOrPut(arena, name.ptr)).found_existing) return error.BadUiBinary;
            }
        }
        if (d.first_clip != first_clip) return error.BadUiBinary;
        const end = first_clip + d.clip_names.len;
        if (end > model.clips.len) return error.BadUiBinary;
        if (d.clip_names.len != 0) {
            instances += try countInstances(graph_allocator, model, @intCast(i), null);
            if (instances > clipInstanceBudget(model)) return error.BadUiBinary;
            // Node-dependent rules are checked here, on an instance of the document, so a player checks nothing per frame.
            var t = tree.Tree.initDocument(graph_allocator, model, @intCast(i), null, null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadUiBinary,
            };
            defer t.deinit();
            const scope: ClipScope = .{ .first = d.first_clip, .end = @intCast(end), .nodes = t.nodes[0..t.static_count], .events = d.events.len };
            for (model.clips[d.first_clip..@intCast(end)], d.first_clip..) |clip, index| try validateClip(model, clip, @intCast(index), scope, &next);
        }
        first_clip = end;
    }
    if (first_clip != model.clips.len or next.tracks != model.tracks.len or next.blocks != model.blocks.len or
        next.keys != model.clip_keys.len or next.pivots != model.pivots.len) return error.BadUiBinary;
    var curve_key: u64 = 0;
    for (model.curves) |curve| {
        if (curve.keys.start != curve_key or curve.keys.len == 0 or curve.keys.end() > model.curve_keys.len) return error.BadUiBinary;
        curve_key = curve.keys.end();
        (motion.Curve{ .keys = curve.keys.of(motion.Key, model.curve_keys) }).validate() catch return error.BadUiBinary;
    }
    if (curve_key != model.curve_keys.len) return error.BadUiBinary;
}

const Cursors = struct { tracks: u64 = 0, blocks: u64 = 0, keys: u64 = 0, pivots: u64 = 0 };
const ClipScope = struct { first: u32, end: u32, nodes: []const tree.Node, events: usize };

/// A range that starts where the previous one of its kind ended and fits in `len` items.
fn nextRange(cursor: *u64, r: Range, len: usize) ReadError!void {
    if (r.start != cursor.* or r.end() > len) return error.BadUiBinary;
    cursor.* = r.end();
}

fn validateClip(model: Model, clip: Clip, index: u32, scope: ClipScope, next: *Cursors) ReadError!void {
    if (!(std.math.isFinite(clip.length) and clip.length > 0)) return error.BadUiBinary;
    for ([_]u32{ clip.then, clip.reduced }) |ref| {
        if (ref != no_index and (ref < scope.first or ref >= scope.end)) return error.BadUiBinary;
    }
    if (clip.loop and clip.then != no_index) return error.BadUiBinary;
    if (clip.reduced != no_index and (clip.reduced == index or model.clips[clip.reduced].reduced != no_index)) return error.BadUiBinary;
    try nextRange(&next.tracks, clip.tracks, model.tracks.len);
    try nextRange(&next.keys, clip.keys, model.clip_keys.len);
    try nextRange(&next.pivots, clip.pivots, model.pivots.len);
    const tracks = clip.tracks.of(Track, model.tracks);
    for (tracks, 0..) |track, i| {
        if (track.node >= scope.nodes.len or track.blocks.len == 0) return error.BadUiBinary;
        if (track.target == .material) {
            const param = MaterialParam.of(track.param) orelse return error.BadUiBinary;
            const material = scope.nodes[track.node].material;
            if (material == 0 or param.offset + 4 * @as(u32, param.lanes) > model.materials[material - 1].size) return error.BadUiBinary;
        } else if (track.param != 0 or track.target.missing(scope.nodes[track.node].p) != null) return error.BadUiBinary;
        // Sorted by node then target (material parameters by offset), and no two tracks of one node write the same value.
        var k = i;
        while (k > 0 and tracks[k - 1].node == track.node) {
            k -= 1;
            const other = tracks[k];
            if (other.target == .material and track.target == .material) {
                const a = MaterialParam.of(other.param).?;
                const b = MaterialParam.of(track.param).?;
                if (a.offset + 4 * @as(u32, a.lanes) > b.offset) return error.BadUiBinary;
            } else if (@intFromEnum(other.target) >= @intFromEnum(track.target) or other.target.channels() & track.target.channels() != 0)
                return error.BadUiBinary;
        }
        if (i != 0 and tracks[i - 1].node > track.node) return error.BadUiBinary;
        try nextRange(&next.blocks, track.blocks, model.blocks.len);
        var last_tween: ?Block = null;
        var start: f32 = 0;
        for (track.blocks.of(Block, model.blocks)) |block| {
            if (!(block.start >= start) or !(block.duration >= 0) or !(block.start + block.duration <= clip.length)) return error.BadUiBinary;
            start = block.start;
            try validateBlock(model, track, block, last_tween == null);
            if (block.kind != .tween) continue;
            if (last_tween) |prev| if (!(block.start > prev.start) or block.start < prev.start + prev.duration) return error.BadUiBinary;
            last_tween = block;
        }
    }
    var time: f32 = 0;
    for (clip.keys.of(ClipKey, model.clip_keys)) |key| {
        if (!(key.time >= time) or key.time > clip.length or key.event >= scope.events) return error.BadUiBinary;
        if (key.burst != no_index) {
            if (key.burst >= scope.nodes.len) return error.BadUiBinary;
            const particles = scope.nodes[key.burst].p.particles orelse return error.BadUiBinary;
            if (particles.play) return error.BadUiBinary;
        }
        time = key.time;
    }
    for (clip.pivots.of(Pivot, model.pivots), 0..) |pivot, i| {
        if (pivot.node >= scope.nodes.len or (i != 0 and model.pivots[clip.pivots.start + i - 1].node >= pivot.node)) return error.BadUiBinary;
        if (!std.math.isFinite(pivot.pivot[0]) or !std.math.isFinite(pivot.pivot[1])) return error.BadUiBinary;
    }
}

/// The rules the baker checks on a block's own fields, so a loaded block can be played without checks. What the compact
/// record cannot hold (`Decoder.block`: values past the track's lanes, fields a kind does not use, a step's `from`, a
/// capturing tween's `from`, non-finite numbers) is asserted.
fn validateBlock(model: Model, track: Track, block: Block, first_tween: bool) ReadError!void {
    const target = track.target;
    const used = blockLanes(track).?;
    for ([_][4]f32{ block.from, block.to }) |lanes| for (lanes[used..]) |v| std.debug.assert(v == 0);
    for (block.to[0..used]) |v| std.debug.assert(std.math.isFinite(v));
    const flag = target.valueKind() == .boolean;
    if (block.kind != .tween and (target == .tint or flag)) return error.BadUiBinary;
    switch (block.kind) {
        .tween => {
            if (std.enums.tagName(motion.Ease, block.ease) == null or block.ease == .unset) return error.BadUiBinary;
            if ((block.ease == .custom_curve) != (block.curve != no_index) or (block.curve != no_index and block.curve >= model.curves.len))
                return error.BadUiBinary;
            if (block.capture and !first_tween) return error.BadUiBinary;
            std.debug.assert(block.hz == 0 and block.decay == 0 and block.seed == 0);
            if (block.fade != .none) return error.BadUiBinary;
            if (!target.validLanes(block.to)) return error.BadUiBinary;
            // A step jumps to `to`; a capturing tween's `from` is read at play.
            if (block.duration == 0) {
                std.debug.assert(std.meta.eql(block.from, block.to));
                if (block.capture or block.ease != .linear) return error.BadUiBinary;
            } else if (flag) {
                return error.BadUiBinary;
            } else if (block.capture) {
                for (block.from) |v| std.debug.assert(v == 0);
            } else if (!target.validLanes(block.from)) return error.BadUiBinary;
        },
        .ring, .shake, .wobble => {
            if (!(block.duration > 0) or !(block.hz > 0) or block.capture or block.ease != .unset) return error.BadUiBinary;
            std.debug.assert(block.curve == no_index and std.math.isFinite(block.hz));
            for (block.from) |v| std.debug.assert(v == 0);
            if (block.kind == .ring and !(block.decay > 0)) return error.BadUiBinary;
            std.debug.assert(block.kind == .ring or block.decay == 0);
            std.debug.assert(block.kind == .shake or block.seed == 0);
            if (block.kind != .wobble and block.fade != .none) return error.BadUiBinary;
        },
    }
}

fn validateDocument(arena: Allocator, d: Document, textures: StringMap(Texture), strings: StringTable) ReadError!void {
    var names: StringMap(void) = .empty;
    defer names.deinit(arena);
    for (d.exposes) |x| {
        if (x.name.len == 0 or (try names.getOrPut(arena, x.name.ptr)).found_existing or
            !validAddress(x.node, x.prop, x.category, strings)) return error.BadUiBinary;
    }
    names.clearRetainingCapacity();
    for (d.behaviors) |name| {
        if (name.len == 0 or (try names.getOrPut(arena, name.ptr)).found_existing) return error.BadUiBinary;
    }
    names.clearRetainingCapacity();
    var states: StringMap(void) = .empty;
    defer states.deinit(arena);
    for (d.states) |category| {
        if (schema.eql(category.name, "none") or
            (try names.getOrPut(arena, category.name.ptr)).found_existing) return error.BadUiBinary;
        states.clearRetainingCapacity();
        if (category.transition) |t| if (!validTransition(d, t)) return error.BadUiBinary;
        for (category.states) |state| {
            if (state.name.len == 0 or (try states.getOrPut(arena, state.name.ptr)).found_existing)
                return error.BadUiBinary;
            if (state.transition) |t| if (!validTransition(d, t)) return error.BadUiBinary;
            try validatePatches(state.set, textures, strings);
            for (state.reset) |reset| {
                if (reset.prop == .state or !validAddress(reset.node, reset.prop, "", strings)) return error.BadUiBinary;
            }
        }
    }
}

/// A transition's clip names a clip of the document that declares it.
fn validTransition(d: Document, t: schema.Transition) bool {
    if (!t.valid()) return false;
    if (t.clip.len == 0) return true;
    for (d.clip_names) |name| if (schema.eql(name, t.clip)) return true;
    return false;
}

fn validAddress(path: []const u8, prop: schema.Property, category: []const u8, strings: StringTable) bool {
    if (prop == .state) {
        if (schema.eql(category, "none")) return false;
    } else if (category.len != 0) return false;
    return path.len == 0 or strings.get(path).path;
}

fn validValue(prop: schema.Property, value: schema.Value, textures: StringMap(Texture), strings: StringTable) bool {
    if (value != schema.propertyType(prop)) return false;
    return switch (prop) {
        .tex => value.string.len == 0 or textures.contains(value.string.ptr),
        .tint => value.string.len == 7 and value.string[0] == '#' and blk: {
            for (value.string[1..]) |digit| {
                if (!std.ascii.isDigit(digit) and (digit < 'A' or digit > 'F')) break :blk false;
            }
            break :blk true;
        },
        .style => value.string.len != 0,
        .font_file => if (value.font_file) |path| path.len != 0 and strings.get(path).asset else true,
        .text => switch (value.text) {
            .literal => true,
            .key => |key| key.len != 0,
            .baked_rich => |rich| if (rich.key) |key| key.len != 0 else true,
            .rich, .rich_key => false,
        },
        else => schema.validValue(prop, value),
    };
}

fn validatePatches(patches: []const schema.Patch, textures: StringMap(Texture), strings: StringTable) ReadError!void {
    for (patches) |p| {
        if (!validAddress(p.node, p.prop, "", strings) or !validValue(p.prop, p.value, textures, strings)) return error.BadUiBinary;
    }
}

const WireValues = struct { textures: StringMap(Texture), strings: StringTable };

pub fn validateNode(n: schema.Node, inherits: bool, texture: ?Texture, wire: ?WireValues, scope: u32, sink: ?IssueSink) ReadError!void {
    const report: Report = .{ .site = .{ .scope = scope }, .sink = sink };
    if (!(if (wire) |w| n.name.len != 0 and w.strings.get(n.name).node_name else schema.nodeName(n.name)))
        try report.emit("name", null, "expected a nonempty node name without '/' or '.'");
    if (!(if (wire) |w| validAddress(n.mount, .x, "", w.strings) else schema.nodePath(n.mount)))
        try report.emit("mount", null, "invalid node path");
    if (inherits) {
        var local = n;
        local.overrides = &.{};
        local.state = &.{};
        local.dynamic = .{};
        if (!schema.equal(local, schema.Node{ .name = n.name, .mount = n.mount }))
            try report.emit("overrides", null, "inherited properties must be assigned through overrides");
    } else if (n.overrides.len != 0) try report.emit("overrides", null, "requires an instance or extended root");

    const renderables = @as(u8, @intFromBool(n.sprite != null)) + @intFromBool(n.nine != null) + @intFromBool(n.text != null);
    if (renderables > 1) try report.emit("", null, "only one of sprite, nine and text is allowed");
    const w_aspect = n.size.w == .aspect or n.size.w == .texture_aspect;
    const h_aspect = n.size.h == .aspect or n.size.h == .texture_aspect;
    if (w_aspect and h_aspect) try report.emit("size", null, "both axes depend on the other axis");
    if ((n.size.w == .texture_aspect or n.size.h == .texture_aspect) and n.sprite == null and n.nine == null)
        try report.emit(schema.nodeField(n, if (n.size.w == .texture_aspect) .w else .h), null, "texture aspect requires a sprite or nine-slice");
    if (!schema.boundsOrdered(n.min.w, n.max.w)) try report.emit("min.w", null, "exceeds max.w");
    if (!schema.boundsOrdered(n.min.h, n.max.h)) try report.emit("min.h", null, "exceeds max.h");
    if (n.text) |t| {
        if (t.shrink != null and t.wrap != .none)
            try report.emit("text.shrink", .shrink, "shrink requires wrap = .none");
    }
    if (n.particles) |particles| {
        if (particles.effect.len == 0 or !std.unicode.utf8ValidateSlice(particles.effect))
            try report.emit("particles.effect", null, "expected a nonempty effect id");
    }
    if ((n.flip_x or n.flip_y) and n.sprite == null and n.nine == null)
        try report.emit(if (n.flip_x) "flip_x" else "flip_y", null, "requires a sprite or nine-slice");
    if (n.fill) |fill| {
        if (n.sprite == null and n.nine == null) try report.emit("fill", null, "requires a sprite or nine-slice");
        if (!std.math.isFinite(fill.start_angle)) try report.emit("fill.start_angle", null, "expected a finite angle");
    }
    if (n.tile) |tile| {
        if (n.sprite == null) try report.emit("tile", null, "requires a sprite");
        if (!std.math.isFinite(tile.scale) or tile.scale <= 0) try report.emit("tile.scale", null, "expected a scale above 0");
    }
    for (std.enums.values(schema.Property)) |prop| {
        const v = schema.property(n, prop) orelse continue;
        const valid = if (wire) |w| validValue(prop, v, w.textures, w.strings) else switch (prop) {
            // The baker validates these while resolving the palette and assets.
            .tex, .tint, .font_file => true,
            else => schema.validValue(prop, v),
        };
        if (!valid) try report.emit(schema.nodeField(n, prop), prop, if (prop == .shrink)
            "min_scale must be in (0, 1]"
        else
            "invalid value");
    }
    if (texture) |t| {
        const region = schema.property(n, .region).?.region;
        const border = if (n.nine) |nine| nine.border else 0;
        if (schema.textureIssue(t.width, t.height, region, border, n.tile != null)) |issue| switch (issue) {
            .tiled_region => try report.emit(schema.nodeField(n, .region), null, "a tiled sprite repeats its whole texture and cannot use a region"),
            .region_outside_texture => try report.emit(schema.nodeField(n, .region), null, "region is outside the texture"),
            .border_exceeds_extent => try report.emit(schema.nodeField(n, .border), null, "twice the nine-slice border exceeds the smaller texture extent"),
        };
    }
    if (n.authored_defaults != 0) {
        const offset_bits = schema.propertyBit(.x) | schema.propertyBit(.y);
        const offset = n.authored_defaults & offset_bits;
        if (n.state.len == 0 or n.authored_defaults & ~schema.defaultPropertyBits(n) != 0 or
            (offset != 0 and offset != offset_bits))
            try report.emit("state", null, "invalid authored node defaults");
    }
    if (n.state.len != 0 and !schema.validValue(.state, .{ .state = n.state }))
        try report.emit("state", null, "invalid state selection; use .none for uncategorized states");
}

const AddressKey = struct {
    scope: u32,
    path: []const u8,
    prop: ?schema.Property = null,

    const Context = struct {
        pub fn hash(_: Context, key: AddressKey) u64 {
            const seed = @as(u64, key.scope) << 8 | if (key.prop) |prop| @as(u64, @backingInt(prop)) + 1 else 0;
            return std.hash.Wyhash.hash(seed, key.path);
        }

        pub fn eql(_: Context, a: AddressKey, b: AddressKey) bool {
            return a.scope == b.scope and a.prop == b.prop and schema.eql(a.path, b.path);
        }
    };

    fn Map(comptime T: type) type {
        return std.HashMapUnmanaged(AddressKey, T, Context, std.hash_map.default_max_load_percentage);
    }
};

const Definition = struct {
    path: []const u8,
    kind: enum(u8) { child, override, category, state },
    prop: ?schema.Property = null,
    state: []const u8 = "",

    fn weight(key: Definition) usize {
        return key.path.len +| key.state.len +| 1;
    }

    const Context = struct {
        pub fn hash(_: Context, key: Definition) u64 {
            var hasher = std.hash.Wyhash.init(@backingInt(key.kind));
            hasher.update(key.path);
            hasher.update(key.state);
            if (key.prop) |prop| hasher.update(&.{@backingInt(prop)});
            return hasher.final();
        }
        pub fn eql(_: Context, a: Definition, b: Definition) bool {
            return a.kind == b.kind and a.prop == b.prop and schema.eql(a.path, b.path) and schema.eql(a.state, b.state);
        }
    };
};

/// Each key has a timeline of definitions visible in the prototype forest's DFS order.
const InheritedIndex = struct {
    keys: std.HashMapUnmanaged(Definition, Timeline, Definition.Context, std.hash_map.default_max_load_percentage) = .empty,

    const Payload = union(enum) { child: u32, override: *const schema.Patch, state: *const schema.State, category: *const schema.Category };
    const Match = struct { scope: u32, payload: Payload };
    const Event = struct {
        stamp: u32,
        active: ?u32,
        match: ?Match,
    };
    const Timeline = struct {
        events: std.ArrayList(Event) = .empty,
        active: ?u32 = null,
    };

    fn enter(index: *InheritedIndex, a: Allocator, key: Definition, stamp: u32, match: Match) ReadError!void {
        const entry = try index.keys.getOrPut(a, key);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const timeline = entry.value_ptr;
        const active: u32 = @intCast(timeline.events.items.len);
        try timeline.events.append(a, .{ .stamp = stamp, .active = timeline.active, .match = match });
        timeline.active = active;
    }

    fn leave(index: *InheritedIndex, a: Allocator, key: Definition, stamp: u32) ReadError!void {
        const timeline = index.keys.getPtr(key).?;
        timeline.active = timeline.events.items[timeline.active.?].active;
        try timeline.events.append(a, .{
            .stamp = stamp,
            .active = null,
            .match = if (timeline.active) |active| timeline.events.items[active].match else null,
        });
    }

    fn get(index: InheritedIndex, key: Definition, stamp: u32) ?Match {
        const timeline = index.keys.get(key) orelse return null;
        const events = timeline.events.items;
        // A 32-bit stream can encode fewer than 2^32 events for any key.
        var lo: usize = 0;
        var hi: usize = events.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (events[mid].stamp <= stamp) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else events[lo - 1].match;
    }
};

const WorkBudget = struct {
    remaining: usize,
    exhausted: bool = false,

    fn spend(work: *WorkBudget, n: usize) bool {
        if (work.exhausted or n > work.remaining) {
            work.exhausted = true;
            return false;
        }
        work.remaining -= n;
        return true;
    }
};

/// Resolves named addresses against stored records without expanding any instances.
const Graph = struct {
    model: Model,
    roots: []?u32,
    longest_mount: []usize,
    stamps: []u32,
    terminal: []u32,
    child_keys: [][]const u8,
    override_lists: []Expansion,
    effective_overrides: [][]const schema.Patch,
    index: InheritedIndex = .{},
    override_index: InheritedIndex = .{},
    work: *WorkBudget,
    has_mounts: bool = false,

    fn template(g: Graph, index: u32) ?u32 {
        const reference = g.model.nodes[index].component orelse if (g.roots[index]) |d| g.model.documents[d].base else null;
        return if (reference) |d| g.model.documents[d].root else null;
    }

    const IndexPass = enum { addresses, overrides };

    fn definitions(g: *Graph, a: Allocator, scope: u32, stamp: u32, entering: bool, pass: IndexPass) ReadError!void {
        if (pass == .overrides) {
            for (g.effective_overrides[scope]) |*patch| {
                const key: Definition = .{ .kind = .override, .path = patch.node, .prop = patch.prop };
                try g.event(a, key, stamp, scope, .{ .override = patch }, entering);
            }
            return;
        }
        const node = g.model.nodes[scope];
        var child = scope + 1;
        while (child < node.end) : (child = g.model.nodes[child].end) {
            const key: Definition = .{ .kind = .child, .path = g.child_keys[child] };
            try g.event(a, key, stamp, scope, .{ .child = child }, entering);
        }
        if (g.roots[scope]) |doc| for (g.model.documents[doc].states) |*group| {
            try g.event(a, .{ .kind = .category, .path = group.name }, stamp, scope, .{ .category = group }, entering);
            for (group.states) |*state| {
                try g.event(a, .{ .kind = .state, .path = group.name, .state = state.name }, stamp, scope, .{ .state = state }, entering);
            }
        };
    }

    fn event(g: *Graph, a: Allocator, key: Definition, stamp: u32, scope: u32, payload: InheritedIndex.Payload, entering: bool) ReadError!void {
        if (!g.work.spend(key.weight())) return error.ValidationLimit;
        const index = if (key.kind == .override) &g.override_index else &g.index;
        if (entering)
            try index.enter(a, key, stamp, .{ .scope = scope, .payload = payload })
        else
            try index.leave(a, key, stamp);
    }

    fn indexDefinitions(g: *Graph, a: Allocator, pass: IndexPass, report: *Report) ReadError!void {
        const len = g.model.nodes.len;
        const first_child = try a.alloc(?u32, len);
        const next = try a.alloc(?u32, len);
        @memset(first_child, null);
        for (0..len) |i| {
            if (g.template(@intCast(i))) |parent| {
                next[i] = first_child[parent];
                first_child[parent] = @intCast(i);
            }
        }
        // The input graph has been checked for cycles, so each scope is visited once.
        var stamp: u32 = 0;
        for (0..len) |i| {
            if (g.template(@intCast(i)) != null) continue;
            var scope: u32 = @intCast(i);
            var entering = true;
            while (true) : (stamp += 1) {
                report.site = .{ .scope = scope, .kind = if (pass == .overrides) .override else .node };
                try g.definitions(a, scope, stamp, entering, pass);
                if (entering) {
                    g.stamps[scope] = stamp;
                    g.terminal[scope] = @intCast(i);
                    if (first_child[scope]) |child| {
                        g.longest_mount[child] = @max(g.longest_mount[child], g.longest_mount[scope]);
                        scope = child;
                        continue;
                    }
                    entering = false;
                } else {
                    if (scope == i) break;
                    const parent = g.template(scope).?;
                    if (next[scope]) |sibling| {
                        scope = sibling;
                        entering = true;
                    } else scope = parent;
                }
                if (entering) g.longest_mount[scope] = @max(g.longest_mount[scope], g.longest_mount[g.template(scope).?]);
            }
            stamp += 1;
        }
    }

    fn definitionAt(g: Graph, key: Definition, scope: u32) ?InheritedIndex.Match {
        if (!g.work.spend(key.weight())) return null;
        return (if (key.kind == .override) g.override_index else g.index).get(key, g.stamps[scope]);
    }

    const Child = struct { index: u32, scope: u32, tail: []const u8 };

    fn childAt(g: Graph, scope: u32, path: []const u8) ?Child {
        var offset: usize = 0;
        var best: ?Child = null;
        const last_mount_end = g.longest_mount[scope];
        while (true) {
            const search_end = if (offset == 0) path.len else @min(last_mount_end + 1, path.len);
            const end = std.mem.indexOfScalarPos(u8, path[0..search_end], offset, '/') orelse
                if (search_end == path.len) path.len else return best;
            if (g.definitionAt(.{ .kind = .child, .path = path[0..end] }, scope)) |match| {
                const child = match.payload.child;
                if (best == null or g.stamps[match.scope] > g.stamps[best.?.scope] or
                    (match.scope == best.?.scope and child < best.?.index))
                    best = .{ .index = child, .scope = match.scope, .tail = path[@min(end + 1, path.len)..] };
            }
            if (end >= last_mount_end or end == path.len or g.work.exhausted) return best;
            offset = end + 1;
        }
    }

    fn lookup(g: Graph, start: u32, path: []const u8) ?u32 {
        var scope = start;
        var tail = path;
        while (tail.len != 0) {
            const child = g.childAt(scope, tail) orelse return null;
            scope = child.index;
            tail = child.tail;
        }
        return scope;
    }

    fn property(g: Graph, start: u32, path: []const u8, prop: schema.Property, include_local: bool) ?schema.Value {
        var scope = start;
        var tail = path;
        var override_scope = if (include_local) start else g.template(start);
        while (true) {
            const child = if (tail.len == 0) null else g.childAt(scope, tail);
            if (override_scope) |from| {
                if (g.definitionAt(.{ .kind = .override, .path = tail, .prop = prop }, from)) |match| {
                    if (child == null or g.stamps[match.scope] >= g.stamps[child.?.scope]) return match.payload.override.value;
                }
            }
            const found = child orelse return if (tail.len == 0) schema.property(g.model.nodes[g.terminal[scope]].local, prop) else null;
            scope = found.index;
            tail = found.tail;
            override_scope = scope;
        }
    }

    fn address(g: Graph, start: u32, path: []const u8, prop: schema.Property, group: []const u8) bool {
        const scope = g.lookup(start, path) orelse return false;
        if (prop == .state)
            return g.definitionAt(.{ .kind = .category, .path = group }, scope) != null;
        if (prop == .gap) {
            const layout = g.property(start, path, .layout, true) orelse return false;
            return layout.layout != .free;
        }
        return schema.property(g.model.nodes[g.terminal[scope]].local, prop) != null;
    }

    const Expansion = struct {
        patches: []const schema.Patch,
        origins: []const usize = &.{},
        resets: []const schema.StateReset = &.{},

        fn origin(expansion: Expansion, index: usize) usize {
            return if (expansion.origins.len == 0) index else expansion.origins[index];
        }
    };

    const SelectedState = struct {
        path: []const u8,
        selection: schema.Selection,
    };

    const ExpansionFrame = struct {
        patches: []const schema.Patch,
        next_patch: usize = 0,
        next_selection: usize = 0,
        ordinary: bool = false,
        target: ?u32 = null,
        path: []const u8 = "",
        selected: ?SelectedState = null,
        origin: ?usize = null,
    };

    fn expansionLimit(g: Graph, a: Allocator, report: *Report, frames: anytype, selected: ?SelectedState) ReadError {
        if (report.sink == null) return error.ValidationLimit;
        var message: std.Io.Writer.Allocating = .init(a);
        defer message.deinit();
        const w = &message.writer;
        w.writeAll(if (g.work.exhausted)
            "state expansion exceeds the decoded-size graph validation budget"
        else
            "state expansion exceeds the expansion budget") catch return error.OutOfMemory;
        var separator: []const u8 = "; selection chain: ";
        for (frames) |frame| if (frame.selected) |step| {
            writeSelection(w, separator, step) catch return error.OutOfMemory;
            separator = " -> ";
        };
        if (selected) |step| writeSelection(w, separator, step) catch return error.OutOfMemory;
        report.emit("", null, message.written()) catch |err| return err;
        report.limit_reported = true;
        return error.ValidationLimit;
    }

    fn writeSelection(w: *std.Io.Writer, separator: []const u8, step: SelectedState) std.Io.Writer.Error!void {
        try w.print("{s}{s}[{s}={s}]", .{ separator, if (step.path.len == 0) "<root>" else step.path, step.selection.category, step.selection.name });
    }

    fn spendExpansion(g: Graph, remaining: *usize, cost: usize) bool {
        if (cost > remaining.* or !g.work.spend(cost)) return false;
        remaining.* -= cost;
        return true;
    }

    fn selectedState(g: Graph, target: u32, selection: schema.Selection) ?*const schema.State {
        const match = g.definitionAt(.{ .kind = .state, .path = selection.category, .state = selection.name }, target) orelse return null;
        return match.payload.state;
    }

    fn joinPath(a: Allocator, prefix: []const u8, path: []const u8) Allocator.Error![]const u8 {
        return if (path.len == 0) prefix else if (prefix.len == 0) path else std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, path });
    }

    fn stateFootprint(g: Graph, a: Allocator, scope: u32, patches: []const schema.Patch, work: *WorkBudget) ReadError![]const AddressKey {
        const Frame = struct { prefix: []const u8, patches: []const schema.Patch };
        var queue: std.ArrayList(Frame) = .empty;
        var seen: schema.SelectionKey.Set = .empty;
        var addresses: std.ArrayList(AddressKey) = .empty;
        try queue.append(a, .{ .prefix = "", .patches = patches });
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const frame = queue.items[cursor];
            for (frame.patches) |patch| {
                if (!work.spend(frame.prefix.len +| patch.node.len +| 1)) return error.ValidationLimit;
                const path = try joinPath(a, frame.prefix, patch.node);
                if (patch.prop != .state) {
                    try addresses.append(a, .{ .scope = scope, .path = path, .prop = patch.prop });
                    continue;
                }
                const target = g.lookup(scope, path) orelse return if (g.work.exhausted) error.ValidationLimit else error.BadUiBinary;
                for (patch.value.state) |selection| {
                    if (!work.spend(path.len +| selection.category.len +| 1)) return error.ValidationLimit;
                    const earlier = try seen.getOrPut(a, .{ .path = path, .category = selection.category });
                    if (earlier.found_existing) continue;
                    const key: Definition = .{ .kind = .category, .path = selection.category };
                    const category = g.definitionAt(key, target) orelse return if (g.work.exhausted) error.ValidationLimit else error.BadUiBinary;
                    // Selecting any nested state writes its category's complete footprint.
                    for (category.payload.category.states) |state| {
                        if (!work.spend(1)) return error.ValidationLimit;
                        try queue.append(a, .{ .prefix = path, .patches = state.set });
                    }
                }
            }
        }
        return addresses.items;
    }

    const ExpansionCost = struct {
        units: usize = 0,
        paths: usize = 0,

        fn add(cost: *ExpansionCost, child: ExpansionCost, prefix_len: usize) void {
            cost.units +|= child.units +| (child.paths *| prefix_len);
            cost.paths +|= child.paths;
        }
    };

    // Mounts can shadow a path spanning the selection boundary. Without them, the selected
    // element and state determine all nested targets, so repeated subtrees share a cost.
    fn checkExpansionCost(g: Graph, a: Allocator, scope: u32, patches: []const schema.Patch, remaining: usize, report: *Report) ReadError!void {
        if (g.has_mounts) return;
        const Key = struct { target: u32, patches: [*]const schema.Patch };
        const Frame = struct {
            scope: u32,
            patches: []const schema.Patch,
            index: usize = 0,
            next_selection: usize = 0,
            target: ?u32 = null,
            cost: ExpansionCost = .{},
            selected: ?SelectedState = null,
            origin: ?usize = null,
        };
        var memo: std.AutoHashMapUnmanaged(Key, ExpansionCost) = .empty;
        var active: std.AutoHashMapUnmanaged([*]const schema.Patch, void) = .empty;
        var frames: std.ArrayList(Frame) = .empty;
        try frames.append(a, .{ .scope = scope, .patches = patches });
        try active.put(a, patches.ptr, {});
        while (frames.items.len != 0) {
            const frame = &frames.items[frames.items.len - 1];
            if (frame.index == frame.patches.len) {
                const done = frames.pop().?;
                _ = active.remove(done.patches.ptr);
                if (done.selected) |step| {
                    try memo.put(a, .{ .target = done.scope, .patches = done.patches.ptr }, done.cost);
                    const parent = &frames.items[frames.items.len - 1];
                    parent.cost.add(done.cost, step.path.len);
                    if (parent.cost.units > remaining)
                        return g.expansionLimit(a, report, frames.items, step);
                }
                continue;
            }
            const patch = frame.patches[frame.index];
            report.site.patch = frame.origin orelse frame.index;
            if (frame.next_selection == 0) {
                frame.cost.units +|= patch.node.len +| 1;
                frame.cost.paths +|= 1;
            }
            if (patch.prop != .state or patch.value != .state or frame.next_selection == patch.value.state.len) {
                frame.index += 1;
                frame.next_selection = 0;
                if (frame.cost.units > remaining) return g.expansionLimit(a, report, frames.items, null);
                continue;
            }
            const selection = patch.value.state[frame.next_selection];
            const step: SelectedState = .{ .path = patch.node, .selection = selection };
            if (frame.next_selection == 0) frame.target = g.lookup(frame.scope, patch.node);
            frame.next_selection += 1;
            const child = if (frame.target) |target| g.selectedState(target, selection) else null;
            if (g.work.exhausted) return g.expansionLimit(a, report, frames.items, step);
            const selected = (child orelse return).set;
            frame.cost.units +|= selection.category.len +| selection.name.len +| 1;
            if (selected.len != 0) {
                if (active.contains(selected.ptr)) return;
                const key: Key = .{ .target = frame.target.?, .patches = selected.ptr };
                if (memo.get(key)) |cost| {
                    frame.cost.add(cost, patch.node.len);
                } else {
                    try active.put(a, selected.ptr, {});
                    try frames.append(a, .{ .scope = key.target, .patches = selected, .selected = step, .origin = report.site.patch });
                    continue;
                }
            }
            if (frame.cost.units > remaining) return g.expansionLimit(a, report, frames.items, step);
        }
    }

    fn expand(g: Graph, a: Allocator, scratch: Allocator, scope: u32, patches: []const schema.Patch, work: *usize, report: *Report) ReadError!Expansion {
        if (!hasSelector(patches)) return .{ .patches = patches };
        try g.checkExpansionCost(scratch, scope, patches, work.*, report);
        var expanded: std.ArrayList(schema.Patch) = .empty;
        var origins: std.ArrayList(usize) = .empty;
        var resets: std.ArrayList(schema.StateReset) = .empty;
        var frames: std.ArrayList(ExpansionFrame) = .empty;
        try frames.append(scratch, .{ .patches = patches });
        var active: std.AutoHashMapUnmanaged([*]const schema.Patch, void) = .empty;
        try active.put(scratch, patches.ptr, {});
        while (frames.items.len != 0) {
            const frame = &frames.items[frames.items.len - 1];
            if (frame.next_patch == frame.patches.len) {
                if (!frame.ordinary) {
                    frame.ordinary = true;
                    frame.next_patch = 0;
                } else {
                    _ = active.remove(frame.patches.ptr);
                    _ = frames.pop();
                }
                continue;
            }
            var patch = frame.patches[frame.next_patch];
            const selector = patch.prop == .state and patch.value == .state;
            if (selector == frame.ordinary) {
                frame.next_patch += 1;
                continue;
            }
            const origin = frame.origin orelse frame.next_patch;
            report.site.patch = origin;
            const prefix = if (frame.selected) |step| step.path else "";
            if (frame.next_selection == 0) {
                if (!g.spendExpansion(work, prefix.len +| patch.node.len +| 1))
                    return g.expansionLimit(scratch, report, frames.items, if (selector and patch.value.state.len != 0)
                        .{ .path = patch.node, .selection = patch.value.state[0] }
                    else
                        null);
                frame.path = try joinPath(a, prefix, patch.node);
                if (selector) frame.target = g.lookup(scope, frame.path);
            }
            if (selector and frame.next_selection < patch.value.state.len) {
                const step: SelectedState = .{ .path = frame.path, .selection = patch.value.state[frame.next_selection] };
                frame.next_selection += 1;
                if (!g.spendExpansion(work, step.selection.category.len +| step.selection.name.len +| 1))
                    return g.expansionLimit(scratch, report, frames.items, step);
                const found = if (frame.target) |target| g.selectedState(target, step.selection) else null;
                if (g.work.exhausted) return g.expansionLimit(scratch, report, frames.items, step);
                if (found) |state| {
                    for (state.reset) |reset| {
                        if (!g.spendExpansion(work, frame.path.len +| reset.node.len +| 1))
                            return g.expansionLimit(scratch, report, frames.items, step);
                        const path = try joinPath(a, frame.path, reset.node);
                        try resets.append(a, .{ .node = path, .prop = reset.prop });
                    }
                    const selected = state.set;
                    if (selected.len == 0) continue;
                    if ((try active.getOrPut(scratch, selected.ptr)).found_existing) {
                        try report.emit(step.path, .state, "cyclic state selection");
                        continue;
                    }
                    try frames.append(scratch, .{ .patches = selected, .selected = step, .origin = origin });
                } else try report.emitSelection(step.path, step.selection, frame.origin != null, "unknown state or state target");
                continue;
            }
            frame.next_selection = 0;
            frame.next_patch += 1;
            if (selector) continue;
            patch.node = frame.path;
            try expanded.append(a, patch);
            if (report.sink != null) try origins.append(a, origin);
        }
        return .{ .patches = expanded.items, .origins = origins.items, .resets = resets.items };
    }

    fn applyNodeFields(a: Allocator, node: schema.Node, expansion: Expansion) Allocator.Error!Expansion {
        const defaults = schema.defaultPropertyBits(node) & ~node.authored_defaults;
        var touched: u64 = 0;
        for (expansion.patches) |p| {
            if (p.node.len == 0) touched |= schema.propertyBit(p.prop);
        }
        var replay: [schema.property_count]schema.Patch = undefined;
        var count: usize = 0;
        for (std.enums.values(schema.Property)) |prop| {
            if ((touched & ~defaults) & schema.propertyBit(prop) == 0) continue;
            if (schema.property(node, prop)) |value| {
                replay[count] = .{ .prop = prop, .value = value };
                count += 1;
            }
        }
        if (count == 0) return expansion;
        const patches = try a.alloc(schema.Patch, expansion.patches.len + count);
        @memcpy(patches[0..expansion.patches.len], expansion.patches);
        @memcpy(patches[expansion.patches.len..], replay[0..count]);
        if (expansion.origins.len == 0) return .{ .patches = patches, .resets = expansion.resets };
        const origins = try a.alloc(usize, patches.len);
        @memcpy(origins[0..expansion.origins.len], expansion.origins);
        @memset(origins[expansion.origins.len..], 0);
        return .{ .patches = patches, .origins = origins, .resets = expansion.resets };
    }

    fn uniqueSelections(g: Graph, a: Allocator, seen: *schema.SelectionKey.Set, patches: []const schema.Patch, report: *Report) ReadError!void {
        seen.clearRetainingCapacity();
        for (patches, 0..) |patch, i| {
            if (patch.prop != .state or patch.value != .state) continue;
            report.site.patch = i;
            for (patch.value.state) |selection| {
                if (!g.work.spend(patch.node.len +| selection.category.len +| 1)) return error.ValidationLimit;
                const key: schema.SelectionKey = .{ .path = patch.node, .category = selection.category };
                if ((try seen.getOrPut(a, key)).found_existing) try report.emitSelection(patch.node, selection, false, "duplicate state selection");
            }
        }
    }

    fn indexOverrides(g: *Graph, a: Allocator, temp: *std.heap.ArenaAllocator, work: *usize, report: *Report) ReadError!void {
        var last: AddressKey.Map(usize) = .empty;
        var selections: schema.SelectionKey.Set = .empty;
        for (g.model.nodes, 0..) |n, i| {
            const scope: u32 = @intCast(i);
            report.site = .{ .scope = scope, .kind = .override };
            const patches = if (n.local.state.len != 0) blk: {
                const combined = try a.alloc(schema.Patch, n.local.overrides.len + 1);
                combined[0] = .{ .prop = .state, .value = .{ .state = n.local.state } };
                @memcpy(combined[1..], n.local.overrides);
                break :blk combined;
            } else n.local.overrides;
            try g.uniqueSelections(a, &selections, patches, report);
            last.clearRetainingCapacity();
            for (patches, 0..) |p, patch_index| {
                if (p.prop == .state) continue;
                report.site.patch = patch_index;
                if (!g.work.spend(p.node.len +| 1)) return error.ValidationLimit;
                const entry = try last.getOrPut(a, .{ .scope = scope, .path = p.node, .prop = p.prop });
                if (entry.found_existing) try report.emit(p.node, p.prop, "duplicate override");
                entry.value_ptr.* = patch_index;
            }
            var expanded = try g.expand(a, temp.allocator(), scope, patches, work, report);
            if (n.local.state.len != 0 and g.template(scope) == null)
                expanded = try applyNodeFields(a, n.local, expanded);
            _ = temp.reset(.retain_capacity);
            g.override_lists[i] = expanded;
            last.clearRetainingCapacity();
            for (expanded.patches, 0..) |p, patch_index| {
                if (p.value != schema.propertyType(p.prop) or p.prop == .state) continue;
                try last.put(a, .{ .scope = scope, .path = p.node, .prop = p.prop }, patch_index);
            }
            if (last.count() == expanded.patches.len) {
                g.effective_overrides[i] = expanded.patches;
            } else {
                const effective = try a.alloc(schema.Patch, last.count());
                var entries = last.valueIterator();
                for (effective) |*p| p.* = expanded.patches[entries.next().?.*];
                g.effective_overrides[i] = effective;
            }
        }
        try g.indexDefinitions(a, .overrides, report);
    }

    fn checkPatches(g: Graph, a: Allocator, textures: TextureLookup, expansion: Expansion, resets: []const schema.StateReset, report: *Report) ReadError!void {
        const scope = report.site.scope;
        const include_local = report.site.kind == .state;
        const Update = struct { patch: *const schema.Patch, origin: usize };
        var updates: AddressKey.Map(Update) = .empty;
        var reset_groups: schema.SelectionKey.Set = .empty;
        for ([_][]const schema.StateReset{ resets, expansion.resets }) |list| for (list) |reset| {
            const group = schema.StateConstraint.forProperty(reset.prop) orelse continue;
            try reset_groups.put(a, .{ .path = reset.node, .category = @tagName(group) }, {});
        };
        if (reset_groups.count() != 0) {
            if (report.runtime_checks) |checks| checks[scope] = true;
        }
        for (expansion.patches, 0..) |*p, i| {
            const path = p.node;
            report.site.patch = expansion.origin(i);
            if (!g.work.spend(path.len +| 1)) return error.ValidationLimit;
            if (p.prop != .gap and !g.address(scope, path, p.prop, "")) {
                if (g.work.exhausted) return error.ValidationLimit;
                try report.emit(path, p.prop, "patch targets a missing node or property");
                continue;
            }
            if (p.value != schema.propertyType(p.prop)) continue;
            if (p.value == .size and p.value.size == .texture_aspect and !g.address(scope, path, .tex, "")) {
                if (g.work.exhausted) return error.ValidationLimit;
                try report.emit(path, p.prop, "texture aspect requires a sprite or nine-slice");
            }
            switch (p.prop) {
                .w, .h, .min_w, .min_h, .max_w, .max_h, .tex, .region, .border, .layout, .shrink, .wrap => {
                    try updates.put(a, .{ .scope = scope, .path = path, .prop = p.prop }, .{ .patch = p, .origin = report.site.patch.? });
                },
                .gap => {
                    if (reset_groups.contains(.{ .path = path, .category = @tagName(schema.StateConstraint.stack) })) continue;
                    const layout = g.updated(updates, scope, path, .layout, include_local);
                    if (g.work.exhausted) return error.ValidationLimit;
                    if (layout == null or layout.?.layout == .free) try report.emit(path, .gap, "gap requires an active stack layout");
                },
                else => {},
            }
        }
        var iter = updates.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const path = key.path;
            const prop = key.prop.?;
            report.site.patch = entry.value_ptr.origin;
            const group = schema.StateConstraint.forProperty(prop).?;
            // These combinations depend on the instantiated defaults checked by the baker and tree.
            if (reset_groups.contains(.{ .path = path, .category = @tagName(group) })) continue;
            switch (prop) {
                .w, .h => {
                    if (prop == .w and updates.contains(.{ .scope = scope, .path = path, .prop = .h })) continue;
                    const width = g.updated(updates, scope, path, .w, include_local);
                    const height = g.updated(updates, scope, path, .h, include_local);
                    if (g.work.exhausted) return error.ValidationLimit;
                    const w = (width orelse continue).size;
                    const h = (height orelse continue).size;
                    if ((w == .aspect or w == .texture_aspect) and (h == .aspect or h == .texture_aspect))
                        try report.emit(path, prop, "both axes depend on the other axis");
                },
                .min_w, .max_w, .min_h, .max_h => {
                    const width = prop == .min_w or prop == .max_w;
                    const min = if (width) schema.Property.min_w else .min_h;
                    const max = if (width) schema.Property.max_w else .max_h;
                    if (prop == min and updates.contains(.{ .scope = scope, .path = path, .prop = max })) continue;
                    const lo = g.updated(updates, scope, path, min, include_local);
                    const hi = g.updated(updates, scope, path, max, include_local);
                    if (g.work.exhausted) return error.ValidationLimit;
                    if (!schema.boundsOrdered(if (lo) |v| v.limit else null, if (hi) |v| v.limit else null))
                        try report.emit(path, prop, if (width) "min_w exceeds max_w" else "min_h exceeds max_h");
                },
                .tex, .region, .border => {
                    // Check texture geometry once per target, even when several inputs changed.
                    if (prop != .region and updates.contains(.{ .scope = scope, .path = path, .prop = .region })) continue;
                    if (prop == .tex and updates.contains(.{ .scope = scope, .path = path, .prop = .border })) continue;
                    const tex = g.updated(updates, scope, path, .tex, include_local);
                    if (g.work.exhausted) return error.ValidationLimit;
                    const texture_path = (tex orelse continue).string;
                    if (!g.work.spend(texture_path.len +| 1)) return error.ValidationLimit;
                    const t = textures.get(texture_path) orelse continue;
                    const region = g.updated(updates, scope, path, .region, include_local);
                    const border = g.updated(updates, scope, path, .border, include_local);
                    const tiled = g.updated(updates, scope, path, .tile_offset, include_local) != null;
                    if (g.work.exhausted) return error.ValidationLimit;
                    if (schema.textureIssue(t.width, t.height, if (region) |v| v.region else null, if (border) |v| v.number else 0, tiled)) |issue|
                        try report.emit(path, prop, switch (issue) {
                            .tiled_region => "a tiled sprite repeats its whole texture and cannot use a region",
                            .region_outside_texture => "region is outside the texture",
                            .border_exceeds_extent => "twice the nine-slice border exceeds the smaller texture extent",
                        });
                },
                .shrink, .wrap => {
                    if (prop == .wrap and updates.contains(.{ .scope = scope, .path = path, .prop = .shrink })) continue;
                    const shrink = g.updated(updates, scope, path, .shrink, include_local);
                    const wrap = g.updated(updates, scope, path, .wrap, include_local);
                    if (g.work.exhausted) return error.ValidationLimit;
                    if (shrink != null and shrink.?.shrink != null and wrap != null and wrap.?.wrap != .none)
                        try report.emit(path, prop, "shrink requires wrap = .none");
                },
                .layout => {},
                else => unreachable,
            }
        }
    }

    fn updated(g: Graph, updates: anytype, scope: u32, path: []const u8, prop: schema.Property, is_state: bool) ?schema.Value {
        return if (updates.get(.{ .scope = scope, .path = path, .prop = prop })) |value| value.patch.value else g.property(scope, path, prop, is_state);
    }
};

const TextureLookup = union(enum) {
    decoded: StringMap(Texture),
    baked: std.StringHashMapUnmanaged(Texture),

    fn get(table: TextureLookup, path: []const u8) ?Texture {
        return switch (table) {
            .decoded => |texture| if (path.len == 0) null else texture.get(path.ptr),
            .baked => |texture| texture.get(path),
        };
    }
};

fn indexGraph(a: Allocator, model: Model, work: *WorkBudget, report: *Report) ReadError!Graph {
    const len = model.nodes.len;
    var g: Graph = .{
        .model = model,
        .roots = try a.alloc(?u32, len),
        .longest_mount = try a.alloc(usize, len),
        .stamps = try a.alloc(u32, len),
        .terminal = try a.alloc(u32, len),
        .child_keys = try a.alloc([]const u8, len),
        .override_lists = try a.alloc(Graph.Expansion, len),
        .effective_overrides = try a.alloc([]const schema.Patch, len),
        .work = work,
    };
    @memset(g.roots, null);
    @memset(g.longest_mount, 0);
    for (model.documents, 0..) |d, i| g.roots[d.root] = @intCast(i);
    for (model.nodes, 0..) |n, i| {
        const scope: u32 = @intCast(i);
        var child = scope + 1;
        while (child < n.end) : (child = model.nodes[child].end) {
            const local = model.nodes[child].local;
            report.site = .{ .scope = child, .kind = .mount };
            if (!work.spend(local.name.len +| local.mount.len +| 1)) return error.ValidationLimit;
            g.child_keys[child] = if (local.mount.len == 0) local.name else try std.fmt.allocPrint(a, "{s}/{s}", .{ local.mount, local.name });
            if (local.mount.len != 0) {
                g.has_mounts = true;
                g.longest_mount[scope] = @max(g.longest_mount[scope], g.child_keys[child].len);
            }
        }
    }
    try g.indexDefinitions(a, .addresses, report);
    return g;
}

pub const Issue = struct {
    site: Site,
    path: []const u8,
    property: ?schema.Property = null,
    selection: ?schema.Selection = null,
    nested: bool = false,
    message: []const u8,

    pub const Site = struct {
        scope: u32 = 0,
        kind: enum { node, mount, child, exposure, category, override, state } = .node,
        name: []const u8 = "",
        category: []const u8 = "",
        patch: ?usize = null,
    };
};

pub const IssueSink = struct {
    context: *anyopaque,
    report: *const fn (*anyopaque, Issue) Allocator.Error!void,
};

const Report = struct {
    site: Issue.Site = .{},
    sink: ?IssueSink,
    limit_reported: bool = false,
    runtime_checks: ?[]bool = null,

    fn emit(report: Report, path: []const u8, property: ?schema.Property, message: []const u8) ReadError!void {
        const sink = report.sink orelse return error.BadUiBinary;
        try sink.report(sink.context, .{ .site = report.site, .path = path, .property = property, .message = message });
    }

    fn emitSelection(report: Report, path: []const u8, selection: schema.Selection, nested: bool, message: []const u8) ReadError!void {
        const sink = report.sink orelse return error.BadUiBinary;
        try sink.report(sink.context, .{ .site = report.site, .path = path, .selection = selection, .nested = nested, .message = message });
    }
};

/// The reader and baker use the same graph checks and work budget. The baker supplies source locations.
pub fn checkBaked(gpa: Allocator, model: Model, sink: IssueSink, runtime_checks: []bool) ReadError!void {
    _ = countInstances(gpa, model, null, sink) catch |err| switch (err) {
        error.ValidationLimit => return,
        else => return err,
    };
    var sizing: DecodedSize = .{ .wire_version = wireVersion(model) };
    encodeValue(&sizing, model) catch return error.BadUiBinary;
    var textures: std.StringHashMapUnmanaged(Texture) = .empty;
    defer textures.deinit(gpa);
    for (model.textures) |t| try textures.put(gpa, t.path, t);
    try checkGraph(gpa, model, .{ .baked = textures }, sizing.bytes, .{ .sink = sink, .runtime_checks = runtime_checks });
}

/// Normalize effective categories while leaving the source documents untouched.
pub fn bakeStateDefaults(gpa: Allocator, output: Allocator, model: Model, sink: IssueSink) ReadError!void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var group = std.heap.ArenaAllocator.init(gpa);
    defer group.deinit();
    var sizing: DecodedSize = .{ .wire_version = wireVersion(model) };
    encodeValue(&sizing, model) catch return error.BadUiBinary;
    var budget: WorkBudget = .{ .remaining = sizing.bytes *| 128 };
    var defaults_budget: WorkBudget = .{ .remaining = patchWork(model) };
    try inheritCategoryStates(scratch.allocator(), output, model, sink, &defaults_budget);
    var report: Report = .{ .sink = null };
    const g = try indexGraph(scratch.allocator(), model, &budget, &report);
    for (model.documents) |d| for (d.states) |category| {
        if (category.states.len < 2) continue;
        const a = group.allocator();
        const maps = try a.alloc(AddressKey.Map(void), category.states.len);
        @memset(maps, .empty);
        var all: AddressKey.Map(void) = .empty;
        var order: std.ArrayList(AddressKey) = .empty;
        var cost: usize = 0;
        for (category.states, maps) |state, *written| {
            report.site = .{ .scope = d.root, .kind = .state, .category = category.name, .name = state.name };
            const footprint = g.stateFootprint(a, d.root, state.set, &defaults_budget) catch |err| {
                if (err == error.ValidationLimit) {
                    report.sink = sink;
                    try report.emit("", null, "state defaults exceed the expansion budget");
                }
                return err;
            };
            for (footprint) |key| {
                try written.put(a, key, {});
                if (!(try all.getOrPut(a, key)).found_existing) {
                    try order.append(a, key);
                    cost +|= key.path.len +| 1;
                }
            }
        }
        if (!defaults_budget.spend(cost *| category.states.len)) {
            report.sink = sink;
            report.site = .{ .scope = d.root, .kind = .category, .category = category.name };
            try report.emit("", null, "state defaults exceed the expansion budget");
            return error.ValidationLimit;
        }
        for (@constCast(category.states), maps) |*state, written| {
            var missing: std.ArrayList(schema.StateReset) = .empty;
            for (order.items) |key| {
                if (written.contains(key)) continue;
                if (key.prop.? == .gap and all.contains(.{ .scope = d.root, .path = key.path, .prop = .layout })) continue;
                try missing.append(output, .{ .node = try output.dupe(u8, key.path), .prop = key.prop.? });
            }
            state.reset = try missing.toOwnedSlice(output);
        }
        _ = group.reset(.retain_capacity);
    };
}

fn inheritCategoryStates(a: Allocator, output: Allocator, model: Model, sink: IssueSink, budget: *WorkBudget) ReadError!void {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var inherited: std.ArrayList(schema.State) = .empty;
    for (model.documents) |d| {
        const prototype = model.nodes[d.root].component orelse continue;
        for (@constCast(d.states)) |*category| {
            inherited.clearRetainingCapacity();
            names.clearRetainingCapacity();
            for (category.states) |state| try names.put(a, state.name, {});
            var current: ?u32 = prototype;
            while (current) |index| {
                const base = model.documents[index];
                current = base.base orelse model.nodes[base.root].component;
                if (!budget.spend(1 +| base.states.len *| (category.name.len +| 1))) break;
                for (base.states) |parent| {
                    if (!schema.eql(parent.name, category.name)) continue;
                    for (parent.states) |state| {
                        if (!budget.spend(state.name.len +| authoredWork(state.set))) break;
                        if (!(try names.getOrPut(a, state.name)).found_existing) try inherited.append(a, state);
                    }
                }
            }
            if (budget.exhausted) {
                try sink.report(sink.context, .{
                    .site = .{ .scope = d.root, .kind = .category, .category = category.name },
                    .path = "",
                    .message = "inherited states exceed the expansion budget",
                });
                return error.ValidationLimit;
            }
            if (inherited.items.len != 0) category.states = try std.mem.concat(output, schema.State, &.{ category.states, inherited.items });
        }
    }
}

fn checkGraph(arena: Allocator, model: Model, textures: TextureLookup, decoded_size: usize, options: Report) ReadError!void {
    var report = options;
    var budget: WorkBudget = .{ .remaining = decoded_size *| 128 };
    validateGraph(arena, model, textures, &budget, &report) catch |err| switch (err) {
        error.ValidationLimit => if (report.sink == null) return err else if (!report.limit_reported) try report.emit("", null, "graph exceeds the validation budget"),
        else => return err,
    };
}

fn validateGraph(gpa: Allocator, model: Model, table: TextureLookup, budget: *WorkBudget, report: *Report) ReadError!void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var g = try indexGraph(a, model, budget, report);
    var work = patchWork(model);
    var temp = std.heap.ArenaAllocator.init(gpa);
    defer temp.deinit();
    const validation = temp.allocator();
    try g.indexOverrides(a, &temp, &work, report);
    var children: std.StringHashMapUnmanaged(void) = .empty;
    for (model.nodes, 0..) |n, i| {
        const scope: u32 = @intCast(i);
        var child = scope + 1;
        children.clearRetainingCapacity();
        while (child < n.end) : (child = model.nodes[child].end) {
            const mount = model.nodes[child].local.mount;
            const key = g.child_keys[child];
            report.site = .{ .scope = child, .kind = .child };
            if (!budget.spend(key.len +| 1)) return error.ValidationLimit;
            if ((try children.getOrPut(a, key)).found_existing) try report.emit(key, null, "duplicate child at mount");
            report.site.kind = .mount;
            if (g.template(scope)) |parent| {
                if (g.lookup(parent, mount) == null) {
                    if (budget.exhausted) return error.ValidationLimit;
                    try report.emit(mount, null, "unknown inherited parent");
                } else if (g.lookup(parent, key) != null) {
                    try report.emit(key, null, "child conflicts with an inherited node");
                }
            } else if (mount.len != 0) try report.emit(mount, null, "unknown inherited parent");
            if (budget.exhausted) return error.ValidationLimit;
        }
    }
    for (g.override_lists, 0..) |expansion, i| {
        if (expansion.patches.len == 0 and expansion.resets.len == 0) continue;
        report.site = .{ .scope = @intCast(i), .kind = .override };
        try g.checkPatches(validation, table, expansion, &.{}, report);
        _ = temp.reset(.retain_capacity);
    }
    var selectors: schema.SelectionKey.Set = .empty;
    for (model.documents) |d| {
        for (d.exposes) |x| {
            report.site = .{ .scope = d.root, .kind = .exposure, .name = x.name };
            if (!g.address(d.root, x.node, x.prop, x.category)) {
                if (budget.exhausted) return error.ValidationLimit;
                try report.emit(x.node, x.prop, if (x.prop == .gap) "gap requires an active stack layout" else "exposure targets a missing node, property, or category");
            }
        }
        for (d.states) |category| {
            report.site = .{ .scope = d.root, .kind = .category, .category = category.name };
            if (d.base) |base| {
                if (g.definitionAt(.{ .kind = .category, .path = category.name }, model.documents[base].root) != null)
                    try report.emit("", null, "category is also declared in a base component");
                if (budget.exhausted) return error.ValidationLimit;
            }
            for (category.states) |state| {
                report.site = .{ .scope = d.root, .kind = .state, .category = category.name, .name = state.name };
                for (state.reset) |reset| {
                    const prop = if (reset.prop == .gap) .layout else reset.prop;
                    if (!g.address(d.root, reset.node, prop, "")) {
                        if (budget.exhausted) return error.ValidationLimit;
                        try report.emit(reset.node, reset.prop, "state default targets a missing node or property");
                    }
                }
                if (state.set.len == 0 and state.reset.len == 0) continue;
                try g.uniqueSelections(a, &selectors, state.set, report);
                const expansion = try g.expand(validation, validation, d.root, state.set, &work, report);
                try g.checkPatches(validation, table, expansion, state.reset, report);
                _ = temp.reset(.retain_capacity);
            }
        }
    }
}

fn authoredWork(patches: []const schema.Patch) usize {
    var total: usize = 0;
    for (patches) |p| {
        total +|= p.node.len +| 1;
        if (p.value == .state) total +|= selectionWork(p.value.state);
    }
    return total;
}

fn selectionWork(selections: []const schema.Selection) usize {
    var total: usize = 0;
    for (selections) |selection| total +|= selection.category.len +| selection.name.len +| 1;
    return total;
}

const min_expansion_budget = 4_000_000;

fn patchWork(model: Model) usize {
    var total: usize = 0;
    for (model.nodes) |n| {
        total +|= authoredWork(n.local.overrides);
        if (n.local.state.len != 0) total +|= 1 +| selectionWork(n.local.state);
    }
    for (model.documents) |d| for (d.states) |category| for (category.states) |state| {
        total +|= authoredWork(state.set);
    };
    // Component instances are stored once, but selectors can fan out over many concrete paths.
    return @max(total *| 64, min_expansion_budget);
}

fn hasSelector(patches: []const schema.Patch) bool {
    for (patches) |p| if (p.prop == .state and p.value == .state) return true;
    return false;
}

fn componentIndex(model: Model, ref: ?u32) bool {
    const index = ref orelse return true;
    return index < model.documents.len and model.documents[index].kind == .component;
}

pub const Edge = struct { from: u32, to: u32, node: ?u32 };

/// All table indices and subtree extents must already have been validated.
pub fn cycles(a: Allocator, model: Model) Allocator.Error![]Edge {
    var edges: std.ArrayList(Edge) = .empty;
    errdefer edges.deinit(a);
    const marks = try a.alloc(enum { unseen, active, done }, model.documents.len);
    defer a.free(marks);
    @memset(marks, .unseen);
    const Frame = struct { doc: u32, cursor: u32, base: bool = true };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(a);
    for (marks, 0..) |mark, i| {
        if (mark != .unseen) continue;
        marks[i] = .active;
        try stack.append(a, .{ .doc = @intCast(i), .cursor = model.documents[i].root });
        while (stack.items.len != 0) {
            const f = &stack.items[stack.items.len - 1];
            const d = model.documents[f.doc];
            var node: ?u32 = null;
            const next = next: {
                if (f.base) {
                    f.base = false;
                    if (d.base) |base| break :next base;
                }
                const end = model.nodes[d.root].end;
                while (f.cursor < end) {
                    defer f.cursor += 1;
                    if (model.nodes[f.cursor].component) |component| {
                        node = f.cursor;
                        break :next component;
                    }
                }
                marks[f.doc] = .done;
                _ = stack.pop();
                continue;
            };
            switch (marks[next]) {
                .active => try edges.append(a, .{ .from = f.doc, .to = next, .node = node }),
                .unseen => {
                    marks[next] = .active;
                    try stack.append(a, .{ .doc = next, .cursor = model.documents[next].root });
                },
                .done => {},
            }
        }
    }
    return edges.toOwnedSlice(a);
}

/// Count each document once in dependency order. A reference reuses the template's root.
pub fn countInstances(a: Allocator, model: Model, requested: ?u32, sink: ?IssueSink) ReadError!usize {
    return countInstancesWithLimit(a, model, requested, sink, null);
}

/// How many nodes the documents with clips may instantiate in all when a blob is checked, so a small blob cannot make the
/// load build trees without end. The baker refuses a project over it.
pub fn clipInstanceBudget(model: Model) usize {
    return 16 * instanceLimit(model, null);
}

pub fn instanceLimit(model: Model, maximum: ?u32) usize {
    return @min(65_536, maximum orelse @max(1024, model.nodes.len *| 64));
}

pub fn countInstancesWithLimit(a: Allocator, model: Model, requested: ?u32, sink: ?IssueSink, maximum: ?u32) ReadError!usize {
    const limit = instanceLimit(model, maximum);
    const Count = union(enum) { unseen, active, done: usize };
    const counts = try a.alloc(Count, model.documents.len);
    defer a.free(counts);
    @memset(counts, .unseen);
    const Frame = struct { doc: u32, cursor: usize, total: usize };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(a);
    const start = requested orelse 0;
    if (requested != null and start >= counts.len) return error.BadUiBinary;
    const stop = if (requested != null) @as(usize, start) + 1 else counts.len;
    for (start..stop) |i| {
        if (counts[i] != .unseen) continue;
        counts[i] = .active;
        try stack.append(a, .{ .doc = @intCast(i), .cursor = model.documents[i].root, .total = 0 });
        while (stack.items.len != 0) {
            const f = &stack.items[stack.items.len - 1];
            const d = model.documents[f.doc];
            if (d.root >= model.nodes.len) return error.BadUiBinary;
            const end = model.nodes[d.root].end;
            if (end <= d.root or end > model.nodes.len) return error.BadUiBinary;
            if (f.cursor == end) {
                counts[f.doc] = .{ .done = f.total };
                _ = stack.pop();
                continue;
            }
            const record = model.nodes[f.cursor];
            const ref = record.component orelse if (f.cursor == d.root) d.base else null;
            const added = if (ref) |target| blk: {
                if (!componentIndex(model, target)) return error.BadUiBinary;
                switch (counts[target]) {
                    .done => |n| break :blk n,
                    .active => return error.BadUiBinary,
                    .unseen => {
                        counts[target] = .active;
                        try stack.append(a, .{ .doc = target, .cursor = model.documents[target].root, .total = 0 });
                        continue;
                    },
                }
            } else 1;
            f.total +|= added;
            if (f.total > limit) {
                if (sink) |report| {
                    var buf: [128]u8 = undefined;
                    const message = std.fmt.bufPrint(&buf, "instantiation exceeds the limit of {d} nodes", .{limit}) catch unreachable;
                    try report.report(report.context, .{ .site = .{ .scope = d.root }, .path = "", .message = message });
                }
                return error.ValidationLimit;
            }
            f.cursor += 1;
        }
    }
    return if (requested) |doc| counts[doc].done else 0;
}

const test_patches: []const schema.Patch = &.{
    .{ .prop = .tex, .value = .{ .string = "art.png" } },
    .{ .prop = .x, .value = .{ .number = 2 } },
    .{ .prop = .rotation, .value = .{ .number = -30 } },
};

fn testFixture() Model {
    return .{
        .textures = &.{.{ .path = "art.png", .width = 8, .height = 8 }},
        .documents = &.{
            .{
                .name = "Base",
                .kind = .component,
                .canvas = .{ 64, 64 },
                .base = null,
                .root = 0,
                .exposes = &.{.{ .name = "Picture", .prop = .tex }},
                .states = &.{.{ .name = "", .states = &.{.{ .name = "active", .set = test_patches }} }},
                .behaviors = &.{"Widget"},
            },
            .{ .name = "Home", .kind = .screen, .canvas = null, .base = null, .root = 2, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
        },
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root", .rotation = 15, .sprite = .{ .tex = "art.png", .region = .{ 1, 1, 6, 6 } } } },
            .{ .end = 2, .component = null, .local = .{ .name = "Label", .text = .{ .style = "body" } } },
            .{ .end = 3, .component = 0, .local = .{ .name = "Home", .overrides = test_patches } },
        },
    };
}

fn refreshHash(bytes: []u8) void {
    put(u64, bytes, 8, Hash.hash(0, bytes[16..]));
}

test "v4 round trips authored rotation and rotation patches" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const model = testFixture();
    const bytes = try write(a, model);
    defer a.free(bytes);
    try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), bytes));
}

test "v5 round trips scalers and default letterbox still emits v4" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var docs = model.documents[0..2].*;
    model.documents = &docs;

    const legacy = try write(a, model);
    defer a.free(legacy);
    try std.testing.expectEqual(@as(u16, 4), get(u16, legacy, 4));
    try std.testing.expectEqual(letterbox_schema_id, get(u64, legacy, 24));

    for ([_]schema.CanvasScaler{
        .{ .constant_pixel_size = .{ .scale_factor = 2 } },
        .{ .scale_with_screen_size = .{ .reference_resolution = .{ 270, 480 }, .match = 0.5 } },
        .{ .scale_with_screen_size = .{ .screen_match_mode = .shrink } },
        .{ .constant_physical_size = .{ .physical_unit = .millimeter, .fallback_screen_dpi = 200, .default_sprite_dpi = 120 } },
    }) |scaler| {
        docs[1].scaler = scaler;
        const bytes = try write(a, model);
        defer a.free(bytes);
        try std.testing.expectEqual(scaler_version, get(u16, bytes, 4));
        try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), bytes));
    }
    docs[1].scaler = .{ .constant_pixel_size = .{ .scale_factor = 0 } };
    try std.testing.expectError(error.InvalidModel, write(a, model));
}

test "an authored bleed flag or property reference alone forces v5" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var nodes = model.nodes[0..3].* ++ [_]Node{
        .{ .end = 4, .component = null, .local = .{ .name = "Backdrop", .ignore_safe_area = true } },
    };
    nodes[2].end = 4;
    model.nodes = &nodes;
    const authored = try write(a, model);
    defer a.free(authored);
    try std.testing.expectEqual(@as(u16, 5), get(u16, authored, 4));
    try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), authored));

    nodes[3].local.ignore_safe_area = false;
    var docs = model.documents[0..2].*;
    model.documents = &docs;
    docs[0].exposes = &.{.{ .name = "bleed", .prop = .ignore_safe_area }};
    const exposed = try write(a, model);
    defer a.free(exposed);
    try std.testing.expectEqual(@as(u16, 5), get(u16, exposed, 4));
    try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), exposed));
}

test "v10 carries particles and hit padding; particles alone stay v9 and a v9 blob may not name hit_padding" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var nodes = model.nodes[0..3].* ++ [_]Node{
        .{ .end = 4, .component = null, .local = .{ .name = "Coins" } },
    };
    nodes[2].end = 4;
    model.nodes = &nodes;
    nodes[3].local.particles = .{ .effect = "coin" };
    const particles_only = try write(a, model);
    defer a.free(particles_only);
    try std.testing.expectEqual(particles_version, get(u16, particles_only, 4));
    try std.testing.expectEqual(particles_schema_id, get(u64, particles_only, 24));
    try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), particles_only));

    nodes[3].local.hit_padding = .{ 6, 4 };
    const both = try write(a, model);
    defer a.free(both);
    try std.testing.expectEqual(hit_padding_version, get(u16, both, 4));
    try std.testing.expectEqual(hit_padding_schema_id, get(u64, both, 24));
    const back = try read(a, arena.allocator(), both);
    try std.testing.expectEqualDeep(model, back);
    try std.testing.expectEqual([2]f32{ 6, 4 }, back.nodes[3].local.hit_padding);
    try std.testing.expectEqualStrings("coin", back.nodes[3].local.particles.?.effect);

    // a v9 blob (particles) whose document names the hit_padding property is rejected by the reader
    nodes[3].local.hit_padding = .{ 0, 0 };
    var docs = model.documents[0..2].*;
    model.documents = &docs;
    docs[0].exposes = &.{.{ .name = "pad", .prop = .hit_padding }};
    const forged = try writeAt(a, model, particles_version);
    defer a.free(forged);
    try std.testing.expectEqual(particles_version, get(u16, forged, 4));
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), forged));
    // at v10 the same model is fine
    const fine = try write(a, model);
    defer a.free(fine);
    try std.testing.expectEqual(hit_padding_version, get(u16, fine, 4));
    _ = try read(a, arena.allocator(), fine);
}

test "schema changes have a separate read error" {
    const a = std.testing.allocator;
    const bytes = try write(a, testFixture());
    defer a.free(bytes);
    put(u64, bytes, 24, hit_padding_schema_id ^ 1);
    refreshHash(bytes);
    try std.testing.expectError(error.SchemaMismatch, read(a, a, bytes));
}

test "hash-valid binary rejects invalid patch kinds, asset paths, floats and required names" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var nodes: [3]Node = model.nodes[0..3].*;
    model.nodes = &nodes;

    var bad = nodes;
    bad[2].local.overrides = &.{.{ .prop = .visible, .value = .{ .byte = 1 } }};
    bad[1].local.text.?.style = "";
    bad[0].local.sprite.?.tex = "missing.png";
    for (bad, 0..) |node, i| {
        nodes[i] = node;
        const bytes = try write(a, model);
        defer a.free(bytes);
        try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), bytes));
        nodes[i] = testFixture().nodes[i];
    }
    nodes[0].local.offset[0] = std.math.nan(f32);
    const bytes = try write(a, model);
    defer a.free(bytes);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), bytes));
}

test "ordered patch lists use the current layout and enforce selected-state bounds" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var docs: [2]Document = model.documents[0..2].*;
    model.documents = &docs;
    var states = [_]schema.State{
        .{ .name = "large", .set = &.{.{ .prop = .min_w, .value = .{ .limit = 50 } }} },
        .{ .name = "stack", .set = &.{
            .{ .prop = .layout, .value = .{ .layout = .{ .row = .{} } } },
            .{ .prop = .gap, .value = .{ .number = 3 } },
        } },
    };
    docs[0].states = &.{.{ .name = "", .states = &states }};
    const valid = try write(a, model);
    defer a.free(valid);
    _ = try read(a, arena.allocator(), valid);
    states[1].set = &.{
        .{ .prop = .state, .value = .{ .state = &.{.{ .category = "", .name = "large" }} } },
        .{ .prop = .max_w, .value = .{ .limit = 40 } },
    };
    const invalid = try write(a, model);
    defer a.free(invalid);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), invalid));
}

test "rehashed word mutations reject corrupt models or decode safely" {
    const a = std.testing.allocator;
    const fixture = try write(a, testFixture());
    defer a.free(fixture);
    const bytes = try a.dupe(u8, fixture);
    defer a.free(bytes);
    const end_word = get(u32, fixture, 20) / 4;
    var prng: std.Random.DefaultPrng = .init(1234);
    const random = prng.random();
    var accepted: usize = 0;
    var rejected: usize = 0;
    for (0..1024) |_| {
        @memcpy(bytes, fixture);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            const pos = random.intRangeLessThan(usize, 4, end_word) * 4;
            const word = get(u32, bytes, pos);
            put(u32, bytes, pos, switch (random.intRangeLessThan(u8, 0, 7)) {
                0 => random.int(u32),
                1 => 0,
                2 => 1,
                3 => 0xffffffff,
                4 => word +% 1,
                5 => word -% 1,
                else => @bitCast(std.math.nan(f32)),
            });
        }
        refreshHash(bytes);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const decoded = read(a, arena.allocator(), bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.BadUiBinary, error.SchemaMismatch, error.ValidationLimit => {
                rejected += 1;
                continue;
            },
        };
        accepted += 1;
        const encoded = try write(a, decoded);
        defer a.free(encoded);
        try std.testing.expectEqualDeep(decoded, try read(a, arena.allocator(), encoded));
    }
    try std.testing.expect(accepted > 0 and rejected > 0);
}

test "a hidden sprite does not inherit the first texture's dimensions" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var nodes: [3]Node = model.nodes[0..3].*;
    model.nodes = &nodes;
    nodes[0].local.sprite = .{ .region = .{ 0, 0, 30, 30 } };
    nodes[2].local.overrides = &.{.{ .prop = .tex, .value = .{ .string = "" } }};
    var docs: [2]Document = model.documents[0..2].*;
    model.documents = &docs;
    docs[0].states = &.{};
    const bytes = try write(a, model);
    defer a.free(bytes);
    const decoded = try read(a, arena.allocator(), bytes);
    try std.testing.expectEqualStrings("", decoded.nodes[0].local.sprite.?.tex);
}

test "state validation uses defaults set by an inherited override selector" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var docs: [2]Document = model.documents[0..2].*;
    var nodes: [3]Node = model.nodes[0..3].*;
    model.documents = &docs;
    model.nodes = &nodes;
    docs[0].states = &.{.{ .name = "limits", .states = &.{.{
        .name = "large",
        .set = &.{.{ .prop = .min_w, .value = .{ .limit = 50 } }},
    }} }};
    nodes[2].local.overrides = &.{.{ .prop = .state, .value = .{ .state = &.{.{ .category = "limits", .name = "large" }} } }};
    docs[1].states = &.{.{ .name = "", .states = &.{.{
        .name = "small",
        .set = &.{.{ .prop = .max_w, .value = .{ .limit = 40 } }},
    }} }};
    const bytes = try write(a, model);
    defer a.free(bytes);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), bytes));
}

test "reader rejects duplicate path and category pairs in each selector scope" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    var docs: [2]Document = model.documents[0..2].*;
    var nodes: [3]Node = model.nodes[0..3].*;
    model.documents = &docs;
    model.nodes = &nodes;
    const selection: schema.Selection = .{ .category = "", .name = "active" };
    const patch: schema.Patch = .{ .prop = .state, .value = .{ .state = &.{selection} } };
    nodes[2].local.state = &.{selection};
    nodes[2].local.overrides = &.{patch};
    const duplicate_scope = try write(a, model);
    defer a.free(duplicate_scope);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), duplicate_scope));

    nodes[2].local.state = &.{};
    nodes[2].local.overrides = &.{.{ .prop = .state, .value = .{ .state = &.{ selection, selection } } }};
    const duplicate_map = try write(a, model);
    defer a.free(duplicate_map);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), duplicate_map));

    nodes[2].local.overrides = &.{};
    docs[1].states = &.{.{ .name = "check", .states = &.{.{ .name = "bad", .set = &.{ patch, patch } }} }};
    const duplicate_state = try write(a, model);
    defer a.free(duplicate_state);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), duplicate_state));
}

test "rich style and FX references require their bake-time catalog at load" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const attributed: text.rich.Attributed = .{
        .text = "A",
        .attrs = .{
            .runs = &.{.{ .cp_start = 0, .cp_end = 1, .style_id = 0 }},
            .styles = &.{.{ .font_style = 7, .fx = 9 }},
        },
        .links = &.{},
        .slots = &.{},
    };
    const wire = try rich_wire.encode(attributed, try scratch.alloc(u8, try rich_wire.encodedSize(attributed)));
    const node: Node = .{
        .end = 1,
        .component = null,
        .local = .{ .name = "Root", .text = .{ .style = "body", .str = .{ .baked_rich = .{ .key = null, .wire = wire } } } },
    };
    var model: Model = .{
        .textures = &.{},
        .documents = &.{.{ .kind = .screen, .name = "Test", .canvas = null, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
        .nodes = &.{node},
    };

    for ([_]RichCatalog{
        .{ .styles = &.{7}, .fx = &.{9} },
        .{ .styles = &.{8}, .fx = &.{9} },
        .{ .styles = &.{7}, .fx = &.{8} },
    }, 0..) |catalog, i| {
        model.rich_catalog = catalog;
        const bytes = try write(a, model);
        defer a.free(bytes);
        if (i == 0) {
            try std.testing.expectEqual(@as(u16, 4), get(u16, bytes, 4));
            const loaded = try read(a, scratch, bytes);
            try std.testing.expectEqualSlices(text.StyleId, catalog.styles, loaded.rich_catalog.styles);
            try std.testing.expectEqualSlices(u16, catalog.fx, loaded.rich_catalog.fx);
        } else {
            try std.testing.expectError(error.BadUiBinary, read(a, scratch, bytes));
        }
    }
}

test "v6 persists a dynamic paint hint through the baked model" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var model = testFixture();
    const nodes = try arena.allocator().dupe(Node, model.nodes);
    nodes[0].local.dynamic = .{ .transform = true, .color = true };
    model.nodes = nodes;
    const bytes = try write(a, model);
    defer a.free(bytes);
    try std.testing.expectEqual(@as(u16, 6), get(u16, bytes, 4));
    try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), bytes));
}

test "a v8 blob that names the hit_padding property is rejected" {
    const a = std.testing.allocator;
    const nodes: []const Node = &.{.{ .end = 1, .component = null, .local = .{ .name = "Root" } }};
    const with = struct {
        fn bytes(g: std.mem.Allocator, prop: schema.Property, ns: []const Node) ![]align(8) u8 {
            const doc: Document = .{ .name = "Screen", .kind = .screen, .canvas = .{ 200, 200 }, .base = null, .root = 0, .exposes = &.{.{ .name = "p", .prop = prop }}, .states = &.{}, .behaviors = &.{} };
            return write(g, .{ .textures = &.{}, .documents = &.{doc}, .nodes = ns });
        }
    };
    const one = try with.bytes(a, .alpha, nodes);
    defer a.free(one);
    const two = try with.bytes(a, .w, nodes);
    defer a.free(two);
    try std.testing.expect(get(u16, one, 4) <= mask_version);
    try std.testing.expectEqual(one.len, two.len);
    // The two blobs differ in exactly the property's word: put the v9 property there.
    var at: ?usize = null;
    var i: usize = header_size;
    while (i + 4 <= one.len) : (i += 4) {
        if (get(u32, one, i) != get(u32, two, i)) {
            try std.testing.expectEqual(@as(?usize, null), at);
            at = i;
        }
    }
    put(u32, one, at.?, @intFromEnum(schema.Property.hit_padding));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), one));
}

fn view3dModel(nodes: []const Node, docs: []const Document) Model {
    return .{ .textures = &.{}, .documents = docs, .nodes = nodes };
}

const view3d_doc: Document = .{ .name = "Screen", .kind = .screen, .canvas = .{ 100, 100 }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };

test "v11 round trips a 3D view node, and a model without one keeps its v4 to v10 bytes" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var nodes = [_]Node{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "View", .view3d = 7 } },
    };
    const model = view3dModel(&nodes, &.{view3d_doc});
    const bytes = try write(a, model);
    defer a.free(bytes);
    try std.testing.expectEqual(view3d_version, get(u16, bytes, 4));
    try std.testing.expectEqual(view3d_schema_id, get(u64, bytes, 24));
    const back = try read(a, arena.allocator(), bytes);
    try std.testing.expectEqual(@as(u16, 7), back.nodes[1].local.view3d);
    try std.testing.expectEqualDeep(model, back);

    nodes[1].local.view3d = std.math.maxInt(u16);
    const edge = try write(a, model);
    defer a.free(edge);
    try std.testing.expectEqual(@as(u16, std.math.maxInt(u16)), (try read(a, arena.allocator(), edge)).nodes[1].local.view3d);

    nodes[1].local.view3d = 0;
    const plain = try write(a, model);
    defer a.free(plain);
    try std.testing.expectEqual(letterbox_version, get(u16, plain, 4));
    nodes[1].local.mask = true;
    const masked = try write(a, model);
    defer a.free(masked);
    try std.testing.expectEqual(mask_version, get(u16, masked, 4));
    try std.testing.expectEqual(mask_schema_id, get(u64, masked, 24));
    try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), masked));
    nodes[1].local.mask = false;
    nodes[1].local.hit_padding = .{ 4, 4 };
    const padded = try write(a, model);
    defer a.free(padded);
    try std.testing.expectEqual(hit_padding_version, get(u16, padded, 4));
    try std.testing.expectEqual(hit_padding_schema_id, get(u64, padded, 24));
}

test "an exposure, a state patch or an override naming view3d forces v11" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var nodes = [_]Node{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "View" } },
    };
    var doc = view3d_doc;
    doc.exposes = &.{.{ .name = "scene", .prop = .view3d }};
    const exposed = try write(a, view3dModel(&nodes, &.{doc}));
    defer a.free(exposed);
    try std.testing.expectEqual(view3d_version, get(u16, exposed, 4));
    try std.testing.expectEqualDeep(view3dModel(&nodes, &.{doc}), try read(a, arena.allocator(), exposed));

    doc.exposes = &.{};
    nodes[1].local.authored_defaults = schema.propertyBit(.view3d);
    const authored = try write(a, view3dModel(&nodes, &.{doc}));
    defer a.free(authored);
    try std.testing.expectEqual(view3d_version, get(u16, authored, 4));
}

test "a v10 reader path rejects the view3d field, the property tag and the authored bit" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var nodes = [_]Node{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "View", .view3d = 7 } },
    };
    var doc = view3d_doc;
    // The same blob relabelled as v10: the node record is one word longer than v10 allows.
    const bytes = try write(a, view3dModel(&nodes, &.{doc}));
    defer a.free(bytes);
    put(u16, bytes, 4, hit_padding_version);
    put(u64, bytes, 24, hit_padding_schema_id);
    refreshHash(bytes);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), bytes));

    // A property tag is rejected below v11 even when the node record is well formed.
    nodes[1].local.view3d = 0;
    doc.exposes = &.{.{ .name = "scene", .prop = .view3d }};
    const forged = try writeAt(a, view3dModel(&nodes, &.{doc}), hit_padding_version);
    defer a.free(forged);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), forged));
}

const fill_nodes = [_]Node{
    .{ .end = 4, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 2, .component = null, .local = .{
        .name = "Ring",
        .sprite = .{ .tex = "" },
        .fill = .{ .amount = 0.25, .kind = .radial, .start_angle = -90, .clockwise = false },
        .filter = .sharp,
    } },
    .{ .end = 3, .component = null, .local = .{ .name = "Bar", .nine = .{ .tex = "" }, .fill = .{ .kind = .from_end }, .filter = .linear } },
    .{ .end = 4, .component = null, .local = .{ .name = "Sky", .sprite = .{ .tex = "" }, .tile = .{ .scale = 2, .offset = .{ -3.5, 7 } } } },
};

test "v12 round trips fill, filter and tile, and any other model keeps its older bytes" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const model = view3dModel(&fill_nodes, &.{view3d_doc});
    const bytes = try write(a, model);
    defer a.free(bytes);
    try std.testing.expectEqual(fill_version, get(u16, bytes, 4));
    try std.testing.expectEqual(fill_schema_id, get(u64, bytes, 24));
    try std.testing.expectEqualDeep(model, try read(a, arena.allocator(), bytes));

    // Each field alone needs v12.
    for ([_]usize{ 1, 2, 3 }) |i| {
        var nodes = [_]Node{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "N", .sprite = .{ .tex = "" } } },
        };
        switch (i) {
            1 => nodes[1].local.fill = .{},
            2 => nodes[1].local.filter = .point,
            else => nodes[1].local.tile = .{},
        }
        const one = try write(a, view3dModel(&nodes, &.{view3d_doc}));
        defer a.free(one);
        try std.testing.expectEqual(fill_version, get(u16, one, 4));
        try std.testing.expectEqualDeep(view3dModel(&nodes, &.{view3d_doc}), try read(a, arena.allocator(), one));
    }

    // The same nodes without the new fields keep the bytes the older writer gave them.
    var plain = fill_nodes;
    for (&plain) |*n| {
        n.local.fill = null;
        n.local.filter = null;
        n.local.tile = null;
    }
    const old = try write(a, view3dModel(&plain, &.{view3d_doc}));
    defer a.free(old);
    try std.testing.expectEqual(letterbox_version, get(u16, old, 4));
    const same = try writeAt(a, view3dModel(&plain, &.{view3d_doc}), letterbox_version);
    defer a.free(same);
    try std.testing.expectEqualSlices(u8, same, old);
    plain[1].local.view3d = 3;
    const view = try write(a, view3dModel(&plain, &.{view3d_doc}));
    defer a.free(view);
    try std.testing.expectEqual(view3d_version, get(u16, view, 4));
}

test "an exposure, a state patch, an override or an authored bit naming fill_amount or tile_offset forces v12" {
    const a = std.testing.allocator;
    var nodes = [_]Node{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "N", .sprite = .{ .tex = "" } } },
    };
    var doc = view3d_doc;
    doc.exposes = &.{.{ .name = "amount", .node = "N", .prop = .fill_amount }};
    const exposed = try write(a, view3dModel(&nodes, &.{doc}));
    defer a.free(exposed);
    try std.testing.expectEqual(fill_version, get(u16, exposed, 4));

    doc.exposes = &.{};
    doc.states = &.{.{ .name = "c", .states = &.{.{ .name = "s", .set = &.{.{ .node = "N", .prop = .tile_offset, .value = .{ .pair = .{ 3, -2 } } }} }} }};
    // The targets have no fill or tile, so the model is not valid to read, but the writer only chooses a version.
    try std.testing.expectEqual(fill_version, wireVersion(view3dModel(&nodes, &.{doc})));

    doc.states = &.{};
    nodes[1].local.overrides = &.{.{ .node = "", .prop = .fill_amount, .value = .{ .number = 0.5 } }};
    try std.testing.expectEqual(fill_version, wireVersion(view3dModel(&nodes, &.{doc})));
    nodes[1].local.overrides = &.{};
    nodes[1].local.authored_defaults = schema.propertyBit(.tile_offset);
    try std.testing.expectEqual(fill_version, wireVersion(view3dModel(&nodes, &.{doc})));
}

test "a v11 blob naming a v12 property, field or authored bit is rejected" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var nodes = [_]Node{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "N", .sprite = .{ .tex = "" } } },
    };
    var doc = view3d_doc;
    doc.exposes = &.{.{ .name = "amount", .node = "N", .prop = .fill_amount }};
    const forged = try writeAt(a, view3dModel(&nodes, &.{doc}), view3d_version);
    defer a.free(forged);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), forged));

    // The v12 blob relabelled as v11: its node records are longer than v11 allows.
    nodes[1].local.fill = .{};
    doc.exposes = &.{};
    const bytes = try write(a, view3dModel(&nodes, &.{doc}));
    defer a.free(bytes);
    put(u16, bytes, 4, view3d_version);
    put(u64, bytes, 24, view3d_schema_id);
    refreshHash(bytes);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), bytes));
}

test "v12 validation: fill needs a sprite or nine-slice, tile a sprite, and a positive scale" {
    const text_node: schema.Node = .{ .name = "T", .text = .{ .style = "ui" } };
    var bad = [_]schema.Node{
        .{ .name = "A", .text = text_node.text, .fill = .{} },
        .{ .name = "B", .nine = .{ .tex = "" }, .tile = .{} },
        .{ .name = "C", .sprite = .{ .tex = "" }, .tile = .{ .scale = 0 } },
        .{ .name = "D", .sprite = .{ .tex = "" }, .fill = .{ .start_angle = std.math.inf(f32) } },
        .{ .name = "E", .sprite = .{ .tex = "" }, .tile = .{ .offset = .{ std.math.nan(f32), 0 } } },
    };
    for (bad) |n| try std.testing.expectError(error.BadUiBinary, validateNode(n, false, null, null, 0, null));
    bad[0] = .{ .name = "A", .sprite = .{ .tex = "" }, .fill = .{ .amount = 4 }, .tile = .{ .scale = 0.5, .offset = .{ -7, 100 } } };
    try validateNode(bad[0], false, null, null, 0, null);
    // A tiled sprite repeats the whole texture, so a region is an error.
    try std.testing.expectError(error.BadUiBinary, validateNode(.{ .name = "R", .sprite = .{ .tex = "a.png", .region = .{ 0, 0, 4, 4 } }, .tile = .{} }, false, .{ .path = "a.png", .width = 8, .height = 8 }, null, 0, null));
}

test "v13 carries flip_x and flip_y; a model without them keeps its v12 bytes, and v12 cannot name them" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var nodes = [_]Node{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 3, .component = null, .local = .{ .name = "S", .sprite = .{ .tex = "" }, .tile = .{} } },
        .{ .end = 3, .component = null, .local = .{ .name = "N", .nine = .{ .tex = "" } } },
    };
    const plain = try write(a, view3dModel(&nodes, &.{view3d_doc}));
    defer a.free(plain);
    try std.testing.expectEqual(fill_version, get(u16, plain, 4));
    const same = try writeAt(a, view3dModel(&nodes, &.{view3d_doc}), fill_version);
    defer a.free(same);
    try std.testing.expectEqualSlices(u8, same, plain);

    nodes[1].local.flip_x = true;
    nodes[2].local.flip_y = true;
    const flipped = try write(a, view3dModel(&nodes, &.{view3d_doc}));
    defer a.free(flipped);
    try std.testing.expectEqual(clip_version, get(u16, flipped, 4));
    try std.testing.expectEqualDeep(view3dModel(&nodes, &.{view3d_doc}), try read(a, arena.allocator(), flipped));

    nodes[1].local.flip_x = false;
    nodes[2].local.flip_y = false;
    var doc = view3d_doc;
    doc.states = &.{.{ .name = "c", .states = &.{.{ .name = "s", .set = &.{.{ .node = "N", .prop = .flip_x, .value = .{ .boolean = true } }} }} }};
    try std.testing.expectEqual(clip_version, wireVersion(view3dModel(&nodes, &.{doc})));
    const forged = try writeAt(a, view3dModel(&nodes, &.{doc}), fill_version);
    defer a.free(forged);
    try std.testing.expectError(error.BadUiBinary, read(a, arena.allocator(), forged));

    // A flip needs something to mirror.
    try std.testing.expectError(error.BadUiBinary, validateNode(.{ .name = "T", .text = .{ .style = "ui" }, .flip_x = true }, false, null, null, 0, null));
}

/// Components C0 to C10, where C0 is one node and each later one is a root with two instances of the one before (2047
/// nodes for C10), and `screens` screens whose root is an instance of C10, each with one empty clip.
fn clipBudgetModel(a: Allocator, screens: usize) !Model {
    var nodes: std.ArrayList(Node) = .empty;
    var docs: std.ArrayList(Document) = .empty;
    var clips: std.ArrayList(Clip) = .empty;
    const empty: Document = .{ .name = "", .kind = .component, .canvas = null, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
    for (0..11) |k| {
        var doc = empty;
        doc.name = try std.fmt.allocPrint(a, "C{d:0>2}", .{k});
        doc.root = @intCast(nodes.items.len);
        try docs.append(a, doc);
        const root: u32 = @intCast(nodes.items.len);
        if (k == 0) {
            try nodes.append(a, .{ .end = root + 1, .component = null, .local = .{ .name = "R" } });
        } else {
            try nodes.append(a, .{ .end = root + 3, .component = null, .local = .{ .name = "R" } });
            try nodes.append(a, .{ .end = root + 2, .component = @intCast(k - 1), .local = .{ .name = "A" } });
            try nodes.append(a, .{ .end = root + 3, .component = @intCast(k - 1), .local = .{ .name = "B" } });
        }
    }
    for (0..screens) |j| {
        var doc = empty;
        doc.name = try std.fmt.allocPrint(a, "S{d:0>2}", .{j});
        doc.kind = .screen;
        doc.root = @intCast(nodes.items.len);
        doc.clip_names = &.{"c"};
        doc.first_clip = @intCast(j);
        try docs.append(a, doc);
        try nodes.append(a, .{ .end = @intCast(nodes.items.len + 1), .component = 10, .local = .{ .name = "R" } });
        try clips.append(a, .{ .length = 1, .loop = false, .then = no_index, .reduced = no_index, .tracks = .{}, .keys = .{}, .pivots = .{} });
    }
    return .{ .textures = &.{}, .documents = docs.items, .nodes = nodes.items, .clips = clips.items };
}

test "a blob whose documents with clips instantiate too many nodes in all is rejected" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // 31 screens of 2047 nodes stay under 16 times the instance limit of 62 stored nodes; a 32nd passes it.
    const under = try clipBudgetModel(a, 31);
    try std.testing.expect(31 * 2047 <= clipInstanceBudget(under));
    const fits = try write(gpa, under);
    defer gpa.free(fits);
    _ = try read(gpa, a, fits);
    const over = try clipBudgetModel(a, 32);
    try std.testing.expect(32 * 2047 > clipInstanceBudget(over));
    const bytes = try write(gpa, over);
    defer gpa.free(bytes);
    try std.testing.expectError(error.BadUiBinary, read(gpa, a, bytes));
}

test "a block record keeps only what its kind uses, and the reader refuses forged headers and counts" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const blocks = [_]Block{
        .{ .kind = .ring, .start = 0, .duration = 1, .from = @splat(0), .to = .{ 3, 0, 0, 0 }, .ease = .unset, .curve = no_index, .capture = false, .hz = 2, .decay = 0.1, .seed = 0, .fade = .none },
        .{ .kind = .tween, .start = 0, .duration = 0.5, .from = .{ -2, 0, 0, 0 }, .to = .{ 5, 0, 0, 0 }, .ease = .linear, .curve = no_index, .capture = false, .hz = 0, .decay = 0, .seed = 0, .fade = .none },
        .{ .kind = .tween, .start = 0.6, .duration = 0, .from = .{ 7, 0, 0, 0 }, .to = .{ 7, 0, 0, 0 }, .ease = .linear, .curve = no_index, .capture = false, .hz = 0, .decay = 0, .seed = 0, .fade = .none },
    };
    const model: Model = .{
        .textures = &.{},
        .documents = &.{.{ .name = "S", .kind = .screen, .canvas = null, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{}, .clip_names = &.{"c"} }},
        .nodes = &.{.{ .end = 1, .component = null, .local = .{ .name = "R" } }},
        .clips = &.{.{ .length = 1, .loop = false, .then = no_index, .reduced = no_index, .tracks = .{ .len = 1 }, .keys = .{}, .pivots = .{} }},
        .tracks = &.{.{ .node = 0, .target = .offset_x, .blocks = .{ .len = blocks.len } }},
        .blocks = &blocks,
    };
    const good = try write(gpa, model);
    defer gpa.free(good);
    try std.testing.expectEqualDeep(model.blocks, (try read(gpa, arena.allocator(), good)).blocks);
    // A ring is 6 words, a tween 5 (one lane each of from and to) and a step 3.
    try std.testing.expectEqual(@as(usize, 56), try blockBytes(model, model.tracks));

    // The blocks follow the tracks; the count of blocks is the word before them.
    var size: RecordSize = .{ .wire_version = clip_version };
    try encodeValue(&size, model.rich_catalog);
    inline for (.{ "textures", "documents", "nodes", "clips" }) |field| try encodeValue(&size, @field(model, field));
    // A track record is node, target, param, then its block range's start and length.
    const track = header_size + size.bytes + 4;
    try encodeValue(&size, model.tracks);
    const at = header_size + size.bytes + 4;
    const tween = at + 24;
    const Case = struct { pos: usize, word: u32 };
    const cases = [_]Case{
        .{ .pos = track + 12, .word = 1 }, // a gap before the track's blocks
        .{ .pos = track + 4, .word = @intFromEnum(ClipTarget.offset) }, // two lanes, where the blocks were written with one
        .{ .pos = at, .word = get(u32, good, at) | 1 << 20 }, // a header bit past the known ones
        .{ .pos = at, .word = get(u32, good, at) | 1 << 13 }, // a ring marked as a step
        .{ .pos = at, .word = get(u32, good, at) | 3 << 11 }, // a fade that does not exist
        .{ .pos = tween + 8, .word = 0 }, // a tween of no length not written as a step
        .{ .pos = at - 4, .word = 4 }, // more blocks than the tracks own
        .{ .pos = at - 4, .word = 2 }, // fewer
    };
    for (cases) |case| {
        const bytes = try gpa.dupe(u8, good);
        defer gpa.free(bytes);
        put(u32, bytes, case.pos, case.word);
        refreshHash(bytes);
        try std.testing.expectError(error.BadUiBinary, read(gpa, arena.allocator(), bytes));
    }

    // A value the record would drop cannot be written.
    var lossy = blocks;
    lossy[1].hz = 1;
    var forged = model;
    forged.blocks = &lossy;
    try std.testing.expectError(error.InvalidModel, write(gpa, forged));
    lossy = blocks;
    lossy[2].to[1] = 1;
    try std.testing.expectError(error.InvalidModel, write(gpa, forged));
}
