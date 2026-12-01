//! `Table(T, capacity)`: generational rows with typed ids, stored as columns (default) or whole structs.
//!
//! Capacity is a comptime number or `.runtime` (set once with `start`, changed only by `resize`). Rows are walked
//! through an alive mask a 64-bit word at a time. Free slots hold the field defaults and are reused last-in first-out.

const std = @import("std");
const builtin = @import("builtin");
const registry = @import("registry.zig");
const store_mod = @import("store.zig");
const codec = @import("codec.zig");
const schema = @import("schema.zig");

const Cap = store_mod.Cap;
const Buf = store_mod.Buf;

pub const Layout = store_mod.Layout;

pub const Options = struct {
    layout: Layout = .columns,
    /// Log once when live rows pass 80% of capacity. On in Debug builds.
    warn: bool = builtin.mode == .debug,
};

pub const none_index: u32 = std.math.maxInt(u32);

pub const Stats = struct {
    /// Column bytes at the current capacity.
    bytes: usize,
    /// Bytes of per-row bookkeeping (alive mask, generations, free list, spawn stamps).
    meta_bytes: usize,
    live: u32,
    capacity: u32,
};

pub fn Table(comptime T: type, comptime cap_spec: anytype) type {
    return TableOf(T, cap_spec, .{});
}

pub fn TableOf(comptime T: type, comptime cap_spec: anytype, comptime opts: Options) type {
    comptime registry.validateRow(T);
    const cap = Cap.of(cap_spec);
    const rt = cap.runtime;
    const words: usize = (cap.n + 63) / 64;
    const St = store_mod.Store(T, cap, opts.layout);
    const all_names = St.field_names;
    const has_flags = @hasField(T, "flags");
    const FlagsInt = flagsInt(T);

    return struct {
        const Self = @This();

        pub const Item = T;
        pub const gk_world_container = .table;
        pub const layout = opts.layout;
        pub const runtime_capacity = rt;

        pub const Id = extern struct {
            index: u32 = none_index,
            generation: u32 = 0,

            pub const gk_world_id = true;
            pub const none: Id = .{};

            pub fn isNone(id: Id) bool {
                return id.index == none_index;
            }

            pub fn eql(a: Id, b: Id) bool {
                return a.index == b.index and a.generation == b.generation;
            }

            pub fn toU64(id: Id) u64 {
                return @as(u64, id.index) | (@as(u64, id.generation) << 32);
            }

            pub fn fromU64(v: u64) Id {
                return .{ .index = @truncate(v), .generation = @truncate(v >> 32) };
            }
        };

        pub const Row = store_mod.RowOf(T, all_names, false);
        pub const ConstRow = store_mod.RowOf(T, all_names, true);

        store: St = .{},
        alive: Buf(u64, rt, words) = if (rt) &.{} else @splat(0),
        gen: Buf(u32, rt, cap.n) = store_mod.bufDefault(u32, rt, cap.n),
        stamp: Buf(u64, rt, cap.n) = store_mod.bufDefault(u64, rt, cap.n),
        next_free: Buf(u32, rt, cap.n) = store_mod.bufDefault(u32, rt, cap.n),
        /// Slots ever used: the high-water mark. Rows at or above it do not exist.
        len: u32 = 0,
        live: u32 = 0,
        free_head: u32 = none_index,
        /// Spawn counter: iterators skip rows stamped after they were created. Not part of snapshots or hashes.
        counter: u64 = 0,
        /// Bumped by every add and remove; iterators re-check their word when it moves.
        version: u32 = 0,
        warned: bool = false,

        // -- buffers ------------------------------------------------------------------------------------------

        inline fn aliveMask(self: *const Self) []const u64 {
            return if (rt) self.alive else &self.alive;
        }

        inline fn aliveMaskMut(self: *Self) []u64 {
            return if (rt) self.alive else &self.alive;
        }

        inline fn gens(self: *Self) []u32 {
            return if (rt) self.gen else &self.gen;
        }

        inline fn gensC(self: *const Self) []const u32 {
            return if (rt) self.gen else &self.gen;
        }

        inline fn stamps(self: *const Self) []const u64 {
            return if (rt) self.stamp else &self.stamp;
        }

        inline fn stampsMut(self: *Self) []u64 {
            return if (rt) self.stamp else &self.stamp;
        }

        inline fn frees(self: *Self) []u32 {
            return if (rt) self.next_free else &self.next_free;
        }

        inline fn freesC(self: *const Self) []const u32 {
            return if (rt) self.next_free else &self.next_free;
        }

        inline fn isAlive(self: *const Self, i: usize) bool {
            return (self.aliveMask()[i >> 6] >> @intCast(i & 63)) & 1 != 0;
        }

        inline fn setAlive(self: *Self, i: usize, on: bool) void {
            const bit = @as(u64, 1) << @intCast(i & 63);
            const w = &self.aliveMaskMut()[i >> 6];
            if (on) w.* |= bit else w.* &= ~bit;
        }

        // -- capacity -----------------------------------------------------------------------------------------

        pub inline fn capacity(self: *const Self) u32 {
            return self.store.capacity();
        }

        pub fn count(self: *const Self) u32 {
            return self.live;
        }

        /// Allocate storage for `n` rows. Runtime capacity only; call once, before the first `add`.
        pub fn start(self: *Self, gpa: std.mem.Allocator, n: u32) std.mem.Allocator.Error!void {
            comptime std.debug.assert(rt);
            std.debug.assert(self.capacity() == 0 and n > 0);
            const w = (@as(usize, n) + 63) / 64;
            const alive = try gpa.alloc(u64, w);
            errdefer gpa.free(alive);
            const g = try gpa.alloc(u32, n);
            errdefer gpa.free(g);
            const s = try gpa.alloc(u64, n);
            errdefer gpa.free(s);
            const f = try gpa.alloc(u32, n);
            errdefer gpa.free(f);
            try self.store.start(gpa, n);
            @memset(alive, 0);
            self.alive = alive;
            self.gen = g;
            self.stamp = s;
            self.next_free = f;
        }

        /// Change the capacity between ticks. Fails when a slot at or above `n` has ever been used.
        pub fn resize(self: *Self, gpa: std.mem.Allocator, n: u32) (std.mem.Allocator.Error || error{CapacityExceeded})!void {
            comptime std.debug.assert(rt);
            if (n < self.len) return error.CapacityExceeded;
            const w = (@as(usize, n) + 63) / 64;
            const alive = try gpa.alloc(u64, w);
            errdefer gpa.free(alive);
            const g = try gpa.alloc(u32, n);
            errdefer gpa.free(g);
            const s = try gpa.alloc(u64, n);
            errdefer gpa.free(s);
            const f = try gpa.alloc(u32, n);
            errdefer gpa.free(f);
            try self.store.regrow(gpa, n, self.len);
            @memset(alive, 0);
            const keep_words = @min(w, self.alive.len);
            @memcpy(alive[0..keep_words], self.alive[0..keep_words]);
            @memcpy(g[0..self.len], self.gen[0..self.len]);
            @memcpy(s[0..self.len], self.stamp[0..self.len]);
            @memcpy(f[0..self.len], self.next_free[0..self.len]);
            gpa.free(self.alive);
            gpa.free(self.gen);
            gpa.free(self.stamp);
            gpa.free(self.next_free);
            self.alive = alive;
            self.gen = g;
            self.stamp = s;
            self.next_free = f;
        }

        /// Free runtime storage and reset to an empty, unstarted table.
        pub fn release(self: *Self, gpa: std.mem.Allocator) void {
            comptime std.debug.assert(rt);
            if (self.capacity() == 0) return;
            gpa.free(self.alive);
            gpa.free(self.gen);
            gpa.free(self.stamp);
            gpa.free(self.next_free);
            self.store.release(gpa);
            self.* = .{};
        }

        /// Make this table a copy of `src` in its own storage (`memory.copy`). A runtime-capacity table reallocates
        /// only when the capacities differ, so copying between the same two tables allocates nothing once they match.
        pub fn copyFrom(self: *Self, gpa: std.mem.Allocator, src: *const Self) std.mem.Allocator.Error!void {
            if (comptime rt) if (self.capacity() != src.capacity()) {
                self.release(gpa);
                if (src.capacity() > 0) try self.start(gpa, src.capacity());
            };
            // Slots `[0..len]` (the high-water mark: nothing past it is read) and the whole alive mask, one bit a slot.
            const n = src.len;
            self.store.copyRows(&src.store, n);
            @memcpy(self.aliveMaskMut(), src.aliveMask());
            @memcpy(self.gens()[0..n], src.gensC()[0..n]);
            @memcpy(self.stampsMut()[0..n], src.stamps()[0..n]);
            @memcpy(self.frees()[0..n], src.freesC()[0..n]);
            inline for (@typeInfo(Self).@"struct".field_names) |name| {
                if (comptime std.mem.eql(u8, name, "store") or std.mem.eql(u8, name, "alive") or std.mem.eql(u8, name, "gen") or
                    std.mem.eql(u8, name, "stamp") or std.mem.eql(u8, name, "next_free")) continue;
                @field(self.*, name) = @field(src.*, name);
            }
        }

        pub fn stats(self: *const Self) Stats {
            const c: usize = self.capacity();
            return .{
                .bytes = self.store.bytes(),
                .meta_bytes = ((c + 63) / 64) * 8 + c * 16,
                .live = self.live,
                .capacity = self.capacity(),
            };
        }

        fn noteUse(self: *Self) void {
            if (!opts.warn or self.warned) return;
            if (@as(u64, self.live) * 5 >= @as(u64, self.capacity()) * 4) {
                self.warned = true;
                std.log.scoped(.gk_world).warn("Table({s}) at {d} of {d} rows (80% of capacity)", .{ @typeName(T), self.live, self.capacity() });
            }
        }

        // -- ids ----------------------------------------------------------------------------------------------

        pub fn isLive(self: *const Self, id: Id) bool {
            if (id.index >= self.len) return false;
            return self.isAlive(id.index) and self.gensC()[id.index] == id.generation;
        }

        /// Bit `i & 63` of word `i / 64` says whether slot `i` is live: a caller that walks live rows (the World panel's
        /// paging) skips whole dead words with a popcount. Words past `len` are 0.
        pub inline fn aliveWord(self: *const Self, word: usize) u64 {
            if (word >= (self.len + 63) / 64) return 0;
            return self.aliveMask()[word];
        }

        /// The current id of a live slot.
        pub fn idAt(self: *const Self, index: u32) ?Id {
            if (index >= self.len or !self.isAlive(index)) return null;
            return .{ .index = index, .generation = self.gensC()[index] };
        }

        /// Add a row. Reuses the most recently freed slot first. A new row is skipped by iterators created earlier.
        pub fn add(self: *Self, value: T) error{CapacityExceeded}!Id {
            const i: u32 = blk: {
                if (self.free_head != none_index) {
                    const f = self.free_head;
                    self.free_head = self.freesC()[f];
                    break :blk f;
                }
                if (self.len >= self.capacity()) return error.CapacityExceeded;
                const f = self.len;
                self.len += 1;
                self.gens()[f] = 1;
                break :blk f;
            };
            self.store.load(i, value);
            self.setAlive(i, true);
            self.counter += 1;
            self.stampsMut()[i] = self.counter;
            self.version +%= 1;
            self.live += 1;
            self.noteUse();
            return .{ .index = i, .generation = self.gensC()[i] };
        }

        /// Remove a row. False when the id is stale or already removed. Nothing moves.
        pub fn remove(self: *Self, id: Id) bool {
            if (!self.isLive(id)) return false;
            self.freeSlot(id.index);
            return true;
        }

        fn freeSlot(self: *Self, i: u32) void {
            self.store.load(i, .{});
            self.setAlive(i, false);
            const g = &self.gens()[i];
            g.* +%= 1;
            if (g.* == 0) g.* = 1;
            self.frees()[i] = self.free_head;
            self.free_head = i;
            self.live -= 1;
            self.version +%= 1;
        }

        /// Remove every row.
        pub fn clear(self: *Self) void {
            var i: u32 = 0;
            while (i < self.len) : (i += 1) if (self.isAlive(i)) self.freeSlot(i);
        }

        // -- access -------------------------------------------------------------------------------------------

        pub inline fn rowAt(self: anytype, comptime names: []const [:0]const u8, i: usize) store_mod.RowOf(T, names, store_mod.constOf(@TypeOf(self))) {
            @setRuntimeSafety(false);
            var r: store_mod.RowOf(T, names, store_mod.constOf(@TypeOf(self))) = undefined;
            inline for (names) |n| @field(r, n) = self.store.ptr(n, i);
            return r;
        }

        /// The row of a live id; null for a stale or dead one. The row's pointers live until the next table change.
        pub fn get(self: anytype, id: Id) ?store_mod.RowOf(T, all_names, store_mod.constOf(@TypeOf(self))) {
            if (!self.isLive(id)) return null;
            return self.rowAt(all_names, id.index);
        }

        /// A copy of the whole value.
        pub fn read(self: *const Self, id: Id) ?T {
            if (!self.isLive(id)) return null;
            return self.store.read(id.index);
        }

        /// The column slice up to the high-water mark. Free slots hold defaults, so plain math over them is harmless.
        /// Column layout only.
        pub inline fn col(self: anytype, comptime field: anytype) store_mod.SliceOf(@TypeOf(self), @FieldType(T, @tagName(field))) {
            return self.store.col(@tagName(field), self.len);
        }

        // -- iteration ----------------------------------------------------------------------------------------

        pub fn Iterator(comptime names: []const [:0]const u8, comptime mutable: bool, comptime filtered: bool) type {
            return struct {
                const It = @This();
                pub const Row = store_mod.RowOf(T, names, !mutable);
                const TablePtr = if (mutable) *Self else *const Self;

                t: TablePtr,
                nwords: usize,
                /// Word being walked and the rows of it not yet returned.
                wi: usize = 0,
                w: u64 = 0,
                loaded: bool = false,
                done: bool = false,
                /// The table's mutation count when `w` was last checked against the alive mask.
                ver: u32,
                counter: u64,
                req: FlagsInt = 0,
                forbid: FlagsInt = 0,

                /// The next live row in ascending index order. Rows added since the iterator was made and rows
                /// removed since are skipped.
                pub inline fn next(it: *It) ?It.Row {
                    @setRuntimeSafety(false);
                    while (true) {
                        // The slow path works on a copy so the walk state stays in registers in the hot loop.
                        if (it.t.version != it.ver or it.w == 0) {
                            if (it.done) return null;
                            it.* = it.refresh();
                            continue;
                        }
                        const bit: u6 = @intCast(@ctz(it.w));
                        it.w &= it.w - 1;
                        const i = it.wi * 64 + bit;
                        if (filtered) {
                            const f: FlagsInt = @bitCast(it.t.store.ptr("flags", i).*);
                            if (f & it.req != it.req or f & it.forbid != 0) continue;
                        }
                        return it.t.rowAt(names, i);
                    }
                }

                /// The table changed since the last check (drop removed rows and rows respawned into a slot), or the
                /// word is used up (load the next one).
                fn refresh(self: It) It {
                    var o = self;
                    if (o.t.version != o.ver) {
                        o.ver = o.t.version;
                        if (o.loaded) o.w = o.filter(o.w & o.t.aliveMask()[o.wi]);
                    }
                    if (o.w == 0) {
                        const n = if (o.loaded) o.wi + 1 else 0;
                        if (n >= o.nwords) {
                            o.done = true;
                        } else {
                            o.wi = n;
                            o.loaded = true;
                            o.w = o.filter(o.t.aliveMask()[n]);
                        }
                    }
                    return o;
                }

                /// Clear the rows of `w` spawned after this iterator began.
                fn filter(it: *const It, w0: u64) u64 {
                    if (it.counter == it.t.counter) return w0;
                    var w = w0;
                    var m = w0;
                    while (m != 0) {
                        const bit: u6 = @intCast(@ctz(m));
                        m &= m - 1;
                        if (it.t.stampAt(it.wi * 64 + bit) > it.counter) w &= ~(@as(u64, 1) << bit);
                    }
                    return w;
                }

                fn toFiltered(it: It) Iterator(names, mutable, true) {
                    return .{ .t = it.t, .nwords = it.nwords, .wi = it.wi, .w = it.w, .loaded = it.loaded, .done = it.done, .ver = it.ver, .counter = it.counter, .req = it.req, .forbid = it.forbid };
                }

                /// Keep rows whose `flags` have every flag named true in `m`: `.with(.{ .burning = true })`.
                pub fn with(it: It, m: anytype) Iterator(names, mutable, true) {
                    var o = it.toFiltered();
                    o.req |= flagMask(m);
                    return o;
                }

                /// Keep rows whose `flags` have none of the flags named true in `m`.
                pub fn without(it: It, m: anytype) Iterator(names, mutable, true) {
                    var o = it.toFiltered();
                    o.forbid |= flagMask(m);
                    return o;
                }
            };
        }

        inline fn stampAt(self: *const Self, i: usize) u64 {
            return self.stamps()[i];
        }

        fn flagMask(m: anytype) FlagsInt {
            if (!has_flags) @compileError(@typeName(T) ++ " has no flags field");
            const Flags = @FieldType(T, "flags");
            var f: Flags = @bitCast(@as(FlagsInt, 0));
            inline for (@typeInfo(@TypeOf(m)).@"struct".field_names) |n| @field(f, n) = @field(m, n);
            return @bitCast(f);
        }

        fn makeIter(self: anytype, comptime names: []const [:0]const u8) Iterator(names, !store_mod.constOf(@TypeOf(self)), false) {
            return .{
                .t = self,
                .nwords = (self.len + 63) / 64,
                .ver = self.version,
                .counter = self.counter,
            };
        }

        /// Live rows with every field, in ascending index order.
        pub fn rows(self: anytype) Iterator(all_names, !store_mod.constOf(@TypeOf(self)), false) {
            return makeIter(self, all_names);
        }

        /// Live rows holding only the named fields: the cheap form for hot loops in dev builds.
        /// `t.rowsOf(.{ .body, .health })`.
        pub fn rowsOf(self: anytype, comptime pick: anytype) Iterator(store_mod.pickNames(T, pick), !store_mod.constOf(@TypeOf(self)), false) {
            return makeIter(self, store_mod.pickNames(T, pick));
        }

        // -- image --------------------------------------------------------------------------------------------

        /// Bytes a runtime table of capacity `n` allocates: rows, then the alive mask, generations, spawn stamps and
        /// free list (as `start` allocates them).
        fn restoreBytes(n: u32) u64 {
            return @as(u64, n) * (@sizeOf(T) + 4 + 8 + 4) + (@as(u64, n) + 63) / 64 * 8;
        }

        /// Stream: capacity (snapshot only), slots used, free count, free slots in reuse order, a generation per slot,
        /// then the live rows in ascending slot order.
        pub fn writeImage(self: *const Self, s: *codec.Sink) void {
            s.meta32(self.capacity());
            s.w32(self.len);
            var free_count: u32 = 0;
            var f = self.free_head;
            while (f != none_index) : (f = self.freesC()[f]) free_count += 1;
            s.w32(free_count);
            f = self.free_head;
            while (f != none_index) : (f = self.freesC()[f]) s.w32(f);
            const g = self.gensC();
            if (comptime @import("builtin").cpu.arch.endian() == .little) {
                s.bytes(std.mem.sliceAsBytes(g[0..self.len]));
            } else for (g[0..self.len]) |x| s.w32(x);
            const masks = self.aliveMask();
            for (masks[0 .. (self.len + 63) / 64], 0..) |m0, wi| {
                var m = m0;
                while (m != 0) {
                    const bit: u6 = @intCast(@ctz(m));
                    m &= m - 1;
                    self.writeRow(s, wi * 64 + bit);
                }
            }
        }

        inline fn writeRow(self: *const Self, s: *codec.Sink, i: usize) void {
            switch (opts.layout) {
                .columns => inline for (all_names) |n| codec.write(s, @FieldType(T, n), &@field(self.store.data, n)[i]),
                .rows => codec.write(s, T, &self.store.data[i]),
            }
        }

        /// Fill a fresh table from an image stream (`node` describes the stream's row type).
        pub fn readImage(self: *Self, ctx: *codec.Ctx, r: *codec.Reader, node: *schema.Node, comptime path: []const u8) codec.Error!void {
            const src_cap = try r.r32();
            const src_len = try r.r32();
            const free_count = try r.r32();
            if (free_count > src_len or src_len > src_cap) return error.BadImage;
            // The counts must fit in what is left of the image before anything is allocated for them.
            if (@as(u64, src_len) * 4 + @as(u64, free_count) * 4 > r.remaining()) return error.BadImage;
            try codec.fits(node.child.?, src_len - free_count, r);
            if (rt) {
                // Capacity is image state: exactly the saved one (0 leaves the table unstarted), so a rewind replays
                // the saved run. Charged to the restore budget before it is allocated.
                try ctx.charge(path, restoreBytes(src_cap));
                if (src_cap != self.capacity()) {
                    self.release(ctx.gpa);
                    if (src_cap > 0) self.start(ctx.gpa, src_cap) catch return error.OutOfMemory;
                }
            }
            const cap_now = self.capacity();
            const eff_len: u32 = @min(src_len, cap_now);
            const dropped_needed = src_len - eff_len;

            // Slots in the free list come off the alive mask; those past the capacity are dropped with the table tail.
            @memset(self.aliveMaskMut(), 0);
            var i: u32 = 0;
            while (i < eff_len) : (i += 1) self.setAlive(i, true);
            var prev: u32 = none_index;
            var dropped: u32 = 0;
            // One bit per dropped tail slot: a slot listed twice is damage (the live slots are caught by the mask).
            var seen_tail = std.bit_set.Dynamic.initEmpty(ctx.gpa, dropped_needed) catch return error.OutOfMemory;
            defer seen_tail.deinit(ctx.gpa);
            var k: u32 = 0;
            while (k < free_count) : (k += 1) {
                const f = try r.r32();
                if (f >= src_len) return error.BadImage;
                if (f >= eff_len) {
                    const bit = f - eff_len;
                    if (seen_tail.isSet(bit)) return error.BadImage;
                    seen_tail.set(bit);
                    dropped += 1;
                    continue;
                }
                if (!self.isAlive(f)) return error.BadImage;
                self.setAlive(f, false);
                if (prev == none_index) self.free_head = f else self.frees()[prev] = f;
                prev = f;
            }
            if (prev != none_index) self.frees()[prev] = none_index;
            if (dropped != dropped_needed) return ctx.fail(path, error.CapacityExceeded);

            const gb = try r.bytes(@as(usize, src_len) * 4);
            const g = self.gens();
            for (0..eff_len) |j| {
                g[j] = std.mem.readInt(u32, gb[j * 4 ..][0..4], .little);
                if (g[j] == 0) return error.BadImage; // generations start at 1 and never return to 0
            }
            // The dropped tail slots are not kept, but a generation of 0 there is damage all the same.
            for (eff_len..src_len) |j| if (std.mem.readInt(u32, gb[j * 4 ..][0..4], .little) == 0) return error.BadImage;

            self.len = eff_len;
            const row_path = path ++ "." ++ comptime registry.shortName(@typeName(T));
            const same = codec.isSame(T, node.child.?, ctx, row_path);
            var live: u32 = 0;
            var j: u32 = 0;
            while (j < eff_len) : (j += 1) {
                self.stampsMut()[j] = 0;
                if (!self.isAlive(j)) {
                    self.store.load(j, .{});
                    continue;
                }
                live += 1;
                if (same) {
                    var row: T = undefined;
                    try codec.readInto(T, r, &row);
                    self.store.load(j, row);
                } else {
                    var row: T = .{};
                    try codec.convertInto(T, node.child.?, r, ctx, &row, row_path);
                    self.store.load(j, row);
                }
            }
            self.live = live;
            self.counter = 0;
        }
    };
}

fn flagsInt(comptime T: type) type {
    if (!@hasField(T, "flags")) return u1;
    const F = @FieldType(T, "flags");
    const info = @typeInfo(F);
    if (info != .@"struct" or info.@"struct".layout != .@"packed") @compileError(@typeName(T) ++ ".flags must be a packed struct of bool flags");
    return info.@"struct".backing_integer.?;
}
