const std = @import("std");
const host = @import("../../root.zig");
const Dev = @import("dev.zig").Dev;
const Console = @import("console.zig");
const overrides = @import("overrides.zig");
const Agent = host.agent.Agent;

const set_name = "tune.set";
const reset_name = "tune.reset";
const save_name = "tune.save";
const query_name = "tune";
const whitespace = " \t\r\n";

pub const Binding = struct {
    dev: *Dev,
    command: Console.Command,
    spec: Agent.Spec,
};

pub fn binding(dev: *Dev, comptime command: Console.Command) Binding {
    const args = comptime blk: {
        var entries: [command.args.len]Agent.Arg = undefined;
        for (&entries, command.args) |*entry, arg| {
            entry.* = .{ .name = arg.name, .type = arg.type, .required = true, .doc = "" };
        }
        const frozen = entries;
        break :blk &frozen;
    };
    return .{ .dev = dev, .command = command, .spec = .{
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
        agent.action_count == Agent.max_commands or
        agent.query_count == Agent.max_queries) return error.TooManyCommands;
    try checkName(agent, set_name);
    try checkName(agent, reset_name);
    try checkName(agent, save_name);
    for (agent.queries[0..agent.query_count]) |entry| {
        if (std.mem.eql(u8, entry.name, query_name)) return error.DuplicateCommand;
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
    for (registered) |*item| try addCommand(item, agent);
}

pub fn detach(dev: *Dev, agent: *Agent) void {
    const userdata: ?*anyopaque = dev;
    var commands: u8 = 0;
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

    var actions: u8 = 0;
    for (agent.actions[0..agent.action_count]) |entry| {
        if (entry.run == set and entry.userdata == userdata) continue;
        agent.actions[actions] = entry;
        actions += 1;
    }
    agent.action_count = actions;

    var queries: u8 = 0;
    for (agent.queries[0..agent.query_count]) |entry| {
        if (entry.run == query and entry.userdata == userdata) continue;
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
    try item.command.invoke(args);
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
    // The control writer already contains the envelope prefix and needs room for its closing brace and newline.
    const end = @min(writer.buffer.len, host.agent.control.reply_max) -| "}\n".len;
    if (writer.end > end) return error.ReplyTooLarge;
    var payload: std.Io.Writer = .fixed(writer.buffer[writer.end..end]);
    overrides.write(&owner(ctx).registry, &payload, .{ .format = .all }) catch return error.ReplyTooLarge;
    writer.end += payload.end;
}

test "devtools registers typed commands and tune operations with specs and stages live changes" {
    const Counter = struct {
        var called: u32 = 0;
        var touches: u32 = 0;
        fn give(n: u32) void {
            called = n;
        }
        fn mark() void {
            touches += 1;
        }
    };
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
    try dev.command("give_xp", Counter.give, .{ .doc = "Grant experience." });
    dev.onTouch(Counter.mark);
    try attach(&dev, &agent);
    const give = agent.findCommand("give_xp").?;
    try std.testing.expectEqualStrings("n", give.spec.?.args[0].name);
    try std.testing.expectEqualStrings("u32", give.spec.?.args[0].type);
    try give.run(give.userdata, "{\"n\":500}");
    try std.testing.expectEqual(@as(u32, 500), Counter.called);
    const tune_set = agent.findAction(set_name).?;
    try std.testing.expectEqual(@as(usize, 2), tune_set.spec.args.len);
    var scratch: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&scratch);
    try tune_set.run(tune_set.userdata, "{\"path\":\"fog.density\",\"value\":0.625}", &out);
    try std.testing.expectEqualStrings("{\"ok\":true,\"value\":0.625,\"clamped\":false}", out.buffered());
    try std.testing.expectEqual(@as(f32, 0.5), fog.density);
    dev.apply();
    try std.testing.expectEqual(@as(f32, 0.625), fog.density);
    try std.testing.expectEqual(@as(u32, 2), Counter.touches);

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
    const get = agent.queries[0];
    try std.testing.expect(get.spec != null);
    try get.run(get.userdata, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"fog.density\"") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.buffered(), '\n') == null);
}

test "detach removes every tune and game binding so the agent can be reused" {
    const Counter = struct {
        fn give(_: u32) void {}
    };
    var agent: Agent = .{};
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(std.testing.allocator, .{});
    defer dev.deinit();
    try dev.command("give_xp", Counter.give, .{});
    try attach(&dev, &agent);
    try std.testing.expect(agent.findCommand(save_name) != null);
    detach(&dev, &agent);
    try std.testing.expectEqual(0, agent.command_count);
    try std.testing.expectEqual(0, agent.action_count);
    try std.testing.expectEqual(0, agent.query_count);
    try attach(&dev, &agent);
    try std.testing.expect(agent.findCommand("give_xp") != null);
}
