//! `List(T, capacity)`: a packed mass of rows with no ids. Rows stay in push order, changed only by `swapRemove`.
//! Same storage options as `Table`: columns or whole structs, comptime or runtime capacity.

const std = @import("std");
const builtin = @import("builtin");
const registry = @import("registry.zig");
const store_mod = @import("store.zig");
const codec = @import("codec.zig");
const schema = @import("schema.zig");
const table = @import("table.zig");

const Cap = store_mod.Cap;

pub const Options = table.Options;
pub const Stats = table.Stats;

pub fn List(comptime T: type, comptime cap_spec: anytype) type {
    return ListOf(T, cap_spec, .{});
}

pub fn ListOf(comptime T: type, comptime cap_spec: anytype, comptime opts: Options) type {
    comptime registry.validateRow(T);
    const cap = Cap.of(cap_spec);
    const St = store_mod.Store(T, cap, opts.layout);
    const all_names = St.field_names;

    return struct {
        const Self = @This();

        pub const Item = T;
        pub const gk_world_container = .list;
        pub const layout = opts.layout;
        pub const runtime_capacity = cap.runtime;

        pub const Row = store_mod.RowOf(T, all_names, false);
        pub const ConstRow = store_mod.RowOf(T, all_names, true);

        store: St = .{},
        n: u32 = 0,
        warned: bool = false,

        pub inline fn capacity(self: *const Self) u32 {
            return self.store.capacity();
        }

        pub inline fn len(self: *const Self) u32 {
            return self.n;
        }

        pub fn start(self: *Self, gpa: std.mem.Allocator, n: u32) std.mem.Allocator.Error!void {
            comptime std.debug.assert(cap.runtime);
            try self.store.start(gpa, n);
        }

        /// Change the capacity between ticks. Fails when live rows would not fit.
        pub fn resize(self: *Self, gpa: std.mem.Allocator, n: u32) (std.mem.Allocator.Error || error{CapacityExceeded})!void {
            comptime std.debug.assert(cap.runtime);
            if (n < self.n) return error.CapacityExceeded;
            try self.store.regrow(gpa, n, self.n);
        }

        pub fn release(self: *Self, gpa: std.mem.Allocator) void {
            comptime std.debug.assert(cap.runtime);
            if (self.capacity() == 0) return;
            self.store.release(gpa);
            self.* = .{};
        }

        /// Make this list a copy of `src` in its own storage (`memory.copy`). A runtime-capacity list reallocates only
        /// when the capacities differ, so copying between the same two lists allocates nothing once they match.
        pub fn copyFrom(self: *Self, gpa: std.mem.Allocator, src: *const Self) std.mem.Allocator.Error!void {
            comptime std.debug.assert(@typeInfo(Self).@"struct".field_names.len == 3); // store, n, warned: copied below
            if (comptime cap.runtime) {
                if (self.capacity() != src.capacity()) {
                    self.release(gpa);
                    if (src.capacity() > 0) try self.start(gpa, src.capacity());
                }
            }
            // Rows `[0..n]` and the header; a comptime-capacity list's rows past `n` are not read, so they are not copied.
            self.store.copyRows(&src.store, src.n);
            self.n = src.n;
            self.warned = src.warned;
        }

        pub fn stats(self: *const Self) Stats {
            return .{ .bytes = self.store.bytes(), .meta_bytes = 0, .live = self.n, .capacity = self.capacity() };
        }

        /// Append a row; returns its index.
        pub fn push(self: *Self, value: T) error{CapacityExceeded}!u32 {
            if (self.n >= self.capacity()) return error.CapacityExceeded;
            const i = self.n;
            self.store.load(i, value);
            self.n += 1;
            if (opts.warn and !self.warned and @as(u64, self.n) * 5 >= @as(u64, self.capacity()) * 4) {
                self.warned = true;
                std.log.scoped(.gk_world).warn("List({s}) at {d} of {d} rows (80% of capacity)", .{ @typeName(T), self.n, self.capacity() });
            }
            return i;
        }

        /// Remove row `i` by moving the last row into its place. A loop that removes the row it is on must not
        /// advance its index.
        pub fn swapRemove(self: *Self, i: u32) void {
            std.debug.assert(i < self.n);
            self.n -= 1;
            if (i != self.n) self.store.copyRow(i, self.n);
        }

        pub fn clear(self: *Self) void {
            self.n = 0;
        }

        pub inline fn rowAt(self: anytype, comptime names: []const [:0]const u8, i: usize) store_mod.RowOf(T, names, store_mod.constOf(@TypeOf(self))) {
            @setRuntimeSafety(false);
            var r: store_mod.RowOf(T, names, store_mod.constOf(@TypeOf(self))) = undefined;
            inline for (names) |nm| @field(r, nm) = self.store.ptr(nm, i);
            return r;
        }

        pub fn get(self: anytype, i: u32) ?store_mod.RowOf(T, all_names, store_mod.constOf(@TypeOf(self))) {
            if (i >= self.n) return null;
            return self.rowAt(all_names, i);
        }

        pub fn read(self: *const Self, i: u32) ?T {
            if (i >= self.n) return null;
            return self.store.read(i);
        }

        /// The column slice of the live rows. Column layout only.
        pub inline fn col(self: anytype, comptime field: anytype) store_mod.SliceOf(@TypeOf(self), @FieldType(T, @tagName(field))) {
            return self.store.col(@tagName(field), self.n);
        }

        pub fn Iterator(comptime names: []const [:0]const u8, comptime mutable: bool) type {
            return struct {
                const It = @This();
                pub const Row = store_mod.RowOf(T, names, !mutable);
                t: if (mutable) *Self else *const Self,
                i: u32 = 0,
                end: u32,

                /// Rows in index order up to the length at creation; pushes made since are skipped.
                pub inline fn next(it: *It) ?It.Row {
                    if (it.i >= it.end or it.i >= it.t.n) return null;
                    const r = it.t.rowAt(names, it.i);
                    it.i += 1;
                    return r;
                }

                /// Remove the row `next` returned last, by moving the last row into its place. The moved row is
                /// visited next unless it was pushed after the iterator began. Invalidates that row's pointers.
                pub fn removeCurrent(it: *It) void {
                    comptime std.debug.assert(mutable);
                    std.debug.assert(it.i > 0);
                    const at = it.i - 1;
                    const last = it.t.n - 1;
                    it.t.swapRemove(at);
                    if (last < it.end) {
                        it.end -= 1;
                        it.i = at; // an original row moved into `at`
                    }
                }
            };
        }

        pub fn rows(self: anytype) Iterator(all_names, !store_mod.constOf(@TypeOf(self))) {
            return .{ .t = self, .end = self.n };
        }

        pub fn rowsOf(self: anytype, comptime pick: anytype) Iterator(store_mod.pickNames(T, pick), !store_mod.constOf(@TypeOf(self))) {
            return .{ .t = self, .end = self.n };
        }

        /// Bytes a runtime list of capacity `n` is charged: what it allocates, and at least one byte a slot, so the
        /// budget also bounds the length of a zero-size row type (every later hash, size and `rows` pass loops over it).
        fn restoreBytes(n: u32) u64 {
            return @as(u64, n) * @max(@sizeOf(T), 1);
        }

        /// Stream: capacity (snapshot only), length, then the rows in order.
        pub fn writeImage(self: *const Self, s: *codec.Sink) void {
            s.meta32(self.capacity());
            s.w32(self.n);
            if (comptime (codec.rawSize(T) orelse 1) == 0) return; // rows that write nothing
            for (0..self.n) |i| switch (opts.layout) {
                .columns => inline for (all_names) |nm| codec.write(s, @FieldType(T, nm), &@field(self.store.data, nm)[i]),
                .rows => codec.write(s, T, &self.store.data[i]),
            };
        }

        pub fn readImage(self: *Self, ctx: *codec.Ctx, r: *codec.Reader, node: *schema.Node, comptime path: []const u8) codec.Error!void {
            const src_cap = try r.r32();
            const src_len = try r.r32();
            if (src_len > src_cap) return error.BadImage;
            const child = node.child.?;
            // Rows that take image bytes must fit in what is left of the image before anything is allocated or looped
            // over for them. Rows that take none are bounded by the capacity below.
            try codec.fits(child, src_len, r);
            if (cap.runtime) {
                // Capacity is image state: exactly the saved one (0 leaves the list unstarted), so a rewind replays
                // the saved run. Charged to the restore budget before it is allocated.
                try ctx.charge(path, restoreBytes(src_cap));
                if (src_cap != self.capacity()) {
                    self.release(ctx.gpa);
                    if (src_cap > 0) self.start(ctx.gpa, src_cap) catch return error.OutOfMemory;
                }
            }
            if (src_len > self.capacity()) return ctx.fail(path, error.CapacityExceeded);
            const row_path = path ++ "." ++ comptime registry.shortName(@typeName(T));
            const same = codec.isSame(T, child, ctx, row_path);
            if (child.min_size == 0) {
                // Image rows of no bytes all read the same value: convert one and copy it. The copies are bounded by
                // the capacity (charged, or comptime); rows of a zero-size type need none.
                if (src_len > 0) {
                    var row: T = .{};
                    if (same) try codec.readInto(T, r, &row) else try codec.convertInto(T, child, r, ctx, &row, row_path);
                    if (@sizeOf(T) != 0) for (0..src_len) |i| self.store.load(i, row);
                }
            } else {
                var i: u32 = 0;
                while (i < src_len) : (i += 1) {
                    if (same) {
                        var row: T = undefined;
                        try codec.readInto(T, r, &row);
                        self.store.load(i, row);
                    } else {
                        var row: T = .{};
                        try codec.convertInto(T, child, r, ctx, &row, row_path);
                        self.store.load(i, row);
                    }
                }
            }
            self.n = src_len;
        }
    };
}
