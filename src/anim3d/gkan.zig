//! GKAN: the 3D skeleton and animation container written by `gk-asset-bake` next to a skinned GKMS mesh (kind
//! `anim3d`, spec in docs/formats/anim3d.md). It wraps ozz-animation's own archives (one per skeleton, one per animation)
//! in a small header with names, counts, the skin joint map and a content hash. Pure Zig, std only: the baker writes it
//! and `gk_anim3d` reads it; ozz itself is only needed to load the archives.
//!
//! `Gkan.parse` validates the whole blob once (offsets, ranges, counts, joint map, hash) and returns errors, never
//! asserts. After that the accessors cannot fail and allocate nothing. The ozz archives inside are opaque here.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const magic = "GKAN".*;
pub const format_version: u16 = 1;
pub const alignment = 16;
pub const header_size = 64;
pub const skeleton_size = 64;
pub const animation_size = 48;

/// ozz's skeleton limit (`Skeleton::kMaxJoints`); the joints of a baked skeleton include the ancestors of the skin's joints.
pub const max_joints = 1024;
pub const max_skeletons = 256;

pub const anim_additive: u32 = 1 << 0;

pub const Error = error{
    Truncated,
    BadMagic,
    UnsupportedVersion,
    BadHeader,
    BadSize,
    BadOffset,
    BadRange,
    BadReserved,
    BadFlags,
    BadValue,
    BadSkeleton,
    BadAnimation,
    BadHash,
};

fn alignUp(n: u64) u64 {
    return (n + (alignment - 1)) & ~@as(u64, alignment - 1);
}

fn u32At(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn allZero(b: []const u8) bool {
    for (b) |x| if (x != 0) return false;
    return true;
}

// --- writer --------------------------------------------------------------------------------------------------------

pub const AnimationIn = struct {
    name: []const u8,
    additive: bool = false,
    duration: f32,
    /// An ozz animation archive.
    payload: []const u8,
};

pub const SkeletonIn = struct {
    /// The skin's name.
    name: []const u8 = "",
    /// Index of the skin in the GKMS mesh this was baked with, and that skin's identity (`gk_mesh` `Skin.hash`).
    skin: u32,
    skin_hash: u64,
    /// Joints of the ozz skeleton, ancestors of the skin joints included.
    joint_count: u32,
    /// For each joint of the skin, in the GKMS skin order, its index in the ozz skeleton.
    skin_to_joint: []const u16,
    /// An ozz skeleton archive.
    payload: []const u8,
    animations: []const AnimationIn = &.{},
};

pub const Description = struct {
    skeletons: []const SkeletonIn = &.{},
};

pub const BuildError = error{ InvalidDescription, TooLarge } || Allocator.Error;

pub fn build(a: Allocator, d: Description) BuildError![]u8 {
    if (d.skeletons.len > max_skeletons) return error.InvalidDescription;
    var anim_total: u64 = 0;
    var strings_len: u64 = 0;
    for (d.skeletons) |s| {
        if (s.joint_count == 0 or s.joint_count > max_joints or s.skin_to_joint.len == 0 or s.skin_to_joint.len > max_joints) return error.InvalidDescription;
        for (s.skin_to_joint) |j| if (j >= s.joint_count) return error.InvalidDescription;
        if (s.payload.len == 0) return error.InvalidDescription;
        strings_len += s.name.len;
        anim_total += s.animations.len;
        for (s.animations) |an| {
            if (an.payload.len == 0 or !std.math.isFinite(an.duration) or an.duration <= 0) return error.InvalidDescription;
            strings_len += an.name.len;
        }
    }
    var at: u64 = header_size;
    const skeletons_off = at;
    at += @as(u64, d.skeletons.len) * skeleton_size;
    const animations_off = at;
    at += anim_total * animation_size;
    const strings_off = at;
    at += strings_len;
    const data_off = alignUp(at);
    at = data_off;
    // Per skeleton: the joint map, its archive, then each animation's archive, every one 16-aligned.
    const max_blobs = d.skeletons.len * 2 + anim_total;
    const offs = try a.alloc(u64, max_blobs);
    defer a.free(offs);
    var k: usize = 0;
    for (d.skeletons) |s| {
        offs[k] = at;
        k += 1;
        at = alignUp(at + @as(u64, s.skin_to_joint.len) * 2);
        offs[k] = at;
        k += 1;
        at = alignUp(at + s.payload.len);
        for (s.animations) |an| {
            offs[k] = at;
            k += 1;
            at = alignUp(at + an.payload.len);
        }
    }
    if (at > std.math.maxInt(u32)) return error.TooLarge;
    const buf = try a.alloc(u8, @intCast(at));
    errdefer a.free(buf);
    @memset(buf, 0);

    @memcpy(buf[0..4], &magic);
    std.mem.writeInt(u16, buf[4..6], format_version, .little);
    std.mem.writeInt(u32, buf[8..12], @intCast(at), .little);
    std.mem.writeInt(u32, buf[12..16], @intCast(d.skeletons.len), .little);
    std.mem.writeInt(u32, buf[16..20], @intCast(anim_total), .little);
    std.mem.writeInt(u32, buf[20..24], @intCast(skeletons_off), .little);
    std.mem.writeInt(u32, buf[24..28], @intCast(animations_off), .little);
    std.mem.writeInt(u32, buf[28..32], @intCast(strings_off), .little);
    std.mem.writeInt(u32, buf[32..36], @intCast(strings_len), .little);
    std.mem.writeInt(u32, buf[36..40], @intCast(data_off), .little);

    var str_at: u32 = 0;
    const put = struct {
        fn str(b: []u8, base: u64, cursor: *u32, field: usize, text: []const u8) void {
            std.mem.writeInt(u32, b[field..][0..4], cursor.*, .little);
            std.mem.writeInt(u32, b[field + 4 ..][0..4], @intCast(text.len), .little);
            @memcpy(b[@intCast(base + cursor.*)..][0..text.len], text);
            cursor.* += @intCast(text.len);
        }
        fn w32(b: []u8, field: usize, v: u32) void {
            std.mem.writeInt(u32, b[field..][0..4], v, .little);
        }
    };
    k = 0;
    var anim_at: u32 = 0;
    for (d.skeletons, 0..) |s, si| {
        const e: usize = @intCast(skeletons_off + si * skeleton_size);
        put.str(buf, strings_off, &str_at, e, s.name);
        put.w32(buf, e + 8, s.skin);
        put.w32(buf, e + 12, @intCast(s.skin_to_joint.len));
        put.w32(buf, e + 16, s.joint_count);
        const map_off = offs[k];
        const payload_off = offs[k + 1];
        k += 2;
        put.w32(buf, e + 20, @intCast(payload_off));
        put.w32(buf, e + 24, @intCast(s.payload.len));
        put.w32(buf, e + 28, @intCast(map_off));
        std.mem.writeInt(u64, buf[e + 32 ..][0..8], s.skin_hash, .little);
        put.w32(buf, e + 40, anim_at);
        put.w32(buf, e + 44, @intCast(s.animations.len));
        for (s.skin_to_joint, 0..) |j, q| std.mem.writeInt(u16, buf[@intCast(map_off + q * 2)..][0..2], j, .little);
        @memcpy(buf[@intCast(payload_off)..][0..s.payload.len], s.payload);
        for (s.animations) |an| {
            const x: usize = @intCast(animations_off + @as(u64, anim_at) * animation_size);
            put.str(buf, strings_off, &str_at, x, an.name);
            put.w32(buf, x + 8, @intCast(si));
            put.w32(buf, x + 12, if (an.additive) anim_additive else 0);
            put.w32(buf, x + 16, @bitCast(an.duration));
            put.w32(buf, x + 20, s.joint_count);
            put.w32(buf, x + 24, @intCast(offs[k]));
            put.w32(buf, x + 28, @intCast(an.payload.len));
            @memcpy(buf[@intCast(offs[k])..][0..an.payload.len], an.payload);
            k += 1;
            anim_at += 1;
        }
    }
    std.mem.writeInt(u64, buf[40..48], std.hash.XxHash3.hash(0, buf[header_size..]), .little);
    return buf;
}

// --- reader --------------------------------------------------------------------------------------------------------

pub const Skeleton = struct {
    name: []const u8,
    skin: u32,
    skin_joint_count: u32,
    joint_count: u32,
    skin_hash: u64,
    /// The ozz skeleton archive.
    payload: []const u8,
    first_animation: u32,
    animation_count: u32,
};

pub const Animation = struct {
    name: []const u8,
    skeleton: u32,
    additive: bool,
    duration: f32,
    /// The ozz animation archive.
    payload: []const u8,
};

pub const Gkan = struct {
    bytes: []const u8,
    skeleton_count: u32,
    animation_count: u32,
    skeletons_off: u32,
    animations_off: u32,
    strings_off: u32,
    strings_len: u32,
    data_off: u32,

    /// Validates the whole blob. `bytes` must outlive the `Gkan`. No alignment is required of the bytes, but the ozz
    /// archives inside start 16-aligned relative to them.
    pub fn parse(bytes: []const u8) Error!Gkan {
        if (bytes.len < header_size) return error.Truncated;
        if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.BadMagic;
        if (std.mem.readInt(u16, bytes[4..6], .little) != format_version) return error.UnsupportedVersion;
        if (std.mem.readInt(u16, bytes[6..8], .little) != 0) return error.BadFlags;
        if (u32At(bytes, 8) != bytes.len or bytes.len > std.math.maxInt(u32)) return error.BadSize;
        if (!allZero(bytes[48..64])) return error.BadReserved;
        const g: Gkan = .{
            .bytes = bytes,
            .skeleton_count = u32At(bytes, 12),
            .animation_count = u32At(bytes, 16),
            .skeletons_off = u32At(bytes, 20),
            .animations_off = u32At(bytes, 24),
            .strings_off = u32At(bytes, 28),
            .strings_len = u32At(bytes, 32),
            .data_off = u32At(bytes, 36),
        };
        if (g.skeleton_count > max_skeletons) return error.BadHeader;
        const size: u64 = bytes.len;
        var at: u64 = header_size;
        if (g.skeletons_off != at) return error.BadOffset;
        at += @as(u64, g.skeleton_count) * skeleton_size;
        if (g.animations_off != at) return error.BadOffset;
        at += @as(u64, g.animation_count) * animation_size;
        if (g.strings_off != at) return error.BadOffset;
        at += g.strings_len;
        if (at > size) return error.Truncated;
        if (g.data_off != alignUp(at)) return error.BadOffset;
        if (g.data_off > size) return error.Truncated;
        if (std.mem.readInt(u64, bytes[40..48], .little) != std.hash.XxHash3.hash(0, bytes[header_size..])) return error.BadHash;
        try g.validateSkeletons();
        try g.validateAnimations();
        return g;
    }

    fn entry(g: Gkan, base: u32, size: u32, i: u32) []const u8 {
        std.debug.assert(@as(u64, base) + @as(u64, i + 1) * size <= g.bytes.len);
        return g.bytes[base + @as(usize, i) * size ..][0..size];
    }

    fn stringOk(g: Gkan, off: u32, len: u32) bool {
        return @as(u64, off) + len <= g.strings_len;
    }

    fn blobOk(g: Gkan, off: u32, len: u64) bool {
        return off % alignment == 0 and off >= g.data_off and @as(u64, off) + len <= g.bytes.len;
    }

    fn validateSkeletons(g: Gkan) Error!void {
        var next: u64 = 0;
        var i: u32 = 0;
        while (i < g.skeleton_count) : (i += 1) {
            const e = g.entry(g.skeletons_off, skeleton_size, i);
            if (!g.stringOk(u32At(e, 0), u32At(e, 4))) return error.BadRange;
            const skin_joints = u32At(e, 12);
            const joints = u32At(e, 16);
            if (skin_joints == 0 or skin_joints > max_joints or joints == 0 or joints > max_joints) return error.BadSkeleton;
            const payload_len = u32At(e, 24);
            if (payload_len == 0 or !g.blobOk(u32At(e, 20), payload_len)) return error.BadRange;
            const map_off = u32At(e, 28);
            if (!g.blobOk(map_off, @as(u64, skin_joints) * 2)) return error.BadRange;
            var k: u32 = 0;
            while (k < skin_joints) : (k += 1) {
                if (std.mem.readInt(u16, g.bytes[map_off + k * 2 ..][0..2], .little) >= joints) return error.BadSkeleton;
            }
            // The animations of a skeleton are contiguous, skeletons in order.
            if (u32At(e, 40) != next) return error.BadSkeleton;
            next += u32At(e, 44);
            if (next > g.animation_count) return error.BadSkeleton;
            if (!allZero(e[48..64])) return error.BadReserved;
        }
        if (next != g.animation_count) return error.BadSkeleton;
    }

    fn validateAnimations(g: Gkan) Error!void {
        var i: u32 = 0;
        while (i < g.animation_count) : (i += 1) {
            const e = g.entry(g.animations_off, animation_size, i);
            if (!g.stringOk(u32At(e, 0), u32At(e, 4))) return error.BadRange;
            const skel = u32At(e, 8);
            if (skel >= g.skeleton_count) return error.BadAnimation;
            // `i` lies in the animation range of its skeleton, which validateSkeletons made contiguous.
            const sk = g.skeleton(skel);
            if (i < sk.first_animation or i >= sk.first_animation + sk.animation_count) return error.BadAnimation;
            if (u32At(e, 12) & ~anim_additive != 0) return error.BadFlags;
            const duration: f32 = @bitCast(u32At(e, 16));
            if (!std.math.isFinite(duration) or duration <= 0) return error.BadValue;
            if (u32At(e, 20) != sk.joint_count) return error.BadAnimation;
            const len = u32At(e, 28);
            if (len == 0 or !g.blobOk(u32At(e, 24), len)) return error.BadRange;
            if (!allZero(e[32..48])) return error.BadReserved;
        }
    }

    fn str(g: Gkan, off: u32, len: u32) []const u8 {
        return g.bytes[g.strings_off + off ..][0..len];
    }

    pub fn skeleton(g: Gkan, i: u32) Skeleton {
        const e = g.entry(g.skeletons_off, skeleton_size, i);
        return .{
            .name = g.str(u32At(e, 0), u32At(e, 4)),
            .skin = u32At(e, 8),
            .skin_joint_count = u32At(e, 12),
            .joint_count = u32At(e, 16),
            .skin_hash = std.mem.readInt(u64, e[32..40], .little),
            .payload = g.bytes[u32At(e, 20)..][0..u32At(e, 24)],
            .first_animation = u32At(e, 40),
            .animation_count = u32At(e, 44),
        };
    }

    /// The ozz skeleton joint index of joint `j` of the skeleton's skin (the GKMS skin joint order).
    pub fn skinJoint(g: Gkan, skeleton_index: u32, j: u32) u16 {
        const e = g.entry(g.skeletons_off, skeleton_size, skeleton_index);
        std.debug.assert(j < u32At(e, 12));
        return std.mem.readInt(u16, g.bytes[u32At(e, 28) + j * 2 ..][0..2], .little);
    }

    pub fn animation(g: Gkan, i: u32) Animation {
        const e = g.entry(g.animations_off, animation_size, i);
        return .{
            .name = g.str(u32At(e, 0), u32At(e, 4)),
            .skeleton = u32At(e, 8),
            .additive = u32At(e, 12) & anim_additive != 0,
            .duration = @bitCast(u32At(e, 16)),
            .payload = g.bytes[u32At(e, 24)..][0..u32At(e, 28)],
        };
    }

    /// The global animation index of the clip called `name` on skeleton `skeleton_index`, if any.
    pub fn findAnimation(g: Gkan, skeleton_index: u32, name: []const u8) ?u32 {
        const sk = g.skeleton(skeleton_index);
        var i = sk.first_animation;
        while (i < sk.first_animation + sk.animation_count) : (i += 1) {
            if (std.mem.eql(u8, g.animation(i).name, name)) return i;
        }
        return null;
    }
};

// --- tests ---------------------------------------------------------------------------------------------------------

fn sample(a: Allocator) ![]u8 {
    return build(a, .{ .skeletons = &.{.{
        .name = "rig",
        .skin = 0,
        .skin_hash = 0x1234_5678_9abc_def0,
        .joint_count = 4,
        .skin_to_joint = &.{ 1, 2, 3 },
        .payload = "skeleton-archive",
        .animations = &.{
            .{ .name = "idle", .duration = 2, .payload = "idle-archive" },
            .{ .name = "wave", .duration = 1.5, .additive = true, .payload = "wave-archive-longer" },
        },
    }} });
}

test "round trip" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    try std.testing.expectEqual(@as(usize, 0), blob.len % alignment);
    const g = try Gkan.parse(blob);
    try std.testing.expectEqual(@as(u32, 1), g.skeleton_count);
    try std.testing.expectEqual(@as(u32, 2), g.animation_count);
    const s = g.skeleton(0);
    try std.testing.expectEqualStrings("rig", s.name);
    try std.testing.expectEqual(@as(u32, 3), s.skin_joint_count);
    try std.testing.expectEqual(@as(u32, 4), s.joint_count);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), s.skin_hash);
    try std.testing.expectEqualStrings("skeleton-archive", s.payload);
    try std.testing.expectEqual(@as(u16, 2), g.skinJoint(0, 1));
    try std.testing.expectEqual(@as(?u32, 1), g.findAnimation(0, "wave"));
    try std.testing.expectEqual(@as(?u32, null), g.findAnimation(0, "run"));
    const wave = g.animation(1);
    try std.testing.expect(wave.additive and wave.duration == 1.5 and wave.skeleton == 0);
    try std.testing.expectEqualStrings("wave-archive-longer", wave.payload);
    try std.testing.expectEqual(@as(usize, 0), (@intFromPtr(g.skeleton(0).payload.ptr) - @intFromPtr(blob.ptr)) % alignment);
    const again = try sample(a);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, blob, again);
}

test "an empty container parses" {
    const blob = try build(std.testing.allocator, .{});
    defer std.testing.allocator.free(blob);
    const g = try Gkan.parse(blob);
    try std.testing.expectEqual(@as(u32, 0), g.skeleton_count);
}

test "every truncation is rejected" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    var n: usize = 0;
    while (n < blob.len) : (n += 1) {
        if (Gkan.parse(blob[0..n])) |_| return error.TestExpectedError else |_| {}
    }
}

test "no byte flip parses unless the hash agrees, and none crashes" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const copy = try a.dupe(u8, blob);
    defer a.free(copy);
    var i: usize = 0;
    while (i < blob.len) : (i += 1) {
        for ([_]u8{ 0x00, 0xff, 0x80, 0x01 }) |x| {
            if (copy[i] == x) continue;
            copy[i] = x;
            if (Gkan.parse(copy)) |g| {
                // Only padding bytes (not covered by the content hash's meaning) can flip silently: still readable.
                var k: u32 = 0;
                while (k < g.skeleton_count) : (k += 1) _ = g.skeleton(k);
                k = 0;
                while (k < g.animation_count) : (k += 1) _ = g.animation(k);
            } else |_| {}
            copy[i] = blob[i];
        }
    }
}

fn expectParseError(a: Allocator, blob: []const u8, off: usize, comptime T: type, v: T, rehash: bool, want: anyerror) !void {
    const copy = try a.dupe(u8, blob);
    defer a.free(copy);
    std.mem.writeInt(T, copy[off..][0..@sizeOf(T)], v, .little);
    if (rehash) std.mem.writeInt(u64, copy[40..48], std.hash.XxHash3.hash(0, copy[header_size..]), .little);
    try std.testing.expectError(want, Gkan.parse(copy));
}

test "bad headers and entries name their error" {
    const a = std.testing.allocator;
    const blob = try sample(a);
    defer a.free(blob);
    const g = try Gkan.parse(blob);
    try expectParseError(a, blob, 0, u32, 0, false, error.BadMagic);
    try expectParseError(a, blob, 4, u16, 2, false, error.UnsupportedVersion);
    try expectParseError(a, blob, 6, u16, 1, false, error.BadFlags);
    try expectParseError(a, blob, 8, u32, @intCast(blob.len + 16), false, error.BadSize);
    try expectParseError(a, blob, 48, u32, 1, false, error.BadReserved);
    try expectParseError(a, blob, 40, u64, 1, false, error.BadHash);
    try expectParseError(a, blob, 20, u32, 80, false, error.BadOffset);
    try expectParseError(a, blob, 12, u32, 1000, false, error.BadHeader);
    // The hash is recomputed for the entry cases, so the entry checks themselves are what answers.
    const s0 = g.skeletons_off;
    try expectParseError(a, blob, s0 + 4, u32, 9999, true, error.BadRange);
    try expectParseError(a, blob, s0 + 12, u32, 0, true, error.BadSkeleton);
    try expectParseError(a, blob, s0 + 16, u32, 2000, true, error.BadSkeleton);
    try expectParseError(a, blob, s0 + 16, u32, 3, true, error.BadSkeleton); // a mapped joint (3) is no longer inside
    try expectParseError(a, blob, s0 + 20, u32, 4, true, error.BadRange);
    try expectParseError(a, blob, s0 + 24, u32, 0, true, error.BadRange);
    try expectParseError(a, blob, s0 + 28, u32, @intCast(blob.len), true, error.BadRange);
    try expectParseError(a, blob, s0 + 40, u32, 1, true, error.BadSkeleton);
    try expectParseError(a, blob, s0 + 44, u32, 1, true, error.BadSkeleton);
    try expectParseError(a, blob, s0 + 56, u32, 1, true, error.BadReserved);
    const a1 = g.animations_off + animation_size;
    try expectParseError(a, blob, a1 + 8, u32, 5, true, error.BadAnimation);
    try expectParseError(a, blob, a1 + 12, u32, 2, true, error.BadFlags);
    try expectParseError(a, blob, a1 + 16, u32, @bitCast(@as(f32, -1)), true, error.BadValue);
    try expectParseError(a, blob, a1 + 16, u32, 0x7fc00000, true, error.BadValue);
    try expectParseError(a, blob, a1 + 20, u32, 3, true, error.BadAnimation);
    try expectParseError(a, blob, a1 + 24, u32, 5, true, error.BadRange);
    try expectParseError(a, blob, a1 + 28, u32, 1 << 20, true, error.BadRange);
    try expectParseError(a, blob, a1 + 40, u32, 1, true, error.BadReserved);
}

test "the writer rejects an invalid description" {
    const a = std.testing.allocator;
    const ok: SkeletonIn = .{ .skin = 0, .skin_hash = 0, .joint_count = 2, .skin_to_joint = &.{ 0, 1 }, .payload = "x" };
    var bad = ok;
    bad.joint_count = 0;
    try std.testing.expectError(error.InvalidDescription, build(a, .{ .skeletons = &.{bad} }));
    bad = ok;
    bad.skin_to_joint = &.{ 0, 2 };
    try std.testing.expectError(error.InvalidDescription, build(a, .{ .skeletons = &.{bad} }));
    bad = ok;
    bad.payload = "";
    try std.testing.expectError(error.InvalidDescription, build(a, .{ .skeletons = &.{bad} }));
    bad = ok;
    bad.animations = &.{.{ .name = "z", .duration = 0, .payload = "x" }};
    try std.testing.expectError(error.InvalidDescription, build(a, .{ .skeletons = &.{bad} }));
}
