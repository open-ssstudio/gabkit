//! The record batch: one fixed buffer of encoded records that `pump` hands to the sinks whole and empties. UTF-8,
//! records separated by U+001E and fields by U+001F (`docs/analytics.md` "Record batch"). Encoding never allocates; a
//! record that does not fit is dropped and counted.
const std = @import("std");
const limits = @import("limits.zig");

pub const record_sep: u8 = 0x1e;
pub const field_sep: u8 = 0x1f;

pub const Value = union(enum) { int: i64, float: f64, text: []const u8 };
pub const Param = struct { name: []const u8, value: Value };

/// The four consent types, in the record's field order. Null leaves a type unchanged.
pub const Consent = struct {
    analytics_storage: ?bool = null,
    ad_storage: ?bool = null,
    ad_user_data: ?bool = null,
    ad_personalization: ?bool = null,
};

pub const Stats = struct {
    /// Records accepted into the queue.
    logged: u64 = 0,
    /// Records handed to the sinks.
    sent: u64 = 0,
    /// Records refused because the queue was full.
    dropped: u64 = 0,
    /// Text values cut to their limit.
    truncated: u64 = 0,
    /// Records refused for a bad name or value (`logDynamic`, user id, user property).
    refused: u64 = 0,
};

pub const default_bytes = 8 * 1024;

/// A fixed queue of `cap` bytes, inline: put it in a heap or global value, never on the stack.
pub fn Queue(comptime cap: usize) type {
    return struct {
        const Self = @This();
        pub const capacity = cap;

        buf: [cap]u8 = undefined,
        len: usize = 0,
        /// Records in `buf[0..len]`.
        records: u32 = 0,
        stats: Stats = .{},

        pub fn bytes(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        /// Empties the queue after its bytes were sent; counts them as sent.
        pub fn clear(self: *Self) void {
            self.stats.sent += self.records;
            self.len = 0;
            self.records = 0;
        }

        /// Starts a record of `tag`; finish it with `commit`. On overflow every later write is a no-op and `commit`
        /// drops the record.
        pub fn begin(self: *Self, tag: u8) Rec {
            var r: Rec = .{ .q = self.buf[0..], .start = self.len, .pos = self.len, .stats = &self.stats };
            if (self.len != 0) r.byte(record_sep);
            r.byte(tag);
            return r;
        }

        pub fn commit(self: *Self, r: Rec) void {
            if (r.overflow) {
                self.stats.dropped += 1;
                return;
            }
            self.len = r.pos;
            self.records += 1;
            self.stats.logged += 1;
        }

        /// An event from a runtime name and params. Checks every name and the param count.
        pub fn eventDynamic(self: *Self, name: []const u8, params: []const Param) error{ InvalidName, TooManyParams }!void {
            limits.checkName(name, .event) catch |e| {
                self.stats.refused += 1;
                return e;
            };
            if (params.len > limits.max_params) {
                self.stats.refused += 1;
                return error.TooManyParams;
            }
            for (params) |p| limits.checkName(p.name, .param) catch |e| {
                self.stats.refused += 1;
                return e;
            };
            var r = self.begin('e');
            r.field(name);
            for (params) |p| r.param(p.name, p.value);
            self.commit(r);
        }

        /// One of GabKit's own events (`limits.gabkit_event_names`), which `eventDynamic` refuses. Params are GabKit's.
        pub fn eventGabkit(self: *Self, name: []const u8, params: []const Param) void {
            std.debug.assert(params.len <= limits.max_params);
            for (limits.gabkit_event_names) |own| {
                if (std.mem.eql(u8, name, own)) break;
            } else unreachable;
            var r = self.begin('e');
            r.field(name);
            for (params) |p| r.param(p.name, p.value);
            self.commit(r);
        }

        /// Sets the user id (null or empty clears). Refused when longer than 256 characters.
        pub fn userId(self: *Self, id: ?[]const u8) error{TooLong}!void {
            const s = id orelse "";
            if (s.len > limits.max_user_id) {
                self.stats.refused += 1;
                return error.TooLong;
            }
            var r = self.begin('u');
            r.text(s, limits.max_user_id);
            self.commit(r);
        }

        /// Sets a user property (null clears); the value is cut to 36 characters. The name is checked by the caller
        /// (comptime in `host.analytics`) or here at run time.
        pub fn userProperty(self: *Self, name: []const u8, value: ?[]const u8) error{InvalidName}!void {
            limits.checkName(name, .user_property) catch |e| {
                self.stats.refused += 1;
                return e;
            };
            var r = self.begin('p');
            r.field(name);
            r.text(value orelse "", limits.max_property_value);
            self.commit(r);
        }

        pub fn consent(self: *Self, c: Consent) void {
            var r = self.begin('c');
            inline for (comptime @typeInfo(Consent).@"struct".field_names) |f| r.flag(@field(c, f));
            self.commit(r);
        }

        /// Collection on or off; null leaves one unchanged.
        pub fn collection(self: *Self, analytics: ?bool, crashlytics: ?bool) void {
            var r = self.begin('k');
            r.flag(analytics);
            r.flag(crashlytics);
            self.commit(r);
        }
    };
}

/// One record being written. Fields are prefixed with the field separator.
pub const Rec = struct {
    q: []u8,
    start: usize,
    pos: usize,
    stats: *Stats,
    overflow: bool = false,

    pub fn byte(r: *Rec, c: u8) void {
        if (r.overflow) return;
        if (r.pos >= r.q.len) {
            r.overflow = true;
            return;
        }
        r.q[r.pos] = c;
        r.pos += 1;
    }

    fn raw(r: *Rec, s: []const u8) void {
        if (r.overflow) return;
        if (r.pos + s.len > r.q.len) {
            r.overflow = true;
            return;
        }
        @memcpy(r.q[r.pos..][0..s.len], s);
        r.pos += s.len;
    }

    /// A field whose bytes are known to hold no separators (names, numbers).
    pub fn field(r: *Rec, s: []const u8) void {
        r.byte(field_sep);
        r.raw(s);
    }

    /// A text field cut to `max` UTF-16 units, with separators replaced by a space.
    pub fn text(r: *Rec, s: []const u8, max: usize) void {
        const kept = limits.cut(s, max);
        if (kept.len < s.len) r.stats.truncated += 1;
        r.byte(field_sep);
        for (kept) |c| r.byte(if (c == record_sep or c == field_sep) ' ' else c);
    }

    pub fn int(r: *Rec, v: i64) void {
        var tmp: [24]u8 = undefined;
        r.field(std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable);
    }

    /// The shortest round-trip decimal. NaN and infinities become 0: Firebase has no value for them.
    pub fn float(r: *Rec, v: f64) void {
        var tmp: [64]u8 = undefined;
        const x = if (std.math.isFinite(v)) v else 0;
        const a = @abs(x);
        // Plain decimals for the usual range; exponent form keeps huge and tiny values short.
        const s = if (a != 0 and (a >= 1e15 or a < 1e-6))
            std.fmt.bufPrint(&tmp, "{e}", .{x}) catch unreachable
        else
            std.fmt.bufPrint(&tmp, "{d}", .{x}) catch unreachable;
        r.field(s);
    }

    pub fn flag(r: *Rec, v: ?bool) void {
        r.field(if (v) |b| (if (b) "1" else "0") else "");
    }

    pub fn param(r: *Rec, name: []const u8, v: Value) void {
        switch (v) {
            .int => |x| {
                r.field("i");
                r.field(name);
                r.int(x);
            },
            .float => |x| {
                r.field("d");
                r.field(name);
                r.float(x);
            },
            .text => |x| {
                r.field("s");
                r.field(name);
                r.text(x, limits.max_text);
            },
        }
    }
};

/// Reads a batch back, record by record. Used by the `log` sink and the tests; the Java glue has its own parser.
pub const Reader = struct {
    records: std.mem.SplitIterator(u8, .scalar),

    pub fn init(batch: []const u8) Reader {
        return .{ .records = std.mem.splitScalar(u8, batch, record_sep) };
    }

    pub const Record = struct {
        tag: u8,
        fields: std.mem.SplitIterator(u8, .scalar),
    };

    pub fn next(self: *Reader) ?Record {
        while (self.records.next()) |rec| {
            if (rec.len == 0) continue;
            var fields = std.mem.splitScalar(u8, rec, field_sep);
            const head = fields.first();
            if (head.len != 1) continue;
            return .{ .tag = head[0], .fields = fields };
        }
        return null;
    }
};

/// Writes one record as a log line: `level_end level=12 result=win`, `user_id=…`, `consent analytics_storage=1 …`.
pub fn formatRecord(rec: Reader.Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var f = rec.fields;
    switch (rec.tag) {
        'e' => {
            try w.writeAll(f.next() orelse "?");
            while (f.next()) |_| {
                const name = f.next() orelse break;
                const value = f.next() orelse break;
                try w.print(" {s}={s}", .{ name, value });
            }
        },
        'u' => try w.print("user_id={s}", .{f.next() orelse ""}),
        'p' => {
            const name = f.next() orelse "?";
            try w.print("user_property {s}={s}", .{ name, f.next() orelse "" });
        },
        'c' => {
            try w.writeAll("consent");
            inline for (comptime @typeInfo(Consent).@"struct".field_names) |field| try w.print(" {s}={s}", .{ field, f.next() orelse "" });
        },
        'k' => {
            const a = f.next() orelse "";
            try w.print("collection analytics={s} crashlytics={s}", .{ a, f.next() orelse "" });
        },
        else => try w.print("record {c}", .{rec.tag}),
    }
}

const testing = std.testing;

fn rep(comptime c: u8, comptime n: usize) *const [n]u8 {
    const a: [n]u8 = @splat(c);
    return &a;
}

fn expectBatch(q: anytype, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, q.bytes());
}

test "records and separators" {
    var q: Queue(256) = .{};
    try q.eventDynamic("level_end", &.{
        .{ .name = "level", .value = .{ .int = -12 } },
        .{ .name = "seconds", .value = .{ .float = 83.5 } },
        .{ .name = "result", .value = .{ .text = "w\x1ei\x1fn" } },
    });
    try q.userId("acc-1");
    try q.userProperty("difficulty", "dev");
    q.consent(.{ .analytics_storage = true, .ad_storage = false });
    q.collection(true, null);
    try expectBatch(&q, "e\x1flevel_end\x1fi\x1flevel\x1f-12\x1fd\x1fseconds\x1f83.5\x1fs\x1fresult\x1fw i n" ++
        "\x1eu\x1facc-1\x1ep\x1fdifficulty\x1fdev\x1ec\x1f1\x1f0\x1f\x1f\x1ek\x1f1\x1f");
    try testing.expectEqual(5, q.records);
    q.clear();
    try testing.expectEqual(0, q.bytes().len);
    try testing.expectEqual(5, q.stats.sent);
}

test "round trip through the reader" {
    var q: Queue(512) = .{};
    try q.eventDynamic("shop_open", &.{.{ .name = "source", .value = .{ .text = "hall" } }});
    try q.userId(null);
    var r = Reader.init(q.bytes());
    var line: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    try formatRecord(r.next().?, &w);
    try testing.expectEqualStrings("shop_open source=hall", w.buffered());
    w = .fixed(&line);
    try formatRecord(r.next().?, &w);
    try testing.expectEqualStrings("user_id=", w.buffered());
    try testing.expectEqual(null, r.next());
}

test "a full queue drops the newest record and counts it" {
    var q: Queue(40) = .{};
    try q.eventDynamic("a", &.{.{ .name = "v", .value = .{ .int = 1 } }});
    const kept = q.len;
    try q.eventDynamic("b", &.{.{ .name = "long_value", .value = .{ .text = comptime rep('x', 40) } }});
    try testing.expectEqual(kept, q.len);
    try testing.expectEqual(1, q.records);
    try testing.expectEqual(1, q.stats.dropped);
    try testing.expectEqual(1, q.stats.logged);
}

test "text values are cut at a UTF-8 boundary and counted" {
    var q: Queue(512) = .{};
    const long = comptime rep('a', 99) ++ "\xc3\xa9\xc3\xa9";
    try q.eventDynamic("t", &.{.{ .name = "v", .value = .{ .text = long } }});
    try testing.expect(std.mem.endsWith(u8, q.bytes(), comptime rep('a', 99) ++ "\xc3\xa9"));
    try testing.expectEqual(1, q.stats.truncated);
    try q.userProperty("p", comptime rep('b', 40));
    try testing.expect(std.mem.endsWith(u8, q.bytes(), "\x1f" ++ comptime rep('b', 36)));
}

test "logDynamic errors" {
    var q: Queue(4096) = .{};
    try testing.expectError(error.InvalidName, q.eventDynamic("first_open", &.{}));
    try testing.expectError(error.InvalidName, q.eventDynamic("ok", &.{.{ .name = "email", .value = .{ .int = 0 } }}));
    var many: [26]Param = undefined;
    for (&many) |*p| p.* = .{ .name = "p", .value = .{ .int = 0 } };
    try testing.expectError(error.TooManyParams, q.eventDynamic("ok", &many));
    try q.eventDynamic("ok", many[0..25]);
    try testing.expectError(error.TooLong, q.userId(comptime rep('x', 257)));
    try q.userId(comptime rep('x', 256));
    try testing.expectEqual(4, q.stats.refused);
}

test "floats: shortest round trip, non-finite as zero" {
    var q: Queue(256) = .{};
    try q.eventDynamic("f", &.{
        .{ .name = "a", .value = .{ .float = 0.1 } },
        .{ .name = "b", .value = .{ .float = std.math.nan(f64) } },
        .{ .name = "c", .value = .{ .float = 1e300 } },
    });
    var r = Reader.init(q.bytes());
    var rec = r.next().?;
    _ = rec.fields.next();
    var values: [3]f64 = undefined;
    for (&values) |*v| {
        _ = rec.fields.next();
        _ = rec.fields.next();
        v.* = try std.fmt.parseFloat(f64, rec.fields.next().?);
    }
    try testing.expectEqual(0.1, values[0]);
    try testing.expectEqual(0, values[1]);
    try testing.expectEqual(1e300, values[2]);
}
