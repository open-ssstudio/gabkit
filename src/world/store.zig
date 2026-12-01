//! Row storage shared by `Table` and `List`: one array per field (`.columns`) or one array of whole structs (`.rows`),
//! with comptime capacity or runtime capacity (slices owned by the caller's allocator).

const std = @import("std");

pub const Layout = enum { columns, rows };

pub const Cap = struct {
    runtime: bool,
    n: u32,

    pub fn of(comptime spec: anytype) Cap {
        return switch (@typeInfo(@TypeOf(spec))) {
            .comptime_int, .int => blk: {
                if (spec <= 0 or spec >= std.math.maxInt(u32) - 1) @compileError("capacity must be in 1..4294967293");
                break :blk .{ .runtime = false, .n = spec };
            },
            .enum_literal => if (spec == .runtime) .{ .runtime = true, .n = 0 } else @compileError("capacity is a number or .runtime"),
            else => @compileError("capacity is a number or .runtime"),
        };
    }
};

/// A fixed array, or a slice when the capacity is a runtime value.
pub fn Buf(comptime X: type, comptime runtime: bool, comptime n: usize) type {
    return if (runtime) []X else [n]X;
}

pub fn bufDefault(comptime X: type, comptime runtime: bool, comptime n: usize) Buf(X, runtime, n) {
    return if (runtime) &.{} else undefined;
}

pub fn constOf(comptime P: type) bool {
    return @typeInfo(P).pointer.attrs.@"const";
}

pub fn PtrTo(comptime SelfPtr: type, comptime FT: type) type {
    return if (constOf(SelfPtr)) *const FT else *FT;
}

pub fn SliceOf(comptime SelfPtr: type, comptime FT: type) type {
    return if (constOf(SelfPtr)) []const FT else []FT;
}

/// A struct with the same field names as `T` holding a pointer to each field (only the named ones).
pub fn RowOf(comptime T: type, comptime names: []const [:0]const u8, comptime is_const: bool) type {
    comptime {
        var nm: [names.len][:0]const u8 = undefined;
        var ty: [names.len]type = undefined;
        for (names, 0..) |n, k| {
            nm[k] = n;
            ty[k] = if (is_const) *const @FieldType(T, n) else *@FieldType(T, n);
        }
        const final_nm = nm;
        const final_ty = ty;
        return @Struct(.auto, null, &final_nm, &final_ty, &@splat(.{}));
    }
}

/// Field names from a tuple of enum literals, checked against `T`.
pub fn pickNames(comptime T: type, comptime pick: anytype) []const [:0]const u8 {
    comptime {
        var out: [pick.len][:0]const u8 = undefined;
        for (pick, 0..) |p, k| {
            out[k] = @tagName(p);
            if (!@hasField(T, out[k])) @compileError(@typeName(T) ++ " has no field '" ++ out[k] ++ "'");
        }
        const final = out;
        return &final;
    }
}

pub fn Store(comptime T: type, comptime cap: Cap, comptime layout: Layout) type {
    // A union or packed row has no per-field storage: only the rows layout (List) holds it.
    const names: []const [:0]const u8 = if (@typeInfo(T) == .@"struct") @typeInfo(T).@"struct".field_names else &.{};
    const Cols = if (layout == .columns) blk: {
        const info = @typeInfo(T).@"struct";
        var tys: [names.len]type = undefined;
        var attrs: [names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
        for (info.field_types, 0..) |FT, i| {
            tys[i] = Buf(FT, cap.runtime, cap.n);
            if (cap.runtime) {
                const empty: []FT = &.{};
                attrs[i] = .{ .default_value_ptr = @ptrCast(&empty) };
            } else attrs[i] = .{};
        }
        const final_tys = tys;
        const final_attrs = attrs;
        break :blk @Struct(.auto, null, names, &final_tys, &final_attrs);
    } else void;
    const Data = if (layout == .columns) Cols else Buf(T, cap.runtime, cap.n);

    return struct {
        const Self = @This();
        pub const Item = T;
        pub const field_names = names;
        pub const column_layout = layout == .columns;

        data: Data = if (!cap.runtime) undefined else if (layout == .rows) &.{} else .{},
        cap_rt: u32 = 0,

        pub inline fn capacity(self: *const Self) u32 {
            return if (cap.runtime) self.cap_rt else cap.n;
        }

        /// Pointer to field `name` of row `i`. The caller keeps `i` below the capacity.
        pub inline fn ptr(self: anytype, comptime name: []const u8, i: usize) PtrTo(@TypeOf(self), @FieldType(T, name)) {
            return switch (layout) {
                .columns => &@field(self.data, name)[i],
                .rows => &@field(self.data[i], name),
            };
        }

        pub inline fn col(self: anytype, comptime name: []const u8, n: usize) SliceOf(@TypeOf(self), @FieldType(T, name)) {
            if (layout != .columns) {
                if (@typeInfo(T) != .@"struct" or @typeInfo(T).@"struct".layout == .@"packed")
                    @compileError("col() needs struct rows in the column layout; this row is a union or packed struct: use rows(), items() or get()");
                @compileError("col() needs the column layout; use rows(), rowsOf() or get()");
            }
            return @field(self.data, name)[0..n];
        }

        /// Pointer to the whole row `i`. Rows layout only.
        pub inline fn rowPtr(self: anytype, i: usize) PtrTo(@TypeOf(self), T) {
            if (layout != .rows) @compileError("rowPtr() needs the rows layout");
            return &self.data[i];
        }

        /// The first `n` rows as one slice. Rows layout only.
        pub inline fn rowSlice(self: anytype, n: usize) SliceOf(@TypeOf(self), T) {
            if (layout != .rows) @compileError("items() and mut() need the rows layout; use col(), rows(), rowsOf() or get()");
            return self.data[0..n];
        }

        pub inline fn load(self: *Self, i: usize, v: T) void {
            switch (layout) {
                .columns => inline for (names) |n| {
                    @field(self.data, n)[i] = @field(v, n);
                },
                .rows => self.data[i] = v,
            }
        }

        pub inline fn read(self: *const Self, i: usize) T {
            switch (layout) {
                .columns => {
                    var v: T = undefined;
                    inline for (names) |n| @field(v, n) = @field(self.data, n)[i];
                    return v;
                },
                .rows => return self.data[i],
            }
        }

        pub inline fn copyRow(self: *Self, dst: usize, src: usize) void {
            switch (layout) {
                .columns => inline for (names) |n| {
                    @field(self.data, n)[dst] = @field(self.data, n)[src];
                },
                .rows => self.data[dst] = self.data[src],
            }
        }

        /// Move rows `at+1..n` down one place, dropping row `at` (`at < n`).
        pub inline fn shiftDown(self: *Self, at: usize, n: usize) void {
            switch (layout) {
                .columns => inline for (names) |nm| {
                    const c = @field(self.data, nm)[0..n];
                    @memmove(c[at .. n - 1], c[at + 1 .. n]);
                },
                .rows => @memmove(self.data[at .. n - 1], self.data[at + 1 .. n]),
            }
        }

        /// Column bytes held at the current capacity.
        pub fn bytes(self: *const Self) usize {
            return @as(usize, self.capacity()) * @sizeOf(T);
        }

        /// Allocate runtime storage for `n` rows. The store must be empty.
        pub fn start(self: *Self, gpa: std.mem.Allocator, n: u32) std.mem.Allocator.Error!void {
            comptime std.debug.assert(cap.runtime);
            std.debug.assert(self.cap_rt == 0);
            self.data = try allocData(gpa, n);
            self.cap_rt = n;
        }

        /// Move the first `keep` rows into storage for `n` rows (`keep <= n`).
        pub fn regrow(self: *Self, gpa: std.mem.Allocator, n: u32, keep: usize) std.mem.Allocator.Error!void {
            comptime std.debug.assert(cap.runtime);
            std.debug.assert(keep <= n and keep <= self.cap_rt);
            var fresh = try allocData(gpa, n);
            switch (layout) {
                .columns => inline for (names) |nm| @memcpy(@field(fresh, nm)[0..keep], @field(self.data, nm)[0..keep]),
                .rows => @memcpy(fresh[0..keep], self.data[0..keep]),
            }
            self.freeData(gpa);
            self.data = fresh;
            self.cap_rt = n;
        }

        /// Copy the first `n` rows of `src` (same type and capacity) into this store's own storage.
        pub fn copyRows(self: *Self, src: *const Self, n: usize) void {
            std.debug.assert(n <= self.capacity() and self.capacity() == src.capacity());
            switch (layout) {
                .columns => inline for (names) |nm| @memcpy(@field(self.data, nm)[0..n], @field(src.data, nm)[0..n]),
                .rows => @memcpy(self.data[0..n], src.data[0..n]),
            }
        }

        pub fn release(self: *Self, gpa: std.mem.Allocator) void {
            comptime std.debug.assert(cap.runtime);
            self.freeData(gpa);
            self.data = if (layout == .rows) &.{} else .{};
            self.cap_rt = 0;
        }

        fn freeData(self: *Self, gpa: std.mem.Allocator) void {
            switch (layout) {
                .columns => inline for (names) |nm| gpa.free(@field(self.data, nm)),
                .rows => gpa.free(self.data),
            }
        }

        fn allocData(gpa: std.mem.Allocator, n: u32) std.mem.Allocator.Error!Data {
            switch (layout) {
                .rows => return gpa.alloc(T, n),
                .columns => {
                    var d: Data = .{};
                    var done: usize = 0;
                    errdefer inline for (names, 0..) |nm, k| {
                        if (k < done) gpa.free(@field(d, nm));
                    };
                    inline for (names, 0..) |nm, k| {
                        @field(d, nm) = try gpa.alloc(@FieldType(T, nm), n);
                        done = k + 1;
                    }
                    return d;
                },
            }
        }
    };
}
