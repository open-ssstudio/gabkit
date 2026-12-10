//! World image (docs/formats/world-image.md): snapshot, restore with migration, and the world hash.

const std = @import("std");
const registry = @import("registry.zig");
const codec = @import("codec.zig");
const schema = @import("schema.zig");
const memory = @import("memory.zig");

pub const Report = schema.Report;
/// v2 marks non-exhaustive enums in the type signature (`_`). No v1 saves shipped, so v1 is not migrated: a v1
/// image is `BadImage`.
pub const format_version: u32 = 2;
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

pub const OnFieldError = codec.OnFieldError;

pub const RestoreOptions = struct {
    /// The restore budget: the most bytes the runtime-capacity containers read from the image may hold, summed over
    /// all of them (rows plus per-slot bookkeeping, at the saved capacity each is restored to). Each is charged before
    /// it is allocated; storage started like the live World for a container the image lacks is not charged. Capacity
    /// is image state, so a damaged image could otherwise ask for any size; past the budget a restore fails with
    /// `RestoreBudgetExceeded` and changes nothing. The default is 512 MiB; a mobile game should set one near its
    /// real need, since a tiny damaged image can make a restore allocate close to the budget before it is refused.
    max_container_bytes: usize = codec.default_max_container_bytes,
    /// The largest type section (layout signature text) accepted. Parsing allocates outside the restore budget, about
    /// 50 times the text, so a larger section is `BadImage` before it is parsed. Real signatures are kilobytes.
    max_type_bytes: usize = default_max_type_bytes,
    /// What a field that cannot migrate does (TypeChanged, OutOfRange, UnknownVariant, CapacityExceeded): `.fail` fails the
    /// restore and names it (`report.failedPath()`); `.default` gives that field its default, lists it in `report.reset`
    /// and keeps the rest of the World (GKIT-D68, the live restart's mode). Damage (BadImage), the budget and OutOfMemory fail either way.
    on_field_error: OnFieldError = .fail,
    /// How what the image lacks is filled from the World restored over (`memory.Lacking`): `.start_like` (exact, for a
    /// rewind or `snapshot load`) or `.take` (the live restart, GKIT-D82: whatever the image lacks or saved unstarted
    /// keeps what the game's `start` made, and a container `start` sized larger than the saved one keeps that size).
    lacking: memory.Lacking = .start_like,
};

pub const default_max_type_bytes: usize = 1 << 20;

pub const Info = struct {
    gabkit_build: u64,
    game_build: u64,
    /// The layout signature text. It equals `registry.signature(World)` when the image was written by the same World type.
    type_text: []const u8,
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

pub const WriteError = error{ BufferTooSmall, ImageTooLarge };

fn writeInto(s: *codec.Sink, world: anytype, opts: Options) void {
    const World = worldType(@TypeOf(world));
    comptime registry.validate(World);
    s.bytes(&magic);
    var at = s.reserve32();
    var start = s.pos;
    s.w32(format_version);
    s.int(opts.gabkit_build);
    s.int(opts.game_build);
    s.patch32(at, s.lenSince(start));

    at = s.reserve32();
    start = s.pos;
    s.bytes(comptime registry.signature(World));
    s.patch32(at, s.lenSince(start));

    at = s.reserve32();
    start = s.pos;
    codec.write(s, World, world);
    s.patch32(at, s.lenSince(start));

    at = s.reserve32();
    start = s.pos;
    s.w32(s.len32(opts.states.len));
    for (opts.states) |st| {
        s.w32(s.len32(st.name.len));
        s.bytes(st.name);
        s.w32(s.len32(st.bytes.len));
        s.bytes(st.bytes);
    }
    s.patch32(at, s.lenSince(start));
}

/// Bytes `write` needs. `ImageTooLarge` when a section would pass the u32 length field (4 GiB).
pub fn size(world: anytype, opts: Options) error{ImageTooLarge}!usize {
    var s = codec.Sink.counting();
    writeInto(&s, world, opts);
    if (s.too_large) return error.ImageTooLarge;
    return s.pos;
}

/// Write the image of `world` into `out` and return the used prefix. Live rows only; no allocation.
pub fn write(world: anytype, out: []u8, opts: Options) WriteError![]u8 {
    var s = codec.Sink.toBuffer(out);
    writeInto(&s, world, opts);
    if (s.too_large) return error.ImageTooLarge;
    if (s.overflowed()) return error.BufferTooSmall;
    return out[0..s.pos];
}

pub fn writeAlloc(gpa: std.mem.Allocator, world: anytype, opts: Options) (std.mem.Allocator.Error || error{ImageTooLarge})![]u8 {
    const buf = try gpa.alloc(u8, try size(world, opts));
    errdefer gpa.free(buf);
    return write(world, buf, opts) catch |e| switch (e) {
        error.ImageTooLarge => error.ImageTooLarge,
        error.BufferTooSmall => unreachable,
    };
}

fn section(r: *codec.Reader) error{BadImage}![]const u8 {
    return r.bytes(try r.r32());
}

const Sections = struct { info: Info, type_text: []const u8, world_bytes: []const u8 };

fn parseSections(image: []const u8) RestoreError!Sections {
    var r: codec.Reader = .{ .data = image };
    if (!std.mem.eql(u8, try r.bytes(4), &magic)) return error.BadImage;
    var hr: codec.Reader = .{ .data = try section(&r) };
    const version = try hr.r32();
    if (version == 1) return error.BadImage; // the v1 signature cannot mark non-exhaustive enums
    if (version != format_version) return error.UnsupportedVersion;
    var info: Info = .{ .gabkit_build = try hr.int(u64), .game_build = try hr.int(u64), .type_text = &.{}, .states = &.{} };
    const type_text = try section(&r);
    info.type_text = type_text;
    const world_bytes = try section(&r);
    info.states = try section(&r);
    if (r.remaining() != 0) return error.BadImage;
    // The state section must be exactly its entries: a count that runs short or long is damage.
    var sr: codec.Reader = .{ .data = info.states };
    for (0..try sr.r32()) |_| {
        _ = try sr.bytes(try sr.r32());
        _ = try sr.bytes(try sr.r32());
    }
    if (sr.remaining() != 0) return error.BadImage;
    return .{ .info = info, .type_text = type_text, .world_bytes = world_bytes };
}

/// Read only the header and plugin states of an image (no World needed), to validate them before a restore swaps
/// anything in.
pub fn inspect(image: []const u8) RestoreError!Info {
    return (try parseSections(image)).info;
}

/// What `peek` reads from the first bytes of an image.
pub const Peek = struct {
    gabkit_build: u64,
    game_build: u64,
    /// The layout signature text. It equals `registry.signature(World)` when the image was written by the same World type.
    type_text: []const u8,
};

/// Reads the builds and the layout signature from the start of an image, so a tool can say whether a file belongs to the
/// running game without reading all of it. `error.Truncated` when `prefix` ends inside those sections (read more of the file
/// and call again); the other errors are `inspect`'s.
pub fn peek(prefix: []const u8) (RestoreError || error{Truncated})!Peek {
    if (prefix.len < magic.len) return error.Truncated;
    if (!std.mem.eql(u8, prefix[0..magic.len], &magic)) return error.BadImage;
    var r: codec.Reader = .{ .data = prefix, .pos = magic.len };
    const head_len = r.r32() catch return error.Truncated;
    var hr: codec.Reader = .{ .data = r.bytes(head_len) catch return error.Truncated };
    const version = try hr.r32();
    if (version == 1) return error.BadImage;
    if (version != format_version) return error.UnsupportedVersion;
    const gabkit_build = try hr.int(u64);
    const game_build = try hr.int(u64);
    const type_len = r.r32() catch return error.Truncated;
    return .{ .gabkit_build = gabkit_build, .game_build = game_build, .type_text = r.bytes(type_len) catch return error.Truncated };
}

/// Restore `image` into `world` with the default options (see `restoreWith`).
pub fn restore(gpa: std.mem.Allocator, image: []const u8, world: anytype, report: *Report) RestoreError!Info {
    return restoreWith(gpa, image, world, report, .{});
}

/// Restore `image` into `world`. A fresh World is built on the side and swapped in only on success, so a failed
/// restore (including `OutOfMemory`) leaves `world` untouched; `report` lists what migration changed, and names the
/// field that failed. Runtime-capacity containers in the image are allocated from `gpa` at exactly the capacity the
/// image saved, so a restored or rewound run replays the saved one (call `resize` afterwards for more room); those
/// the image lacks are started like the live World's. The image's containers are bounded by
/// `opts.max_container_bytes`, its type section by `opts.max_type_bytes`. Each container is allocated once, so the
/// peak is the live World plus the restored one. The old storage is released on success. With
/// `opts.on_field_error = .default` a field that cannot migrate takes its default instead of failing the restore.
pub fn restoreWith(gpa: std.mem.Allocator, image: []const u8, world: anytype, report: *Report, opts: RestoreOptions) RestoreError!Info {
    const World = worldType(@TypeOf(world));
    comptime registry.validate(World);
    report.* = .{};

    const sec = try parseSections(image);
    if (sec.type_text.len > opts.max_type_bytes) return error.BadImage;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const root = try schema.Parser.parse(arena.allocator(), sec.type_text);

    const scratch = try gpa.create(World);
    defer gpa.destroy(scratch);
    scratch.* = .{};
    var ok = false;
    defer if (!ok) memory.releaseRuntime(gpa, scratch);

    // The scratch World starts unstarted: each container the image holds is allocated once, at its saved capacity, as
    // it is read; only those it lacks are then started like the live World's. So a restore holds at most the live
    // World plus the restored one, not a second copy at the live capacities.
    var ctx: codec.Ctx = .{ .gpa = gpa, .report = report, .budget = opts.max_container_bytes, .on_field_error = opts.on_field_error };
    defer ctx.deinit();
    var wr: codec.Reader = .{ .data = sec.world_bytes };
    try codec.convertInto(World, root, &wr, &ctx, scratch, comptime registry.shortName(@typeName(World)));
    if (wr.remaining() != 0) return error.BadImage;
    switch (opts.lacking) {
        inline else => |how| try memory.startLacking(gpa, root, scratch, world, how),
    }

    memory.releaseRuntime(gpa, world);
    // A byte copy, not `world.* = scratch.*`: a Debug build copies an aggregate through a World-sized stack temporary.
    @memcpy(std.mem.asBytes(world), std.mem.asBytes(scratch));
    ok = true;
    return sec.info;
}
