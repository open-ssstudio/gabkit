//! `List(T, capacity)`: a packed mass of rows with no ids. Rows stay in push order until `swapRemove` moves the last
//! row into a gap; `orderedRemove` and `retain` keep the order of the rows that stay.
//! Same storage options as `Table`: columns or whole structs, comptime or runtime capacity.
//!
//! Rows are a struct, a packed struct or a tagged union. A packed struct or union row is stored as whole rows whatever
//! `Options.layout` says (there are no field pointers into it): `get`, `rows()` and `retain` hand out `*T`, and
//! `col`, `rowsOf` are compile errors. The rows layout also gives `items()` and `mut()`, the live rows as one slice.
//!
//! `retain`'s `keep` receives `*T` whenever the rows are stored whole (a packed struct or union, or `.layout = .rows`),
//! and a row of field pointers in the columns layout. `get` and `rows()` still hand out field pointers for a plain
//! struct in either layout.

const std = @import("std");
const builtin = @import("builtin");
const registry = @import("registry.zig");
const store_mod = @import("store.zig");
const codec = @import("codec.zig");
const schema = @import("schema.zig");
const table = @import("table.zig");

const Cap = store_mod.Cap;

/// Debug builds only: `orderedRemove`, `retain`, `truncate` and `clear` count themselves so an iterator can assert it was not walking
/// while they ran. Release builds carry no field and no check.
const guard = builtin.mode == .debug;

pub const Options = table.Options;
pub const Stats = table.Stats;

pub fn List(comptime T: type, comptime cap_spec: anytype) type {
    return ListOf(T, cap_spec, .{});
}

pub fn ListOf(comptime T: type, comptime cap_spec: anytype, comptime opts: Options) type {
    comptime registry.validateListRow(T);
    const cap = Cap.of(cap_spec);
    // No field pointers into a packed struct or a union, so those rows are always stored whole.
    const whole = @typeInfo(T) != .@"struct" or @typeInfo(T).@"struct".layout == .@"packed";
    const lay: store_mod.Layout = if (whole) .rows else opts.layout;
    const St = store_mod.Store(T, cap, lay);
    const all_names = St.field_names;

    // The row handle: a struct of field pointers, or `*T` when the row is stored whole.
    const RowT = struct {
        fn of(comptime names: []const [:0]const u8, comptime is_const: bool) type {
            if (whole) return if (is_const) *const T else *T;
            return store_mod.RowOf(T, names, is_const);
        }
    };

    return struct {
        const Self = @This();

        pub const Item = T;
        pub const gk_world_container = .list;
        pub const layout = lay;
        pub const runtime_capacity = cap.runtime;

        pub const Row = RowT.of(all_names, false);
        pub const ConstRow = RowT.of(all_names, true);

        store: St = .{},
        n: u32 = 0,
        warned: bool = false,
        order_edits: if (guard) u32 else void = if (guard) 0 else {},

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
            comptime std.debug.assert(@typeInfo(Self).@"struct".field_names.len == 4); // store, n, warned: copied below; order_edits: bumped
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
            if (comptime guard) self.order_edits +%= 1; // the rows changed under any walk of this list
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

        /// Remove row `i` and move every later row down one place, so the rows stay in push order. Costs a memmove of
        /// the rows after `i`; prefer `swapRemove` when the order does not matter. A loop that removes the row it is on
        /// must not advance its index. **Do not call it while a `rows()` / `rowsOf()` iterator is walking**: the rows
        /// shift under the iterator and one is skipped (Debug builds panic at the next `next()`). To drop rows during a
        /// walk use `retain`, or `removeCurrent` when the order does not matter.
        pub fn orderedRemove(self: *Self, i: u32) void {
            std.debug.assert(i < self.n);
            if (comptime guard) self.order_edits +%= 1;
            if (i + 1 != self.n) self.store.shiftDown(i, self.n);
            self.n -= 1;
        }

        /// Keep the rows for which `keep(ctx, row)` returns true, in one compaction pass that preserves their order
        /// and allocates nothing; returns how many rows were removed. `row` is `*T` when the rows are stored whole (the rows
        /// layout, or a packed struct or union) and a mutable row of field pointers in the columns layout, so `keep` may
        /// update a row it keeps. `ctx` is passed through (`{}` when unused).
        ///
        /// Contract for `keep`: `row` is valid only during that call, so `keep` must not keep it, and must not read or
        /// keep pointers to other rows of this list (rows move while the pass runs). It must not push to or remove from
        /// this list. It returns `bool` and cannot fail. Do not call `retain` while a `rows()` iterator is walking.
        pub fn retain(self: *Self, ctx: anytype, comptime keep: anytype) u32 {
            if (comptime guard) self.order_edits +%= 1;
            var w: u32 = 0;
            var i: u32 = 0;
            const n = self.n;
            while (i < n) : (i += 1) {
                if (keep(ctx, if (comptime lay == .rows) self.store.rowPtr(i) else self.rowAt(all_names, i))) {
                    if (w != i) self.store.copyRow(w, i);
                    w += 1;
                }
            }
            self.n = w;
            return n - w;
        }

        /// Keep the first `n` rows and drop the rest; allocates nothing. The end step of a manual compaction loop:
        /// walk `mut()` or `rows()`, write the kept rows forward, then `truncate` to the count kept (use `retain` when
        /// the loop body needs no calls back into game code). `items()` / `mut()` slices taken before the call still show
        /// the old length.
        pub fn truncate(self: *Self, n: u32) void {
            std.debug.assert(n <= self.n);
            if (comptime guard) self.order_edits +%= 1;
            self.n = n;
        }

        pub fn clear(self: *Self) void {
            if (comptime guard) self.order_edits +%= 1; // a `rows()` walk across a clear is the same hazard as `truncate`
            self.n = 0;
        }

        pub inline fn rowAt(self: anytype, comptime names: []const [:0]const u8, i: usize) RowT.of(names, store_mod.constOf(@TypeOf(self))) {
            @setRuntimeSafety(false);
            if (comptime whole) return self.store.rowPtr(i);
            var r: RowT.of(names, store_mod.constOf(@TypeOf(self))) = undefined;
            inline for (names) |nm| @field(r, nm) = self.store.ptr(nm, i);
            return r;
        }

        pub fn get(self: anytype, i: u32) ?RowT.of(all_names, store_mod.constOf(@TypeOf(self))) {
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

        /// The live rows as one contiguous slice, for `for (list.items()) |e|`. Rows layout only (a compile error in the
        /// columns layout). Valid until the next `push`, `swapRemove`, `orderedRemove`, `retain`, `clear`, `resize`,
        /// `release` or snapshot restore.
        pub inline fn items(self: *const Self) []const T {
            return self.store.rowSlice(self.n);
        }

        /// `items()` for writing: `for (list.mut()) |*e| e.hp -= 1`. The same validity rule.
        pub inline fn mut(self: *Self) []T {
            return self.store.rowSlice(self.n);
        }

        pub fn Iterator(comptime names: []const [:0]const u8, comptime mutable: bool) type {
            return struct {
                const It = @This();
                pub const Row = RowT.of(names, !mutable);
                t: if (mutable) *Self else *const Self,
                i: u32 = 0,
                end: u32,
                edits: if (guard) u32 else void = if (guard) 0 else {},

                /// Rows in index order up to the length at creation; pushes made since are skipped.
                pub inline fn next(it: *It) ?It.Row {
                    if (comptime guard) std.debug.assert(it.edits == it.t.order_edits); // orderedRemove or retain during the walk
                    if (it.i >= it.end or it.i >= it.t.n) return null;
                    const r = it.t.rowAt(names, it.i);
                    it.i += 1;
                    return r;
                }

                /// The index of the row `next` returned last. Not valid before the first row or after
                /// `removeCurrent` (the row moved in is returned by the next `next`, with its new index).
                pub inline fn index(it: *const It) u32 {
                    std.debug.assert(it.i > 0);
                    return it.i - 1;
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
            return .{ .t = self, .end = self.n, .edits = if (guard) self.order_edits else {} };
        }

        pub fn rowsOf(self: anytype, comptime pick: anytype) if (whole) @compileError("rowsOf() needs plain struct rows; use rows() or items()") else Iterator(store_mod.pickNames(T, pick), !store_mod.constOf(@TypeOf(self))) {
            return .{ .t = self, .end = self.n, .edits = if (guard) self.order_edits else {} };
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
            for (0..self.n) |i| switch (lay) {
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
                    var row: T = codec.defaultOf(T);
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
                        var row: T = codec.defaultOf(T);
                        try codec.convertInto(T, child, r, ctx, &row, row_path);
                        self.store.load(i, row);
                    }
                }
            }
            self.n = src_len;
        }
    };
}
