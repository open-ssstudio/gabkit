//! `SpriteInstance` and the bulk writer that fills a `SpriteLayer.instances` slice from columns of game data.
//!
//! The drawer copies a layer's `instances` slice to the GPU as is, so the fastest way to produce one is to write
//! the 16-byte records straight from the columns the game keeps (`Table.col()` slices, or plain `[]f32`
//! arrays) in one loop: no per-sprite call, no struct copied through a helper, one 16-byte store per sprite.

const std = @import("std");
const builtin = @import("builtin");

/// One instanced sprite. Position is the sprite's pivot anchor in layer units.
pub const SpriteInstance = extern struct {
    x: f32,
    y: f32,
    /// Uniform, greater than zero.
    scale: f32,
    /// Index into the sheet's regions. The shader clamps it to `region_count - 1`.
    region: u16,
    /// Bit 0 mirrors around the anchor, like `Placement.flip_x`.
    flags: u8 = 0,
    /// Flash weight 0..255, colour from `SpriteLayer.flash`.
    flash: u8 = 0,

    pub const flip_x: u8 = 1;
};

comptime {
    if (@sizeOf(SpriteInstance) != 16) @compileError("sprite-instanced.vert reads 16-byte instances");
    if (builtin.cpu.arch.endian() != .little) @compileError("writeSprites packs region, flags and flash into one little-endian word");
}

/// Columns of per-sprite data, one entry per row. `x.len` is the row count; every other column that is not empty
/// must be at least that long. An empty column means "the same value for every row" (`SpriteDefaults`).
pub const SpriteColumns = struct {
    x: []const f32,
    y: []const f32,
    /// Uniform scale, greater than zero.
    scale: []const f32 = &.{},
    region: []const u16 = &.{},
    /// Bit 0 mirrors (`SpriteInstance.flip_x`). A `bool` column works too: `std.mem.sliceAsBytes(table.col(.flip))`,
    /// since true is 1.
    flags: []const u8 = &.{},
    flash: []const u8 = &.{},
    /// A row is written only when its byte is non-zero (a free `Table` slot, a clip that is not playing). Empty: all rows.
    /// Use `std.mem.sliceAsBytes` on a `bool` column.
    live: []const u8 = &.{},
};

/// The value of every column the caller leaves empty.
pub const SpriteDefaults = struct {
    scale: f32 = 1,
    region: u16 = 0,
    flags: u8 = 0,
    flash: u8 = 0,
};

pub const SpriteWrite = struct {
    /// Write the rows in this order (a y-sort, a visible list) instead of 0 to `x.len`. Each entry must be below `x.len`;
    /// the output holds at most `order.len` sprites.
    order: ?[]const u32 = null,
    /// Added to every `x` and `y` (a drop shadow's offset). A position of -0 turns into +0 when an offset is given.
    offset: [2]f32 = .{ 0, 0 },
    defaults: SpriteDefaults = .{},
};

/// Where the sprites of `writeSpritesSplit` go: a row whose `mask` byte is non-zero goes to `out`, the others to
/// the main output (dying enemies drawn by a second layer with a material, for instance).
pub const SpriteSplit = struct {
    mask: []const u8,
    out: []SpriteInstance,
};

pub const SpriteCounts = struct { len: usize, split_len: usize };

/// Writes one `SpriteInstance` per live row of `cols` into the front of `out` and returns how many it wrote. The result
/// equals building each `SpriteInstance` by hand row by row (`.x = cols.x[i] + offset[0]` and so on) and skipping the
/// rows whose `live` byte is zero, in the same order.
///
/// `out` must hold every row (`cols.x.len`, or `opts.order.len`), not only the live ones: the loop stores before
/// it knows whether to keep the record. A `SpriteLayer` for the drawer is `out[0..n]`.
pub fn writeSprites(out: []SpriteInstance, cols: SpriteColumns, opts: SpriteWrite) usize {
    return switch (variantOf(cols, opts)) {
        inline 0...7 => |v| run(v & 1 != 0, v & 2 != 0, v & 4 != 0, false, out, &.{}, cols, opts, &.{}).len,
    };
}

/// `writeSprites` with a second output: rows whose `split.mask` byte is non-zero are written to `split.out`, the rest
/// to `out`. Both outputs must hold every row.
pub fn writeSpritesSplit(out: []SpriteInstance, split: SpriteSplit, cols: SpriteColumns, opts: SpriteWrite) SpriteCounts {
    return switch (variantOf(cols, opts)) {
        inline 0...7 => |v| run(v & 1 != 0, v & 2 != 0, v & 4 != 0, true, out, split.out, cols, opts, split.mask),
    };
}

/// The loop is compiled once per combination of the options that change its shape, a `u3` of bit 0 ordered, bit 1
/// shifted and bit 2 dense (every column but `live` given and `live` too, so no read needs the broadcast mask).
fn variantOf(cols: SpriteColumns, opts: SpriteWrite) u3 {
    const moved = opts.offset[0] != 0 or opts.offset[1] != 0;
    const dense = cols.scale.len != 0 and cols.region.len != 0 and cols.flags.len != 0 and cols.flash.len != 0 and cols.live.len != 0;
    return @as(u3, @intFromBool(opts.order != null)) | @as(u3, @intFromBool(moved)) << 1 | @as(u3, @intFromBool(dense)) << 2;
}

/// A column that is either a slice or one repeated value, read without a branch: `p[i & m]`. A dense loop reads `p[i]`.
fn Col(comptime T: type) type {
    return struct {
        p: [*]const T,
        m: usize,

        fn of(s: []const T, one: *const T) @This() {
            return if (s.len == 0) .{ .p = @ptrCast(one), .m = 0 } else .{ .p = s.ptr, .m = std.math.maxInt(usize) };
        }

        inline fn at(c: @This(), i: usize, comptime dense: bool) T {
            return if (dense) c.p[i] else c.p[i & c.m];
        }

        /// Four rows from `i`: a load, or the repeated value.
        inline fn at4(c: @This(), i: usize) @Vector(4, T) {
            return if (c.m == 0) @splat(c.p[0]) else @as(*align(1) const [4]T, @ptrCast(c.p + i)).*;
        }
    };
}

const U4 = @Vector(4, u32);

fn run(
    comptime ordered: bool,
    comptime offset: bool,
    comptime dense: bool,
    comptime split: bool,
    out: []SpriteInstance,
    alt: []SpriteInstance,
    cols: SpriteColumns,
    opts: SpriteWrite,
    mask_slice: []const u8,
) SpriteCounts {
    const rows = cols.x.len;
    const count = if (ordered) opts.order.?.len else rows;
    std.debug.assert(cols.y.len >= rows);
    inline for (.{ cols.scale, cols.region, cols.flags, cols.flash, cols.live }) |c| std.debug.assert(c.len == 0 or c.len >= rows);
    std.debug.assert(out.len >= count);
    if (split) {
        std.debug.assert(alt.len >= count);
        std.debug.assert(mask_slice.len >= rows);
    }

    const d = opts.defaults;
    const one: u8 = 1;
    const zero: u8 = 0;
    const x = cols.x.ptr;
    const y = cols.y.ptr;
    const scale = Col(f32).of(cols.scale, &d.scale);
    const region = Col(u16).of(cols.region, &d.region);
    const flags = Col(u8).of(cols.flags, &d.flags);
    const flash = Col(u8).of(cols.flash, &d.flash);
    const live = Col(u8).of(cols.live, &one);
    const to_alt = Col(u8).of(mask_slice, &zero);
    const dx = opts.offset[0];
    const dy = opts.offset[1];
    const order: []const u32 = if (ordered) opts.order.? else &.{};

    var n: usize = 0;
    var m: usize = 0;
    var j: usize = 0;
    // Rows in order, no split: four at a time, transposed from the columns into four records.
    if (!ordered and !split) while (j + 4 <= count) : (j += 4) {
        const vx: @Vector(4, f32) = @as(*align(1) const [4]f32, @ptrCast(x + j)).*;
        const vy: @Vector(4, f32) = @as(*align(1) const [4]f32, @ptrCast(y + j)).*;
        const px = if (offset) vx + @as(@Vector(4, f32), @splat(dx)) else vx;
        const py = if (offset) vy + @as(@Vector(4, f32), @splat(dy)) else vy;
        const tail: U4 = @as(U4, @intCast(region.at4(j))) | @as(U4, @intCast(flags.at4(j))) << @splat(16) | @as(U4, @intCast(flash.at4(j))) << @splat(24);
        const a: U4 = @bitCast(px);
        const b: U4 = @bitCast(py);
        const c: U4 = @bitCast(scale.at4(j));
        const ab_lo = @shuffle(u32, a, b, [4]i32{ 0, -1, 1, -2 });
        const ab_hi = @shuffle(u32, a, b, [4]i32{ 2, -3, 3, -4 });
        const ct_lo = @shuffle(u32, c, tail, [4]i32{ 0, -1, 1, -2 });
        const ct_hi = @shuffle(u32, c, tail, [4]i32{ 2, -3, 3, -4 });
        const records = [4]U4{
            @shuffle(u32, ab_lo, ct_lo, [4]i32{ 0, 1, -1, -2 }),
            @shuffle(u32, ab_lo, ct_lo, [4]i32{ 2, 3, -3, -4 }),
            @shuffle(u32, ab_hi, ct_hi, [4]i32{ 0, 1, -1, -2 }),
            @shuffle(u32, ab_hi, ct_hi, [4]i32{ 2, 3, -3, -4 }),
        };
        inline for (records, 0..) |record, lane| {
            @as(*[4]u32, @ptrCast(&out[n])).* = record;
            n += @intFromBool(live.at(j + lane, dense) != 0);
        }
    };
    while (j < count) : (j += 1) {
        const i: usize = if (ordered) order[j] else j;
        std.debug.assert(i < rows);
        const px = if (offset) x[i] + dx else x[i];
        const py = if (offset) y[i] + dy else y[i];
        const tail: u32 = @as(u32, region.at(i, dense)) | @as(u32, flags.at(i, dense)) << 16 | @as(u32, flash.at(i, dense)) << 24;
        const record: [4]u32 = .{ @bitCast(px), @bitCast(py), @bitCast(scale.at(i, dense)), tail };
        const keep = live.at(i, dense) != 0;
        if (split) {
            const other = to_alt.at(i, true) != 0;
            // One store, to the output the row belongs to (a select, not a branch).
            const dst: *[4]u32 = @ptrCast(if (other) &alt[m] else &out[n]);
            dst.* = record;
            n += @intFromBool(keep and !other);
            m += @intFromBool(keep and other);
        } else {
            @as(*[4]u32, @ptrCast(&out[n])).* = record;
            n += @intFromBool(keep);
        }
    }
    return .{ .len = n, .split_len = m };
}

test "writeSprites equals the hand-written loop" {
    const n = 37;
    var x: [n]f32 = undefined;
    var y: [n]f32 = undefined;
    var s: [n]f32 = undefined;
    var region: [n]u16 = undefined;
    var flags: [n]u8 = undefined;
    var flash: [n]u8 = undefined;
    var live: [n]u8 = undefined;
    var mask: [n]u8 = undefined;
    var order: [n]u32 = undefined;
    for (0..n) |i| {
        x[i] = @floatFromInt(i * 3);
        y[i] = @as(f32, @floatFromInt(i)) * 0.5 - 4;
        s[i] = 0.25 + @as(f32, @floatFromInt(i % 5));
        region[i] = @intCast(i * 7 % 300);
        flags[i] = @intCast(i % 2);
        flash[i] = @intCast(i * 11 % 256);
        live[i] = @intFromBool(i % 4 != 1);
        mask[i] = @intFromBool(i % 3 == 0);
        order[i] = @intCast((i * 13) % n);
    }
    const cols: SpriteColumns = .{ .x = &x, .y = &y, .scale = &s, .region = &region, .flags = &flags, .flash = &flash, .live = &live };

    var got: [n]SpriteInstance = undefined;
    var want: [n]SpriteInstance = undefined;
    var alt_got: [n]SpriteInstance = undefined;
    var alt_want: [n]SpriteInstance = undefined;
    var all_want: [n]SpriteInstance = undefined;

    for ([_]bool{ false, true }) |ordered| for ([_]bool{ false, true }) |shifted| for ([_]bool{ false, true }) |bare| {
        const c: SpriteColumns = if (bare) .{ .x = &x, .y = &y } else cols;
        const opts: SpriteWrite = .{
            .order = if (ordered) &order else null,
            .offset = if (shifted) .{ 1.5, 2 } else .{ 0, 0 },
            .defaults = .{ .scale = 0.75, .region = 9, .flags = 1, .flash = 3 },
        };
        var all: usize = 0;
        var wn: usize = 0;
        var wm: usize = 0;
        for (0..n) |j| {
            const i = if (ordered) order[j] else j;
            if (!bare and live[i] == 0) continue;
            const r: SpriteInstance = .{
                .x = if (shifted) x[i] + 1.5 else x[i],
                .y = if (shifted) y[i] + 2 else y[i],
                .scale = if (bare) 0.75 else s[i],
                .region = if (bare) 9 else region[i],
                .flags = if (bare) 1 else flags[i],
                .flash = if (bare) 3 else flash[i],
            };
            all_want[all] = r;
            all += 1;
            if (mask[i] != 0) {
                alt_want[wm] = r;
                wm += 1;
            } else {
                want[wn] = r;
                wn += 1;
            }
        }
        const plain = writeSprites(&got, c, opts);
        try std.testing.expectEqual(all, plain);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(all_want[0..all]), std.mem.sliceAsBytes(got[0..plain]));

        const counts = writeSpritesSplit(&got, .{ .mask = &mask, .out = &alt_got }, c, opts);
        try std.testing.expectEqual(wn, counts.len);
        try std.testing.expectEqual(wm, counts.split_len);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want[0..wn]), std.mem.sliceAsBytes(got[0..counts.len]));
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(alt_want[0..wm]), std.mem.sliceAsBytes(alt_got[0..counts.split_len]));
    };
}

test "writeSprites keeps the bits of an unshifted position and accepts a bool column" {
    const nz = [_]f32{ -0.0, 1, std.math.inf(f32) };
    const flip = [_]bool{ true, false, true };
    var out: [3]SpriteInstance = undefined;
    const n = writeSprites(&out, .{ .x = &nz, .y = &nz, .flags = std.mem.sliceAsBytes(&flip) }, .{});
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, -0.0))), @as(u32, @bitCast(out[0].x)));
    try std.testing.expectEqual(SpriteInstance.flip_x, out[0].flags);
    try std.testing.expectEqual(@as(u8, 0), out[1].flags);
    try std.testing.expectEqual(@as(f32, 1), out[0].scale);
}
