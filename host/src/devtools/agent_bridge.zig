const std = @import("std");
const host = @import("../../root.zig");
const Dev = @import("dev.zig").Dev;
const Console = @import("console.zig");
const log_ring = @import("log.zig");
const overrides = @import("overrides.zig");
const Agent = host.agent.Agent;
const motion_list = @import("motion_list.zig");

const set_name = "tune.set";
const reset_name = "tune.reset";
const save_name = "tune.save";
const mark_name = "playtest.mark";
const bookmark_name = "playtest.bookmark";
const query_name = "tune";
const log_name = "log";
/// The query has its own name: an action and a query sharing one name are ambiguous in `help`.
const log_query_name = "log.recent";
const whitespace = " \t\r\n";

pub const Binding = struct {
    dev: *Dev,
    command: Console.Command,
    spec: Agent.Spec,
};

pub fn binding(dev: *Dev, comptime command: Console.Command, context: ?*anyopaque) Binding {
    const args = comptime blk: {
        var entries: [command.args.len]Agent.Arg = undefined;
        for (&entries, command.args) |*entry, arg| {
            entry.* = .{ .name = arg.name, .type = arg.type, .required = true, .doc = "" };
        }
        const frozen = entries;
        break :blk &frozen;
    };
    var bound = command;
    bound.context = context;
    return .{ .dev = dev, .command = bound, .spec = .{
        .description = command.doc,
        .args = args,
        .example = command.example,
    } };
}

pub fn addCommand(item: *Binding, agent: *Agent) !void {
    try checkName(agent, item.command.name);
    try agent.registerWithSpec(item.command.name, item, runCommand, item.spec);
}

pub fn attach(dev: *Dev, agent: *Agent) !void {
    if (2 + dev.commands.command_count > Agent.max_commands - agent.command_count or
        agent.action_count + 4 > Agent.max_commands or
        agent.query_count + 2 + @intFromBool(dev.motion_banks.len != 0) > Agent.max_queries) return error.TooManyCommands;
    try checkName(agent, set_name);
    try checkName(agent, log_name);
    try checkName(agent, log_query_name);
    try checkName(agent, reset_name);
    try checkName(agent, save_name);
    try checkName(agent, mark_name);
    try checkName(agent, bookmark_name);
    for (agent.queries[0..agent.query_count]) |entry| {
        if (std.mem.eql(u8, entry.name, query_name) or std.mem.eql(u8, entry.name, log_query_name)) return error.DuplicateCommand;
        if (dev.motion_banks.len != 0 and std.mem.eql(u8, entry.name, motion_list.query_name)) return error.DuplicateCommand;
    }
    const registered = dev.agent_bindings[0..dev.commands.command_count];
    for (registered) |item| try checkName(agent, item.command.name);
    try agent.registerAction(set_name, dev, .{
        .description = "Stage a tunable edit at the host frame boundary. Returns the applied value and whether it was clamped to declared or type bounds.",
        .args = &.{
            .{ .name = "path", .type = "string", .required = true, .doc = "Dotted tunable path from get tune." },
            .{ .name = "value", .type = "JSON", .required = true, .doc = "The value in the target field's type. Bare enum names also work in positional form." },
        },
        .example = "gk-ctl set fog.density 0.6",
    }, set);
    try agent.registerAction(mark_name, dev, .{
        .description = "Save a play-test mark: a folder under the capture directory's playtest/ with mark.json (the note and what was saved), tunables.txt (changed tunables), state.gkimg (the rewind history as a repro file) and shot.png (the next frame drawn). Returns the folder.",
        .args = &.{.{ .name = "note", .type = "string", .required = false, .doc = "What felt wrong or right here. Its words name the folder." }},
        .example = "gk-ctl mark too fast on wave 3",
    }, markAction);
    try agent.registerAction(bookmark_name, dev, .{
        .description = "Named states in the dev tools: list them (bookmarks from history save and the play-test marks), save the run as one, jump to one (paused in history, Play branches) or delete one. A file from another build says so and does not load.",
        .args = &.{
            .{ .name = "op", .type = "string", .required = false, .doc = "list (default), save, jump or delete." },
            .{ .name = "name", .type = "string", .required = false, .doc = "The bookmark. save without a name picks bm-DATE-TIME." },
        },
        .example = "gk-ctl bookmark jump before-boss",
    }, bookmarkAction);
    try agent.registerAction(log_name, dev, .{
        .description = "Read the dev tools log (the console drawer's entries) with filters. Entries are oldest first; pass the last seq back as after to read only newer ones.",
        .args = &.{
            .{ .name = "severity", .type = "string", .required = false, .doc = "Minimum severity: info, warn or error. Default info." },
            .{ .name = "category", .type = "string", .required = false, .doc = "One of tune, cmd, agent, game, engine, build." },
            .{ .name = "search", .type = "string", .required = false, .doc = "Case-insensitive text in the line or its category." },
            .{ .name = "after", .type = "number", .required = false, .doc = "Only entries with a greater seq." },
            .{ .name = "limit", .type = "number", .required = false, .doc = "The newest N matches. Default 100, at most 256." },
        },
        .example = "gk-ctl call log '{\"severity\":\"warn\",\"category\":\"cmd\"}'",
    }, logAction);
    try agent.registerQueryWithSpec(log_query_name, dev, logQuery, .{
        .description = "The newest 50 dev tools log entries, oldest first. Use the log action to filter.",
        .example = "gk-ctl get log.recent",
    });
    try agent.registerWithSpec(reset_name, dev, reset, .{
        .description = "Stage a reset of a field, group or every tunable.",
        .args = &.{.{ .name = "path", .type = "string", .required = true, .doc = "A dotted path, or * for all." }},
        .example = "gk-ctl call tune.reset fog",
    });
    try agent.registerWithSpec(save_name, dev, save, .{
        .description = "Save the current overrides. OverridesChanged means the file changed on disk and must reload first.",
        .example = "gk-ctl call tune.save",
    });
    try agent.registerQueryWithSpec(query_name, dev, query, .{
        .description = "Read current tunable values keyed by dotted path.",
        .example = "gk-ctl get tune",
    });
    if (dev.motion_banks.len != 0) try addMotionsQuery(dev, agent);
    for (registered) |*item| try addCommand(item, agent);
}

/// Adds `get motions` (the banks of `Dev.addMotions`).
pub fn addMotionsQuery(dev: *Dev, agent: *Agent) !void {
    for (agent.queries[0..agent.query_count]) |entry| {
        if (std.mem.eql(u8, entry.name, motion_list.query_name)) return error.DuplicateCommand;
    }
    try agent.registerQueryWithSpec(motion_list.query_name, dev, motionsQuery, .{
        .description = "Live motions of the banks the game listed with dev.addMotions, in slot order: handle, debug name, kind, shape, parent sequence, phase, time, duration, loops, value, and the UI node and target each one drives.",
        .example = "gk-ctl get motions",
    });
}

fn motionsQuery(ctx: ?*anyopaque, writer: *std.Io.Writer) !void {
    const dev = owner(ctx);
    try motion_list.writeJson(dev.motion_banks.slice(), if (dev.agent) |a| a.screens.items else &.{}, writer);
}

pub fn detach(dev: *Dev, agent: *Agent) void {
    const userdata: ?*anyopaque = dev;
    var commands: u16 = 0;
    for (agent.commands[0..agent.command_count]) |entry| {
        if ((entry.run == reset or entry.run == save) and entry.userdata == userdata) continue;
        if (entry.run == runCommand) {
            const item: *const Binding = @ptrCast(@alignCast(entry.userdata.?));
            if (item.dev == dev) continue;
        }
        agent.commands[commands] = entry;
        commands += 1;
    }
    agent.command_count = commands;

    var actions: u16 = 0;
    for (agent.actions[0..agent.action_count]) |entry| {
        if ((entry.run == set or entry.run == logAction or entry.run == markAction or entry.run == bookmarkAction) and entry.userdata == userdata) continue;
        agent.actions[actions] = entry;
        actions += 1;
    }
    agent.action_count = actions;

    var queries: u16 = 0;
    for (agent.queries[0..agent.query_count]) |entry| {
        if ((entry.run == query or entry.run == logQuery or entry.run == motionsQuery) and entry.userdata == userdata) continue;
        agent.queries[queries] = entry;
        queries += 1;
    }
    agent.query_count = queries;
}

fn checkName(agent: *const Agent, name: []const u8) !void {
    if (agent.findCommand(name) != null or agent.findAction(name) != null) return error.DuplicateCommand;
}

fn owner(ctx: ?*anyopaque) *Dev {
    return @ptrCast(@alignCast(ctx.?));
}

fn runCommand(ctx: ?*anyopaque, args: []const u8) !void {
    const item: *Binding = @ptrCast(@alignCast(ctx.?));
    item.dev.beforeCommand();
    item.command.invoke(item.command.context, args) catch |err| {
        item.dev.failedCommand();
        return err;
    };
    item.dev.touch();
}

fn set(ctx: ?*anyopaque, raw: []const u8, writer: *std.Io.Writer) !void {
    const dev = owner(ctx);
    const args = std.mem.trim(u8, raw, whitespace);
    if (args.len == 0) return error.MissingPath;
    const row, const clamped = if (args[0] == '{') blk: {
        var scratch: [4096]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const parsed = try std.json.parseFromSliceLeaky(struct { path: []const u8, value: std.json.Value }, fixed.allocator(), args, .{
            .parse_numbers = false,
        });
        const row = dev.registry.find(parsed.path) orelse return error.UnknownPath;
        break :blk .{ row, try overrides.stageJson(row, parsed.value) };
    } else blk: {
        const split = std.mem.indexOfAny(u8, args, whitespace) orelse return error.MissingValue;
        const row = dev.registry.find(args[0..split]) orelse return error.UnknownPath;
        break :blk .{ row, try overrides.stageText(row, args[split..]) };
    };
    if (clamped) (overrides.Diagnostics{}).report(null, row.meta.path, .clamped_value);
    try writer.writeAll("{\"ok\":true,\"value\":");
    try overrides.writeValue(row, row.pending.?, writer);
    try writer.print(",\"clamped\":{s}}}", .{if (clamped) "true" else "false"});
}

fn reset(ctx: ?*anyopaque, raw: []const u8) !void {
    const dev = owner(ctx);
    var scratch: [2048]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const args = std.mem.trim(u8, raw, whitespace);
    if (args.len == 0) return error.MissingPath;
    const path = if (args[0] == '{')
        (try std.json.parseFromSliceLeaky(struct { path: []const u8 }, fixed.allocator(), args, .{})).path
    else
        args;
    const target = if (std.mem.eql(u8, path, "*")) "" else path;
    if (!dev.registry.hasPath(target)) return error.UnknownPath;
    _ = dev.registry.reset(target);
}

fn save(ctx: ?*anyopaque, raw: []const u8) !void {
    const args = std.mem.trim(u8, raw, whitespace);
    if (args.len != 0 and !std.mem.eql(u8, args, "{}")) return error.TooManyArguments;
    try owner(ctx).save();
}

fn query(ctx: ?*anyopaque, writer: *std.Io.Writer) !void {
    try overrides.write(&owner(ctx).registry, writer, .{ .format = .all });
}

const LogArgs = struct {
    severity: ?[]const u8 = null,
    category: ?[]const u8 = null,
    search: ?[]const u8 = null,
    after: ?u64 = null,
    limit: ?u32 = null,
};

const MarkArgs = struct { note: []const u8 = "" };

fn markAction(ctx: ?*anyopaque, raw: []const u8, writer: *std.Io.Writer) !void {
    const args = std.mem.trim(u8, raw, whitespace);
    var scratch: [2048]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const parsed: MarkArgs = if (args.len == 0) .{} else std.json.parseFromSliceLeaky(MarkArgs, fixed.allocator(), args, .{}) catch |err| return if (err == error.OutOfMemory) error.NoteTooLong else err;
    const dev = owner(ctx);
    const saved = try dev.mark(parsed.note);
    try writer.writeAll("{\"ok\":true,\"dir\":");
    try std.json.Stringify.value(saved.dir, .{}, writer);
    try writer.print(",\"state\":{s}}}", .{if (saved.state) "true" else "false"});
}

const BookmarkArgs = struct { op: []const u8 = "list", name: []const u8 = "" };

fn bookmarkAction(ctx: ?*anyopaque, raw: []const u8, writer: *std.Io.Writer) !void {
    const args = std.mem.trim(u8, raw, whitespace);
    var scratch: [2048]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const parsed: BookmarkArgs = if (args.len == 0) .{} else try std.json.parseFromSliceLeaky(BookmarkArgs, fixed.allocator(), args, .{ .ignore_unknown_fields = true });
    const dev = owner(ctx);
    const Op = enum { list, save, jump, delete };
    const op = std.meta.stringToEnum(Op, parsed.op) orelse return Agent.writeFailure(writer, "invalid_arg", "op is list, save, jump or delete", "Send {\"op\":\"list\"}.");
    var text: [320]u8 = undefined;
    if (op != .list and op != .save and parsed.name.len == 0) return Agent.writeFailure(writer, "invalid_arg", "that op needs a name", "Send {\"op\":\"jump\",\"name\":\"before-boss\"}.");
    var auto: [40]u8 = undefined;
    switch (op) {
        .list => {
            dev.bookmarkRefresh();
            const state = dev.bookmark_state orelse return error.DevtoolsNotInitialized;
            try writer.writeAll("{\"ok\":true,\"bookmarks\":[");
            for (state.list(), 0..) |*e, i| {
                if (i != 0) try writer.writeByte(',');
                try std.json.Stringify.value(.{ .name = e.name(), .kind = @tagName(e.kind), .tick = e.tick, .offset = e.offset, .compat = @tagName(e.compat), .loadable = e.compat.loadable(), .note = e.compat.describe(), .file = e.file() }, .{}, writer);
            }
            try writer.print("],\"more\":{d}}}", .{state.more});
        },
        .save => {
            const chosen = if (parsed.name.len != 0) parsed.name else dev.bookmarkAutoName(&auto) catch |err| return Agent.writeFailure(writer, "rejected", Dev.bookmarkMessage(&text, err, parsed.name), "See the dev tools log.");
            const tick = dev.bookmarkSave(chosen) catch |err| return Agent.writeFailure(writer, "rejected", Dev.bookmarkMessage(&text, err, chosen), "See the dev tools log.");
            try writer.writeAll("{\"ok\":true,\"name\":");
            try std.json.Stringify.value(chosen, .{}, writer);
            try writer.print(",\"tick\":{d}}}", .{tick});
        },
        .jump => {
            const opened = dev.bookmarkJump(parsed.name) catch |err| return Agent.writeFailure(writer, "rejected", Dev.bookmarkMessage(&text, err, parsed.name), "gk-ctl bookmark list says which files load.");
            const h = dev.history.?;
            try writer.print("{{\"ok\":true,\"tick\":{d},\"in_history\":{}", .{ opened.tick, h.in_history(h.userdata) });
            if (opened.warning) |why| {
                try writer.writeAll(",\"warning\":");
                try std.json.Stringify.value(why, .{}, writer);
            }
            try writer.writeByte('}');
        },
        .delete => {
            dev.bookmarkDelete(parsed.name) catch |err| return Agent.writeFailure(writer, "rejected", Dev.bookmarkMessage(&text, err, parsed.name), "gk-ctl bookmark list shows the names.");
            try writer.writeAll("{\"ok\":true}");
        },
    }
}

fn logAction(ctx: ?*anyopaque, raw: []const u8, writer: *std.Io.Writer) !void {
    const args = std.mem.trim(u8, raw, whitespace);
    var scratch: [2048]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const parsed: LogArgs = if (args.len == 0) .{} else try std.json.parseFromSliceLeaky(LogArgs, fixed.allocator(), args, .{});
    var filter: log_ring.Filter = .{ .search = parsed.search orelse "" };
    if (parsed.severity) |name| {
        const minimum = std.meta.stringToEnum(log_ring.Severity, name) orelse return error.InvalidSeverity;
        filter.severities = log_ring.severity_all & ~((@as(u3, 1) << @intCast(@intFromEnum(minimum))) -% 1);
    }
    if (parsed.category) |name| filter.category = std.meta.stringToEnum(log_ring.Category, name) orelse return error.InvalidCategory;
    try writer.writeAll("{\"ok\":true,\"log\":");
    try owner(ctx).commands.ring.writeJson(filter, parsed.after orelse 0, @min(parsed.limit orelse 100, log_ring.capacity), writer);
    try writer.writeAll("}");
}

fn logQuery(ctx: ?*anyopaque, writer: *std.Io.Writer) !void {
    try owner(ctx).commands.ring.writeJson(.{}, 0, 50, writer);
}

test "devtools registers typed commands and tune operations with specs and stages live changes" {
    const Counter = struct {
        called: u32 = 0,
        touches: u32 = 0,
        fn give(self: *@This(), n: u32) void {
            self.called = n;
        }
        fn mark(self: *@This()) void {
            self.touches += 1;
        }
    };
    var counter: Counter = .{};
    var agent: Agent = .{};
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(std.testing.allocator, .{});
    defer dev.deinit();
    var fog: struct {
        density: f32 = 0.5,
        count: u32 = 100,
        pub const tune = .{ .density = .{ .max = 1 } };
    } = .{};
    try host.tune.register(&dev, "fog", &fog);
    try dev.command("give_xp", Counter.give, &counter, .{ .doc = "Grant experience." });
    dev.onTouch(&counter, Counter.mark);
    try attach(&dev, &agent);
    const give = agent.findCommand("give_xp").?;
    try std.testing.expectEqualStrings("n", give.spec.?.args[0].name);
    try std.testing.expectEqualStrings("u32", give.spec.?.args[0].type);
    try give.run(give.userdata, "{\"n\":500}");
    try std.testing.expectEqual(@as(u32, 500), counter.called);
    const tune_set = agent.findAction(set_name).?;
    try std.testing.expectEqual(@as(usize, 2), tune_set.spec.args.len);
    var scratch: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&scratch);
    try tune_set.run(tune_set.userdata, "{\"path\":\"fog.density\",\"value\":0.625}", &out);
    try std.testing.expectEqualStrings("{\"ok\":true,\"value\":0.625,\"clamped\":false}", out.buffered());
    try std.testing.expectEqual(@as(f32, 0.5), fog.density);
    dev.apply();
    try std.testing.expectEqual(@as(f32, 0.625), fog.density);
    try std.testing.expectEqual(@as(u32, 2), counter.touches);

    out.end = 0;
    try tune_set.run(tune_set.userdata, "fog.density 10", &out);
    try std.testing.expectEqualStrings("{\"ok\":true,\"value\":1,\"clamped\":true}", out.buffered());
    out.end = 0;
    try tune_set.run(tune_set.userdata, "fog.count 1000", &out);
    try std.testing.expectEqualStrings("{\"ok\":true,\"value\":1000,\"clamped\":false}", out.buffered());
    dev.apply();
    try std.testing.expectEqual(@as(f32, 1), fog.density);
    try std.testing.expectEqual(@as(u32, 1000), fog.count);

    out.end = 0;
    const get = agent.queries[1];
    try std.testing.expect(get.spec != null);
    try get.run(get.userdata, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"fog.density\"") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.buffered(), '\n') == null);
}

test "detach removes every tune and game binding so the agent can be reused" {
    const Counter = struct {
        fn give(_: *@This(), _: u32) void {}
    };
    var counter: Counter = .{};
    var agent: Agent = .{};
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(std.testing.allocator, .{});
    defer dev.deinit();
    try dev.command("give_xp", Counter.give, &counter, .{});
    try attach(&dev, &agent);
    try std.testing.expect(agent.findCommand(save_name) != null);
    detach(&dev, &agent);
    try std.testing.expectEqual(0, agent.command_count);
    try std.testing.expectEqual(0, agent.action_count);
    try std.testing.expectEqual(0, agent.query_count);
    try attach(&dev, &agent);
    try std.testing.expect(agent.findCommand("give_xp") != null);
}

test "devtools mark writes the manifest and the changed tunables into one folder and asks for a shot" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var out_dir: [128]u8 = undefined;
    var agent: Agent = .{ .out_dir = try std.fmt.bufPrint(&out_dir, ".zig-cache/tmp/{s}", .{temp.sub_path}), .out_explicit = true };
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(std.testing.allocator, .{});
    defer dev.deinit();
    var fog: struct { density: f32 = 0.5 } = .{};
    try host.tune.register(&dev, "fog", &fog);
    try attach(&dev, &agent);
    dev.agent = &agent;
    defer dev.agent = null;

    var scratch: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&scratch);
    const tune_set = agent.findAction(set_name).?;
    try tune_set.run(tune_set.userdata, "fog.density 0.9", &out);
    dev.apply();
    const action = agent.findAction(mark_name).?;
    var folders: [2][]const u8 = undefined;
    var names: [2][96]u8 = undefined;
    for (&folders, &names) |*folder, *name| {
        out.end = 0;
        try action.run(action.userdata, "{\"note\":\"Too fast on wave 3!\"}", &out);
        const reply = try std.json.parseFromSlice(struct { ok: bool, dir: []const u8, state: bool }, std.testing.allocator, out.buffered(), .{});
        defer reply.deinit();
        try std.testing.expect(!reply.value.state);
        const at = std.mem.indexOf(u8, reply.value.dir, "playtest/").?;
        @memcpy(name[0 .. reply.value.dir.len - at], reply.value.dir[at..]);
        folder.* = name[0 .. reply.value.dir.len - at];
    }
    // A second mark in the same second gets its own folder.
    try std.testing.expect(!std.mem.eql(u8, folders[0], folders[1]));
    try std.testing.expect(std.mem.indexOf(u8, folders[0], "-too-fast-on-wave-3") != null);
    // The first mark's shot still waits for its frame, so the second does not replace it.
    var path: [160]u8 = undefined;
    try std.testing.expect(agent.shot_pending);
    try std.testing.expect(std.mem.endsWith(u8, agent.shot_buf[0..agent.shot_len], try std.fmt.bufPrint(&path, "{s}/shot.png", .{folders[0]})));

    const manifest = try temp.dir.readFileAlloc(io, try std.fmt.bufPrint(&path, "{s}/mark.json", .{folders[0]}), std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"note\":\"Too fast on wave 3!\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"state\":null,\"state_error\":\"NoHistory\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"tunables_changed\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "\"shot\":\"shot.png\"") != null);
    const diff = try temp.dir.readFileAlloc(io, try std.fmt.bufPrint(&path, "{s}/tunables.txt", .{folders[0]}), std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(diff);
    try std.testing.expectEqualStrings("fog.density: 0.5 -> 0.9\n", diff);
}

test "the log action and query return filtered entries" {
    var agent: Agent = .{};
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(std.testing.allocator, .{});
    defer dev.deinit();
    try attach(&dev, &agent);
    dev.logAs(.info, .game, "started");
    dev.logAs(.warn, .tune, "clamped fog.density");
    dev.logAs(.@"error", .cmd, "bad command");
    const action = agent.findAction("log").?;
    var scratch: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&scratch);
    try action.run(action.userdata, "{\"severity\":\"warn\"}", &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"clamped fog.density\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"bad command\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"started\"") == null);
    out.end = 0;
    try action.run(action.userdata, "{\"category\":\"game\",\"search\":\"star\"}", &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"started\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "bad command") == null);
    out.end = 0;
    try std.testing.expectError(error.InvalidSeverity, action.run(action.userdata, "{\"severity\":\"loud\"}", &out));
    out.end = 0;
    var found = false;
    for (agent.queries[0..agent.query_count]) |q| try std.testing.expect(!std.mem.eql(u8, q.name, "log"));
    for (agent.queries) |q| if (std.mem.eql(u8, q.name, "log.recent")) {
        try q.run(q.userdata, &out);
        found = true;
    };
    try std.testing.expect(found);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"entries\"") != null);
}
