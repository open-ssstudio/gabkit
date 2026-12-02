//! The event catalog: a game declares its events once, as a comptime table of names to param structs, and every
//! Firebase limit is checked at compile time.
//!
//!     const Events = gk_analytics.Catalog(.{
//!         .level_start = struct { level: u32 },
//!         .level_end = struct { level: u32, result: Result, seconds: f32 },
//!     });
//!
//! Param types: integers that fit in `i64`, floats up to `f64`, `bool` (sent as 0 or 1), exhaustive enums (sent as the
//! tag name), `[]const u8` (cut to 100 characters) and an optional of any of these (left out when null).
const std = @import("std");
const limits = @import("limits.zig");
const queue = @import("queue.zig");

pub fn Catalog(comptime events: anytype) type {
    const E = @TypeOf(events);
    const names = switch (@typeInfo(E)) {
        .@"struct" => |s| s.field_names,
        else => @compileError("gk_analytics.Catalog takes a struct literal of event names to param structs, like .{ .level_end = struct { level: u32 } }"),
    };
    comptime {
        @setEvalBranchQuota(10_000 + 20_000 * names.len);
        if (names.len + limits.gabkit_events > limits.max_events)
            @compileError(std.fmt.comptimePrint("gk_analytics: the catalog has {d} events; with GabKit's own {d} that is over Firebase's 500 distinct event names", .{ names.len, limits.gabkit_events }));
        for (names) |event| {
            if (limits.problem(event, .event)) |why| @compileError("gk_analytics: event name `" ++ event ++ "` is " ++ why);
            const P = @field(events, event);
            if (@TypeOf(P) != type) @compileError("gk_analytics: event `" ++ event ++ "` must be a param struct type, like `struct { level: u32 }`");
            const info = switch (@typeInfo(P)) {
                .@"struct" => |s| s,
                else => @compileError("gk_analytics: event `" ++ event ++ "` must be a param struct type, like `struct { level: u32 }`"),
            };
            if (info.field_names.len > limits.max_params)
                @compileError(std.fmt.comptimePrint("gk_analytics: event `{s}` has {d} params; Firebase allows 25", .{ event, info.field_names.len }));
            for (info.field_names, info.field_types) |p, T| {
                if (limits.problem(p, .param)) |why| @compileError("gk_analytics: param `" ++ p ++ "` of event `" ++ event ++ "` is " ++ why);
                if (!supported(T)) @compileError("gk_analytics: param `" ++ p ++ "` of event `" ++ event ++ "` has type " ++ @typeName(T) ++
                    "; use an integer that fits in i64, a float, bool, an exhaustive enum, []const u8, or an optional of one");
            }
        }
    }
    return struct {
        /// One tag per event.
        pub const Name = std.meta.FieldEnum(E);
        pub const count = names.len;

        pub fn Params(comptime name: Name) type {
            return @field(events, @tagName(name));
        }

        /// Encodes one event into `q` (a `gk_analytics.Queue`). Never allocates; a full queue drops it.
        pub fn encode(q: anytype, comptime name: Name, params: Params(name)) void {
            var r = q.begin('e');
            r.field(@tagName(name));
            inline for (comptime @typeInfo(Params(name)).@"struct".field_names) |p| encodeParam(&r, p, @field(params, p));
            q.commit(r);
        }
    };
}

fn supported(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool => true,
        .int => |i| (i.signedness == .signed and i.bits <= 64) or (i.signedness == .unsigned and i.bits <= 63),
        .float => |f| f.bits <= 64,
        .@"enum" => |e| e.mode == .exhaustive,
        .pointer => |p| p.size == .slice and p.child == u8,
        .optional => |o| @typeInfo(o.child) != .optional and supported(o.child),
        else => false,
    };
}

fn encodeParam(r: *queue.Rec, comptime name: []const u8, v: anytype) void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .optional => if (v) |x| encodeParam(r, name, x),
        .bool => r.param(name, .{ .int = @intFromBool(v) }),
        .int => r.param(name, .{ .int = v }),
        .float => r.param(name, .{ .float = v }),
        .@"enum" => r.param(name, .{ .text = @tagName(v) }),
        .pointer => r.param(name, .{ .text = v }),
        else => comptime unreachable,
    }
}

const testing = std.testing;

test "typed events encode like logDynamic" {
    const Result = enum { win, lose };
    const Events = Catalog(.{
        .level_end = struct { level: u32, result: Result, seconds: f32, boosted: bool, note: ?[]const u8 = null },
        .shop_open = struct { source: []const u8 },
    });
    var a: queue.Queue(256) = .{};
    var b: queue.Queue(256) = .{};
    Events.encode(&a, .level_end, .{ .level = 12, .result = .win, .seconds = 83.5, .boosted = true });
    try b.eventDynamic("level_end", &.{
        .{ .name = "level", .value = .{ .int = 12 } },
        .{ .name = "result", .value = .{ .text = "win" } },
        .{ .name = "seconds", .value = .{ .float = 83.5 } },
        .{ .name = "boosted", .value = .{ .int = 1 } },
    });
    try testing.expectEqualStrings(b.bytes(), a.bytes());
    Events.encode(&a, .shop_open, .{ .source = "hall" });
    try testing.expectEqual(2, a.records);
    try testing.expectEqual(2, Events.count);
}

test "25 params is the limit" {
    const Wide = struct {
        p01: u8 = 0, p02: u8 = 0, p03: u8 = 0, p04: u8 = 0, p05: u8 = 0, p06: u8 = 0, p07: u8 = 0, p08: u8 = 0, p09: u8 = 0,
        p10: u8 = 0, p11: u8 = 0, p12: u8 = 0, p13: u8 = 0, p14: u8 = 0, p15: u8 = 0, p16: u8 = 0, p17: u8 = 0, p18: u8 = 0,
        p19: u8 = 0, p20: u8 = 0, p21: u8 = 0, p22: u8 = 0, p23: u8 = 0, p24: u8 = 0, p25: u8 = 0,
    };
    const Events = Catalog(.{ .wide = Wide });
    var q: queue.Queue(1024) = .{};
    Events.encode(&q, .wide, .{});
    try testing.expectEqual(1, q.records);
}
