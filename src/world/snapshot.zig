//! World image (docs/formats/world-image.md): snapshot, restore with migration, and the world hash.

const std = @import("std");
const registry = @import("registry.zig");
const codec = @import("codec.zig");
const schema = @import("schema.zig");
const memory = @import("memory.zig");

pub const Report = schema.Report;
pub const format_version: u32 = 1;
pub const magic: [4]u8 = "GKWI".*;

pub const State = struct {
    name: []const u8,
    bytes: []const u8,
};

pub const Options = struct {
    gabkit_build: u64 = 0,
    game_build: u64 = 0,
    /// Plugin states stored in the image beside the World (E2); an engine plugin's state is one entry.
    states: []const State = &.{},
};

pub const Info = struct {
    gabkit_build: u64,
    game_build: u64,
    /// The image's plugin-state section; read entries with `state`.
    states: []const u8,

    pub fn state(info: Info, name: []const u8) ?[]const u8 {
        var r: codec.Reader = .{ .data = info.states };
        const n = r.r32() catch return null;
        for (0..n) |_| {
            const nl = r.r32() catch return null;
            const nm = r.bytes(nl) catch return null;
            const bl = r.r32() catch return null;
            const b = r.bytes(bl) catch return null;
            if (std.mem.eql(u8, nm, name)) return b;
        }
        return null;
    }
};

pub const RestoreError = codec.Error || error{UnsupportedVersion};

fn worldType(comptime P: type) type {
    return @typeInfo(P).pointer.child;
}

/// The world hash: a fixed 64-bit hash of every live row, id generation and free-slot order, and every other field.
/// Capacity, container layout and spawn counters are not part of it.
pub fn hash(world: anytype) u64 {
    const World = worldType(@TypeOf(world));
    comptime registry.validate(World);
    var s = codec.Sink.hashing();
    codec.write(&s, World, world);
    return s.finishHash();
}

fn writeInto(s: *codec.Sink, world: anytype, opts: Options) void {
    const World = worldType(@TypeOf(world));
    comptime registry.validate(World);
    s.bytes(&magic);
    var at = s.reserve32();
    var start = s.pos;
    s.w32(format_version);
    s.int(opts.gabkit_build);
    s.int(opts.game_build);
    s.patch32(at, @intCast(s.pos - start));

    at = s.reserve32();
    start = s.pos;
    s.bytes(comptime registry.signature(World));
    s.patch32(at, @intCast(s.pos - start));

    at = s.reserve32();
    start = s.pos;
    codec.write(s, World, world);
    s.patch32(at, @intCast(s.pos - start));

    at = s.reserve32();
    start = s.pos;
    s.w32(@intCast(opts.states.len));
    for (opts.states) |st| {
        s.w32(@intCast(st.name.len));
        s.bytes(st.name);
        s.w32(@intCast(st.bytes.len));
        s.bytes(st.bytes);
    }
    s.patch32(at, @intCast(s.pos - start));
}

/// Bytes `write` needs.
pub fn size(world: anytype, opts: Options) usize {
    var s = codec.Sink.counting();
    writeInto(&s, world, opts);
    return s.pos;
}

/// Write the image of `world` into `out` and return the used prefix. Live rows only; no allocation.
pub fn write(world: anytype, out: []u8, opts: Options) error{BufferTooSmall}![]u8 {
    var s = codec.Sink.toBuffer(out);
    writeInto(&s, world, opts);
    if (s.overflowed()) return error.BufferTooSmall;
    return out[0..s.pos];
}

pub fn writeAlloc(gpa: std.mem.Allocator, world: anytype, opts: Options) std.mem.Allocator.Error![]u8 {
    const buf = try gpa.alloc(u8, size(world, opts));
    errdefer gpa.free(buf);
    return write(world, buf, opts) catch unreachable;
}

fn section(r: *codec.Reader) error{BadImage}![]const u8 {
    return r.bytes(try r.r32());
}

/// Restore `image` into `world`. A fresh World is built on the side and swapped in only on success, so a failed
/// restore leaves `world` untouched; `report` lists what migration changed, and names the field that failed.
/// Containers with runtime capacity are allocated from `gpa` (the old ones are released on success).
pub fn restore(gpa: std.mem.Allocator, image: []const u8, world: anytype, report: *Report) RestoreError!Info {
    const World = worldType(@TypeOf(world));
    comptime registry.validate(World);
    report.* = .{};

    var r: codec.Reader = .{ .data = image };
    if (!std.mem.eql(u8, try r.bytes(4), &magic)) return error.BadImage;
    var hr: codec.Reader = .{ .data = try section(&r) };
    if (try hr.r32() != format_version) return error.UnsupportedVersion;
    var info: Info = .{ .gabkit_build = try hr.int(u64), .game_build = try hr.int(u64), .states = &.{} };
    const type_text = try section(&r);
    const world_bytes = try section(&r);
    info.states = try section(&r);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const root = try schema.Parser.parse(arena.allocator(), type_text);

    const scratch = try gpa.create(World);
    defer gpa.destroy(scratch);
    scratch.* = .{};
    var ok = false;
    defer if (!ok) memory.releaseRuntime(gpa, scratch);

    var ctx: codec.Ctx = .{ .gpa = gpa, .report = report };
    var wr: codec.Reader = .{ .data = world_bytes };
    try codec.convertInto(World, root, &wr, &ctx, scratch, comptime registry.shortName(@typeName(World)));
    if (wr.remaining() != 0) return error.BadImage;

    memory.releaseRuntime(gpa, world);
    world.* = scratch.*;
    ok = true;
    return info;
}
