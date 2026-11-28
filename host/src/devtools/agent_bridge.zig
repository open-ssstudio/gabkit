const std = @import("std");
const host = @import("../../root.zig");
const Dev = @import("dev.zig").Dev;
const Console = @import("console.zig");
const overrides = @import("overrides.zig");
const Agent = host.agent.Agent;

const set_name = "tune.set";
const reset_name = "tune.reset";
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
        agent.query_count == Agent.max_queries) return error.TooManyCommands;
    try checkName(agent, set_name);
    try checkName(agent, reset_name);
    for (agent.queries[0..agent.query_count]) |entry| {
        if (std.mem.eql(u8, entry.name, query_name)) return error.DuplicateCommand;
    }
    const registered = dev.agent_bindings[0..dev.commands.command_count];
    for (registered) |item| try checkName(agent, item.command.name);
    try agent.registerWithSpec(set_name, dev, set, .{
        .description = "Stage a tunable edit at the host frame boundary. Numeric values clamp to their fields' ranges.",
        .args = &.{
            .{ .name = "path", .type = "string", .required = true, .doc = "Dotted tunable path from get tune." },
            .{ .name = "value", .type = "JSON", .required = true, .doc = "The value in the target field's type. Bare enum names also work in positional form." },
        },
        .example = "gk-ctl set fog.density 0.6",
    });
    try agent.registerWithSpec(reset_name, dev, reset, .{
        .description = "Stage a reset of a field, group or every tunable.",
        .args = &.{.{ .name = "path", .type = "string", .required = true, .doc = "A dotted path, or * for all." }},
        .example = "gk-ctl call tune.reset fog",
    });
    try agent.registerQueryWithSpec(query_name, dev, query, .{
        .description = "Read current tunable values keyed by dotted path.",
        .example = "gk-ctl get tune",
    });
    for (registered) |*item| try addCommand(item, agent);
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

fn set(ctx: ?*anyopaque, raw: []const u8) !void {
    const dev = owner(ctx);
    const args = std.mem.trim(u8, raw, whitespace);
    if (args.len == 0) return error.MissingPath;
    if (args[0] == '{') {
        var scratch: [4096]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const parsed = try std.json.parseFromSliceLeaky(struct { path: []const u8, value: std.json.Value }, fixed.allocator(), args, .{
            .parse_numbers = false,
        });
        const row = dev.registry.find(parsed.path) orelse return error.UnknownPath;
        return overrides.stageJson(row, parsed.value);
    }
    const split = std.mem.indexOfAny(u8, args, whitespace) orelse return error.MissingValue;
    const row = dev.registry.find(args[0..split]) orelse return error.UnknownPath;
    try overrides.stageText(row, args[split..]);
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

fn query(ctx: ?*anyopaque, writer: *std.Io.Writer) !void {
    try overrides.write(&owner(ctx).registry, writer, .all);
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
    var fog: struct { density: f32 = 0.5 } = .{};
    try host.tune.register(&dev, "fog", &fog);
    try dev.command("give_xp", Counter.give, .{ .doc = "Grant experience." });
    dev.onTouch(Counter.mark);
    try attach(&dev, &agent);
    const give = agent.findCommand("give_xp").?;
    try std.testing.expectEqualStrings("n", give.spec.?.args[0].name);
    try std.testing.expectEqualStrings("u32", give.spec.?.args[0].type);
    try give.run(give.userdata, "{\"n\":500}");
    try std.testing.expectEqual(@as(u32, 500), Counter.called);
    const tune_set = agent.findCommand(set_name).?;
    try std.testing.expectEqual(@as(usize, 2), tune_set.spec.?.args.len);
    try tune_set.run(tune_set.userdata, "{\"path\":\"fog.density\",\"value\":0.625}");
    try std.testing.expectEqual(@as(f32, 0.5), fog.density);
    dev.apply();
    try std.testing.expectEqual(@as(f32, 0.625), fog.density);
    try std.testing.expectEqual(@as(u32, 2), Counter.touches);

    var scratch: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&scratch);
    const get = agent.queries[0];
    try std.testing.expect(get.spec != null);
    try get.run(get.userdata, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\"fog.density\"") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.buffered(), '\n') == null);
}
