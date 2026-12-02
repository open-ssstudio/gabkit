//! The World over the agent: the `world.*` actions of live control and scripts, the World conditions of `wait_until` and
//! `expect`, and the game's named queries. Paths and value conversion are `gk_world.path` (docs/world.md "Paths");
//! this file only reads the request, calls it and writes the reply. The actions run where every action does: at a frame
//! boundary, before the tick, so a write is never seen half-way through a tick.
//!
//!     world.get      {"path":"battle.wave"}                          -> {"ok":true,"value":3}
//!     world.set      {"path":"units#12.hp","value":50}               -> {"ok":true,"value":50}
//!     world.find     {"table":"units","where":"hp < 20 and flags.burning"}
//!     world.spawn    {"table":"units","row":{"hp":30,"team":"dogs"}} -> {"ok":true,"result":{"id":"units#12@3"}}
//!     world.despawn  {"path":"units#12"}
//!     world.count    {"path":"units"}
//!     world.list     {"path":"units","offset":0,"limit":20}
//!     world.snapshot {"op":"save","name":"before-boss"}              (and "load")
//!     world.hash     {}
const std = @import("std");
const host = @import("../../root.zig");
const gk_world = @import("gk_world");
const world_path = gk_world.path;
const Agent = host.agent.Agent;
const Writer = std.Io.Writer;
const app_mod = @import("app.zig");

/// Scratch for one request's parsed JSON, on the stack. A row or value that needs more is refused.
const arg_bytes = 16 * 1024;
/// A snapshot file is read and written whole; this caps one.
const max_snapshot_bytes = 256 * 1024 * 1024;

const Spec = Agent.Spec;

const spec_get: Spec = .{
    .description = "Read the World at a path: a field, a row of a table, a vector element. A table or list answers {count, capacity}.",
    .args = &.{.{ .name = "path", .type = "string", .required = true, .doc = "battle.wave, units#12.hp, units#12@3.flags.burning, grid[4].cost. Empty is the whole World." }},
    .example = "{\"path\":\"battle.wave\"}",
};
const spec_set: Spec = .{
    .description = "Write a field of the World at a frame boundary. The value converts like a snapshot migration: out of range is an error, never a clamp.",
    .args = &.{
        .{ .name = "path", .type = "string", .required = true, .doc = "The field to write (units#12.hp). Enums and flag bits take their names." },
        .{ .name = "value", .type = "json", .required = true, .doc = "A number, a bool, null (an optional), or a string (an enum name or text)." },
    },
    .example = "{\"path\":\"units#12.hp\",\"value\":50}",
};
const spec_find: Spec = .{
    .description = "The rows of a table or list that meet every condition, as table#index@generation ids (at most 100; count is the total).",
    .args = &.{
        .{ .name = "table", .type = "string", .required = true, .doc = "The table or list path (units)." },
        .{ .name = "where", .type = "string", .required = true, .doc = "Terms joined by `and`: `field op value` with < <= == != >= >, an enum name or number, or a bare bool field (flags.burning)." },
    },
    .example = "{\"table\":\"units\",\"where\":\"team == dogs and hp < 20\"}",
};
const spec_spawn: Spec = .{
    .description = "Add a row to a table or list from a JSON object of field values; fields left out keep their defaults. Nothing is added when a value is wrong.",
    .args = &.{
        .{ .name = "table", .type = "string", .required = true, .doc = "The table or list path (units)." },
        .{ .name = "row", .type = "object", .doc = "Field values; nested objects and arrays follow paths ({\"pos\":[1,2],\"flags\":{\"burning\":true}})." },
    },
    .example = "{\"table\":\"units\",\"row\":{\"hp\":30,\"team\":\"dogs\"}}",
};
const spec_despawn: Spec = .{
    .description = "Remove a row of a table or list. A list swaps its last row in, so its indices move; a table row's id goes stale.",
    .args = &.{.{ .name = "path", .type = "string", .required = true, .doc = "The row: units#12." }},
    .example = "{\"path\":\"units#12\"}",
};
const spec_count: Spec = .{
    .description = "How many rows a table or list holds, and its capacity.",
    .args = &.{.{ .name = "path", .type = "string", .required = true, .doc = "The table or list path (units)." }},
    .example = "{\"path\":\"units\"}",
};
const spec_list: Spec = .{
    .description = "The children of a node, paged: fields of a struct, elements of an array, live rows of a table. This is what the World panel shows.",
    .args = &.{
        .{ .name = "path", .type = "string", .doc = "The node; empty is the World." },
        .{ .name = "offset", .type = "integer", .default = "0", .doc = "Children to skip." },
        .{ .name = "limit", .type = "integer", .default = "20", .doc = "Children to return, at most 64." },
    },
    .example = "{\"path\":\"units\",\"offset\":20}",
};
const spec_snapshot: Spec = .{
    .description = "Save the World, tick count and seed to a file under the capture directory (world/NAME.gkw), or load one back (development builds only). Load is all or nothing; plugin state is not in the image.",
    .args = &.{
        .{ .name = "op", .type = "string", .required = true, .doc = "save or load." },
        .{ .name = "name", .type = "string", .required = true, .doc = "Letters, digits, - _ and . only." },
    },
    .example = "{\"op\":\"save\",\"name\":\"before-boss\"}",
};
const spec_hash: Spec = .{
    .description = "A hash of the whole World and the tick count: the same seed and ticks give the same hash.",
    .example = "{}",
};

const hint_path = "Paths follow the World's fields: battle.wave, units#12.hp, grid[4].cost. `gk-ctl world list PATH` shows what a node holds.";

/// Registers the World's actions and conditions with the agent. `loop` must not move afterwards (the Loop contract).
/// Nothing is registered unless the agent is driven (a script, a recording, a fixed step or live control), so a
/// shipped game pays nothing.
pub fn register(comptime Loop: type, loop: *Loop, a: *Agent) !void {
    const A = Actions(Loop);
    a.setWorldAccess(.{ .userdata = loop, .check = A.check });
    // The console and the World panel read the same paths through the dev tools' source.
    if (comptime host.devtools.enabled) {
        if (loop.app.get(@import("defaults.zig").devtools)) |state| if (state.initialised) {
            state.dev.commands.world = .{ .userdata = loop, .list = A.srcList, .get = A.srcGet, .set = A.srcSet, .spawn = A.srcSpawn, .despawn = A.srcDespawn };
        };
    }
    if (!a.on and !a.listening()) return;
    try a.registerAction("world.get", loop, spec_get, A.get);
    // The actions that change the World (and `snapshot load`) are for development: without `-Dagent-control` (a release
    // build that still runs scripts) only the reads and `snapshot save` exist, so a script or a recording cannot rewrite a
    // shipped game's state. The World conditions of `wait_until` and `expect` are reads and stay.
    if (comptime host.agent.control.enabled) {
        try a.registerAction("world.set", loop, spec_set, A.set);
        try a.registerAction("world.spawn", loop, spec_spawn, A.spawn);
        try a.registerAction("world.despawn", loop, spec_despawn, A.despawn);
    }
    try a.registerAction("world.find", loop, spec_find, A.find);
    try a.registerAction("world.count", loop, spec_count, A.count);
    try a.registerAction("world.list", loop, spec_list, A.list);
    try a.registerAction("world.snapshot", loop, spec_snapshot, A.snapshot);
    try a.registerAction("world.hash", loop, spec_hash, A.hash);
}

/// Tune by type: every field of the World whose type declares `pub const tune` joins the tune registry under its path
/// (`fog: Fog` in the World is `fog.density`, a `Fog` inside a plain struct `battle` is `battle.fog.density`), with no
/// `tune.register` call (a field the game already registered by hand keeps that registration; a full registry logs a warning
/// and goes on). Tables, lists, arrays and unions are not walked. A type with a `tune` declaration opts in, so
/// one with an unsupported field is a compile error, as it is for `tune.register`. Does nothing without dev tools.
pub fn registerTunables(comptime Loop: type, loop: *Loop) !void {
    if (comptime !host.devtools.enabled) return;
    const state = loop.app.get(@import("defaults.zig").devtools) orelse return;
    if (!state.initialised) return;
    try tuneWalk(Loop.World, "", loop.core.world, &state.dev);
}

fn tuneWalk(comptime T: type, comptime prefix: []const u8, ptr: *T, dev: anytype) !void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, FT| {
        if (comptime @typeInfo(FT) == .@"struct" and gk_world.registry.tagOf(FT) == .@"struct") {
            const path = prefix ++ name;
            if (comptime @typeInfo(FT).@"struct".layout == .@"packed") {
                // A packed struct has no addressable fields, so it cannot be registered by pointer: opting in is an error.
                if (comptime @hasDecl(FT, "tune")) @compileError("World." ++ path ++ ": a packed struct cannot declare `pub const tune` (its fields have no address to tune); use a plain struct for tunable fields");
            } else if (comptime @hasDecl(FT, "tune")) {
                host.tune.register(dev, path, &@field(ptr, name)) catch |err| switch (err) {
                    // The game registered this field by hand: its registration stands.
                    error.DuplicateTunable => std.log.scoped(.tune).info("{s}: already registered; the World field is not added again", .{path}),
                    // A full registry must not stop the game launching: the rest of the World stays reachable by path.
                    error.TooManyTunables => std.log.scoped(.tune).warn("{s}: the tune registry is full; this World field is not in the Tunables window", .{path}),
                    else => return err,
                };
            } else {
                try tuneWalk(FT, path ++ ".", &@field(ptr, name), dev);
            }
        }
    }
}

/// Makes `.{ .query = name }` in `wait_until` and `expect` answer with `f(world)`, where `f` is `fn (*const World) bool`,
/// or with an argument, `.{ .query = .{ .name = name, .arg = .fire } }`, with `f(world, arg)` for
/// `fn (*const World, Arg) bool`. `Arg` is an enum (the script gives its name), an integer, a bool or a `[]const u8`
/// (the text borrows the script; do not keep it). The arg is converted per evaluation with no allocation; a missing, surplus
/// or unreadable one fails the step and says what the query takes. Call from the game's `start`; nothing happens without
/// a window or agent.
pub fn worldQuery(ctx: *const app_mod.Ctx, world: anytype, name: []const u8, comptime f: anytype) !void {
    const hc = app_mod.hostOf(ctx) orelse return;
    const W = @typeInfo(@TypeOf(world)).pointer.child;
    try hc.agent.registerWorldQuery(name, world, queryRunner(W, f));
}

/// The callback `Agent.registerWorldQuery` takes for `f` (see `worldQuery`).
pub fn queryRunner(comptime W: type, comptime f: anytype) Agent.WorldQuery.RunFn {
    const params = @typeInfo(@TypeOf(f)).@"fn".param_types;
    comptime {
        if (params.len < 1 or params.len > 2 or params[0].? != *const W)
            @compileError("worldQuery: f must be fn (*const " ++ @typeName(W) ++ ") bool or fn (*const " ++ @typeName(W) ++ ", Arg) bool");
    }
    const Arg = if (params.len == 2) params[1].? else void;
    const Wrap = struct {
        fn run(userdata: ?*anyopaque, arg: host.agent.format.Literal, d: *world_path.Diag) error{BadArg}!bool {
            const w: *const W = @ptrCast(@alignCast(userdata));
            if (comptime Arg == void) {
                if (arg.kind != .none) {
                    d.print("takes no arg, got {f}", .{arg});
                    return error.BadArg;
                }
                return f(w);
            } else {
                return f(w, try queryArg(Arg, arg, d));
            }
        }
    };
    return Wrap.run;
}

/// What a query argument of type `A` is, for the message of a bad one.
fn argDescription(comptime A: type) []const u8 {
    return comptime switch (@typeInfo(A)) {
        .@"enum" => |e| blk: {
            var text: []const u8 = "an enum name (";
            for (e.field_names, 0..) |n, i| text = text ++ (if (i == 0) "" else "|") ++ n;
            break :blk text ++ ")";
        },
        .int => "an integer (" ++ @typeName(A) ++ ")",
        .bool => "true or false",
        .pointer => if (A == []const u8) "a string" else @compileError("worldQuery: a string argument is []const u8, not " ++ @typeName(A)),
        else => @compileError("worldQuery: the argument must be an enum, an integer, a bool or []const u8, not " ++ @typeName(A)),
    };
}

fn queryArg(comptime A: type, arg: host.agent.format.Literal, d: *world_path.Diag) error{BadArg}!A {
    const Kind = host.agent.format.Literal.Kind;
    const bad = struct {
        fn at(dd: *world_path.Diag, a: host.agent.format.Literal) error{BadArg} {
            if (a.kind == .none) dd.print("needs an arg: {s}", .{argDescription(A)}) else dd.print("arg must be {s}, got {f}", .{ argDescription(A), a });
            return error.BadArg;
        }
    }.at;
    switch (@typeInfo(A)) {
        .@"enum" => {
            if (arg.kind != Kind.name) return bad(d, arg);
            return std.meta.stringToEnum(A, arg.text) orelse return bad(d, arg);
        },
        .int => {
            if (arg.kind != Kind.int) return bad(d, arg);
            return std.math.cast(A, arg.int) orelse return bad(d, arg);
        },
        .bool => {
            if (arg.kind != Kind.flag) return bad(d, arg);
            return arg.int != 0;
        },
        .pointer => {
            if (arg.kind != Kind.name) return bad(d, arg);
            return arg.text;
        },
        else => comptime unreachable,
    }
}

fn code(err: world_path.Error) []const u8 {
    return switch (err) {
        error.BadPath, error.BadValue, error.OutOfRange => "invalid_arg",
        error.Absent => "not_found",
        error.CapacityExceeded => "rejected",
        error.WriteFailed => "reply_too_large",
    };
}

/// Replaces whatever the action wrote so far with a failure reply.
pub fn refuse(w: *Writer, code_name: []const u8, text: []const u8, hint: []const u8) anyerror!void {
    w.end = 0;
    try Agent.writeFailure(w, code_name, text, hint);
}

fn refusePath(w: *Writer, err: world_path.Error, d: *const world_path.Diag) anyerror!void {
    if (err == error.WriteFailed) return error.WriteFailed;
    return refuse(w, code(err), d.text(), if (err == error.CapacityExceeded) "Despawn a row first, or raise the table's capacity." else hint_path);
}

/// The request's JSON, parsed into `T` from `scratch`. Null (after writing the failure) when it is not valid.
pub fn parseArgs(comptime T: type, scratch: []u8, args: []const u8, w: *Writer) anyerror!?T {
    var fba: std.heap.FixedBufferAllocator = .init(scratch);
    const text = if (std.mem.trim(u8, args, " \t\r\n").len == 0) "{}" else args;
    const parsed = std.json.parseFromSliceLeaky(T, fba.allocator(), text, .{ .ignore_unknown_fields = true }) catch |failure| {
        var buf: [160]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "the arguments are not valid for this action: {s} (they are a JSON object; see gk-ctl help)", .{@errorName(failure)}) catch "the arguments are not valid for this action";
        try refuse(w, "invalid_arg", message, "Check the arguments with gk-ctl help world.NAME.");
        return null;
    };
    return parsed;
}

/// A JSON scalar as the text `path.set` reads: numbers and bools as written, a string quoted.
fn valueText(v: std.json.Value, buf: []u8) ?[]const u8 {
    var w: Writer = .fixed(buf);
    switch (v) {
        .integer => |i| w.print("{d}", .{i}) catch return null,
        .float => |f| w.print("{d}", .{f}) catch return null,
        .number_string => |s| w.writeAll(s) catch return null,
        .string => |s| std.json.Stringify.encodeJsonString(s, .{}, &w) catch return null,
        .bool => |b| w.writeAll(if (b) "true" else "false") catch return null,
        .null => w.writeAll("null") catch return null,
        else => return null,
    }
    return w.buffered();
}

/// `load` replaces the World, so it is a write like `set`: without development control (`-Dagent-control`) only `save` runs.
pub fn snapshotOpAllowed(dev_control: bool, op: []const u8) bool {
    return dev_control or std.mem.eql(u8, op, "save");
}

const held_text = "the game is held on a failed hook, and a write would change the World that failed tick left half done";
const held_hint = "gk-ctl resume first (it re-runs the failed tick); then write.";

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 96) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

/// The action functions, public for the tests (`Actions(Loop).set(loop, json_args, writer)`).
pub fn Actions(comptime Loop: type) type {
    return struct {
        const logged = @hasDecl(Loop, "History") and Loop.History != void;
        const EditOp = @import("history.zig").EditOp;

        /// A World edit in history branches first (D1).
        fn beforeEdit(loop: *Loop) void {
            if (comptime logged) Loop.History.beforeEdit(loop);
        }

        /// The edit went in: it joins the history's log.
        fn logEdit(loop: *Loop, op: EditOp, p: []const u8, value: []const u8) void {
            if (comptime logged) Loop.History.onEdit(loop, op, p, value);
        }

        pub fn loopOf(userdata: ?*anyopaque) *Loop {
            return @ptrCast(@alignCast(userdata));
        }

        pub fn check(userdata: ?*anyopaque, p: []const u8, op: world_path.Op, value: world_path.Value, d: *world_path.Diag) world_path.Error!bool {
            const world: *const Loop.World = loopOf(userdata).core.world;
            return world_path.check(world, p, op, value, d);
        }

        pub fn srcList(userdata: ?*anyopaque, p: []const u8, offset: u32, out: []world_path.Entry, d: *world_path.Diag) world_path.Error!world_path.Listing {
            return world_path.list(loopOf(userdata).core.world, p, offset, out, d);
        }

        pub fn srcGet(userdata: ?*anyopaque, p: []const u8, w: *Writer, d: *world_path.Diag) world_path.Error!void {
            return world_path.get(loopOf(userdata).core.world, p, w, d);
        }

        /// A write while a failure is held would change the World a failed tick left half done.
        pub fn held(userdata: ?*anyopaque) bool {
            return loopOf(userdata).app.failure != null;
        }

        pub fn srcSet(userdata: ?*anyopaque, p: []const u8, value: []const u8, d: *world_path.Diag) world_path.Error!void {
            if (held(userdata)) {
                d.print("{s}: {s}", .{ held_text, held_hint });
                return error.BadValue;
            }
            const loop = loopOf(userdata);
            beforeEdit(loop);
            try world_path.set(loop.core.world, p, value, d);
            logEdit(loop, .set, p, value);
        }

        pub fn srcSpawn(userdata: ?*anyopaque, table: []const u8, json: []const u8, w: *Writer, d: *world_path.Diag) world_path.Error!void {
            if (held(userdata)) {
                d.print("{s}: {s}", .{ held_text, held_hint });
                return error.BadValue;
            }
            var scratch: [arg_bytes]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&scratch);
            const loop = loopOf(userdata);
            beforeEdit(loop);
            try world_path.spawn(loop.core.world, table, json, fba.allocator(), w, d);
            logEdit(loop, .spawn, table, json);
        }

        pub fn srcDespawn(userdata: ?*anyopaque, p: []const u8, d: *world_path.Diag) world_path.Error!void {
            if (held(userdata)) {
                d.print("{s}: {s}", .{ held_text, held_hint });
                return error.BadValue;
            }
            const loop = loopOf(userdata);
            beforeEdit(loop);
            try world_path.despawn(loop.core.world, p, d);
            logEdit(loop, .despawn, p, "");
        }

        const PathArgs = struct { path: []const u8 = "" };

        pub fn get(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try parseArgs(PathArgs, &scratch, args, w)) orelse return;
            var d: world_path.Diag = .{};
            try w.writeAll("{\"ok\":true,\"path\":");
            try std.json.Stringify.encodeJsonString(req.path, .{}, w);
            try w.writeAll(",\"value\":");
            world_path.get(loopOf(userdata).core.world, req.path, w, &d) catch |err| return refusePath(w, err, &d);
            try w.writeByte('}');
        }

        const SetArgs = struct { path: []const u8 = "", value: ?std.json.Value = null };

        pub fn set(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            if (held(userdata)) return refuse(w, "wrong_state", held_text, held_hint);
            const req = (try parseArgs(SetArgs, &scratch, args, w)) orelse return;
            const value = req.value orelse return refuse(w, "invalid_arg", "world.set needs a value", "Send {\"path\":\"units#12.hp\",\"value\":50}.");
            var text_buf: [1024]u8 = undefined;
            const text = valueText(value, &text_buf) orelse return refuse(w, "invalid_arg", "the value must be a number, a bool, null or a string of at most 1000 bytes", "Set one field at a time; use world.spawn for a whole row.");
            var d: world_path.Diag = .{};
            const loop = loopOf(userdata);
            const world = loop.core.world;
            beforeEdit(loop);
            world_path.set(world, req.path, text, &d) catch |err| return refusePath(w, err, &d);
            logEdit(loop, .set, req.path, text);
            try w.writeAll("{\"ok\":true,\"path\":");
            try std.json.Stringify.encodeJsonString(req.path, .{}, w);
            try w.writeAll(",\"value\":");
            world_path.get(world, req.path, w, &d) catch |err| return refusePath(w, err, &d);
            try w.writeByte('}');
        }

        const FindArgs = struct { table: []const u8 = "", where: []const u8 = "" };

        pub fn find(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try parseArgs(FindArgs, &scratch, args, w)) orelse return;
            var d: world_path.Diag = .{};
            try w.writeAll("{\"ok\":true,\"result\":");
            world_path.find(loopOf(userdata).core.world, req.table, req.where, w, &d) catch |err| return refusePath(w, err, &d);
            try w.writeByte('}');
        }

        const SpawnArgs = struct { table: []const u8 = "", row: ?std.json.Value = null };

        pub fn spawn(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            if (held(userdata)) return refuse(w, "wrong_state", held_text, held_hint);
            const req = (try parseArgs(SpawnArgs, &scratch, args, w)) orelse return;
            var d: world_path.Diag = .{};
            const loop = loopOf(userdata);
            // The row as JSON text, for the history's log.
            var row_buf: [arg_bytes]u8 = undefined;
            var row_w: Writer = .fixed(&row_buf);
            const row_text: ?[]const u8 = if (req.row) |row| (if (std.json.Stringify.value(row, .{}, &row_w)) row_w.buffered() else |_| null) else "";
            try w.writeAll("{\"ok\":true,\"result\":");
            beforeEdit(loop);
            world_path.spawnValue(loop.core.world, req.table, req.row, w, &d) catch |err| return refusePath(w, err, &d);
            if (row_text) |text| logEdit(loop, .spawn, req.table, text) else if (comptime logged) Loop.History.cut(loop);
            try w.writeByte('}');
        }

        pub fn despawn(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            if (held(userdata)) return refuse(w, "wrong_state", held_text, held_hint);
            const req = (try parseArgs(PathArgs, &scratch, args, w)) orelse return;
            var d: world_path.Diag = .{};
            const loop = loopOf(userdata);
            beforeEdit(loop);
            world_path.despawn(loop.core.world, req.path, &d) catch |err| return refusePath(w, err, &d);
            logEdit(loop, .despawn, req.path, "");
            try w.writeAll("{\"ok\":true}");
        }

        pub fn count(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try parseArgs(PathArgs, &scratch, args, w)) orelse return;
            var d: world_path.Diag = .{};
            try w.writeAll("{\"ok\":true,\"result\":");
            world_path.count(loopOf(userdata).core.world, req.path, w, &d) catch |err| return refusePath(w, err, &d);
            try w.writeByte('}');
        }

        const ListArgs = struct { path: []const u8 = "", offset: u32 = 0, limit: u32 = 20 };
        const max_list = 64;

        pub fn list(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try parseArgs(ListArgs, &scratch, args, w)) orelse return;
            var entries: [max_list]world_path.Entry = undefined;
            var d: world_path.Diag = .{};
            const room = @min(req.limit, max_list);
            const world = loopOf(userdata).core.world;
            const listing = world_path.list(world, req.path, req.offset, entries[0..room], &d) catch |err| return refusePath(w, err, &d);
            const Json = host.agent.protocol.Json;
            try w.print("{{\"ok\":true,\"path\":{f},\"kind\":\"{s}\",\"total\":{d},\"entries\":[", .{ Json{ .s = req.path }, @tagName(listing.kind), listing.total });
            for (entries[0..listing.count], 0..) |*e, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{{\"suffix\":{f},\"value\":{f},\"kind\":\"{s}\",\"editable\":{}}}", .{ Json{ .s = e.suffixText() }, Json{ .s = e.valueText() }, @tagName(e.kind), e.editable });
            }
            try w.writeAll("]}");
        }

        const SnapshotArgs = struct { op: []const u8 = "", name: []const u8 = "" };

        pub fn snapshot(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try parseArgs(SnapshotArgs, &scratch, args, w)) orelse return;
            const loop = loopOf(userdata);
            const save = std.mem.eql(u8, req.op, "save");
            if (!save and !std.mem.eql(u8, req.op, "load")) return refuse(w, "invalid_arg", "op must be save or load", "Send {\"op\":\"save\",\"name\":\"before-boss\"}.");
            if (!snapshotOpAllowed(host.agent.control.enabled, req.op)) return refuse(w, "wrong_state", "snapshot load replaces the World, and this build has no development control (-Dagent-control): only save is available", "Use a development build to load a snapshot.");
            if (!validName(req.name)) return refuse(w, "invalid_arg", "the snapshot name must be letters, digits, - _ and . (at most 96 bytes)", "Use a short name such as before-boss.");
            const hc = loop.app.host orelse return refuse(w, "unsupported", "this run has no host context to name a snapshot directory", "Run the game under the host.");
            var dir_buf: [512]u8 = undefined;
            const dir = std.fmt.bufPrint(&dir_buf, "{s}/world", .{hc.agent.captureDir()}) catch return refuse(w, "invalid_arg", "the capture directory path is too long", "Pass a shorter --gk-out.");
            var file_buf: [640]u8 = undefined;
            const file = std.fmt.bufPrint(&file_buf, "{s}/{s}.gkw", .{ dir, req.name }) catch return refuse(w, "invalid_arg", "the snapshot path is too long", "Use a shorter name or --gk-out.");
            const io = std.Io.Threaded.global_single_threaded.io();
            const gpa = loop.app.gpa;
            if (save) {
                const image = loop.writeSnapshotAlloc(gpa) catch |err| return refuse(w, "wrong_state", @errorName(err), "A held failure blocks a snapshot; gk-ctl resume first.");
                defer gpa.free(image);
                std.Io.Dir.cwd().createDirPath(io, dir) catch |err| return refuse(w, "io_failed", @errorName(err), "Check that the capture directory is writable.");
                std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = image }) catch |err| return refuse(w, "io_failed", @errorName(err), "Check that the capture directory is writable.");
                try w.print("{{\"ok\":true,\"name\":{f},\"path\":{f},\"bytes\":{d}}}", .{ host.agent.protocol.Json{ .s = req.name }, host.agent.protocol.Json{ .s = file }, image.len });
                return;
            }
            if (held(userdata)) return refuse(w, "wrong_state", held_text, held_hint);
            const image = std.Io.Dir.cwd().readFileAlloc(io, file, gpa, .limited(max_snapshot_bytes)) catch |err| return refuse(w, if (err == error.FileNotFound) "not_found" else "io_failed", @errorName(err), "Save one first: world.snapshot {\"op\":\"save\",\"name\":NAME}.");
            defer gpa.free(image);
            var report: gk_world.RestoreReport = .{};
            loop.restore(image, &report) catch |err| return refuse(w, "rejected", @errorName(err), "The image does not fit this World; nothing changed.");
            try w.print("{{\"ok\":true,\"name\":{f},\"ticks\":{d}}}", .{ host.agent.protocol.Json{ .s = req.name }, loop.core.tick_count });
        }

        pub fn hash(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            _ = args;
            const loop = loopOf(userdata);
            try w.print("{{\"ok\":true,\"hash\":\"{x:0>16}\",\"ticks\":{d}}}", .{ loop.hash(), loop.core.tick_count });
        }
    };
}
