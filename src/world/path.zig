//! World paths: read, write, compare, find, spawn and despawn through the type registry's view of a World, by
//! text. This is what the agent (`world.get`, `world.set`, `world.find`, `wait_until` and `expect` on the World),
//! the console and the World panel call. Docs: docs/world.md "Paths".
//!
//! A path follows the World's fields: `battle.wave`, `units#12.hp`, `units#12@3.flags.burning`, `grid[4].cost`.
//!   - `name` selects a struct field, a union variant (it must be the active one) or a flag bit;
//!   - `#index` addresses a row of a table or list; `@generation` after it checks the generation (a stale id fails);
//!   - `[i]` addresses an element of an array or vector;
//!   - an optional is transparent: `note` reads the payload, and a null one is "absent".
//! An empty path is the World itself.
//!
//! Writes convert like snapshot migration: an integer must fit its field (out of range is an error, never a clamp),
//! a float written to an integer must be whole, enums and flag bits are written by name. None of these functions
//! allocate except `spawn`, which parses its JSON into the allocator it is given. They never run a tick: the caller
//! runs them at a frame boundary.

const std = @import("std");
const Writer = std.Io.Writer;
const registry = @import("registry.zig");
const store_mod = @import("store.zig");

pub const Op = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,

    pub fn symbol(op: Op) []const u8 {
        return switch (op) {
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
        };
    }

    pub fn parse(text: []const u8) ?Op {
        const table = [_]struct { []const u8, Op }{
            .{ "==", .eq }, .{ "=", .eq },  .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge },
            .{ "<", .lt },  .{ ">", .gt },  .{ "eq", .eq }, .{ "ne", .ne }, .{ "lt", .lt },
            .{ "le", .le }, .{ "gt", .gt }, .{ "ge", .ge },
        };
        for (table) |entry| if (std.mem.eql(u8, text, entry[0])) return entry[1];
        return null;
    }
};

/// The right-hand side of a comparison. `none` is a bare boolean (`flags.burning`): the field must be a bool.
/// `name` is an enum variant, a flag-free text or `null`; the text is borrowed.
pub const Value = union(enum) {
    none,
    int: i64,
    float: f64,
    name: []const u8,
    flag: bool,

    /// A number (an integer when it is written as one), `true` or `false`, else a name; surrounding quotes drop.
    pub fn parse(text: []const u8) Value {
        const t = std.mem.trim(u8, text, " \t");
        if (std.mem.eql(u8, t, "true")) return .{ .flag = true };
        if (std.mem.eql(u8, t, "false")) return .{ .flag = false };
        if (std.fmt.parseInt(i64, t, 0)) |i| return .{ .int = i } else |_| {}
        if (std.fmt.parseFloat(f64, t)) |f| {
            if (std.math.isFinite(f)) return .{ .float = f };
        } else |_| {}
        if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') return .{ .name = t[1 .. t.len - 1] };
        return .{ .name = t };
    }

    pub fn format(v: Value, w: *Writer) Writer.Error!void {
        switch (v) {
            .none => try w.writeAll("true"),
            .int => |i| try w.print("{d}", .{i}),
            .float => |f| try w.print("{d}", .{f}),
            .name => |n| try w.writeAll(n),
            .flag => |b| try w.writeAll(if (b) "true" else "false"),
        }
    }
};

pub const Error = error{
    /// The path does not parse, names nothing, or does not fit the type it reaches.
    BadPath,
    /// The value text does not parse, does not suit the field, or the comparison is not meaningful for it.
    BadValue,
    /// A number does not fit the field.
    OutOfRange,
    /// The path is right but nothing is there now: a dead or stale entity, a null optional, an inactive variant.
    Absent,
    /// A table or list is full.
    CapacityExceeded,
    /// The output did not fit.
    WriteFailed,
};

/// What went wrong, as one line naming the path and what was seen or expected.
pub const Diag = struct {
    buf: [320]u8 = undefined,
    len: usize = 0,

    pub fn text(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }

    pub fn print(d: *Diag, comptime fmt: []const u8, args: anytype) void {
        var w: Writer = .fixed(&d.buf);
        w.print(fmt, args) catch {};
        d.len = w.end;
    }

    fn fail(d: *Diag, err: Error, comptime fmt: []const u8, args: anytype) Error {
        d.print(fmt, args);
        return err;
    }
};

// -- path syntax ------------------------------------------------------------------------------------------------

pub const Step = union(enum) {
    field: []const u8,
    row: struct { index: u32, generation: ?u32 },
    index: u32,
};

pub const Path = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn init(text: []const u8) Path {
        return .{ .text = std.mem.trim(u8, text, " \t") };
    }

    pub fn atEnd(p: Path) bool {
        return p.pos >= p.text.len;
    }

    /// The text consumed so far.
    pub fn done(p: Path) []const u8 {
        return p.text[0..p.pos];
    }

    fn isIdent(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn number(p: *Path, d: *Diag) Error!u32 {
        const start = p.pos;
        while (p.pos < p.text.len and std.ascii.isDigit(p.text[p.pos])) p.pos += 1;
        if (p.pos == start) return d.fail(error.BadPath, "bad path \"{s}\": a number is expected at {d}", .{ p.text, start });
        return std.fmt.parseInt(u32, p.text[start..p.pos], 10) catch d.fail(error.BadPath, "bad path \"{s}\": the number at {d} is too large", .{ p.text, start });
    }

    /// The next step, or null at the end.
    pub fn next(p: *Path, d: *Diag) Error!?Step {
        if (p.atEnd()) return null;
        const c = p.text[p.pos];
        if (c == '#') {
            p.pos += 1;
            const index = try p.number(d);
            var generation: ?u32 = null;
            if (p.pos < p.text.len and p.text[p.pos] == '@') {
                p.pos += 1;
                generation = try p.number(d);
            }
            return .{ .row = .{ .index = index, .generation = generation } };
        }
        if (c == '[') {
            p.pos += 1;
            const index = try p.number(d);
            if (p.pos >= p.text.len or p.text[p.pos] != ']') return d.fail(error.BadPath, "bad path \"{s}\": \"]\" is expected at {d}", .{ p.text, p.pos });
            p.pos += 1;
            return .{ .index = index };
        }
        if (c == '.') {
            if (p.pos == 0) return d.fail(error.BadPath, "bad path \"{s}\": it cannot start with \".\"", .{p.text});
            p.pos += 1;
        } else if (p.pos != 0) {
            return d.fail(error.BadPath, "bad path \"{s}\": unexpected \"{c}\" at {d}", .{ p.text, c, p.pos });
        }
        const start = p.pos;
        while (p.pos < p.text.len and isIdent(p.text[p.pos])) p.pos += 1;
        if (p.pos == start) return d.fail(error.BadPath, "bad path \"{s}\": a field name is expected at {d}", .{ p.text, start });
        return .{ .field = p.text[start..p.pos] };
    }
};

/// Checks the syntax of `text` with no World.
pub fn validate(text: []const u8, d: *Diag) Error!void {
    var it = Path.init(text);
    while (try it.next(d) != null) {}
}

/// A row with its declared defaults; a field with none is zero (an enum: its first variant).
fn defaultRow(comptime T: type) T {
    @setEvalBranchQuota(1_000_000);
    if (comptime @typeInfo(T) != .@"struct") return @import("codec.zig").defaultOf(T); // a union row: its first variant
    // `T{}` when every field has a default (the usual row); else the field-by-field fallback below.
    const all_default = comptime blk: {
        for (@typeInfo(T).@"struct".field_types, @typeInfo(T).@"struct".field_attrs) |FT, attr| {
            if (!attr.@"comptime" and attr.defaultValue(FT) == null) break :blk false;
        }
        break :blk true;
    };
    if (comptime all_default) return .{};
    var t: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types, @typeInfo(T).@"struct".field_attrs) |fname, FT, attr| {
        if (comptime attr.@"comptime") continue;
        if (comptime attr.defaultValue(FT)) |dv| {
            @field(t, fname) = dv;
        } else if (comptime @typeInfo(FT) == .@"enum") {
            @field(t, fname) = @enumFromInt(@typeInfo(FT).@"enum".field_values[0]);
        } else {
            @field(t, fname) = std.mem.zeroes(FT);
        }
    }
    return t;
}

// -- the conditions of `find` ------------------------------------------------------------------------------------

pub const Cond = struct {
    path: []const u8,
    op: Op = .eq,
    value: Value = .none,
};

pub const max_conds = 8;

/// `flags.burning and hp < 20 and team == dogs`: the terms are separated by `and`; a term is `path op value` (with or
/// without spaces around the operator) or a bare path, a boolean. Returns the number of conditions in `out`.
pub fn parseWhere(text: []const u8, out: *[max_conds]Cond, d: *Diag) Error!usize {
    var n: usize = 0;
    var pos: usize = 0;
    const s = std.mem.trim(u8, text, " \t");
    if (s.len == 0) return d.fail(error.BadValue, "the condition is empty", .{});
    while (true) {
        if (n == max_conds) return d.fail(error.BadValue, "at most {d} conditions", .{max_conds});
        while (pos < s.len and s[pos] == ' ') pos += 1;
        const start = pos;
        while (pos < s.len and (Path.isIdent(s[pos]) or s[pos] == '.' or s[pos] == '#' or s[pos] == '@' or s[pos] == '[' or s[pos] == ']')) pos += 1;
        if (pos == start) return d.fail(error.BadValue, "a field path is expected at {d} of \"{s}\"", .{ start, s });
        var cond: Cond = .{ .path = s[start..pos] };
        while (pos < s.len and s[pos] == ' ') pos += 1;
        if (pos < s.len and std.mem.indexOfScalar(u8, "<>=!", s[pos]) != null) {
            const op_start = pos;
            while (pos < s.len and std.mem.indexOfScalar(u8, "<>=!", s[pos]) != null) pos += 1;
            cond.op = Op.parse(s[op_start..pos]) orelse return d.fail(error.BadValue, "unknown comparison \"{s}\"", .{s[op_start..pos]});
            while (pos < s.len and s[pos] == ' ') pos += 1;
            const v_start = pos;
            if (pos < s.len and s[pos] == '"') {
                pos += 1;
                while (pos < s.len and s[pos] != '"') pos += 1;
                if (pos < s.len) pos += 1;
            } else while (pos < s.len and s[pos] != ' ') pos += 1;
            if (pos == v_start) return d.fail(error.BadValue, "a value is expected after \"{s}\"", .{cond.op.symbol()});
            cond.value = Value.parse(s[v_start..pos]);
        }
        out[n] = cond;
        n += 1;
        while (pos < s.len and s[pos] == ' ') pos += 1;
        if (pos == s.len) return n;
        if (!std.mem.startsWith(u8, s[pos..], "and") or (pos + 3 < s.len and s[pos + 3] != ' ')) return d.fail(error.BadValue, "\"and\" is expected at {d} of \"{s}\"", .{ pos, s });
        pos += 3;
    }
}

// -- the walker ---------------------------------------------------------------------------------------------------

fn worldOf(comptime P: type) type {
    return @typeInfo(P).pointer.child;
}

fn writesOf(comptime V: type) bool {
    return @hasDecl(V, "writes") and V.writes;
}

/// Up to 16 names, comma separated, for "no field X (fields: ...)".
fn namesOf(comptime T: type) []const u8 {
    return comptime namesImpl(T);
}

fn namesImpl(comptime T: type) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        var n: usize = 0;
        switch (@typeInfo(T)) {
            .@"struct" => |s| for (s.field_names, s.field_attrs) |name, attr| {
                if (attr.@"comptime" or name[0] == '_') continue;
                if (n == 16) {
                    out = out ++ ", ...";
                    break;
                }
                out = out ++ (if (n == 0) "" else ", ") ++ name;
                n += 1;
            },
            .@"union" => |u| for (u.field_names) |name| {
                if (n == 16) {
                    out = out ++ ", ...";
                    break;
                }
                out = out ++ (if (n == 0) "" else ", ") ++ name;
                n += 1;
            },
            .@"enum" => |e| for (e.field_names) |name| {
                if (n == 16) {
                    out = out ++ ", ...";
                    break;
                }
                out = out ++ (if (n == 0) "" else ", ") ++ name;
                n += 1;
            },
            else => {},
        }
        return out;
    }
}

fn describe(comptime T: type) []const u8 {
    return switch (comptime registry.tagOf(T)) {
        .int => "an integer",
        .float => "a number",
        .bool => "a bool",
        .@"enum" => "an enum",
        .flags => "flags",
        .vector => "a vector",
        .array => "an array",
        .optional => "an optional",
        .@"struct" => "a struct",
        .@"union" => "a union",
        .id => "an id",
        .text => "text",
        .table => "a table",
        .list => "a list",
        .void => "void",
    };
}

/// Walks `path` down from `ptr` (a pointer to `T`, const or not) and calls `v.leaf(T, ptr, d)` where it ends.
/// `v` is a pointer to a visitor; a visitor with `pub const writes = true` has its changes to a table row written back,
/// and may declare `rowLeaf(comptime Container, ptr, step, d)` to take a path that ends on a row itself.
fn walk(comptime T: type, ptr: anytype, it_in: Path, v: anytype, d: *Diag) Error!void {
    @setEvalBranchQuota(1_000_000);
    const V = @typeInfo(@TypeOf(v)).pointer.child;
    var it = it_in;
    if (it.atEnd()) return v.leaf(T, ptr, d);
    if (comptime @typeInfo(T) == .optional) {
        const Child = @typeInfo(T).optional.child;
        if (ptr.* == null) return d.fail(error.Absent, "{s} is null", .{it.done()});
        return walk(Child, &ptr.*.?, it, v, d);
    }
    const here = it.done();
    const step = (try it.next(d)).?;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                const row = switch (step) {
                    .row => |r| r,
                    else => return d.fail(error.BadPath, "{s} is {s}: address a row as {s}#index", .{ here, describe(T), here }),
                };
                const Item = T.Item;
                if (comptime registry.isTable(T)) {
                    const id = ptr.idAt(row.index) orelse return d.fail(error.Absent, "{s}#{d} is not alive", .{ here, row.index });
                    if (row.generation) |g| if (g != id.generation) return d.fail(error.Absent, "{s}#{d}@{d} is stale (the row is now generation {d})", .{ here, row.index, g, id.generation });
                    if (it.atEnd() and comptime @hasDecl(V, "rowLeaf")) return v.rowLeaf(T, ptr, row, d);
                    var item: Item = ptr.read(id).?;
                    try walk(Item, &item, it, v, d);
                    if (comptime writesOf(V)) ptr.store.load(row.index, item);
                } else {
                    if (row.generation != null) return d.fail(error.BadPath, "{s} is a list: its rows have no generation", .{here});
                    if (row.index >= ptr.n) return d.fail(error.Absent, "{s}#{d}: the list has {d} rows", .{ here, row.index, ptr.n });
                    if (it.atEnd() and comptime @hasDecl(V, "rowLeaf")) return v.rowLeaf(T, ptr, row, d);
                    var item: Item = ptr.read(row.index).?;
                    try walk(Item, &item, it, v, d);
                    if (comptime writesOf(V)) ptr.store.load(row.index, item);
                }
                return;
            }
            if (comptime registry.isFlags(T)) {
                const name = switch (step) {
                    .field => |n| n,
                    else => return d.fail(error.BadPath, "{s} is flags: name a bit (.{s})", .{ here, namesOf(T) }),
                };
                inline for (s.field_names, s.field_types) |fname, FT| {
                    if (comptime fname[0] == '_') continue;
                    if (std.mem.eql(u8, fname, name)) {
                        var bit: FT = @field(ptr.*, fname);
                        try walk(FT, &bit, it, v, d);
                        if (comptime writesOf(V)) @field(ptr.*, fname) = bit;
                        return;
                    }
                }
                return d.fail(error.BadPath, "{s} has no flag \"{s}\" (flags: {s})", .{ here, name, namesOf(T) });
            }
            if (comptime registry.isText(T) or registry.isId(T)) return d.fail(error.BadPath, "{s} is {s}: it has no parts", .{ here, describe(T) });
            const name = switch (step) {
                .field => |n| n,
                else => return d.fail(error.BadPath, "{s} is a struct: name a field (.{s})", .{ here, namesOf(T) }),
            };
            inline for (s.field_names, s.field_types, s.field_attrs) |fname, FT, attr| {
                if (comptime attr.@"comptime") continue;
                if (std.mem.eql(u8, fname, name)) {
                    // A pointer into a packed field is not allowed: walk a copy and write it back.
                    if (comptime s.layout == .@"packed") {
                        var local: FT = @field(ptr.*, fname);
                        try walk(FT, &local, it, v, d);
                        if (comptime writesOf(V)) @field(ptr.*, fname) = local;
                        return;
                    }
                    return walk(FT, &@field(ptr.*, fname), it, v, d);
                }
            }
            return d.fail(error.BadPath, "{s} has no field \"{s}\" (fields: {s})", .{ if (here.len == 0) "the World" else here, name, namesOf(T) });
        },
        .array => |a| {
            const i = switch (step) {
                .index => |i| i,
                else => return d.fail(error.BadPath, "{s} is an array of {d}: use [index]", .{ here, a.len }),
            };
            if (i >= a.len) return d.fail(error.BadPath, "{s}[{d}]: the array has {d} elements", .{ here, i, a.len });
            return walk(a.child, &ptr.*[i], it, v, d);
        },
        .vector => |vec| {
            const i = switch (step) {
                .index => |i| i,
                else => return d.fail(error.BadPath, "{s} is a vector of {d}: use [index]", .{ here, vec.len }),
            };
            if (i >= vec.len) return d.fail(error.BadPath, "{s}[{d}]: the vector has {d} elements", .{ here, i, vec.len });
            var arr: [vec.len]vec.child = ptr.*;
            try walk([vec.len]vec.child, &arr, it_in, v, d);
            if (comptime writesOf(V)) ptr.* = arr;
            return;
        },
        .@"union" => |u| {
            const name = switch (step) {
                .field => |n| n,
                else => return d.fail(error.BadPath, "{s} is a union: name its active variant (.{s})", .{ here, namesOf(T) }),
            };
            inline for (u.field_names) |vname| {
                if (std.mem.eql(u8, vname, name)) {
                    switch (ptr.*) {
                        inline else => |*payload, tag| {
                            if (comptime !std.mem.eql(u8, @tagName(tag), vname)) return d.fail(error.Absent, "{s} is {s}, not {s}", .{ here, @tagName(tag), vname });
                            return walk(@TypeOf(payload.*), payload, it, v, d);
                        },
                    }
                }
            }
            return d.fail(error.BadPath, "{s} has no variant \"{s}\" (variants: {s})", .{ here, name, namesOf(T) });
        },
        else => return d.fail(error.BadPath, "{s} is {s}: it has no parts", .{ here, describe(T) }),
    }
}

// -- writing values as JSON ---------------------------------------------------------------------------------------

/// `bare` writes the human form used in messages: names and text without quotes, flags as `a|b`.
fn writeValue(comptime T: type, v: *const T, w: *Writer, bare: bool) Writer.Error!void {
    @setEvalBranchQuota(1_000_000);
    switch (@typeInfo(T)) {
        .void => try w.writeAll("null"),
        .bool => try w.writeAll(if (v.*) "true" else "false"),
        .int => try w.print("{d}", .{v.*}),
        .float => if (std.math.isFinite(v.*)) try w.print("{d}", .{v.*}) else try w.print("\"{d}\"", .{v.*}),
        .@"enum" => if (std.enums.tagName(T, v.*)) |name| {
            if (bare) try w.writeAll(name) else try w.print("\"{s}\"", .{name});
        } else try w.print("{d}", .{@intFromEnum(v.*)}),
        .vector => |vec| {
            try w.writeByte('[');
            inline for (0..vec.len) |i| {
                if (i != 0) try w.writeByte(',');
                const e: vec.child = v.*[i];
                try writeValue(vec.child, &e, w, bare);
            }
            try w.writeByte(']');
        },
        .array => |a| {
            try w.writeByte('[');
            for (v, 0..) |*e, i| {
                if (i != 0) try w.writeByte(',');
                try writeValue(a.child, e, w, bare);
            }
            try w.writeByte(']');
        },
        .optional => |o| if (v.*) |*p| try writeValue(o.child, p, w, bare) else try w.writeAll("null"),
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                const st = v.stats();
                try w.print("{{\"count\":{d},\"capacity\":{d}}}", .{ st.live, st.capacity });
            } else if (comptime registry.isText(T)) {
                if (bare) try w.writeAll(v.slice()) else try std.json.Stringify.encodeJsonString(v.slice(), .{}, w);
            } else if (comptime registry.isId(T)) {
                if (v.isNone()) try w.writeAll("null") else try w.print("{{\"index\":{d},\"generation\":{d}}}", .{ v.index, v.generation });
            } else if (comptime registry.isFlags(T)) {
                if (bare) {
                    var any = false;
                    inline for (s.field_names) |fname| {
                        if (comptime fname[0] == '_') continue;
                        if (@field(v.*, fname)) {
                            if (any) try w.writeByte('|');
                            try w.writeAll(fname);
                            any = true;
                        }
                    }
                    if (!any) try w.writeAll("none");
                } else {
                    try w.writeByte('{');
                    var first = true;
                    inline for (s.field_names) |fname| {
                        if (comptime fname[0] == '_') continue;
                        if (!first) try w.writeByte(',');
                        first = false;
                        try w.print("\"{s}\":{}", .{ fname, @field(v.*, fname) });
                    }
                    try w.writeByte('}');
                }
            } else {
                try w.writeByte('{');
                var first = true;
                inline for (s.field_names, s.field_types, s.field_attrs) |fname, FT, attr| {
                    if (comptime attr.@"comptime") continue;
                    if (!first) try w.writeByte(',');
                    first = false;
                    try w.print("\"{s}\":", .{fname});
                    if (comptime s.layout == .@"packed") {
                        const local: FT = @field(v.*, fname);
                        try writeValue(FT, &local, w, bare);
                    } else try writeValue(FT, &@field(v.*, fname), w, bare);
                }
                try w.writeByte('}');
            }
        },
        .@"union" => switch (v.*) {
            inline else => |*payload, tag| {
                try w.print("{{\"tag\":\"{s}\"", .{@tagName(tag)});
                if (comptime @TypeOf(payload.*) != void) {
                    try w.writeAll(",\"value\":");
                    try writeValue(@TypeOf(payload.*), payload, w, bare);
                }
                try w.writeByte('}');
            },
        },
        else => try w.writeAll("null"),
    }
}

// -- parsing values -----------------------------------------------------------------------------------------------

const scratch_len = 1024;

/// `text` without surrounding quotes, JSON escapes resolved into `scratch`.
fn unquote(scratch: []u8, text: []const u8, d: *Diag) Error![]const u8 {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0 or t[0] != '"') return t;
    var fba: std.heap.FixedBufferAllocator = .init(scratch);
    return std.json.parseFromSliceLeaky([]const u8, fba.allocator(), t, .{}) catch d.fail(error.BadValue, "the text value is not a valid string (at most {d} bytes)", .{scratch.len / 2});
}

fn intRange(comptime T: type) struct { i128, i128 } {
    const info = @typeInfo(T).int;
    const bits: u7 = @intCast(info.bits);
    return if (info.signedness == .signed)
        .{ -(@as(i128, 1) << (bits - 1)), (@as(i128, 1) << (bits - 1)) - 1 }
    else
        .{ 0, (@as(i128, 1) << bits) - 1 };
}

/// The mask of a `|`, `,` or space separated list of flag names (`burning|frozen`, `none` is no bit).
fn flagNames(comptime T: type, text: []const u8, d: *Diag) Error!@Int(.unsigned, @bitSizeOf(T)) {
    const Int = @Int(.unsigned, @bitSizeOf(T));
    const s = @typeInfo(T).@"struct";
    var bits: Int = 0;
    var parts = std.mem.tokenizeAny(u8, text, "|, ");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "none")) continue;
        var found = false;
        inline for (s.field_names) |fname| {
            if (comptime fname[0] != '_') {
                if (std.mem.eql(u8, fname, part)) {
                    var one: T = @bitCast(@as(Int, 0));
                    @field(one, fname) = true;
                    bits |= @as(Int, @bitCast(one));
                    found = true;
                }
            }
        }
        if (!found) return d.fail(error.BadValue, "\"{s}\" is no flag (flags: {s})", .{ part, namesOf(T) });
    }
    return bits;
}

/// The converted value of `text`, written into `ptr` only when it is good.
fn parseInto(comptime T: type, ptr: *T, text: []const u8, scratch: []u8, d: *Diag) Error!void {
    @setEvalBranchQuota(1_000_000);
    // A number or bool may arrive as a JSON string (gk-ctl sends `1.50` that way): the same value, unquoted.
    const t = switch (@typeInfo(T)) {
        .bool, .int, .float => try unquote(scratch, text, d),
        else => std.mem.trim(u8, text, " \t"),
    };
    switch (@typeInfo(T)) {
        .bool => {
            if (std.mem.eql(u8, t, "true")) ptr.* = true else if (std.mem.eql(u8, t, "false")) ptr.* = false else return d.fail(error.BadValue, "\"{s}\" is not a bool (true or false)", .{t});
        },
        .int => {
            const lo, const hi = comptime intRange(T);
            const x: i128 = std.fmt.parseInt(i128, t, 0) catch |e| blk: {
                if (e == error.Overflow) return d.fail(error.OutOfRange, "{s} does not fit {s} ({d} to {d})", .{ t, @typeName(T), lo, hi });
                const f = std.fmt.parseFloat(f64, t) catch return d.fail(error.BadValue, "\"{s}\" is not a number", .{t});
                if (!std.math.isFinite(f) or f != @floor(f)) return d.fail(error.BadValue, "{s} is not a whole number, and the field is {s}", .{ t, @typeName(T) });
                if (f < @as(f64, @floatFromInt(lo)) or f > @as(f64, @floatFromInt(hi))) return d.fail(error.OutOfRange, "{s} does not fit {s} ({d} to {d})", .{ t, @typeName(T), lo, hi });
                break :blk @intFromFloat(f);
            };
            if (x < lo or x > hi) return d.fail(error.OutOfRange, "{s} does not fit {s} ({d} to {d})", .{ t, @typeName(T), lo, hi });
            ptr.* = @intCast(x);
        },
        .float => {
            const f = std.fmt.parseFloat(f64, t) catch return d.fail(error.BadValue, "\"{s}\" is not a number", .{t});
            if (!std.math.isFinite(f)) return d.fail(error.BadValue, "\"{s}\" is not a finite number", .{t});
            const x: T = @floatCast(f);
            if (!std.math.isFinite(x)) return d.fail(error.OutOfRange, "{s} does not fit {s}", .{ t, @typeName(T) });
            ptr.* = x;
        },
        .@"enum" => |e| {
            const name = try unquote(scratch, t, d);
            if (std.meta.stringToEnum(T, name)) |value| {
                ptr.* = value;
            } else if (std.fmt.parseInt(i128, name, 0)) |n| {
                const Tag = e.tag_type;
                const lo, const hi = comptime intRange(Tag);
                if (n < lo or n > hi) return d.fail(error.OutOfRange, "{s} does not fit the enum's {s}", .{ name, @typeName(Tag) });
                const value = std.enums.fromInt(T, @as(Tag, @intCast(n))) orelse return d.fail(error.BadValue, "{s} is no variant of the enum (variants: {s})", .{ name, namesOf(T) });
                ptr.* = value;
            } else |_| return d.fail(error.BadValue, "\"{s}\" is no variant of the enum (variants: {s})", .{ name, namesOf(T) });
        },
        .optional => |o| {
            if (std.mem.eql(u8, t, "null")) {
                ptr.* = null;
            } else if (ptr.*) |*p| {
                try parseInto(o.child, p, text, scratch, d);
            } else {
                var tmp: o.child = undefined;
                try parseInto(o.child, &tmp, text, scratch, d);
                ptr.* = tmp;
            }
        },
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                return d.fail(error.BadValue, "this is {s}: change its rows with spawn and despawn, or set a field of one row", .{describe(T)});
            } else if (comptime registry.isText(T)) {
                const name = try unquote(scratch, t, d);
                ptr.set(name) catch return d.fail(error.OutOfRange, "the text is {d} bytes and the field holds {d}", .{ name.len, T.capacity });
            } else if (comptime registry.isFlags(T)) {
                const Int = @Int(.unsigned, @bitSizeOf(T));
                const flags_text = try unquote(scratch, t, d);
                // The bits a flag name stands for; a numeric mask may not set any other (padding) bit.
                const named: Int = comptime blk: {
                    var m: Int = 0;
                    for (s.field_names) |fname| {
                        if (fname[0] != '_') {
                            var one: T = @bitCast(@as(Int, 0));
                            @field(one, fname) = true;
                            m |= @as(Int, @bitCast(one));
                        }
                    }
                    break :blk m;
                };
                var bits: Int = 0;
                if (std.fmt.parseInt(u128, flags_text, 0)) |mask| {
                    if (mask > std.math.maxInt(Int)) return d.fail(error.OutOfRange, "{s} does not fit the {d} flag bits", .{ flags_text, @bitSizeOf(T) });
                    if (@as(Int, @intCast(mask)) & ~named != 0) return d.fail(error.BadValue, "{s} sets bits that are no flag (flags: {s})", .{ flags_text, namesOf(T) });
                    bits = @intCast(mask);
                } else |_| bits = try flagNames(T, flags_text, d);
                ptr.* = @bitCast(bits);
            } else if (comptime registry.isId(T)) {
                const id_text = try unquote(scratch, t, d);
                // `null` is JSON's null; the quoted string "null" is not it (an id's own spelling is `none`).
                const bare_null = std.mem.eql(u8, t, "null");
                if (bare_null or std.mem.eql(u8, id_text, "none")) {
                    ptr.* = .{};
                } else {
                    const colon = std.mem.indexOfScalar(u8, id_text, ':') orelse return d.fail(error.BadValue, "an id is written index:generation, or none", .{});
                    const index = std.fmt.parseInt(u32, id_text[0..colon], 10) catch return d.fail(error.BadValue, "\"{s}\" is not an id index", .{id_text[0..colon]});
                    const generation = std.fmt.parseInt(u32, id_text[colon + 1 ..], 10) catch return d.fail(error.BadValue, "\"{s}\" is not an id generation", .{id_text[colon + 1 ..]});
                    ptr.* = .{ .index = index, .generation = generation };
                }
            } else return d.fail(error.BadValue, "this is a struct: set one of its fields (.{s})", .{namesOf(T)});
        },
        .@"union" => return d.fail(error.BadValue, "this is a union: set a field of its active variant (.{s})", .{namesOf(T)}),
        .array, .vector => return d.fail(error.BadValue, "this is {s}: set one element, [index]", .{describe(T)}),
        else => return d.fail(error.BadValue, "this value cannot be set", .{}),
    }
}

// -- comparing ----------------------------------------------------------------------------------------------------

fn orderHolds(order: std.math.Order, op: Op) bool {
    return switch (op) {
        .eq => order == .eq,
        .ne => order != .eq,
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
    };
}

fn floatHolds(a: f64, op: Op, b: f64) bool {
    return switch (op) {
        .eq => a == b,
        .ne => a != b,
        .lt => a < b,
        .le => a <= b,
        .gt => a > b,
        .ge => a >= b,
    };
}

fn numberHolds(lhs: i128, op: Op, rhs: Value, d: *Diag, what: []const u8) Error!bool {
    return switch (rhs) {
        .int => |i| orderHolds(std.math.order(lhs, i), op),
        .float => |f| floatHolds(@floatFromInt(lhs), op, f),
        .none => d.fail(error.BadValue, "{s} is a number: compare it with a value (hp < 20)", .{what}),
        .name, .flag => d.fail(error.BadValue, "{s} is a number and \"{f}\" is not", .{ what, rhs }),
    };
}

/// Evaluates `field op value`, where the visitor stores what it saw (`seen`).
const Check = struct {
    op: Op,
    value: Value,
    path: []const u8,
    want_seen: bool = true,
    holds: bool = false,
    seen: [96]u8 = undefined,
    seen_len: usize = 0,

    fn note(c: *Check, comptime T: type, ptr: anytype) void {
        if (!c.want_seen) return;
        var w: Writer = .fixed(&c.seen);
        writeValue(T, ptr, &w, true) catch {};
        c.seen_len = w.end;
    }

    fn leaf(c: *Check, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        const op = c.op;
        switch (@typeInfo(T)) {
            .bool => {
                c.note(T, ptr);
                const want = switch (c.value) {
                    .none => true,
                    .flag => |b| b,
                    else => return d.fail(error.BadValue, "{s} is a bool: compare it with true or false", .{c.path}),
                };
                c.holds = switch (op) {
                    .eq => ptr.* == want,
                    .ne => ptr.* != want,
                    else => return d.fail(error.BadValue, "{s} is a bool: use == or !=", .{c.path}),
                };
            },
            .int => {
                c.note(T, ptr);
                c.holds = try numberHolds(ptr.*, op, c.value, d, c.path);
            },
            .float => {
                c.note(T, ptr);
                const lhs: f64 = ptr.*;
                c.holds = switch (c.value) {
                    .int => |i| floatHolds(lhs, op, @floatFromInt(i)),
                    .float => |f| floatHolds(lhs, op, f),
                    .none => return d.fail(error.BadValue, "{s} is a number: compare it with a value (x < 2.5)", .{c.path}),
                    .name, .flag => return d.fail(error.BadValue, "{s} is a number and \"{f}\" is not", .{ c.path, c.value }),
                };
            },
            .@"enum" => |e| {
                c.note(T, ptr);
                switch (c.value) {
                    .name => |n| {
                        const want = std.meta.stringToEnum(T, n) orelse return d.fail(error.BadValue, "{s} has no variant \"{s}\" (variants: {s})", .{ c.path, n, namesOf(T) });
                        c.holds = switch (op) {
                            .eq => ptr.* == want,
                            .ne => ptr.* != want,
                            else => return d.fail(error.BadValue, "{s} is an enum: compare names with == or !=", .{c.path}),
                        };
                    },
                    .int => |i| c.holds = orderHolds(std.math.order(@as(i128, @intFromEnum(ptr.*)), i), op),
                    else => return d.fail(error.BadValue, "{s} is an enum: compare it with a variant name ({s})", .{ c.path, namesOf(T) }),
                }
                _ = e;
            },
            .optional => |o| {
                if (ptr.* == null) {
                    c.note(T, ptr);
                    switch (c.value) {
                        .name => |n| if (std.mem.eql(u8, n, "null")) {
                            c.holds = op == .eq;
                            return;
                        },
                        else => {},
                    }
                    // Not null: a null optional differs from any value, and no ordering holds for it.
                    c.holds = op == .ne;
                    return;
                }
                switch (c.value) {
                    .name => |n| if (std.mem.eql(u8, n, "null")) {
                        c.note(T, ptr);
                        c.holds = op == .ne;
                        return;
                    },
                    else => {},
                }
                return c.leaf(o.child, &ptr.*.?, d);
            },
            .@"struct" => {
                if (comptime registry.isContainer(T)) {
                    const st = ptr.stats();
                    c.note(u32, &st.live);
                    c.holds = try numberHolds(st.live, op, c.value, d, c.path);
                } else if (comptime registry.isText(T)) {
                    c.note(T, ptr);
                    switch (c.value) {
                        .name => |n| c.holds = switch (op) {
                            .eq => ptr.eqlSlice(n),
                            .ne => !ptr.eqlSlice(n),
                            else => return d.fail(error.BadValue, "{s} is text: use == or !=", .{c.path}),
                        },
                        else => return d.fail(error.BadValue, "{s} is text: compare it with a string", .{c.path}),
                    }
                } else if (comptime registry.isFlags(T)) {
                    c.note(T, ptr);
                    const Int = @Int(.unsigned, @bitSizeOf(T));
                    const have: Int = @bitCast(ptr.*);
                    switch (c.value) {
                        .int => |i| c.holds = orderHolds(std.math.order(@as(i128, have), i), op),
                        // `burning|frozen`: exactly those flags are set (== or !=).
                        .name => |n| {
                            const want = try flagNames(T, n, d);
                            c.holds = switch (op) {
                                .eq => have == want,
                                .ne => have != want,
                                else => return d.fail(error.BadValue, "{s} is flags: use == or != with names, or compare the mask with a number", .{c.path}),
                            };
                        },
                        else => return d.fail(error.BadValue, "{s} is flags: name its bits (burning|frozen) or compare the mask with a number (or test one bit: .{s})", .{ c.path, namesOf(T) }),
                    }
                } else return d.fail(error.BadValue, "{s} is a struct: compare one of its fields (.{s})", .{ c.path, namesOf(T) });
            },
            else => return d.fail(error.BadValue, "{s} is {s}: it cannot be compared", .{ c.path, describe(T) }),
        }
    }
};

/// True when `path op value` holds on `world` (a pointer, const is fine). On false, `d` says what was seen and what
/// was expected (`battle.wave is 2, expected >= 3`). An error is a path or comparison that is not right (`BadPath`,
/// `BadValue`) or a thing that is not there now (`Absent`; `d` says which); either way `d` names it.
pub fn check(world: anytype, path_text: []const u8, op: Op, value: Value, d: *Diag) Error!bool {
    const W = worldOf(@TypeOf(world));
    var c: Check = .{ .op = op, .value = value, .path = path_text };
    try walk(W, world, .init(path_text), &c, d);
    if (!c.holds) {
        if (value == .none)
            d.print("{s} is {s}, expected true", .{ path_text, c.seen[0..c.seen_len] })
        else
            d.print("{s} is {s}, expected {s} {f}", .{ path_text, c.seen[0..c.seen_len], op.symbol(), value });
    }
    return c.holds;
}

// -- the operations -----------------------------------------------------------------------------------------------

const GetV = struct {
    w: *Writer,

    fn leaf(g: *GetV, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        _ = d;
        writeValue(T, ptr, g.w, false) catch return error.WriteFailed;
    }
};

/// Writes the JSON value at `path_text`. Tables and lists write `{"count":N,"capacity":C}`.
pub fn get(world: anytype, path_text: []const u8, w: *Writer, d: *Diag) Error!void {
    var v: GetV = .{ .w = w };
    try walk(worldOf(@TypeOf(world)), world, .init(path_text), &v, d);
}

const SetV = struct {
    pub const writes = true;
    text: []const u8,
    scratch: [scratch_len]u8 = undefined,

    fn leaf(s: *SetV, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        try parseInto(T, ptr, s.text, &s.scratch, d);
    }
};

/// Writes `value_text` at `path_text`, converting it to the field's type. Nothing changes on an error.
pub fn set(world: anytype, path_text: []const u8, value_text: []const u8, d: *Diag) Error!void {
    var v: SetV = .{ .text = value_text };
    try walk(worldOf(@TypeOf(world)), world, .init(path_text), &v, d);
}

const CountV = struct {
    w: *Writer,

    fn leaf(c: *CountV, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        if (comptime !registry.isContainer(T)) return d.fail(error.BadPath, "this is {s}, not a table or list", .{describe(T)});
        writeValue(T, ptr, c.w, false) catch return error.WriteFailed;
    }
};

/// `{"count":N,"capacity":C}` of the table or list at `path_text`.
pub fn count(world: anytype, path_text: []const u8, w: *Writer, d: *Diag) Error!void {
    var v: CountV = .{ .w = w };
    try walk(worldOf(@TypeOf(world)), world, .init(path_text), &v, d);
}

/// How many ids `find` writes; the reply also carries the total.
pub const find_limit = 100;

const FindV = struct {
    w: *Writer,
    table: []const u8,
    conds: []const Cond,

    fn leaf(f: *FindV, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        if (comptime !registry.isContainer(T)) return d.fail(error.BadPath, "{s} is {s}, not a table or list", .{ f.table, describe(T) });
        const Item = T.Item;
        // The conditions are checked on a default row first, so a wrong path or value fails even on an empty table.
        {
            const probe: Item = defaultRow(Item);
            for (f.conds) |cond| {
                var c: Check = .{ .op = cond.op, .value = cond.value, .path = cond.path, .want_seen = false };
                var copy = probe;
                walk(Item, &copy, .init(cond.path), &c, d) catch |e| {
                    if (e != error.Absent) return e;
                };
            }
        }
        var found: usize = 0;
        f.w.writeAll("{\"table\":") catch return error.WriteFailed;
        std.json.Stringify.encodeJsonString(f.table, .{}, f.w) catch return error.WriteFailed;
        f.w.writeAll(",\"ids\":[") catch return error.WriteFailed;
        var index: u32 = 0;
        const rows: u32 = if (comptime registry.isTable(T)) ptr.len else ptr.n;
        while (index < rows) : (index += 1) {
            var item: Item = if (comptime registry.isTable(T))
                (ptr.read(ptr.idAt(index) orelse continue) orelse continue)
            else
                ptr.read(index).?;
            var all = true;
            for (f.conds) |cond| {
                var c: Check = .{ .op = cond.op, .value = cond.value, .path = cond.path, .want_seen = false };
                walk(Item, &item, .init(cond.path), &c, d) catch |e| switch (e) {
                    error.Absent => {
                        all = false;
                        break;
                    },
                    else => return e,
                };
                if (!c.holds) {
                    all = false;
                    break;
                }
            }
            if (!all) continue;
            if (found < find_limit) {
                if (found != 0) f.w.writeByte(',') catch return error.WriteFailed;
                if (comptime registry.isTable(T))
                    f.w.print("\"{s}#{d}@{d}\"", .{ f.table, index, ptr.idAt(index).?.generation }) catch return error.WriteFailed
                else
                    f.w.print("\"{s}#{d}\"", .{ f.table, index }) catch return error.WriteFailed;
            }
            found += 1;
        }
        f.w.print("],\"count\":{d},\"truncated\":{}}}", .{ found, found > find_limit }) catch return error.WriteFailed;
    }
};

/// Writes `{"table":...,"ids":[...],"count":N,"truncated":bool}` for the rows of the table or list at `table_text`
/// that meet `where_text` (see `parseWhere`). Ids are `table#index@generation` (lists: `table#index`).
pub fn find(world: anytype, table_text: []const u8, where_text: []const u8, w: *Writer, d: *Diag) Error!void {
    var conds: [max_conds]Cond = undefined;
    const n = try parseWhere(where_text, &conds, d);
    var v: FindV = .{ .w = w, .table = std.mem.trim(u8, table_text, " \t"), .conds = conds[0..n] };
    try walk(worldOf(@TypeOf(world)), world, .init(table_text), &v, d);
}

const PathBuf = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn text(p: *const PathBuf) []const u8 {
        return p.buf[0..p.len];
    }

    fn push(p: *PathBuf, piece: []const u8, dot: bool, d: *Diag) Error!usize {
        const at = p.len;
        const need = piece.len + @intFromBool(dot and p.len != 0);
        if (p.len + need > p.buf.len) return d.fail(error.BadValue, "the spawn value nests too deeply", .{});
        if (dot and p.len != 0) {
            p.buf[p.len] = '.';
            p.len += 1;
        }
        @memcpy(p.buf[p.len..][0..piece.len], piece);
        p.len += piece.len;
        return at;
    }
};

fn applyJson(comptime Item: type, item: *Item, value: std.json.Value, prefix: *PathBuf, setter: *SetV, d: *Diag) Error!void {
    switch (value) {
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                const at = try prefix.push(entry.key_ptr.*, true, d);
                defer prefix.len = at;
                try applyJson(Item, item, entry.value_ptr.*, prefix, setter, d);
            }
        },
        .array => |arr| for (arr.items, 0..) |element, i| {
            var piece: [16]u8 = undefined;
            const text = std.fmt.bufPrint(&piece, "[{d}]", .{i}) catch unreachable;
            const at = try prefix.push(text, false, d);
            defer prefix.len = at;
            try applyJson(Item, item, element, prefix, setter, d);
        },
        else => {
            var text: [scratch_len]u8 = undefined;
            var w: Writer = .fixed(&text);
            const ok = switch (value) {
                .string => |s| std.json.Stringify.encodeJsonString(s, .{}, &w),
                .integer => |i| w.print("{d}", .{i}),
                .float => |f| w.print("{d}", .{f}),
                .number_string => |s| w.writeAll(s),
                .bool => |b| w.writeAll(if (b) "true" else "false"),
                .null => w.writeAll("null"),
                else => unreachable,
            };
            ok catch return d.fail(error.BadValue, "a spawn value is too long", .{});
            setter.text = w.buffered();
            walk(Item, item, .init(prefix.text()), setter, d) catch |e| {
                // A walk error names the path inside the row; say which key of the JSON it was.
                if (e == error.Absent) return d.fail(error.BadValue, "{s} is not present in the new row", .{prefix.text()});
                return e;
            };
        },
    }
}

const SpawnV = struct {
    w: *Writer,
    table: []const u8,
    /// The row's fields as a JSON object; null is a default row.
    row: ?std.json.Value,

    fn leaf(s: *SpawnV, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        if (comptime !registry.isContainer(T)) return d.fail(error.BadPath, "{s} is {s}, not a table or list", .{ s.table, describe(T) });
        const Item = T.Item;
        var item: Item = defaultRow(Item);
        if (s.row) |row| {
            if (row != .object) return d.fail(error.BadValue, "the row must be a JSON object such as {{\"hp\":10}}", .{});
            var setter: SetV = .{ .text = "" };
            var prefix: PathBuf = .{};
            try applyJson(Item, &item, row, &prefix, &setter, d);
        }
        if (comptime registry.isTable(T)) {
            const id = ptr.add(item) catch return d.fail(error.CapacityExceeded, "{s} is full ({d} of {d} rows)", .{ s.table, ptr.count(), ptr.capacity() });
            s.w.print("{{\"id\":\"{s}#{d}@{d}\"}}", .{ s.table, id.index, id.generation }) catch return error.WriteFailed;
        } else {
            const index = ptr.push(item) catch return d.fail(error.CapacityExceeded, "{s} is full ({d} of {d} rows)", .{ s.table, ptr.n, ptr.capacity() });
            s.w.print("{{\"id\":\"{s}#{d}\"}}", .{ s.table, index }) catch return error.WriteFailed;
        }
    }
};

/// Adds a row to the table or list at `table_text`, from a JSON object of field values (nested objects and arrays
/// follow the paths: `{"hp":30,"pos":{"x":4},"flags":{"burning":true}}`; fields it leaves out keep their defaults).
/// Writes `{"id":"units#12@3"}`. `row` null adds a default row. Nothing is added when a value is wrong.
pub fn spawnValue(world: anytype, table_text: []const u8, row: ?std.json.Value, w: *Writer, d: *Diag) Error!void {
    var v: SpawnV = .{ .w = w, .table = std.mem.trim(u8, table_text, " \t"), .row = row };
    try walk(worldOf(@TypeOf(world)), world, .init(table_text), &v, d);
}

/// `spawnValue` with the row as JSON text (empty text is a default row). `gpa` holds the parsed JSON; a bump
/// allocator over a few KiB is enough.
pub fn spawn(world: anytype, table_text: []const u8, json_text: []const u8, gpa: std.mem.Allocator, w: *Writer, d: *Diag) Error!void {
    const text = std.mem.trim(u8, json_text, " \t\r\n");
    const row: ?std.json.Value = if (text.len == 0) null else std.json.parseFromSliceLeaky(std.json.Value, gpa, text, .{}) catch
        return d.fail(error.BadValue, "the row is not valid JSON, or is too large (an object such as {{\"hp\":10}})", .{});
    return spawnValue(world, table_text, row, w, d);
}

const DespawnV = struct {
    path: []const u8,

    fn leaf(s: *DespawnV, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        _ = ptr;
        return d.fail(error.BadPath, "{s} is {s}: despawn takes a row, table#index", .{ s.path, describe(T) });
    }

    pub fn rowLeaf(s: *DespawnV, comptime T: type, ptr: anytype, row: anytype, d: *Diag) Error!void {
        _ = s;
        if (comptime registry.isTable(T)) {
            if (!ptr.remove(ptr.idAt(row.index).?)) return d.fail(error.Absent, "that row is already gone", .{});
        } else ptr.swapRemove(row.index);
    }
};

/// Removes the row at `path_text` (`units#12`). A list removes by swapping the last row in, so its indices move.
pub fn despawn(world: anytype, path_text: []const u8, d: *Diag) Error!void {
    var v: DespawnV = .{ .path = std.mem.trim(u8, path_text, " \t") };
    try walk(worldOf(@TypeOf(world)), world, .init(path_text), &v, d);
}

// -- listing, for the World panel ----------------------------------------------------------------------------------

pub const Kind = enum {
    /// A value with no parts shown here.
    leaf,
    /// A struct, flags or a union: its children are fields, bits or the active variant.
    object,
    array,
    table,
    list,
};

pub const Entry = struct {
    /// The path piece after the parent's path: `.hp`, `#12` or `[3]`.
    suffix: [40]u8 = undefined,
    suffix_len: u8 = 0,
    /// A short view of the value (compact JSON, cut when long), or `n of capacity` for a table.
    value: [80]u8 = undefined,
    value_len: u8 = 0,
    kind: Kind = .leaf,
    /// `set` takes a value for it.
    editable: bool = false,

    pub fn suffixText(e: *const Entry) []const u8 {
        return e.suffix[0..e.suffix_len];
    }

    pub fn valueText(e: *const Entry) []const u8 {
        return e.value[0..e.value_len];
    }
};

pub const Listing = struct {
    kind: Kind = .leaf,
    /// The children the node has; `out` held the ones from `offset`.
    total: u32 = 0,
    count: u32 = 0,
};

fn kindOf(comptime T: type) Kind {
    return switch (comptime registry.tagOf(T)) {
        .table => .table,
        .list => .list,
        .array, .vector => .array,
        .@"struct", .flags, .@"union" => .object,
        else => .leaf,
    };
}

fn editableOf(comptime T: type) bool {
    return switch (comptime registry.tagOf(T)) {
        .int, .float, .bool, .@"enum", .text => true,
        .flags => true,
        .optional => editableOf(@typeInfo(T).optional.child),
        else => false,
    };
}

const ListV = struct {
    out: []Entry,
    offset: u32,
    result: Listing = .{},

    fn fill(l: *ListV, comptime suffix_arg: []const u8, comptime FT: type, p: *const FT) void {
        const e = &l.out[l.result.count];
        var sw: Writer = .fixed(&e.suffix);
        sw.print("{s}", .{suffix_arg}) catch {};
        e.suffix_len = @intCast(sw.end);
        fillValue(e, FT, p);
        l.result.count += 1;
    }

    /// `#i` for a list row, `#i@g` for a table row (`generation` set, so a panel's path goes stale with the slot's reuse),
    /// `[i]` for an element.
    fn fillIndexed(l: *ListV, comptime open: u8, index: usize, generation: ?u32, comptime FT: type, p: *const FT) void {
        const e = &l.out[l.result.count];
        var sw: Writer = .fixed(&e.suffix);
        if (open == '#') {
            if (generation) |g| sw.print("#{d}@{d}", .{ index, g }) catch {} else sw.print("#{d}", .{index}) catch {};
        } else sw.print("[{d}]", .{index}) catch {};
        e.suffix_len = @intCast(sw.end);
        fillValue(e, FT, p);
        l.result.count += 1;
    }

    fn fillValue(e: *Entry, comptime FT: type, p: *const FT) void {
        var vw: Writer = .fixed(&e.value);
        if (comptime registry.isContainer(FT)) {
            const st = p.stats();
            vw.print("{d} of {d}", .{ st.live, st.capacity }) catch {};
        } else writeValue(FT, p, &vw, true) catch {};
        e.value_len = @intCast(vw.end);
        e.kind = kindOf(FT);
        e.editable = editableOf(FT);
        if (@typeInfo(FT) == .optional) {
            const C = @typeInfo(FT).optional.child;
            e.kind = if (p.* == null) .leaf else kindOf(C);
        }
    }

    fn room(l: *const ListV) bool {
        return l.result.count < l.out.len;
    }

    fn leaf(l: *ListV, comptime T: type, ptr: anytype, d: *Diag) Error!void {
        @setEvalBranchQuota(1_000_000);
        l.result.kind = kindOf(T);
        switch (comptime registry.tagOf(T)) {
            .@"struct" => {
                const s = @typeInfo(T).@"struct";
                var i: u32 = 0;
                inline for (s.field_names, s.field_types, s.field_attrs) |fname, FT, attr| {
                    if (comptime attr.@"comptime") continue;
                    if (i >= l.offset and l.room()) {
                        if (comptime s.layout == .@"packed") {
                            const local: FT = @field(ptr.*, fname);
                            l.fill("." ++ fname, FT, &local);
                        } else l.fill("." ++ fname, FT, &@field(ptr.*, fname));
                    }
                    i += 1;
                }
                l.result.total = i;
            },
            .flags => {
                const s = @typeInfo(T).@"struct";
                var i: u32 = 0;
                inline for (s.field_names, s.field_types) |fname, FT| {
                    if (comptime fname[0] == '_') continue;
                    const bit: FT = @field(ptr.*, fname);
                    if (i >= l.offset and l.room()) l.fill("." ++ fname, FT, &bit);
                    i += 1;
                }
                l.result.total = i;
            },
            .array => {
                const a = @typeInfo(T).array;
                l.result.total = a.len;
                var i: usize = l.offset;
                while (i < a.len and l.room()) : (i += 1) l.fillIndexed('[', i, null, a.child, &ptr.*[i]);
            },
            .vector => {
                const vec = @typeInfo(T).vector;
                l.result.total = vec.len;
                var i: usize = l.offset;
                const arr: [vec.len]vec.child = ptr.*;
                while (i < vec.len and l.room()) : (i += 1) {
                    const element: vec.child = arr[i];
                    l.fillIndexed('[', i, null, vec.child, &element);
                }
            },
            .optional => {
                if (ptr.*) |*p| return l.leaf(@typeInfo(T).optional.child, p, d);
            },
            .@"union" => {
                switch (ptr.*) {
                    inline else => |*payload, tag| {
                        l.result.total = 1;
                        if (l.offset == 0 and l.room()) l.fill("." ++ @tagName(tag), @TypeOf(payload.*), payload);
                    },
                }
            },
            .table => {
                l.result.total = ptr.count();
                // Skip `offset` live rows by popcount, a 64-slot word at a time, so a page costs the page, not the
                // table's high-water mark; then walk the set bits.
                var skip: u32 = l.offset;
                var word: usize = 0;
                const words = (ptr.len + 63) / 64;
                while (word < words and l.room()) : (word += 1) {
                    var bits = ptr.aliveWord(word);
                    const live: u32 = @popCount(bits);
                    if (skip >= live) {
                        skip -= live;
                        continue;
                    }
                    while (bits != 0 and l.room()) {
                        const bit: u6 = @intCast(@ctz(bits));
                        bits &= bits - 1;
                        if (skip != 0) {
                            skip -= 1;
                            continue;
                        }
                        const index: u32 = @intCast(word * 64 + bit);
                        const id = ptr.idAt(index).?;
                        const item: T.Item = ptr.read(id).?;
                        l.fillIndexed('#', index, id.generation, T.Item, &item);
                    }
                }
            },
            .list => {
                l.result.total = ptr.n;
                var index: u32 = l.offset;
                while (index < ptr.n and l.room()) : (index += 1) {
                    const item: T.Item = ptr.read(index).?;
                    l.fillIndexed('#', index, null, T.Item, &item);
                }
            },
            else => {},
        }
    }
};

/// The children of the node at `path_text` (the World when empty): fields of a struct, bits of flags, elements of an
/// array, the live rows of a table (the `offset`-th live row on, so a page of a big table costs one walk), the rows of
/// a list. Fills `out` from `offset` and says how many children there are in all. A leaf has none.
pub fn list(world: anytype, path_text: []const u8, offset: u32, out: []Entry, d: *Diag) Error!Listing {
    var v: ListV = .{ .out = out, .offset = offset };
    try walk(worldOf(@TypeOf(world)), world, .init(path_text), &v, d);
    return v.result;
}

comptime {
    _ = store_mod;
}
