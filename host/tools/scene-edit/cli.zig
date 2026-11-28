//! Command-line syntax for the scene editor's shared registry.
const std = @import("std");
const CommandError = @import("command-error.zig").CommandError;
const host = @import("gk_host");
const agent = @import("agent.zig");
const Call = host.agent.format.Call;
const A = std.mem.Allocator;

pub const usage =
    \\gk-scene [--root DIR]... [--cache DIR] COMMAND
    \\  assets ROOT [--filter TEXT] | inspect ASSET | bake ROOT
    \\  preview ASSET [--clip NAME] [--t SECONDS] [--camera PRESET|JSON] --shot PNG [--size W,H]
    \\  turntable ASSET|REF [--views N] [--clip NAME] [--times S,S,...] --shot PNG
    \\  run SCRIPT.zon | exec --cmd 'CMD [JSON]' [--cmd ...] | help [CMD]
    \\
;

pub const Job = union(enum) {
    commands: struct { calls: []const Call, all_replies: bool = false },
    script: []const u8,
};

fn call(arena: A, name: agent.Name, args: anytype) !Call {
    return .{ .name = @tagName(name), .args = try std.json.Stringify.valueAlloc(arena, args, .{}) };
}

fn number(text: []const u8) !f32 {
    const value = std.fmt.parseFloat(f32, text) catch return error.Usage;
    return if (std.math.isFinite(value) and value >= 0) value else error.Usage;
}

fn timesList(arena: A, text: []const u8) ![]const f32 {
    var times: std.ArrayList(f32) = .empty;
    var fields = std.mem.splitScalar(u8, text, ',');
    while (fields.next()) |field| try times.append(arena, try number(field));
    return times.items;
}

fn sizePair(text: []const u8) ![2]u32 {
    const comma = std.mem.indexOfScalar(u8, text, ',') orelse return error.Usage;
    return .{
        std.fmt.parseInt(u32, text[0..comma], 10) catch return error.Usage,
        std.fmt.parseInt(u32, text[comma + 1 ..], 10) catch return error.Usage,
    };
}

const Verb = enum { assets, inspect, bake, preview, turntable, run, exec };

pub fn parse(arena: A, args: []const []const u8) !Job {
    if (args.len < 2) return error.Usage;
    const verb = std.meta.stringToEnum(Verb, args[0]) orelse return error.Usage;
    if (verb == .run) {
        if (args.len != 2) return error.Usage;
        return .{ .script = args[1] };
    }
    const value = args[1];
    var calls: std.ArrayList(Call) = .empty;
    switch (verb) {
        .run => unreachable,
        .assets => {
            const filter = if (args.len == 4 and std.mem.eql(u8, args[2], "--filter")) args[3] else if (args.len == 2) null else return error.Usage;
            try calls.append(arena, try call(arena, .assets, .{ .root = value, .filter = filter }));
        },
        .inspect, .bake => {
            if (args.len != 2) return error.Usage;
            try calls.append(arena, if (verb == .inspect)
                try call(arena, .asset, .{ .path = value })
            else
                try call(arena, .bake, .{ .root = value }));
        },
        .preview, .turntable => {
            const seeing = @import("seeing.zig");
            var clip: ?[]const u8 = null;
            var path: ?[]const u8 = null;
            var time: ?f32 = null;
            var camera: ?seeing.Camera = null;
            const default: seeing.Shot = .{ .path = "" };
            var size = default.size;
            var views: u32 = 8;
            var times: []const f32 = &.{};
            const Flag = enum { shot, out, clip, t, camera, size, views, times };
            var i: usize = 2;
            while (i < args.len) : (i += 2) {
                if (i + 1 == args.len) return error.Usage;
                const option = std.mem.cutPrefix(u8, args[i], "--") orelse return error.Usage;
                const flag = std.meta.stringToEnum(Flag, option) orelse return error.Usage;
                const str = args[i + 1];
                switch (flag) {
                    .shot, .out => path = str,
                    .clip => clip = str,
                    .t => if (verb == .preview) {
                        time = try number(str);
                    } else return error.Usage,
                    .camera => {
                        if (verb != .preview) return error.Usage;
                        camera = if (std.mem.startsWith(u8, str, "{"))
                            std.json.parseFromSliceLeaky(seeing.Camera, arena, str, .{}) catch return error.Usage
                        else
                            .{ .preset = std.meta.stringToEnum(seeing.Preset, str) orelse return error.Usage };
                    },
                    .size => if (verb == .preview) {
                        size = try sizePair(str);
                    } else return error.Usage,
                    .views => if (verb == .turntable) {
                        views = std.fmt.parseInt(u32, str, 10) catch return error.Usage;
                    } else return error.Usage,
                    .times => if (verb == .turntable) {
                        times = try timesList(arena, str);
                    } else return error.Usage,
                }
            }
            const out = path orelse return error.Usage;
            if (verb == .preview) {
                try calls.append(arena, try call(arena, .preview_asset, .{ .path = value }));
                if (clip != null or time != null) try calls.append(arena, try call(arena, .play_clip, .{ .clip = clip, .time = time, .playing = false }));
                try calls.append(arena, try call(arena, .shot, seeing.Shot{ .path = out, .camera = camera, .size = size }));
            } else {
                try calls.append(arena, try call(arena, .turntable, seeing.Turntable{ .ref = value, .path = out, .views = views, .clip = clip, .times = times }));
            }
        },
        .exec => {
            var i: usize = 1;
            while (i < args.len) : (i += 2) {
                if (i + 1 == args.len or !std.mem.eql(u8, args[i], "--cmd")) return error.Usage;
                const parsed = agent.readCall(args[i + 1]);
                if (parsed.name.len == 0) return error.Usage;
                try calls.append(arena, if (std.mem.eql(u8, parsed.name, "history") and std.mem.eql(u8, parsed.args, "--script"))
                    .{ .name = "history", .args = "{\"script\":true}" }
                else
                    parsed);
            }
        },
    }
    return .{ .commands = .{ .calls = calls.items, .all_replies = verb == .exec } };
}

fn print(io: std.Io, bytes: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(io, &buf);
    try file.interface.writeAll(bytes);
    try file.interface.writeByte('\n');
    try file.interface.flush();
}

pub fn help(io: std.Io, args: []const []const u8) !u8 {
    if (args.len > 1) return error.Usage;
    var reply: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer reply.deinit();
    const found = args.len == 0 or std.meta.stringToEnum(agent.Name, args[0]) != null;
    const code = if (found) blk: {
        try reply.writer.writeAll("{\"ok\":true,\"result\":");
        try agent.help(if (args.len == 0) null else args[0], &reply.writer);
        try reply.writer.writeByte('}');
        break :blk 0;
    } else try agent.writeError(&reply.writer, CommandError.UnknownCommand);
    try print(io, reply.written());
    return code;
}

pub fn report(io: std.Io, err: anyerror) !u8 {
    var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer out.deinit();
    const code = try agent.writeError(&out.writer, err);
    try print(io, out.written());
    std.debug.print("gk-scene: {s}\n", .{@errorName(err)});
    return code;
}

pub fn assetOnly(plan: @FieldType(Job, "commands")) bool {
    for (plan.calls) |command| {
        if (!agent.assetOnly(std.meta.stringToEnum(agent.Name, command.name) orelse return false)) return false;
    }
    return true;
}

pub fn execute(w: anytype, io: std.Io, plan: @FieldType(Job, "commands"), comptime replyFn: anytype) !u8 {
    var reply: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer reply.deinit();
    for (plan.calls, 0..) |command, i| {
        reply.clearRetainingCapacity();
        const code = try replyFn(w, command.name, command.args, &reply.writer);
        if (code != 0 or plan.all_replies or i + 1 == plan.calls.len) try print(io, reply.written());
        if (code != 0) {
            std.debug.print("gk-scene: {s} failed\n", .{command.name});
            return code;
        }
    }
    return 0;
}

pub fn finishScript(w: anytype, io: std.Io, status: host.agent.Agent.Status) !u8 {
    if (status == .passed) return execute(w, io, .{ .calls = &.{.{ .name = "scene" }} }, agent.reply);
    if (w.command_error.written().len != 0) {
        try print(io, w.command_error.written());
        return w.command_exit;
    }
    return report(io, CommandError.ExpectationFailed);
}
