//! The parameter block of a sprite material, as the shader itself declares it (docs/ui-stack.md, "Materials", and
//! docs/formats/material-layout.md). `host/scripts/shaders.sh --material` writes one layout file per shader, from SPIR-V
//! reflection of the block at set 3, binding 0; GabKit's eight built-in materials have hand-written layouts here.
//!
//! Three readers share this file: the UI baker checks screen values against a layout, `addMaterialShader` turns a layout into
//! the shader's `Params` extern struct at compile time, and the host compares layout hashes when a screen names a shader.
//! It depends on nothing but `std`, so a generated material module can import a copy of it.
const std = @import("std");

/// The version of the layout file format (`.version` in a layout file).
pub const version: u32 = 1;
/// Largest parameter block a material may have, in bytes (`Material.params` in the host).
pub const max_size = 64;
/// A `vec2` member with this name is filled by the runtime with the node's size in device pixels.
pub const node_size_name = "node_size";
/// A `float` member with this name is filled by the runtime with the screen's clock in seconds.
pub const time_name = "time";

/// The GLSL type of a block member. Arrays, matrices and structs are `other`: they keep their bytes and cannot be set from
/// a screen or animated.
pub const Kind = enum {
    float,
    vec2,
    vec3,
    vec4,
    int,
    ivec2,
    ivec3,
    ivec4,
    uint,
    uvec2,
    uvec3,
    uvec4,
    other,

    /// Components of a scalar or vector, 0 for `other`.
    pub fn lanes(kind: Kind) u8 {
        return switch (kind) {
            .float, .int, .uint => 1,
            .vec2, .ivec2, .uvec2 => 2,
            .vec3, .ivec3, .uvec3 => 3,
            .vec4, .ivec4, .uvec4 => 4,
            .other => 0,
        };
    }

    /// Float members can be animated by a clip or a bound motion.
    pub fn animatable(kind: Kind) bool {
        return switch (kind) {
            .float, .vec2, .vec3, .vec4 => true,
            else => false,
        };
    }

    /// The number type of a member's lanes.
    pub const Scalar = enum { float, int, uint, other };

    /// The number type of each lane: `float` for `float` to `vec4`, `int` and `uint` for their vectors, `other` for `other`.
    pub fn scalar(kind: Kind) Scalar {
        return switch (kind) {
            .float, .vec2, .vec3, .vec4 => .float,
            .int, .ivec2, .ivec3, .ivec4 => .int,
            .uint, .uvec2, .uvec3, .uvec4 => .uint,
            .other => .other,
        };
    }
};

/// One member of a parameter block.
pub const Member = struct {
    /// The member's name in the shader: the name a screen sets it by.
    name: []const u8,
    kind: Kind,
    /// Byte offset in the block (std140).
    offset: u16,
    /// Bytes of an `other` member; ignored for the rest, whose size follows from the kind.
    size: u16 = 0,

    /// The bytes the member takes in the block: 4 per lane, or `size` for an `other` member.
    pub fn byteSize(m: Member) u16 {
        return if (m.kind == .other) m.size else @as(u16, m.kind.lanes()) * 4;
    }
};

/// What a layout file holds.
pub const Layout = struct {
    /// The file format version. `problem` refuses any other than `version`.
    version: u32 = version,
    /// The shader's name: the name a screen's `.materials` preset gives as `.shader`, and `MaterialDesc.name`.
    name: []const u8,
    /// The block size in bytes, as reflection reports it.
    size: u16,
    /// The block's members, in any order.
    members: []const Member = &.{},

    /// The member called `name`, or null.
    pub fn member(l: Layout, name: []const u8) ?Member {
        for (l.members) |m| if (std.mem.eql(u8, m.name, name)) return m;
        return null;
    }

    /// The offset of the runtime-filled member `name` of kind `kind`, or null when the block has none.
    pub fn filled(l: Layout, name: []const u8, kind: Kind) ?u16 {
        const m = l.member(name) orelse return null;
        return if (m.kind == kind) m.offset else null;
    }

    /// Why the layout cannot be used, or null when it is valid.
    pub fn problem(l: Layout) ?[]const u8 {
        if (l.version != version) return "unsupported layout version";
        if (l.name.len == 0) return "the layout has no shader name";
        if (l.size > max_size) return "the parameter block is larger than 64 bytes";
        if (l.size % 4 != 0) return "the block size is not a multiple of 4";
        for (l.members, 0..) |m, i| {
            if (m.name.len == 0) return "a member has no name";
            if (m.name[0] == '_' and m.name.len > 1 and for (m.name[1..]) |c| {
                if (!std.ascii.isDigit(c)) break false;
            } else true) return "a member name like _0 is reserved for the padding Params generates";
            if (m.offset % 4 != 0) return "a member is not on a 4-byte boundary";
            if (m.byteSize() == 0 or @as(u32, m.offset) + m.byteSize() > l.size) return "a member lies outside the block";
            for (l.members[0..i]) |other| {
                if (std.mem.eql(u8, m.name, other.name)) return "two members have the same name";
                if (m.offset < other.offset + other.byteSize() and other.offset < m.offset + m.byteSize()) return "two members overlap";
            }
            if (std.mem.eql(u8, m.name, node_size_name) and m.kind != .vec2) return "a member named node_size must be a vec2";
            if (std.mem.eql(u8, m.name, time_name) and m.kind != .float) return "a member named time must be a float";
        }
        return null;
    }
};

/// A hash of a layout's size and members (names, kinds, offsets and sizes), not of its file's bytes. A screen baked against
/// one layout carries it, and the host refuses to draw it with a shader whose layout hashes differently.
pub fn hash(l: Layout) u64 {
    var h = std.hash.Wyhash.init(version);
    h.update(std.mem.asBytes(&l.size));
    for (l.members) |m| {
        h.update(std.mem.asBytes(&@as(u32, @intCast(m.name.len))));
        h.update(m.name);
        h.update(&.{@intFromEnum(m.kind)});
        h.update(std.mem.asBytes(&m.offset));
        h.update(std.mem.asBytes(&m.byteSize()));
    }
    return h.final();
}

/// Errors of `read` and `readAll`. `error.InvalidLayout` means a problem was written to the message writer.
pub const ReadError = error{InvalidLayout} || std.mem.Allocator.Error || std.Io.Writer.Error;

/// Parses and checks one layout file: valid ZON of this format, `Layout.problem`, not a built-in's name, and not the name of
/// one of `others` (the layouts read before it). Strings go to `arena`. A problem is written to `msg` as `path: ...` lines
/// and fails with `error.InvalidLayout`.
pub fn read(gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8, source: [:0]const u8, others: []const Layout, msg: *std.Io.Writer) ReadError!Layout {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const l = std.zon.parse.fromSlice(Layout, .{ .gpa = gpa, .arena = arena, .source = source, .diagnostics = &diagnostics }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try msg.print("{f}", .{diagnostics.fmt(path)});
        return error.InvalidLayout;
    };
    var why = l.problem();
    if (builtin(l.name) != null) why = "the name of a built-in material";
    for (others) |other| {
        if (std.mem.eql(u8, other.name, l.name)) why = "a second layout for the same shader";
    }
    if (why) |message| {
        try msg.print("{s}: material layout '{s}': {s}\n", .{ path, l.name, message });
        return error.InvalidLayout;
    }
    return l;
}

/// Reads the layout files at `paths` (relative to `dir`) with `read`, reporting every bad one before failing.
pub fn readAll(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, paths: []const []const u8, msg: *std.Io.Writer) ReadError![]Layout {
    const out = try arena.alloc(Layout, paths.len);
    var bad = false;
    for (paths, out, 0..) |path, *layout, i| {
        layout.* = .{ .name = "", .size = 0 };
        const source = dir.readFileAllocOptions(io, path, arena, .limited(1 << 20), .of(u8), 0) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try msg.print("{s}: cannot read the material layout: {s}\n", .{ path, @errorName(err) });
            bad = true;
            continue;
        };
        layout.* = read(gpa, arena, path, source, out[0..i], msg) catch |err| switch (err) {
            error.InvalidLayout => {
                bad = true;
                continue;
            },
            else => |e| return e,
        };
    }
    if (bad) return error.InvalidLayout;
    return out;
}

/// The extern struct of a layout, with zeroed defaults: each member under its own name at its own offset, and padding
/// named `_0`, `_1` and so on. `addMaterialShader` exposes it as `Params`.
pub fn Params(comptime l: Layout) type {
    comptime {
        if (l.problem()) |message| @compileError("material layout '" ++ l.name ++ "': " ++ message);
        var sorted: [l.members.len]Member = l.members[0..l.members.len].*;
        std.mem.sort(Member, &sorted, {}, struct {
            fn less(_: void, a: Member, b: Member) bool {
                return a.offset < b.offset;
            }
        }.less);
        const max_fields = 2 * sorted.len + 1;
        var names: [max_fields][]const u8 = undefined;
        var types: [max_fields]type = undefined;
        var attrs: [max_fields]std.builtin.Type.Struct.FieldAttributes = undefined;
        var count = 0;
        var at = 0;
        var pads = 0;
        for (sorted ++ [_]Member{.{ .name = "", .kind = .other, .offset = l.size }}) |m| {
            if (m.offset > at) {
                const Pad = [m.offset - at]u8;
                names[count] = std.fmt.comptimePrint("_{d}", .{pads});
                types[count] = Pad;
                attrs[count] = .{ .default_value_ptr = &std.mem.zeroes(Pad) };
                count += 1;
                pads += 1;
            }
            if (m.name.len == 0) break;
            const T = switch (m.kind) {
                .float => f32,
                .vec2 => [2]f32,
                .vec3 => [3]f32,
                .vec4 => [4]f32,
                .int => i32,
                .ivec2 => [2]i32,
                .ivec3 => [3]i32,
                .ivec4 => [4]i32,
                .uint => u32,
                .uvec2 => [2]u32,
                .uvec3 => [3]u32,
                .uvec4 => [4]u32,
                .other => [m.size]u8,
            };
            names[count] = m.name;
            types[count] = T;
            attrs[count] = .{ .default_value_ptr = &std.mem.zeroes(T) };
            count += 1;
            at = m.offset + m.byteSize();
        }
        const final_names = names[0..count].*;
        const final_types = types[0..count].*;
        const final_attrs = attrs[0..count].*;
        return @Struct(.@"extern", null, &final_names, &final_types, &final_attrs);
    }
}

/// One of GabKit's built-in materials, which share one shader and are told apart by `id` (the host's `MaterialId`). Its
/// `block` is what the host's constructor starts from: the id in the fourth word and an amount of 1 where a constructor
/// applies the effect fully by default.
pub const Builtin = struct {
    /// The host's material id, kept in the fourth word of the block.
    id: u16,
    layout: Layout,
    /// The 64-byte block a preset of this material starts from.
    block: [16]f32,
};

fn builtinBlock(id: u16, amount: f32) [16]f32 {
    var block: [16]f32 = @splat(0);
    block[0] = amount;
    block[3] = @floatFromInt(id);
    return block;
}

fn mem(name: []const u8, kind: Kind, offset: u16) Member {
    return .{ .name = name, .kind = kind, .offset = offset };
}

/// The built-ins a screen can name as a `.shader`, with the members their constructors in `host/src/gpu/materials.zig`
/// document. The fourth word of the block (offset 12) is the material id and is no member.
pub const builtins = [_]Builtin{
    .{ .id = 1, .block = builtinBlock(1, 0), .layout = .{ .name = "flash", .size = 32, .members = &.{ mem("amount", .float, 0), mem("color", .vec4, 16) } } },
    .{ .id = 2, .block = builtinBlock(2, 1), .layout = .{ .name = "tint", .size = 32, .members = &.{ mem("amount", .float, 0), mem("mode", .float, 4), mem("color", .vec4, 16) } } },
    .{ .id = 3, .block = builtinBlock(3, 1), .layout = .{ .name = "outline", .size = 32, .members = &.{ mem("amount", .float, 0), mem("width", .float, 4), mem("color", .vec4, 16) } } },
    .{ .id = 4, .block = builtinBlock(4, 0), .layout = .{ .name = "dissolve", .size = 32, .members = &.{ mem("threshold", .float, 0), mem("edge_width", .float, 4), mem("cell", .float, 8), mem("edge", .vec4, 16) } } },
    .{ .id = 5, .block = builtinBlock(5, 1), .layout = .{ .name = "palette", .size = 16, .members = &.{ mem("amount", .float, 0), mem("row", .float, 4) } } },
    .{ .id = 6, .block = builtinBlock(6, 0), .layout = .{ .name = "grayscale", .size = 16, .members = &.{mem("amount", .float, 0)} } },
    .{ .id = 7, .block = builtinBlock(7, 0), .layout = .{ .name = "glow", .size = 32, .members = &.{ mem("amount", .float, 0), mem("core", .float, 4), mem("soft", .float, 8), mem("color", .vec4, 16) } } },
    .{ .id = 8, .block = builtinBlock(8, 0), .layout = .{ .name = "cracks", .size = 48, .members = &.{ mem("damage", .float, 0), mem("offset_x", .float, 4), mem("offset_y", .float, 8), mem("ink", .vec4, 16), mem("edge", .vec4, 32) } } },
};

/// The built-in material called `name` (`"glow"`, `"outline"` and so on), or null.
pub fn builtin(name: []const u8) ?*const Builtin {
    for (&builtins) |*b| if (std.mem.eql(u8, b.layout.name, name)) return b;
    return null;
}

/// `Params` of the built-in material `name` (`"glow"`, `"outline"` and so on), for `Tree.setMaterialParam` offsets:
/// `@offsetOf(material_layout.BuiltinParams("glow"), "amount")`.
pub fn BuiltinParams(comptime name: []const u8) type {
    return Params((builtin(name) orelse @compileError("no built-in material '" ++ name ++ "'")).layout);
}

test "built-in layouts are valid and keep clear of the id word" {
    for (builtins) |b| {
        try std.testing.expectEqual(@as(?[]const u8, null), b.layout.problem());
        for (b.layout.members) |member| try std.testing.expect(member.offset + member.byteSize() <= 12 or member.offset >= 16);
    }
}

test "Params follows the std140 offsets of a mixed block" {
    // The block of the design note's reflection test: phase, axis, size, width, tint, kind, slope.
    const l: Layout = .{ .name = "mixed", .size = 72, .members = &.{
        mem("phase", .float, 0), mem("axis", .vec3, 16), mem("size", .vec2, 32), mem("width", .float, 40),
        mem("tint", .vec4, 48),  mem("kind", .int, 64),  mem("slope", .float, 68),
    } };
    try std.testing.expectEqualStrings("the parameter block is larger than 64 bytes", l.problem().?);
    const small: Layout = comptime .{ .name = "small", .size = 48, .members = &.{ mem("tint", .vec4, 32), mem("phase", .float, 0), mem("axis", .vec3, 16) } };
    const P = Params(small);
    try std.testing.expectEqual(48, @sizeOf(P));
    try std.testing.expectEqual(0, @offsetOf(P, "phase"));
    try std.testing.expectEqual(16, @offsetOf(P, "axis"));
    try std.testing.expectEqual(32, @offsetOf(P, "tint"));
    const p: P = .{ .tint = .{ 1, 2, 3, 4 } };
    try std.testing.expectEqual(@as(f32, 0), p.phase);
    try std.testing.expectEqual(16, @offsetOf(BuiltinParams("glow"), "color"));
    try std.testing.expectEqual(32, @offsetOf(BuiltinParams("cracks"), "edge"));
}

test "a layout file parses and hashes by content" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text =
        \\.{ .version = 1, .name = "stripes", .size = 16, .members = .{ .{ .name = "tint", .kind = .vec4, .offset = 0 } } }
    ;
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const l = try read(gpa, arena.allocator(), "test.layout.zon", text, &.{}, &sink.writer);
    try std.testing.expectEqualStrings("stripes", l.name);
    try std.testing.expectEqual(Kind.vec4, l.member("tint").?.kind);
    const same: Layout = .{ .name = "other name", .size = 16, .members = &.{mem("tint", .vec4, 0)} };
    try std.testing.expectEqual(hash(l), hash(same));
    const moved: Layout = .{ .name = "stripes", .size = 32, .members = &.{mem("tint", .vec4, 16)} };
    try std.testing.expect(hash(l) != hash(moved));
    try std.testing.expectEqualStrings("a member named time must be a float", (Layout{ .name = "t", .size = 16, .members = &.{mem("time", .vec2, 0)} }).problem().?);
}
