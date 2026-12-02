//! Bounded console history, log and command queue. The host drains the queue at the frame boundary.
const std = @import("std");
const tune = @import("tune.zig");
const overrides = @import("overrides.zig");
const log_ring = @import("log.zig");
const world_source = @import("world_source.zig");

pub const line_bytes = 192;
const whitespace = " \t\r\n";

pub const Arg = struct { name: []const u8, type: []const u8 };
pub const Command = struct {
    name: []const u8,
    doc: []const u8,
    example: []const u8,
    args: []const Arg,
    /// The game's registered context, passed back to the handler as its first argument.
    context: ?*anyopaque = null,
    invoke: *const fn (context: ?*anyopaque, args: []const u8) anyerror!void,
};

/// A command handler is `fn (context: *T, ...arguments) !void`: the first parameter is the pointer the game registers
/// with the command, the rest are the typed arguments. String arguments are []const u8, valid only during the callback.
pub const Options = struct {
    doc: []const u8 = "",
    /// Zig function reflection exposes parameter types. Supply names for JSON and agent help when needed.
    args: []const []const u8 = &.{},
    example: []const u8 = "",
};

fn argumentUsesSafePointers(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => T == []const u8,
        .optional => |info| argumentUsesSafePointers(info.child),
        .array => |info| argumentUsesSafePointers(info.child),
        .vector => |info| argumentUsesSafePointers(info.child),
        .@"struct" => |info| allArgsUseSafePointers(info.field_types),
        .@"union" => |info| allArgsUseSafePointers(info.field_types),
        else => true,
    };
}

fn allArgsUseSafePointers(comptime fields: []const type) bool {
    inline for (fields) |T| if (!argumentUsesSafePointers(T)) return false;
    return true;
}

/// The context pointer type a handler declares as its first parameter.
pub fn ContextOf(comptime function: anytype) type {
    const members = @typeInfo(std.meta.ArgsTuple(@TypeOf(function))).@"struct".field_types;
    if (members.len == 0) @compileError("a console command takes its context pointer as the first parameter");
    const T = members[0];
    if (@typeInfo(T) != .pointer or @typeInfo(T).pointer.size != .one)
        @compileError("a console command's first parameter must be a single-item pointer to the registered context, found " ++ @typeName(T));
    return T;
}

/// Reflects a handler into a Command with no context yet; `dev.command` fills it in.
pub fn reflect(comptime name: []const u8, comptime function: anytype, comptime options: Options) Command {
    const Fn = @TypeOf(function);
    const Args = std.meta.ArgsTuple(Fn);
    _ = ContextOf(function);
    const all_members = @typeInfo(Args).@"struct".field_types;
    const members = all_members[1..];
    if (options.args.len != 0 and options.args.len != members.len) @compileError("console argument names must match the arity after the context parameter");
    const args = comptime blk: {
        var info: [members.len]Arg = undefined;
        for (members, 0..) |T, i| {
            if (!argumentUsesSafePointers(T)) @compileError("console pointer arguments must be []const u8");
            const arg_name = if (options.args.len != 0)
                options.args[i]
            else if (members.len == 1)
                "n"
            else
                std.fmt.comptimePrint("arg{d}", .{i + 1});
            for (info[0..i]) |other| {
                if (std.mem.eql(u8, other.name, arg_name)) @compileError("duplicate console argument: " ++ arg_name);
            }
            info[i] = .{ .name = arg_name, .type = if (T == []const u8) "string" else @typeName(T) };
        }
        const frozen = info;
        break :blk &frozen;
    };
    const Invoke = struct {
        fn run(context: ?*anyopaque, raw: []const u8) !void {
            var scratch: [4096]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
            const allocator = fixed.allocator();
            var values: Args = undefined;
            values[0] = @ptrCast(@alignCast(context.?));
            var words: Words = .{ .rest = std.mem.trim(u8, raw, whitespace) };
            if (words.rest.len > 0 and words.rest[0] == '{') {
                const value = try parse(allocator, words.rest);
                if (value != .object or value.object.count() != args.len) return error.InvalidArguments;
                inline for (members, args, 0..) |T, arg, i| {
                    const item = value.object.get(arg.name) orelse return error.InvalidArguments;
                    values[i + 1] = try std.json.parseFromValueLeaky(T, allocator, item, .{});
                }
            } else {
                inline for (members, 0..) |T, i| {
                    const word = (try words.next()) orelse return error.MissingArgument;
                    if (T == []const u8 or @typeInfo(T) == .@"enum") {
                        const item: std.json.Value = if (word[0] == '"') try parse(allocator, word) else .{ .string = word };
                        values[i + 1] = try std.json.parseFromValueLeaky(T, allocator, item, .{});
                    } else {
                        values[i + 1] = try std.json.parseFromSliceLeaky(T, allocator, word, .{});
                    }
                }
                if (try words.next() != null) return error.TooManyArguments;
            }
            const Return = @typeInfo(Fn).@"fn".return_type.?;
            if (@typeInfo(Return) == .error_union) {
                _ = try @call(.auto, function, values);
            } else {
                _ = @call(.auto, function, values);
            }
        }

        fn parse(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{ .parse_numbers = false });
        }
    };
    return .{ .name = name, .doc = options.doc, .example = if (options.example.len == 0) name else options.example, .args = args, .invoke = Invoke.run };
}

const Words = struct {
    rest: []const u8,

    fn next(w: *Words) !?[]const u8 {
        w.rest = std.mem.trimStart(u8, w.rest, whitespace);
        if (w.rest.len == 0) return null;
        var quoted = false;
        var escaped = false;
        var nesting: usize = 0;
        for (w.rest, 0..) |c, i| {
            if (quoted) {
                if (escaped) {
                    escaped = false;
                } else if (c == '\\') {
                    escaped = true;
                } else if (c == '"') quoted = false;
                continue;
            }
            switch (c) {
                '"' => quoted = true,
                '[', '{' => nesting += 1,
                ']', '}' => if (nesting != 0) {
                    nesting -= 1;
                } else return error.InvalidArguments,
                ' ', '\t', '\r', '\n' => if (nesting == 0) {
                    const token = w.rest[0..i];
                    w.rest = w.rest[i..];
                    return token;
                },
                else => {},
            }
        }
        if (quoted or nesting != 0) return error.InvalidArguments;
        const tail = w.rest;
        w.rest = "";
        return tail;
    }
};

pub const builtins = [_][]const u8{ "set", "get", "reset", "save", "help" };

/// Runs after a game command or a batch of edits that changed live settings.
pub const Touch = struct {
    context: ?*anyopaque,
    run: *const fn (context: ?*anyopaque) void,
    /// Runs before each queued command (the rewind history notes the World's hash, to tell a command that wrote
    /// nothing).
    before: ?*const fn (context: ?*anyopaque) void = null,
    /// Runs when a queued command returns an error (a game command may have written the World first).
    failed: ?*const fn (context: ?*anyopaque) void = null,
};

pub const Save = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque) anyerror!void,
};

const Line = struct {
    bytes: [line_bytes]u8 = undefined,
    len: u8 = 0,

    fn set(line: *Line, input: []const u8) void {
        var len = @min(input.len, line.bytes.len);
        if (len < input.len) while (len != 0 and input[len] & 0xc0 == 0x80) {
            len -= 1;
        };
        @memcpy(line.bytes[0..len], input[0..len]);
        line.len = @intCast(len);
    }

    fn get(line: *const Line) []const u8 {
        return line.bytes[0..line.len];
    }
};

pub const State = struct {
    pub const max_commands = 256;
    pub const max_queue = 8;
    pub const max_history = 24;
    commands: [max_commands]Command = undefined,
    command_count: usize = 0,
    queue: [max_queue]Line = @splat(.{}),
    queue_len: usize = 0,
    ring: log_ring.Ring = .{},
    history: [max_history]Line = @splat(.{}),
    history_count: usize = 0,
    history_position: usize = 0,
    /// The game's World by path, when the engine installed one: `get` and `set` fall back to it for a path no tunable
    /// has, and `spawn` and `despawn` work on it (a game command of the same name wins).
    world: ?world_source.Source = null,

    pub fn add(state: *State, cmd: Command) !void {
        if (cmd.name.len == 0 or std.mem.indexOfAny(u8, cmd.name, whitespace) != null) return error.InvalidCommandName;
        for (&builtins) |name| if (std.mem.eql(u8, cmd.name, name)) return error.DuplicateCommand;
        if (state.find(cmd.name) != null) return error.DuplicateCommand;
        if (state.command_count == max_commands) return error.TooManyCommands;
        state.commands[state.command_count] = cmd;
        state.command_count += 1;
    }

    pub fn find(state: *const State, name: []const u8) ?Command {
        for (state.commands[0..state.command_count]) |cmd| if (std.mem.eql(u8, name, cmd.name)) return cmd;
        return null;
    }

    pub fn submit(state: *State, source: []const u8) !void {
        const line = std.mem.trim(u8, source, whitespace);
        if (line.len == 0) return;
        if (line.len > line_bytes) return error.CommandTooLong;
        if (state.queue_len == max_queue) return error.CommandQueueFull;
        state.queue[state.queue_len].set(line);
        state.queue_len += 1;
        state.history[state.history_count % max_history].set(line);
        state.history_count += 1;
        state.history_position = 0;
    }

    pub fn recall(state: *State, older: bool) []const u8 {
        state.history_position = if (older)
            @min(state.history_position + 1, state.history_count, max_history)
        else
            state.history_position -| 1;
        if (state.history_position == 0) return "";
        return state.history[(state.history_count - state.history_position) % max_history].get();
    }

    /// A game's line (`Dev.log`): info severity, category game.
    pub fn log(state: *State, line: []const u8) void {
        state.ring.push(.info, .game, line);
    }

    pub fn logAs(state: *State, severity: log_ring.Severity, category: log_ring.Category, line: []const u8) void {
        state.ring.push(severity, category, line);
    }

    /// Entry `i` counted from the newest, as text.
    pub fn recent(state: *const State, i: usize) []const u8 {
        return if (state.ring.newest(i)) |entry| entry.text() else "";
    }

    pub fn drain(state: *State, registry: *tune.Registry, touch: ?Touch) void {
        state.drainWithSave(registry, touch, null);
    }

    pub fn drainWithSave(state: *State, registry: *tune.Registry, touch: ?Touch, save: ?Save) void {
        for (state.queue[0..state.queue_len]) |*entry| {
            var buffer: [line_bytes]u8 = undefined;
            const line = entry.get();
            state.logAs(.info, .cmd, std.fmt.bufPrint(&buffer, "> {s}", .{line}) catch line);
            var out: std.Io.Writer = .fixed(&buffer);
            if (touch) |notify| if (notify.before) |before| before(notify.context);
            const touched = state.execute(registry, line, &out, save) catch |err| {
                if (touch) |notify| if (notify.failed) |failed| failed(notify.context);
                state.logAs(.@"error", .cmd, if (err == error.OverridesChanged) "OverridesChanged: file edited on disk. Wait for reload before saving again." else @errorName(err));
                continue;
            };
            if (out.end != 0) state.logAs(.info, .cmd, out.buffered());
            if (touched) if (touch) |notify| notify.run(notify.context);
        }
        state.queue_len = 0;
    }

    /// Runs one already queued command on the host thread. True means a game command ran.
    fn execute(state: *State, registry: *tune.Registry, line: []const u8, writer: *std.Io.Writer, save: ?Save) !bool {
        var words: Words = .{ .rest = line };
        const name = (try words.next()) orelse return false;
        if (state.find(name)) |command| {
            try command.invoke(command.context, words.rest);
            try writer.writeAll("OK");
            return true;
        }
        if (std.mem.eql(u8, name, "save")) {
            if (try words.next() != null) return error.TooManyArguments;
            const command = save orelse return error.DevtoolsNotAttached;
            try command.run(command.ctx);
            try writer.writeAll("Overrides saved");
            return false;
        }
        if (std.mem.eql(u8, name, "help")) {
            const requested = (try words.next()) orelse {
                try writer.writeAll(if (state.world != null)
                    "set/get PATH [VALUE]  spawn TABLE [JSON]  despawn PATH  reset PATH  save  help COMMAND"
                else
                    "set PATH VALUE   get PATH   reset PATH   save   help COMMAND");
                for (state.commands[0..state.command_count]) |cmd| state.logAs(.info, .cmd, cmd.name);
                return false;
            };
            const cmd = state.find(requested) orelse return error.UnknownCommand;
            try writer.print("{s}: {s}", .{ cmd.name, cmd.doc });
            return false;
        }
        if (state.world) |world| {
            if (std.mem.eql(u8, name, "spawn") or std.mem.eql(u8, name, "despawn")) return state.worldEdit(world, name, &words, writer, null);
        }
        if (!std.mem.eql(u8, name, "reset") and !std.mem.eql(u8, name, "set") and !std.mem.eql(u8, name, "get")) return error.UnknownCommand;
        const path = (try words.next()) orelse return error.MissingPath;
        if (std.mem.eql(u8, name, "reset")) {
            if (try words.next() != null) return error.TooManyArguments;
            const group = if (std.mem.eql(u8, path, "*")) "" else path;
            if (!registry.hasPath(group)) return error.UnknownPath;
            try writer.print("Reset {d} changed settings", .{registry.reset(group)});
            return false;
        }
        const row = registry.find(path) orelse {
            const world = state.world orelse return error.UnknownPath;
            return state.worldEdit(world, name, &words, writer, path);
        };
        const clamped = if (std.mem.eql(u8, name, "set")) try overrides.stageText(row, words.rest) else blk: {
            if (try words.next() != null) return error.TooManyArguments;
            break :blk false;
        };
        const current = row.pending orelse row.value();
        writeEcho(writer, row, current, clamped) catch {
            const suffix = if (clamped) "... (clamped)" else "...";
            const written = writer.end;
            writer.end = @min(written, writer.buffer.len - suffix.len);
            while (writer.end != 0 and writer.end < written and writer.buffer[writer.end] & 0xc0 == 0x80) writer.end -= 1;
            writer.writeAll(suffix) catch unreachable;
        };
        return false;
    }

    /// `get`, `set`, `spawn` and `despawn` on the World. A failure logs the path error as it is and the command ends. True
    /// when the World was written, so the game's touch callback runs.
    fn worldEdit(state: *State, world: world_source.Source, name: []const u8, words: *Words, writer: *std.Io.Writer, known_path: ?[]const u8) !bool {
        var d: world_source.Diag = .{};
        const first = known_path orelse (try words.next()) orelse return error.MissingPath;
        const is = std.mem.eql;
        if (is(u8, name, "get")) {
            if (try words.next() != null) return error.TooManyArguments;
            writer.print("{s} = ", .{first}) catch {};
            world.get(world.userdata, first, writer, &d) catch |err| {
                if (err != error.WriteFailed) return state.worldFailed(err, &d);
                // A long value fills the line: show what fits.
                writer.end = @min(writer.end, writer.buffer.len - 3);
                writer.writeAll("...") catch unreachable;
            };
            return false;
        }
        if (is(u8, name, "set")) {
            const value = std.mem.trim(u8, words.rest, whitespace);
            if (value.len == 0) return error.MissingValue;
            world.set(world.userdata, first, value, &d) catch |err| return state.worldFailed(err, &d);
            writer.print("{s} = ", .{first}) catch {};
            world.get(world.userdata, first, writer, &d) catch {};
            return true;
        }
        if (is(u8, name, "spawn")) {
            world.spawn(world.userdata, first, std.mem.trim(u8, words.rest, whitespace), writer, &d) catch |err| return state.worldFailed(err, &d);
            return true;
        }
        if (try words.next() != null) return error.TooManyArguments;
        world.despawn(world.userdata, first, &d) catch |err| return state.worldFailed(err, &d);
        writer.print("Removed {s}", .{first}) catch {};
        return true;
    }

    fn worldFailed(state: *State, err: world_source.Error, d: *const world_source.Diag) bool {
        state.logAs(.@"error", .cmd, if (d.text().len != 0) d.text() else @errorName(err));
        return false;
    }

    fn writeEcho(writer: *std.Io.Writer, row: *const tune.Row, current: tune.Value, clamped: bool) !void {
        try writer.print("{s} = ", .{row.meta.path});
        try overrides.writeValue(row, current, writer);
        if (clamped) try writer.writeAll(" (clamped)");
    }

    pub fn complete(state: *State, registry: *tune.Registry, line: []const u8, output: *[line_bytes]u8) ?[]const u8 {
        var words = std.mem.tokenizeAny(u8, line, whitespace);
        var result: Completion = .{ .prefix = "" };
        var start: usize = 0;
        const first = words.next() orelse "";
        if (first.len == line.len) {
            result.prefix = first;
            for (&builtins) |cmd| result.add(cmd);
            for (state.commands[0..state.command_count]) |cmd| result.add(cmd.name);
        } else if (std.mem.eql(u8, first, "set") or std.mem.eql(u8, first, "get") or std.mem.eql(u8, first, "reset")) {
            const path = words.next() orelse "";
            if (path.len == 0 or path.ptr + path.len == line.ptr + line.len) {
                result.prefix = path;
                start = if (path.len == 0) line.len else @intFromPtr(path.ptr) - @intFromPtr(line.ptr);
                for (registry.rows()) |*row| result.add(row.meta.path);
            } else if (std.mem.eql(u8, first, "set")) {
                const row = registry.find(path) orelse return null;
                if (row.meta.kind != .choice) return null;
                const value = words.next() orelse "";
                if (value.len != 0 and value.ptr + value.len != line.ptr + line.len) return null;
                result.prefix = value;
                start = if (value.len == 0) line.len else @intFromPtr(value.ptr) - @intFromPtr(line.ptr);
                for (row.meta.choices) |choice| result.add(choice);
            }
        }
        const matched = result.common orelse return null;
        const suffix = if (result.matches == 1) " " else "";
        if (matched.len == result.prefix.len and result.matches > 1) {
            for (result.examples[0..@min(result.matches, result.examples.len)]) |example| state.logAs(.info, .cmd, example);
            return null;
        }
        return std.fmt.bufPrint(output, "{s}{s}{s}", .{ line[0..start], matched, suffix }) catch null;
    }
};

const Completion = struct {
    prefix: []const u8,
    common: ?[]const u8 = null,
    matches: usize = 0,
    examples: [8][]const u8 = undefined,

    fn add(c: *Completion, candidate: []const u8) void {
        if (!std.mem.startsWith(u8, candidate, c.prefix)) return;
        if (c.matches < c.examples.len) c.examples[c.matches] = candidate;
        c.matches += 1;
        if (c.common) |prev| {
            var count: usize = c.prefix.len;
            while (count < @min(prev.len, candidate.len) and prev[count] == candidate[count]) count += 1;
            c.common = prev[0..count];
        } else c.common = candidate;
    }
};

test "devtools console reflects types and rejects invalid typed invocations" {
    const CommandState = struct {
        last: u32 = 0,
        fn give(self: *@This(), n: u32, label: []const u8, mode: enum { warm, cold }) !void {
            if (!std.mem.eql(u8, label, "red moon") or mode != .cold) return error.IncorrectArguments;
            self.last = n;
        }
    };
    var state: CommandState = .{};
    var cmd = comptime reflect("give", CommandState.give, .{ .args = &.{ "n", "label", "mode" } });
    cmd.context = &state;
    try cmd.invoke(cmd.context, "3 \"red moon\" cold");
    try std.testing.expectEqual(@as(u32, 3), state.last);
    try cmd.invoke(cmd.context, "{\"label\":\"red moon\",\"n\":8,\"mode\":\"cold\"}");
    try std.testing.expectEqual(@as(u32, 8), state.last);
    try std.testing.expectError(error.UnexpectedToken, cmd.invoke(cmd.context, "true \"red moon\" cold"));
    try std.testing.expectError(error.InvalidArguments, cmd.invoke(cmd.context, "{\"label\":\"red moon\"}"));
}

test "devtools console tells the touch hook about a game command that failed after writing" {
    const Game = struct {
        wrote: u32 = 0,
        fn boom(self: *@This()) !void {
            self.wrote += 1;
            return error.Boom;
        }
    };
    const Seen = struct {
        before: u32 = 0,
        run: u32 = 0,
        failed: u32 = 0,
        fn onBefore(c: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(c.?))).before += 1;
        }
        fn onRun(c: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(c.?))).run += 1;
        }
        fn onFailed(c: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(c.?))).failed += 1;
        }
    };
    var game: Game = .{};
    var seen: Seen = .{};
    var state: State = .{};
    var cmd = comptime reflect("boom", Game.boom, .{ .args = &.{} });
    cmd.context = &game;
    try state.add(cmd);
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try state.submit("boom");
    state.drain(&registry, .{ .context = &seen, .run = Seen.onRun, .before = Seen.onBefore, .failed = Seen.onFailed });
    try std.testing.expectEqual(@as(u32, 1), game.wrote);
    try std.testing.expectEqual(Seen{ .before = 1, .run = 0, .failed = 1 }, seen);
}

test "devtools console stages settings and completes commands, paths and enums" {
    var state: State = .{};
    var settings: struct { density: f32 = 0.5, mode: enum { low, high } = .low } = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try tune.register(&registry, "fog", &settings);
    var scratch: [line_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("set ", state.complete(&registry, "se", &scratch).?);
    try std.testing.expectEqualStrings("set fog.density ", state.complete(&registry, "set fog.d", &scratch).?);
    try std.testing.expectEqualStrings("set fog.mode high ", state.complete(&registry, "set fog.mode hi", &scratch).?);
    try state.submit("set fog.density 0.75");
    try state.submit("get fog.density");
    state.drain(&registry, null);
    try std.testing.expectEqual(@as(f32, 0.5), settings.density);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 0.75), settings.density);
    try std.testing.expectEqualStrings("get fog.density", state.recall(true));
    try std.testing.expectEqualStrings("set fog.density 0.75", state.recall(true));
    try std.testing.expectEqualStrings("get fog.density", state.recall(false));
}

test "devtools console reports applied clamps and truncates long successful echoes" {
    const name: [163]u8 = @splat('g');
    const group: []const u8 = &name;
    const Settings = struct {
        count: u32 = 100,
        bounded: u8 = 5,
        vector: [4]f32 = @splat(0),
        pub const tune = .{
            .bounded = .{ .max = 10 },
            .vector = .{ .max = 0.12345678 },
        };
    };
    var state: State = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    var settings: Settings = .{};
    try registry.addTunables(group, &settings);
    try state.submit("set " ++ group ++ ".count 1000");
    try state.submit("set " ++ group ++ ".bounded 256");
    try state.submit("set " ++ group ++ ".vector [1,1,1,1]");
    state.drain(&registry, null);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(u32, 1000), settings.count);
    try std.testing.expectEqualStrings(group ++ ".bounded = 10 (clamped)", state.recent(2));
    try std.testing.expectEqual(@as([4]f32, @splat(0.12345678)), settings.vector);
    try std.testing.expect(std.mem.startsWith(u8, state.recent(0), group ++ ".vector = ["));
    try std.testing.expect(std.mem.endsWith(u8, state.recent(0), "... (clamped)"));
}

test "devtools console typed arguments permit only const string references" {
    try std.testing.expect(argumentUsesSafePointers([]const u8));
    try std.testing.expect(argumentUsesSafePointers(struct { names: [2]?[]const u8 }));
    try std.testing.expect(!argumentUsesSafePointers([]u8));
    try std.testing.expect(!argumentUsesSafePointers([]const u32));
    try std.testing.expect(!argumentUsesSafePointers(struct { name: ?[]u8 }));
}

test "devtools console reads and writes the World by path when the engine installed one" {
    const gk_world = @import("gk_world");
    const Team = enum(u8) { cats, dogs };
    const Crate = struct { hp: u16 = 10, team: Team = .cats };
    const World = struct { wave: u32 = 3, crates: gk_world.Table(Crate, 4) = .{} };
    var w: World = .{};
    var state: State = .{};
    state.world = world_source.of(World, &w);
    var rows: [8]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try state.submit("set wave 7");
    try state.submit("spawn crates {\"hp\":30,\"team\":\"dogs\"}");
    try state.submit("get crates#0.team");
    try state.submit("set crates#0.hp 70000");
    try state.submit("despawn crates#0");
    try state.submit("get crates#0.hp");
    state.drain(&registry, null);
    try std.testing.expectEqual(@as(u32, 7), w.wave);
    try std.testing.expectEqual(@as(u32, 0), w.crates.count());
    // The log keeps each command and its result, newest first.
    const wanted = [_][]const u8{ "crates#0.team = \"dogs\"", "Removed crates#0", "70000", "wave = 7" };
    for (wanted) |needle| {
        var found = false;
        for (0..24) |i| found = found or std.mem.indexOf(u8, state.recent(i), needle) != null;
        if (!found) {
            std.debug.print("missing in the console log: {s}\n", .{needle});
            return error.TestExpectedEqual;
        }
    }
}
