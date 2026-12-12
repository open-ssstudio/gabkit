//! Bounded console history, log and command queue. The host drains the queue at the frame boundary.
const std = @import("std");
const tune = @import("tune.zig");
const fuzzy = @import("fuzzy.zig");
const overrides = @import("overrides.zig");
const log_ring = @import("log.zig");
const world_source = @import("world_source.zig");

pub const line_bytes = 192;
const whitespace = " \t\r\n";

/// One argument of a game command, as the console's help and completion show it.
pub const Arg = struct {
    /// The parameter's name.
    name: []const u8,
    /// The parameter's type, as the usage line writes it (`u32`, `bool`, an enum's name).
    type: []const u8,
    /// The values the console offers for this argument: an enum's names, or `true` and `false` for a bool.
    choices: []const []const u8 = &.{},
};
pub const Command = struct {
    name: []const u8,
    doc: []const u8,
    example: []const u8,
    args: []const Arg,
    /// The game's registered context, passed back to the handler as its first argument.
    context: ?*anyopaque = null,
    invoke: *const fn (context: ?*anyopaque, args: []const u8) anyerror!void,
    /// The command writes no game state, so the touch hooks (the history's cut, the game's `onTouch`) do not run for it.
    passive: bool = false,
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

const bool_choices: []const []const u8 = &.{ "true", "false" };

fn choicesOf(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        .bool => bool_choices,
        .@"enum" => |info| blk: {
            var names: []const []const u8 = &.{};
            for (info.field_names) |name| names = names ++ &[_][]const u8{name};
            break :blk names;
        },
        else => &.{},
    };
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
            info[i] = .{ .name = arg_name, .type = if (T == []const u8) "string" else @typeName(T), .choices = choicesOf(T) };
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
                var corrected: [line_bytes]u8 = undefined;
                // A World path failure is logged by `worldEdit`, not thrown, so no tunable is suggested for one.
                const typo = err == error.UnknownCommand or err == error.UnknownPath or err == error.InvalidEnumTag or err == error.InvalidValue;
                if (if (typo) state.didYouMean(registry, line, &corrected) else null) |better| {
                    var hint: [line_bytes + 16]u8 = undefined;
                    state.logAs(.info, .cmd, std.fmt.bufPrint(&hint, "Did you mean: {s}", .{better}) catch better);
                }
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
            return !command.passive;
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

    /// Ranks what could complete the word under the cursor of `line`: command names, tunable paths, the values of a
    /// choice tunable, and the typed arguments of a game command (enum names, `true` and `false`). Matching is fuzzy and
    /// ignores case. Fills `out` and allocates nothing, so the prompt can call it as the text changes.
    pub fn hints(state: *State, registry: *tune.Registry, line: []const u8, out: *Hints) void {
        out.* = .{};
        const parsed = tokenize(line) orelse return;
        const current: []const u8 = if (parsed.trailing_space) "" else parsed.items[parsed.count - 1];
        const before = parsed.items[0 .. parsed.count - @intFromBool(!parsed.trailing_space)];
        const start = if (parsed.trailing_space) line.len else @intFromPtr(current.ptr) - @intFromPtr(line.ptr);
        out.token_start = start;
        out.token = current;
        const which = slotFor(state, registry, before);
        if (before.len != 0) out.usage_len = @intCast(state.usageLine(before[0], &out.usage_buf).len);
        var sink: HintSink = .{ .out = out, .query = current };
        state.feed(registry, which, &sink);
    }

    /// Tab: completes the word under the cursor to the best match.
    pub fn complete(state: *State, registry: *tune.Registry, line: []const u8, output: *[line_bytes]u8) ?[]const u8 {
        var found: Hints = .{};
        state.hints(registry, line, &found);
        return found.accept(line, 0, output);
    }

    /// For a line that failed: the same line with the first word the console does not know (a command, a path or a value
    /// from a fixed list) replaced by the nearest known one. Null when every word is fine or none is close to anything.
    pub fn didYouMean(state: *State, registry: *tune.Registry, line: []const u8, output: *[line_bytes]u8) ?[]const u8 {
        const parsed = tokenize(line) orelse return null;
        for (0..parsed.count) |i| {
            const word = parsed.items[i];
            if (word[0] == '{' or word[0] == '[') return null;
            const bare = if (word.len > 1 and word[0] == '"' and word[word.len - 1] == '"') word[1 .. word.len - 1] else word;
            const which = slotFor(state, registry, parsed.items[0..i]);
            if (which == .none or which == .arguments) continue;
            var nearest: Nearest = .{ .query = bare };
            state.feed(registry, which, &nearest);
            if (nearest.exact) continue;
            const better = nearest.best() orelse return null;
            const offset = @intFromPtr(word.ptr) - @intFromPtr(line.ptr);
            return std.fmt.bufPrint(output, "{s}{s}{s}", .{ line[0..offset], better, line[offset + word.len ..] }) catch null;
        }
        return null;
    }

    fn feed(state: *const State, registry: *tune.Registry, which: Slot, sink: anytype) void {
        switch (which) {
            .none, .arguments => {},
            .game_commands => for (state.commands[0..state.command_count]) |cmd| sink.add(cmd.name),
            .commands => {
                for (&builtins) |name| sink.add(name);
                if (state.world != null) for ([_][]const u8{ "spawn", "despawn" }) |name| sink.add(name);
                for (state.commands[0..state.command_count]) |cmd| sink.add(cmd.name);
            },
            .paths => for (registry.rows()) |*row| sink.add(row.meta.path),
            .choices => |list| for (list) |name| sink.add(name),
        }
    }

    /// One line for a command's arguments: `give_gold n:u32  Grant gold`.
    fn usageLine(state: *const State, name: []const u8, buffer: *[usage_bytes]u8) []const u8 {
        const cmd = state.find(name) orelse return "";
        var out: std.Io.Writer = .fixed(buffer);
        out.writeAll(cmd.name) catch return out.buffered();
        for (cmd.args) |arg| out.print(" {s}:{s}", .{ arg.name, arg.type }) catch return out.buffered();
        if (cmd.doc.len != 0) out.print("  {s}", .{cmd.doc}) catch {};
        return out.buffered();
    }
};

/// The longest usage line `Hints.usage` holds, in bytes. A longer one is cut.
pub const usage_bytes = 160;
/// How many ranked completions `State.hints` keeps.
pub const max_hints = 8;
const max_words = 16;

/// What the word under the cursor can be.
const Slot = union(enum) {
    none,
    /// A game command's argument with no fixed values: only the usage line helps.
    arguments,
    commands,
    /// What `help NAME` takes: the game's own commands.
    game_commands,
    paths,
    choices: []const []const u8,
};

/// The ranked completions of `State.hints`. The strings point at command names, tunable paths and enum names, which live as
/// long as the registrations.
pub const Hints = struct {
    /// The completions, best first. `count` of them are set.
    items: [max_hints][]const u8 = undefined,
    /// The fuzzy match score of each item. Higher is better.
    scores: [max_hints]i32 = undefined,
    /// How many of `items` are set, at most `max_hints`.
    count: usize = 0,
    /// Every match, including the ones past the list.
    total: usize = 0,
    /// Where the word being completed starts in the line, and what has been typed of it.
    token_start: usize = 0,
    token: []const u8 = "",
    /// The length of the usage line in `usage_buf`. Read it through `usage`.
    usage_len: u8 = 0,
    usage_buf: [usage_bytes]u8 = undefined,

    /// The usage of the command being typed, once its name is complete: `give_gold n:u32  Grant gold`. Empty otherwise.
    pub fn usage(h: *const Hints) []const u8 {
        return h.usage_buf[0..h.usage_len];
    }

    /// `line` with the word under the cursor replaced by hint `index`, and a space after it. Null when there is no such hint.
    pub fn accept(h: *const Hints, line: []const u8, index: usize, output: *[line_bytes]u8) ?[]const u8 {
        if (index >= h.count) return null;
        return std.fmt.bufPrint(output, "{s}{s} ", .{ line[0..h.token_start], h.items[index] }) catch null;
    }

    fn insert(h: *Hints, candidate: []const u8, points: i32) void {
        h.total += 1;
        var at = h.count;
        while (at > 0) : (at -= 1) {
            const better = points > h.scores[at - 1] or (points == h.scores[at - 1] and candidate.len < h.items[at - 1].len);
            if (!better) break;
        }
        if (at == max_hints) return;
        const last = if (h.count == max_hints) max_hints - 1 else h.count;
        var i = last;
        while (i > at) : (i -= 1) {
            h.items[i] = h.items[i - 1];
            h.scores[i] = h.scores[i - 1];
        }
        h.items[at] = candidate;
        h.scores[at] = points;
        if (h.count < max_hints) h.count += 1;
    }
};

const HintSink = struct {
    out: *Hints,
    query: []const u8,

    fn add(s: *HintSink, candidate: []const u8) void {
        if (fuzzy.score(s.query, candidate)) |points| s.out.insert(candidate, points);
    }
};

/// The best "did you mean" for one word: the best fuzzy match when the word is at least three characters long, else the
/// candidate a few edits away.
const Nearest = struct {
    query: []const u8,
    exact: bool = false,
    fuzzy_best: ?[]const u8 = null,
    fuzzy_score: i32 = 0,
    edit_best: ?[]const u8 = null,
    edit_distance: usize = 0,

    fn add(n: *Nearest, candidate: []const u8) void {
        if (std.mem.eql(u8, n.query, candidate)) n.exact = true;
        if (n.query.len >= 3) if (fuzzy.score(n.query, candidate)) |points| {
            if (n.fuzzy_best == null or points > n.fuzzy_score) {
                n.fuzzy_best = candidate;
                n.fuzzy_score = points;
            }
        };
        const allowed = @max(1, @min(3, n.query.len / 3));
        if (fuzzy.distance(n.query, candidate)) |d| if (d <= allowed and (n.edit_best == null or d < n.edit_distance)) {
            n.edit_best = candidate;
            n.edit_distance = d;
        };
    }

    fn best(n: *const Nearest) ?[]const u8 {
        return n.fuzzy_best orelse n.edit_best;
    }
};

const Tokens = struct {
    items: [max_words][]const u8 = undefined,
    count: usize = 0,
    /// The line ends in a space (or is empty): the next word has not started.
    trailing_space: bool = true,
};

/// Splits a prompt line like the command parser does. Null when a quote or bracket is open or there are too many words.
fn tokenize(line: []const u8) ?Tokens {
    var out: Tokens = .{};
    var words: Words = .{ .rest = line };
    while (true) {
        const word = (words.next() catch return null) orelse break;
        if (out.count == max_words) return null;
        out.items[out.count] = word;
        out.count += 1;
    }
    out.trailing_space = line.len == 0 or std.mem.indexOfScalar(u8, whitespace, line[line.len - 1]) != null;
    return out;
}

/// What the word after `before` may be.
fn slotFor(state: *const State, registry: *tune.Registry, before: []const []const u8) Slot {
    if (before.len == 0) return .commands;
    const is = std.mem.eql;
    const first = before[0];
    if (is(u8, first, "set") or is(u8, first, "get") or is(u8, first, "reset")) {
        if (before.len == 1) return .paths;
        if (before.len != 2 or !is(u8, first, "set")) return .none;
        const row = registry.find(before[1]) orelse return .none;
        return switch (row.meta.kind) {
            .choice => .{ .choices = row.meta.choices },
            .bool => .{ .choices = bool_choices },
            else => .none,
        };
    }
    if (is(u8, first, "help")) return if (before.len == 1) .game_commands else .none;
    const cmd = state.find(first) orelse return .none;
    const index = before.len - 1;
    if (index >= cmd.args.len) return .none;
    const choices = cmd.args[index].choices;
    return if (choices.len != 0) .{ .choices = choices } else .arguments;
}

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

test "devtools console ranks fuzzy hints for commands, paths and argument values, ignoring case" {
    const Mode = enum { warm, cold };
    const Game = struct {
        fn giveGold(_: *@This(), _: u32) void {}
        fn setLevel(_: *@This(), _: u8) void {}
        fn spawnFoe(_: *@This(), _: Mode, _: bool) void {}
    };
    var game: Game = .{};
    var state: State = .{};
    inline for (.{ .{ "give_gold", Game.giveGold }, .{ "set_level", Game.setLevel }, .{ "spawn_foe", Game.spawnFoe } }) |entry| {
        var cmd = comptime reflect(entry[0], entry[1], .{ .doc = "Does it." });
        cmd.context = &game;
        try state.add(cmd);
    }
    var settings: struct { density: f32 = 0.5, mode: enum { low, high } = .low } = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try tune.register(&registry, "fog", &settings);
    var found: Hints = .{};

    state.hints(&registry, "GG", &found);
    try std.testing.expectEqualStrings("give_gold", found.items[0]);
    state.hints(&registry, "sl", &found);
    try std.testing.expectEqualStrings("set_level", found.items[0]);
    // Several matches come best first, and the count says how many there are.
    state.hints(&registry, "s", &found);
    try std.testing.expect(found.total >= 4);
    try std.testing.expectEqualStrings("set", found.items[0]);

    state.hints(&registry, "get FDen", &found);
    try std.testing.expectEqualStrings("fog.density", found.items[0]);
    try std.testing.expectEqual(@as(usize, 4), found.token_start);

    state.hints(&registry, "spawn_foe ", &found);
    try std.testing.expectEqual(@as(usize, 2), found.count);
    try std.testing.expectEqualStrings("warm", found.items[0]);
    try std.testing.expect(std.mem.startsWith(u8, found.usage(), "spawn_foe arg1:"));
    state.hints(&registry, "spawn_foe COL", &found);
    try std.testing.expectEqualStrings("cold", found.items[0]);
    state.hints(&registry, "spawn_foe cold T", &found);
    try std.testing.expectEqualStrings("true", found.items[0]);
    state.hints(&registry, "give_gold ", &found);
    try std.testing.expectEqual(@as(usize, 0), found.count);
    try std.testing.expect(found.usage().len != 0);
    state.hints(&registry, "set fog.mode H", &found);
    try std.testing.expectEqualStrings("high", found.items[0]);

    var scratch: [line_bytes]u8 = undefined;
    state.hints(&registry, "spawn_foe c", &found);
    try std.testing.expectEqualStrings("spawn_foe cold ", found.accept("spawn_foe c", 0, &scratch).?);
    try std.testing.expect(found.accept("spawn_foe c", 5, &scratch) == null);
    state.hints(&registry, "give \"unterminated", &found);
    try std.testing.expectEqual(@as(usize, 0), found.count);
}

test "devtools console suggests the nearest name for an unknown command, path or value" {
    const Mode = enum { warm, cold };
    const Game = struct {
        fn spawnFoe(_: *@This(), _: Mode) void {}
    };
    var game: Game = .{};
    var state: State = .{};
    var cmd = comptime reflect("spawn_foe", Game.spawnFoe, .{});
    cmd.context = &game;
    try state.add(cmd);
    var settings: struct { density: f32 = 0.5, mode: enum { low, high } = .low } = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try tune.register(&registry, "fog", &settings);
    var scratch: [line_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("spawn_foe cold", state.didYouMean(&registry, "spwan_foe cold", &scratch).?);
    try std.testing.expectEqualStrings("spawn_foe cold", state.didYouMean(&registry, "spawn_foe colt", &scratch).?);
    try std.testing.expectEqualStrings("spawn_foe cold", state.didYouMean(&registry, "spawn_foe \"Cold\"", &scratch).?);
    try std.testing.expectEqualStrings("get fog.density", state.didYouMean(&registry, "get fog.densty", &scratch).?);
    try std.testing.expectEqualStrings("set fog.mode high", state.didYouMean(&registry, "set fog.mode hgih", &scratch).?);
    try std.testing.expectEqualStrings("help spawn_foe", state.didYouMean(&registry, "help spwn", &scratch).?);
    try std.testing.expect(state.didYouMean(&registry, "spawn_foe cold", &scratch) == null);
    try std.testing.expect(state.didYouMean(&registry, "zzzzzz", &scratch) == null);

    try state.submit("spwan_foe cold");
    try state.submit("spawn_foe colt");
    state.drain(&registry, null);
    try std.testing.expectEqualStrings("Did you mean: spawn_foe cold", state.recent(0));
    try std.testing.expectEqualStrings("InvalidEnumTag", state.recent(1));
    try std.testing.expectEqualStrings("Did you mean: spawn_foe cold", state.recent(3));
    try std.testing.expectEqualStrings("UnknownCommand", state.recent(4));
}
