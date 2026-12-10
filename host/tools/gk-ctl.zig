//! `gk-ctl`: the command-line client of a game's live control. Finds a running game through its discovery file, sends one
//! command and prints the reply. Exit codes: 0 ok, 1 usage, 2 an error reply, 3 no connection.
//! See docs/host.md "Agent control: live" and docs/formats/agent-control.md.
const std = @import("std");
const wire = @import("wire");
const builtin = @import("builtin");

const Io = std.Io;
const usage =
    \\usage: gk-ctl [--dir DIR] [--game NAME] [--pid PID] [--port PORT --token TOKEN] [--adb PACKAGE [--adb-own]] [--timeout SECONDS] COMMAND [ARGS]
    \\       --timeout bounds each reply (default 30 s); for wait-ready it is the total time to wait
    \\       --adb PACKAGE   a dev-profile Android app over adb (ANDROID_SERIAL picks the device): reads its discovery file with
    \\                       `run-as`, forwards the port to 127.0.0.1 and removes the forward afterwards. PACKAGE is `dev.gabkit.*`, or
    \\                       any id with --adb-own. Not combinable with --dir, --port or --token
    \\
    \\  hello | commands | help [NAME] | pause | resume | quit
    \\  tap PATH|X Y        long-press PATH|X Y [--frames N]       drag FROM TO [--frames N]   (a point is X,Y)
    \\  finger down N PATH|X Y | finger move N PATH|X Y [--frames F] | finger up N | finger cancel N   a held finger, N 0 to 9 (the game must set Config.fingers)
    \\  pinch CENTER FROM TO [--frames F]    fingers 0 and 1 FROM px apart to TO px apart, centred on CENTER (a node path or X,Y)
    \\  pad connect | pad disconnect | pad button NAME [--down|--up] | pad axis NAME VALUE   the agent's gamepad (NAME: south east west north back guide start left_stick right_stick left_shoulder right_shoulder dpad_up dpad_down dpad_left dpad_right; axis left_x left_y right_x right_y left_trigger right_trigger, VALUE -1 to 1)
    \\  hover PATH|X Y      wheel PATH|X,Y DX DY   (DX DY are Event.wheel's values; the game must set hover_and_wheel)
    \\  key NAME [--shift] [--ctrl] [--alt]    key-raw CODE [--mod M]    text WORDS...
    \\       NAME: left right home end backspace delete enter escape (editing keys), or up down pageup pagedown insert tab space f1..f24 (raw keys)
    \\  wait-frames N | wait-seconds S | wait-until visible|hidden|exists PATH [--timeout-frames N]
    \\  wait-until text PATH EQUALS | expect visible|not-visible|exists PATH | expect text PATH EQUALS
    \\  wait-until|expect world WORLD_PATH [OP VALUE] [--timeout-frames N]    a World field: wait-until world battle.wave '>=' 3; a bare bool: expect world units#3.flags.burning
    \\  wait-until|expect query NAME [ARG] [--timeout-frames N]             a named World condition the game registered (engine.worldQuery); ARG is an enum name, number or bool for a query that takes one
    \\  world get PATH | set PATH VALUE | find TABLE [where] CONDS... | spawn TABLE [JSON] | despawn PATH | count PATH | list [PATH] [--offset N] [--limit N]
    \\  world snapshot save|load NAME | hash       the World by path (battle.wave, units#12.hp); writes land at a frame boundary
    \\  expect METRIC OP VALUE [--frames N] [--agg avg|max|p95|last]   a performance budget: expect frame_ms '<' 16.6, expect draws '<=' 100
    \\  profile [N | --frames N] | profile top [--frames N] | profile zones | profile spikes [--frames N] [--ms T]
    \\  profile capture N [--out FILE] | profile capture-spike --ms T [--before K] [--out FILE]
    \\  profile show|hide|toggle|gpu-sync-on|gpu-sync-off|gpu-split-on|gpu-split-off|uncap-on|uncap-off
    \\  profile gpu-passes-on|gpu-passes-off|gpu-passes-split-on|gpu-passes-split-off   per-pass GPU timing (read it with `gpu`)
    \\  gpu                 the GPU passes of the last 120 frames, slowest first, and the pipeline cache (same as `get gpu`)
    \\  zones | spikes | capture N [--out FILE] | capture spike --ms T [--before K] [--out FILE]
    \\  ui clip list [--on PATH] | ui clip play NAME [--at S] [--speed X] [--on PATH] | ui clip seek NAME S [--on PATH]   a UI clip: seek poses it and holds it paused; --on is the root of a component instance
    \\  query PATH | tree [PATH] [--depth N] | get NAME | set PATH VALUE | call NAME [ARGS...] | call NAME --json '{...}' | log WORDS... | logs [N]
    \\  step N | speed X | record start PATH | record stop | run FLOW.zon
    \\  fresh               under `zig build dev`: the game starts again with a fresh World (live restart)
    \\  history [--hashes] | history verify [FROM TO] | history diff T | history save NAME    the rewind history (dev builds)
    \\  mark [NOTE...]     a play-test mark: note, screenshot, state and changed tunables in artifacts/playtest/<time>-<note>/ (dev builds)
    \\  bookmark [list | save [NAME] | jump NAME | delete NAME]   named states: history saves and play-test marks; a jump is paused in history (dev builds)
    \\  rewind T            T is a tick or -N ticks back; paused in history (resume branches, dropping the future)
    \\  replay-to T|head [--check] [--stop-on-diverge]   runs the logged inputs forward, on new code after a restart
    \\  gallery list | scene NAME|next|prev | time T | step [N] | pause | resume | show NAME [T] | shot [PATH] | shots [DIR]   the effect gallery (engine.gallery, dev builds)
    \\  shot [FILE]         saves the PNG to FILE (here); --remote PATH has the game write it instead
    \\  raw '{JSON}'        wait-ready [--timeout SECONDS]
    \\  push PACK [--name FILE]   uploads a baked asset pack in chunks; the game (built with -Dasset-hot-reload) reloads what changed
    \\
    \\The game's discovery file is DIR/gk-ctl/*.zon; DIR is the game's --gk-out (default: artifacts).
    \\
;

const max_fingers = 10;

const Target = struct { addr: Io.net.IpAddress, token: []const u8 };

var out_buf: [4096]u8 = undefined;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    android_serial = init.environ_map.get("ANDROID_SERIAL");
    const code = run(arena, io, argv[1..]) catch |failure| switch (failure) {
        error.Usage => blk: {
            std.debug.print("{s}", .{usage});
            break :blk 1;
        },
        else => blk: {
            std.debug.print("gk-ctl: {s}\n", .{@errorName(failure)});
            break :blk 1;
        },
    };
    std.process.exit(code);
}

fn run(arena: std.mem.Allocator, io: Io, argv: []const []const u8) !u8 {
    var dir: []const u8 = "artifacts";
    var game: ?[]const u8 = null;
    var pid: ?u32 = null;
    var port: ?u16 = null;
    var token: ?[]const u8 = null;
    var timeout_s: u32 = 30;
    var timeout_set = false;
    var adb_package: ?[]const u8 = null;
    var adb_own = false;
    var dir_set = false;
    var i: usize = 0;
    while (i < argv.len and std.mem.startsWith(u8, argv[i], "--")) {
        if (std.mem.eql(u8, argv[i], "--adb-own")) {
            adb_own = true;
            i += 1;
            continue;
        }
        if (i + 1 >= argv.len) return error.Usage;
        const value = argv[i + 1];
        defer i += 2;
        if (std.mem.eql(u8, argv[i], "--adb")) adb_package = value else if (std.mem.eql(u8, argv[i], "--dir")) {
            dir = value;
            dir_set = true;
        } else if (std.mem.eql(u8, argv[i], "--game")) game = value else if (std.mem.eql(u8, argv[i], "--pid")) pid = std.fmt.parseInt(u32, value, 10) catch return error.Usage else if (std.mem.eql(u8, argv[i], "--port")) port = std.fmt.parseInt(u16, value, 10) catch return error.Usage else if (std.mem.eql(u8, argv[i], "--token")) token = value else if (std.mem.eql(u8, argv[i], "--timeout")) {
            timeout_s = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
            timeout_set = true;
        } else return error.Usage;
    }
    if (i >= argv.len) return error.Usage;
    const raw_name = try normalize(arena, argv[i]);
    const raw_args = argv[i + 1 ..];
    const dispatched = dispatchProfile(raw_name, raw_args);
    const name = dispatched.name;
    const args = dispatched.args;

    if (adb_own and adb_package == null) {
        std.debug.print("gk-ctl: --adb-own needs --adb PACKAGE\n", .{});
        return error.Usage;
    }
    if (adb_package) |package| {
        if (dir_set or port != null or token != null) return error.Usage;
        if (!adbAllowed(package, adb_own)) {
            std.debug.print("gk-ctl: --adb takes a Java package name that starts with dev.gabkit. (add --adb-own for the game's own id): {s}\n", .{package});
            return error.Usage;
        }
    }

    if (std.mem.eql(u8, name, "wait-ready")) {
        var wait_s = timeout_s;
        if (args.len == 2 and std.mem.eql(u8, args[0], "--timeout")) wait_s = std.fmt.parseInt(u32, args[1], 10) catch return error.Usage else if (args.len != 0) return error.Usage;
        return waitReady(arena, io, dir, game, pid, port, token, wait_s, adb_package);
    }

    // Over adb the game's port is forwarded to 127.0.0.1 for this command; the forward is removed when it ends.
    var session: ?AdbSession = null;
    defer if (session) |forwarded| adbRemoveForward(arena, io, forwarded.local_port);
    if (adb_package) |package| {
        session = adbConnect(arena, io, package, game, pid) catch |failure| return adbFailed(failure);
        const forwarded = session orelse return adbNoGame(package);
        port = forwarded.local_port;
        token = forwarded.token;
    }

    if (std.mem.eql(u8, name, "push")) return pushCommand(arena, io, dir, game, pid, port, token, timeout_s, args);

    var req: std.Io.Writer.Allocating = .init(arena);
    var save_to: ?[]const u8 = null;
    var wait: Wait = .{};
    try buildRequest(arena, io, name, args, &req.writer, &save_to, &wait);
    // Capture commands normally add their expected run time (or use the long spike default), while an explicit
    // --timeout is a hard bound for these open-ended operations.
    if (timeout_set and (std.mem.eql(u8, name, "capture") or std.mem.eql(u8, name, "capture-spike"))) wait = .{};
    // A script has no known length: wait up to ten minutes for it unless told otherwise.
    const reply_s: u32 = if (wait.unbounded and !timeout_set) @max(timeout_s, 600) else timeout_s;

    if (port != null and token != null) {
        const target: Target = .{ .addr = .{ .ip4 = .loopback(port.?) }, .token = token.? };
        return exchange(arena, io, target, req.written(), save_to, reply_s, wait) catch |failure| return connectionFailed(failure);
    }
    const found = try candidates(arena, io, dir, game, pid);
    for (found) |target| {
        return exchange(arena, io, target, req.written(), save_to, reply_s, wait) catch |failure| switch (failure) {
            error.AuthFailed, error.ConnectionRefused, error.Timeout, error.HostUnreachable, error.NetworkUnreachable, error.ConnectionResetByPeer, error.EndOfStream => continue,
            else => return connectionFailed(failure),
        };
    }
    std.debug.print("gk-ctl: no running game found in {s}/gk-ctl (start it with --gk-listen; --dir is its --gk-out)\n", .{dir});
    return 3;
}

fn connectionFailed(failure: anyerror) u8 {
    if (failure == error.NoReply) return 3;
    std.debug.print("gk-ctl: cannot talk to the game: {s}\n", .{@errorName(failure)});
    return 3;
}

fn normalize(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const copy = try arena.dupe(u8, name);
    std.mem.replaceScalar(u8, copy, '_', '-');
    return copy;
}

const Dispatched = struct { name: []const u8, args: []const []const u8 };

fn dispatchProfile(name: []const u8, args: []const []const u8) Dispatched {
    if (args.len == 0 and std.mem.eql(u8, name, "gpu")) return .{ .name = "get", .args = &.{"gpu"} };
    if (args.len == 0) return .{ .name = name, .args = args };
    if (std.mem.eql(u8, name, "capture") and std.mem.eql(u8, args[0], "spike"))
        return .{ .name = "capture-spike", .args = args[1..] };
    if (std.mem.eql(u8, name, "profile")) {
        if (std.mem.eql(u8, args[0], "capture") and args.len > 1 and std.mem.eql(u8, args[1], "spike"))
            return .{ .name = "capture-spike", .args = args[2..] };
        for ([_][]const u8{ "zones", "spikes", "capture", "capture-spike" }) |subcommand| {
            if (std.mem.eql(u8, args[0], subcommand)) return .{ .name = subcommand, .args = args[1..] };
        }
    }
    return .{ .name = name, .args = args };
}

// Requests

const Args = struct {
    items: std.ArrayList([]const u8),

    fn init(arena: std.mem.Allocator, args: []const []const u8) !Args {
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(arena, args);
        return .{ .items = list };
    }

    fn flag(a: *Args, name: []const u8) bool {
        for (a.items.items, 0..) |item, i| if (std.mem.eql(u8, item, name)) {
            _ = a.items.orderedRemove(i);
            return true;
        };
        return false;
    }

    fn option(a: *Args, name: []const u8) !?[]const u8 {
        for (a.items.items, 0..) |item, i| if (std.mem.eql(u8, item, name)) {
            if (i + 1 >= a.items.items.len) return error.Usage;
            const value = a.items.items[i + 1];
            _ = a.items.orderedRemove(i);
            _ = a.items.orderedRemove(i);
            return value;
        };
        return null;
    }

    fn rest(a: *const Args) []const []const u8 {
        return a.items.items;
    }
};

/// A typed value from the command line as JSON: true, false and null as themselves, a number only when printing the
/// parsed number gives back exactly the text typed (so `1.50`, `007` and `1e3` stay strings, which the World converts
/// for a number field and keeps for a text field), anything else a string (an enum name or text). gk-ctl cannot know
/// the field's type, so it never rewrites what was typed.
fn valueJson(w: *Io.Writer, s: []const u8) !void {
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "null")) return w.writeAll(s);
    var buf: [64]u8 = undefined;
    if (std.fmt.parseInt(i64, s, 10)) |n| {
        if (std.mem.eql(u8, std.fmt.bufPrint(&buf, "{d}", .{n}) catch "", s)) return w.writeAll(s);
        return jsonString(w, s);
    } else |_| {}
    if (std.fmt.parseInt(u64, s, 10)) |n| {
        if (std.mem.eql(u8, std.fmt.bufPrint(&buf, "{d}", .{n}) catch "", s)) return w.writeAll(s);
        return jsonString(w, s);
    } else |_| {}
    if (number(s)) |f| {
        if (std.mem.eql(u8, std.fmt.bufPrint(&buf, "{d}", .{f}) catch "", s)) return w.writeAll(s);
    } else |_| {}
    return jsonString(w, s);
}

/// A comparison's value for `wait-until world` and `expect world`: a number whenever it parses as one (a condition's
/// number is compared, never stored, so `1.50` is 1.5), true and false as themselves, anything else a string.
fn conditionJson(w: *Io.Writer, s: []const u8) !void {
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false")) return w.writeAll(s);
    if (std.fmt.parseInt(i64, s, 10)) |n| return w.print("{d}", .{n}) else |_| {}
    if (std.fmt.parseInt(u64, s, 10)) |n| return w.print("{d}", .{n}) else |_| {}
    if (number(s)) |f| return w.print("{d}", .{f}) else |_| {}
    return jsonString(w, s);
}

/// `gallery ...` as the gallery plugin's actions (docs/dev-loop.md "Effect gallery"). `gallery shots` is not one call: it writes a
/// `run` request whose script starts the run, waits for the plugin to be idle and fails when two stills of a scene differ, and returns
/// null with the request already written.
fn galleryCall(arena: std.mem.Allocator, argv: []const []const u8, w: *Io.Writer, wait: *Wait) !?struct { action: []const u8, json: []const u8 } {
    const eql = std.mem.eql;
    if (argv.len == 0) return error.Usage;
    const sub = argv[0];
    const rest = argv[1..];
    var out: Io.Writer.Allocating = .init(arena);
    const j = &out.writer;
    if (eql(u8, sub, "list") or eql(u8, sub, "pause") or eql(u8, sub, "resume")) {
        if (rest.len != 0) return error.Usage;
        return .{ .action = try std.fmt.allocPrint(arena, "gallery.{s}", .{sub}), .json = "{}" };
    }
    if (eql(u8, sub, "next") or eql(u8, sub, "prev")) {
        if (rest.len != 0) return error.Usage;
        return .{ .action = "gallery.scene", .json = if (eql(u8, sub, "next")) "{\"next\":true}" else "{\"prev\":true}" };
    }
    if (eql(u8, sub, "scene")) {
        if (rest.len != 1) return error.Usage;
        try j.writeAll("{\"name\":");
        try jsonString(j, rest[0]);
        try j.writeByte('}');
        return .{ .action = "gallery.scene", .json = out.written() };
    }
    if (eql(u8, sub, "time")) {
        if (rest.len != 1) return error.Usage;
        try j.print("{{\"t\":{d}}}", .{try number(rest[0])});
        return .{ .action = "gallery.time", .json = out.written() };
    }
    if (eql(u8, sub, "step")) {
        if (rest.len > 1) return error.Usage;
        try j.print("{{\"frames\":{d}}}", .{if (rest.len == 1) std.fmt.parseInt(i32, rest[0], 10) catch return error.Usage else 1});
        return .{ .action = "gallery.step", .json = out.written() };
    }
    if (eql(u8, sub, "show")) {
        if (rest.len < 1 or rest.len > 2) return error.Usage;
        try j.writeAll("{\"scene\":");
        try jsonString(j, rest[0]);
        if (rest.len == 2) try j.print(",\"time\":{d}", .{try number(rest[1])});
        try j.writeByte('}');
        return .{ .action = "gallery.show", .json = out.written() };
    }
    if (eql(u8, sub, "shot")) {
        if (rest.len > 1) return error.Usage;
        if (rest.len == 1) {
            try j.writeAll("{\"path\":");
            try jsonString(j, rest[0]);
            try j.writeByte('}');
        } else try j.writeAll("{}");
        return .{ .action = "gallery.shot", .json = out.written() };
    }
    if (eql(u8, sub, "shots")) {
        if (rest.len > 1) return error.Usage;
        try j.writeAll("{\"dir\":");
        try jsonString(j, if (rest.len == 1) rest[0] else "gallery");
        try j.writeByte('}');
        // The script text is ZON, where a string escapes like JSON's; the action's JSON is a string inside it.
        var script: Io.Writer.Allocating = .init(arena);
        try script.writer.writeAll(".{ .steps = .{ .{ .call = .{ .name = \"gallery.shots\", .args = ");
        try jsonString(&script.writer, out.written());
        try script.writer.writeAll(" } }, .{ .wait_until = .{ .query = \"gallery.idle\", .timeout_frames = 20000 } }, .{ .expect = .{ .query = \"gallery.shots_ok\" } } } }");
        try w.writeAll("{\"cmd\":\"run\",\"name\":\"gallery shots\",\"source\":");
        try jsonString(w, script.written());
        try w.writeByte('}');
        wait.unbounded = true;
        return null;
    }
    return error.Usage;
}

/// `history ...`, `rewind T` and `replay-to T|head` as the engine's history actions (docs/dev-loop.md "Rewind").
fn historyCall(arena: std.mem.Allocator, name: []const u8, argv: []const []const u8) !?struct { action: []const u8, json: []const u8 } {
    const eql = std.mem.eql;
    if (eql(u8, name, "rewind")) {
        if (argv.len != 1) return error.Usage;
        const t = std.fmt.parseInt(i64, argv[0], 10) catch return error.Usage;
        return .{ .action = "engine.rewind", .json = try std.fmt.allocPrint(arena, "{{\"tick\":{d}}}", .{t}) };
    }
    if (eql(u8, name, "replay-to")) {
        var target: ?[]const u8 = null;
        var check: ?bool = null;
        var stop = false;
        for (argv) |arg| {
            if (eql(u8, arg, "--check")) check = true else if (eql(u8, arg, "--no-check")) check = false else if (eql(u8, arg, "--stop-on-diverge")) stop = true else if (target == null) target = arg else return error.Usage;
        }
        const t = target orelse return error.Usage;
        const tick = if (eql(u8, t, "head")) "\"head\"" else try std.fmt.allocPrint(arena, "{d}", .{try count(u64, t)});
        const check_text = if (check) |c| (if (c) ",\"check\":true" else ",\"check\":false") else "";
        return .{ .action = "engine.replay", .json = try std.fmt.allocPrint(arena, "{{\"tick\":{s}{s}{s}}}", .{ tick, check_text, if (stop) ",\"stop_on_diverge\":true" else "" }) };
    }
    if (!eql(u8, name, "history")) return null;
    if (argv.len == 0) return .{ .action = "engine.history", .json = "{}" };
    if (argv.len == 1 and eql(u8, argv[0], "--hashes")) return .{ .action = "engine.history", .json = "{\"hashes\":true}" };
    const sub = argv[0];
    const rest = argv[1..];
    if (eql(u8, sub, "verify")) {
        if (rest.len == 0) return .{ .action = "engine.history.verify", .json = "{}" };
        if (rest.len != 2) return error.Usage;
        return .{ .action = "engine.history.verify", .json = try std.fmt.allocPrint(arena, "{{\"from\":{d},\"to\":{d}}}", .{ try count(u64, rest[0]), try count(u64, rest[1]) }) };
    }
    if (eql(u8, sub, "diff")) {
        if (rest.len != 1) return error.Usage;
        return .{ .action = "engine.history.diff", .json = try std.fmt.allocPrint(arena, "{{\"tick\":{d}}}", .{try count(u64, rest[0])}) };
    }
    if (eql(u8, sub, "save")) {
        if (rest.len != 1) return error.Usage;
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"name\":");
        try jsonString(&out.writer, rest[0]);
        try out.writer.writeByte('}');
        return .{ .action = "engine.history.save", .json = out.written() };
    }
    return error.Usage;
}

/// `world SUB ...` as the `world.SUB` action's call: the rest of the request after `"cmd":"call"`.
fn worldCall(arena: std.mem.Allocator, a: *Args, w: *Io.Writer) !void {
    const eql = std.mem.eql;
    const offset = try a.option("--offset");
    const limit = try a.option("--limit");
    const r = a.rest();
    if (r.len == 0) return error.Usage;
    const sub = r[0];
    const rest = r[1..];
    var args: Io.Writer.Allocating = .init(arena);
    const j = &args.writer;
    var action: []const u8 = sub;
    if (eql(u8, sub, "get") or eql(u8, sub, "count") or eql(u8, sub, "despawn")) {
        if (rest.len != 1) return error.Usage;
        try j.writeAll("{\"path\":");
        try jsonString(j, rest[0]);
        try j.writeByte('}');
    } else if (eql(u8, sub, "set")) {
        if (rest.len != 2) return error.Usage;
        try j.writeAll("{\"path\":");
        try jsonString(j, rest[0]);
        try j.writeAll(",\"value\":");
        try valueJson(j, rest[1]);
        try j.writeByte('}');
    } else if (eql(u8, sub, "find")) {
        // find TABLE [where] CONDS...: the conditions are one string, so they may be quoted or typed as words.
        if (rest.len < 2) return error.Usage;
        const conds = if (eql(u8, rest[1], "where")) rest[2..] else rest[1..];
        if (conds.len == 0) return error.Usage;
        try j.writeAll("{\"table\":");
        try jsonString(j, rest[0]);
        try j.writeAll(",\"where\":");
        try jsonString(j, try joinWords(arena, conds));
        try j.writeByte('}');
    } else if (eql(u8, sub, "spawn")) {
        if (rest.len < 1 or rest.len > 2) return error.Usage;
        try j.writeAll("{\"table\":");
        try jsonString(j, rest[0]);
        if (rest.len == 2) {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, rest[1], .{}) catch return error.Usage;
            if (parsed != .object) return error.Usage;
            try j.writeAll(",\"row\":");
            try j.writeAll(rest[1]);
        }
        try j.writeByte('}');
    } else if (eql(u8, sub, "list")) {
        if (rest.len > 1) return error.Usage;
        try j.writeAll("{\"path\":");
        try jsonString(j, if (rest.len == 1) rest[0] else "");
        if (offset) |n| try j.print(",\"offset\":{d}", .{try count(u32, n)});
        if (limit) |n| try j.print(",\"limit\":{d}", .{try count(u32, n)});
        try j.writeByte('}');
    } else if (eql(u8, sub, "snapshot")) {
        if (rest.len != 2 or !(eql(u8, rest[0], "save") or eql(u8, rest[0], "load"))) return error.Usage;
        try j.print("{{\"op\":\"{s}\",\"name\":", .{rest[0]});
        try jsonString(j, rest[1]);
        try j.writeByte('}');
    } else if (eql(u8, sub, "hash")) {
        if (rest.len != 0) return error.Usage;
        try j.writeAll("{}");
    } else return error.Usage;
    action = try std.fmt.allocPrint(arena, "world.{s}", .{action});
    try w.writeAll(",\"name\":");
    try jsonString(w, action);
    try w.writeAll(",\"args\":");
    try jsonString(w, args.written());
}

fn jsonString(w: *Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

/// A finite number. What is sent is the parsed value, never the text typed (`+5`, `1_000`, `inf`, `nan`).
fn number(s: []const u8) !f64 {
    const v = std.fmt.parseFloat(f64, s) catch return error.Usage;
    return if (std.math.isFinite(v)) v else error.Usage;
}

fn count(comptime T: type, s: []const u8) !T {
    return std.fmt.parseInt(T, s, 10) catch error.Usage;
}

/// SDL keycodes (`SDLK_*`) for the keys `key NAME` sends as raw key events: the ones `app.Key` has no name for, which the
/// host delivers as editing keys. F1 to F12 and F13 to F24 are `f1` ... `f24`, in any case.
const raw_keys = [_]struct { name: []const u8, code: u32 }{
    .{ .name = "up", .code = 0x40000052 },
    .{ .name = "down", .code = 0x40000051 },
    .{ .name = "pageup", .code = 0x4000004b },
    .{ .name = "pagedown", .code = 0x4000004e },
    .{ .name = "insert", .code = 0x40000049 },
    .{ .name = "tab", .code = 0x09 },
    .{ .name = "space", .code = 0x20 },
};

fn rawKeyCode(name: []const u8) ?u32 {
    if (name.len >= 2 and (name[0] == 'f' or name[0] == 'F')) fkey: {
        const n = std.fmt.parseInt(u8, name[1..], 10) catch break :fkey;
        if (n >= 1 and n <= 12) return @as(u32, 0x4000003a) + (n - 1);
        if (n >= 13 and n <= 24) return @as(u32, 0x40000068) + (n - 13);
    }
    for (raw_keys) |k| if (std.ascii.eqlIgnoreCase(k.name, name)) return k.code;
    return null;
}

/// The key name of a `key` command: its one argument that is not a flag.
fn keyArg(argv: []const []const u8) ?[]const u8 {
    for (argv) |arg| if (!std.mem.startsWith(u8, arg, "--")) return arg;
    return null;
}

/// A node path, or two numbers as `X,Y`.
fn writeTarget(w: *Io.Writer, a: []const u8, b: ?[]const u8) !void {
    if (b) |y| {
        try w.print("{{\"x\":{d},\"y\":{d}}}", .{ try number(a), try number(y) });
    } else if (std.mem.indexOfScalar(u8, a, ',')) |comma| {
        const x = a[0..comma];
        const y = a[comma + 1 ..];
        const fx = number(x) catch null;
        const fy = number(y) catch null;
        if (fx != null and fy != null)
            try w.print("{{\"x\":{d},\"y\":{d}}}", .{ fx.?, fy.? })
        else {
            try w.writeAll("{\"path\":");
            try jsonString(w, a);
            try w.writeByte('}');
        }
    } else {
        try w.writeAll("{\"path\":");
        try jsonString(w, a);
        try w.writeByte('}');
    }
}

fn joinWords(arena: std.mem.Allocator, words: []const []const u8) ![]const u8 {
    return std.mem.join(arena, " ", words);
}

/// Writes the request without its id and token, which `exchange` adds: `{"cmd":...}`.
/// What a command may take beyond an ordinary reply's wait: frames or seconds of the game's own time, or no known bound.
const Wait = struct { frames: u64 = 0, seconds: f64 = 0, unbounded: bool = false };

/// `ui clip list | play NAME | seek NAME SECONDS` as the live `clip` command.
fn uiRequest(arena: std.mem.Allocator, argv: []const []const u8, w: *Io.Writer) !void {
    const eql = std.mem.eql;
    if (argv.len < 2 or !eql(u8, argv[0], "clip")) return error.Usage;
    const action = argv[1];
    const play = eql(u8, action, "play");
    var a = try Args.init(arena, argv[2..]);
    const on = try a.option("--on");
    var at: ?[]const u8 = if (play) try a.option("--at") else null;
    const speed: ?[]const u8 = if (play) try a.option("--speed") else null;
    const rest = a.rest();
    if (eql(u8, action, "list")) {
        if (rest.len != 0) return error.Usage;
    } else if (play) {
        if (rest.len != 1) return error.Usage;
    } else if (eql(u8, action, "seek")) {
        if (rest.len != 2) return error.Usage;
        at = rest[1];
    } else return error.Usage;
    try w.writeAll("{\"cmd\":\"clip\",\"action\":");
    try jsonString(w, action);
    if (rest.len > 0) {
        try w.writeAll(",\"name\":");
        try jsonString(w, rest[0]);
    }
    if (at) |text| try w.print(",\"seconds\":{d}", .{try number(text)});
    if (speed) |text| try w.print(",\"speed\":{d}", .{try number(text)});
    if (on) |path| {
        try w.writeAll(",\"path\":");
        try jsonString(w, path);
    }
    try w.writeByte('}');
}

fn buildRequest(arena: std.mem.Allocator, io: Io, name: []const u8, argv: []const []const u8, w: *Io.Writer, save_to: *?[]const u8, wait: *Wait) !void {
    if (std.mem.eql(u8, name, "set")) {
        if (argv.len < 2 or argv[0].len == 0 or std.mem.indexOfAny(u8, argv[0], " \t\r\n") != null)
            return error.Usage;
        var args: [3][]const u8 = .{ "tune.set", argv[0], try joinWords(arena, argv[1..]) };
        return buildRequest(arena, io, "call", &args, w, save_to, wait);
    }
    if (std.mem.eql(u8, name, "fresh")) {
        if (argv.len != 0) return error.Usage;
        var args: [1][]const u8 = .{"engine.fresh"};
        return buildRequest(arena, io, "call", &args, w, save_to, wait);
    }
    if (std.mem.eql(u8, name, "gallery")) {
        if (try galleryCall(arena, argv, w, wait)) |call| {
            var args: [3][]const u8 = .{ call.action, "--json", call.json };
            return buildRequest(arena, io, "call", &args, w, save_to, wait);
        }
        return;
    }
    if (std.mem.eql(u8, name, "mark")) {
        var json: Io.Writer.Allocating = .init(arena);
        try json.writer.writeAll("{\"note\":");
        try jsonString(&json.writer, try joinWords(arena, argv));
        try json.writer.writeByte('}');
        var args: [3][]const u8 = .{ "playtest.mark", "--json", json.written() };
        return buildRequest(arena, io, "call", &args, w, save_to, wait);
    }
    if (std.mem.eql(u8, name, "bookmark")) {
        const op: []const u8 = if (argv.len == 0) "list" else argv[0];
        if (argv.len > 2 or !(std.mem.eql(u8, op, "list") or std.mem.eql(u8, op, "save") or std.mem.eql(u8, op, "jump") or std.mem.eql(u8, op, "delete"))) return error.Usage;
        if ((std.mem.eql(u8, op, "jump") or std.mem.eql(u8, op, "delete")) and argv.len != 2) return error.Usage;
        if (std.mem.eql(u8, op, "list") and argv.len > 1) return error.Usage;
        var json: Io.Writer.Allocating = .init(arena);
        try json.writer.writeAll("{\"op\":");
        try jsonString(&json.writer, op);
        if (argv.len == 2) {
            try json.writer.writeAll(",\"name\":");
            try jsonString(&json.writer, argv[1]);
        }
        try json.writer.writeByte('}');
        var args: [3][]const u8 = .{ "playtest.bookmark", "--json", json.written() };
        return buildRequest(arena, io, "call", &args, w, save_to, wait);
    }
    if (try historyCall(arena, name, argv)) |call| {
        var args: [3][]const u8 = .{ call.action, "--json", call.json };
        return buildRequest(arena, io, "call", &args, w, save_to, wait);
    }
    const eql = std.mem.eql;
    if (eql(u8, name, "pad")) {
        if (argv.len == 0) return error.Usage;
        const sub: []const u8 = if (eql(u8, argv[0], "connect")) "pad-connect" else if (eql(u8, argv[0], "disconnect")) "pad-disconnect" else if (eql(u8, argv[0], "button")) "pad-button" else if (eql(u8, argv[0], "axis")) "pad-axis" else return error.Usage;
        return buildRequest(arena, io, sub, argv[1..], w, save_to, wait);
    }
    if (eql(u8, name, "finger")) {
        if (argv.len == 0) return error.Usage;
        const sub: []const u8 = if (eql(u8, argv[0], "down")) "finger-down" else if (eql(u8, argv[0], "move")) "finger-move" else if (eql(u8, argv[0], "up")) "finger-up" else if (eql(u8, argv[0], "cancel")) "finger-cancel" else return error.Usage;
        return buildRequest(arena, io, sub, argv[1..], w, save_to, wait);
    }
    if (eql(u8, name, "ui")) return uiRequest(arena, argv, w);
    var a = try Args.init(arena, argv);
    if (eql(u8, name, "raw")) {
        if (argv.len != 1) return error.Usage;
        try w.writeAll(argv[0]);
        return;
    }
    const cmd: []const u8 = if (eql(u8, name, "finger-down")) "finger_down" else if (eql(u8, name, "finger-move")) "finger_move" else if (eql(u8, name, "finger-up")) "finger_up" else if (eql(u8, name, "finger-cancel")) "finger_cancel" else if (eql(u8, name, "long-press")) "long_press" else if (eql(u8, name, "key-raw") or (eql(u8, name, "key") and rawKeyCode(keyArg(argv) orelse "") != null)) "key_raw" else if (eql(u8, name, "wait-frames")) "wait_frames" else if (eql(u8, name, "wait-seconds")) "wait_seconds" else if (eql(u8, name, "wait-until")) "wait_until" else if (eql(u8, name, "pad-connect")) "pad_connect" else if (eql(u8, name, "pad-disconnect")) "pad_disconnect" else if (eql(u8, name, "pad-button")) "pad_button" else if (eql(u8, name, "pad-axis")) "pad_axis" else if (eql(u8, name, "help")) "commands" else if (eql(u8, name, "world")) "call" else if (eql(u8, name, "zones") or eql(u8, name, "spikes") or eql(u8, name, "capture") or eql(u8, name, "capture-spike")) "profile" else name;
    try w.print("{{\"cmd\":\"{s}\"", .{cmd});
    if (eql(u8, name, "tap") or eql(u8, name, "long-press")) {
        const frames = try a.option("--frames");
        const r = a.rest();
        if (r.len < 1 or r.len > 2) return error.Usage;
        try w.writeAll(",\"target\":");
        try writeTarget(w, r[0], if (r.len == 2) r[1] else null);
        if (frames) |f| try w.print(",\"frames\":{d}", .{try count(u32, f)});
        if (eql(u8, name, "long-press")) wait.frames = if (frames) |f| try count(u32, f) else 30;
    } else if (eql(u8, name, "finger-down") or eql(u8, name, "finger-move")) {
        const moving = eql(u8, name, "finger-move");
        const frames = if (moving) try a.option("--frames") else null;
        const r = a.rest();
        if (r.len < 2 or r.len > 3) return error.Usage;
        const finger = try count(u8, r[0]);
        if (finger >= max_fingers) return error.Usage;
        try w.print(",\"finger\":{d},\"target\":", .{finger});
        try writeTarget(w, r[1], if (r.len == 3) r[2] else null);
        if (frames) |f| try w.print(",\"frames\":{d}", .{try count(u32, f)});
        if (moving) wait.frames = if (frames) |f| try count(u32, f) else 1;
    } else if (eql(u8, name, "finger-up") or eql(u8, name, "finger-cancel")) {
        const r = a.rest();
        if (r.len != 1) return error.Usage;
        const finger = try count(u8, r[0]);
        if (finger >= max_fingers) return error.Usage;
        try w.print(",\"finger\":{d}", .{finger});
    } else if (eql(u8, name, "pinch")) {
        const frames = try a.option("--frames");
        const r = a.rest();
        if (r.len != 3) return error.Usage;
        try w.writeAll(",\"center\":");
        try writeTarget(w, r[0], null);
        try w.print(",\"from_distance\":{d},\"to_distance\":{d}", .{ try number(r[1]), try number(r[2]) });
        if (frames) |f| try w.print(",\"frames\":{d}", .{try count(u32, f)});
        wait.frames = if (frames) |f| try count(u32, f) else 10;
    } else if (eql(u8, name, "hover")) {
        const r = a.rest();
        if (r.len < 1 or r.len > 2) return error.Usage;
        try w.writeAll(",\"target\":");
        try writeTarget(w, r[0], if (r.len == 2) r[1] else null);
    } else if (eql(u8, name, "wheel")) {
        const r = a.rest();
        if (r.len != 3) return error.Usage;
        try w.writeAll(",\"target\":");
        try writeTarget(w, r[0], null);
        try w.print(",\"dx\":{d},\"dy\":{d}", .{ try number(r[1]), try number(r[2]) });
    } else if (eql(u8, name, "drag")) {
        const frames = try a.option("--frames");
        const r = a.rest();
        if (r.len != 2) return error.Usage;
        try w.writeAll(",\"from\":");
        try writeTarget(w, r[0], null);
        try w.writeAll(",\"to\":");
        try writeTarget(w, r[1], null);
        if (frames) |f| try w.print(",\"frames\":{d}", .{try count(u32, f)});
        wait.frames = if (frames) |f| try count(u32, f) else 10;
    } else if (eql(u8, name, "key")) {
        const shift = a.flag("--shift");
        const ctrl = a.flag("--ctrl");
        const alt = a.flag("--alt");
        const r = a.rest();
        if (r.len != 1) return error.Usage;
        if (rawKeyCode(r[0])) |code| {
            // SDL_KMOD_LSHIFT, SDL_KMOD_LCTRL, SDL_KMOD_LALT.
            const mod: u16 = (if (shift) @as(u16, 0x0001) else 0) | (if (ctrl) @as(u16, 0x0040) else 0) | (if (alt) @as(u16, 0x0100) else 0);
            try w.print(",\"code\":{d}", .{code});
            if (mod != 0) try w.print(",\"mod\":{d}", .{mod});
        } else {
            try w.writeAll(",\"key\":");
            try jsonString(w, r[0]);
            if (shift) try w.writeAll(",\"shift\":true");
            if (ctrl) try w.writeAll(",\"ctrl\":true");
            if (alt) try w.writeAll(",\"alt\":true");
        }
    } else if (eql(u8, name, "pad-connect") or eql(u8, name, "pad-disconnect")) {
        if (a.rest().len != 0) return error.Usage;
    } else if (eql(u8, name, "pad-button")) {
        const hold = a.flag("--down");
        const release = a.flag("--up");
        const r = a.rest();
        if (r.len != 1 or (hold and release)) return error.Usage;
        try w.writeAll(",\"button\":");
        try jsonString(w, r[0]);
        if (hold) try w.writeAll(",\"down\":true");
        if (release) try w.writeAll(",\"down\":false");
    } else if (eql(u8, name, "pad-axis")) {
        const r = a.rest();
        if (r.len != 2) return error.Usage;
        try w.writeAll(",\"axis\":");
        try jsonString(w, r[0]);
        try w.print(",\"amount\":{d}", .{try number(r[1])});
    } else if (eql(u8, name, "key-raw")) {
        const mod = try a.option("--mod");
        const r = a.rest();
        if (r.len != 1) return error.Usage;
        try w.print(",\"code\":{d}", .{try count(u32, r[0])});
        if (mod) |m| try w.print(",\"mod\":{d}", .{try count(u16, m)});
    } else if (eql(u8, name, "text") or eql(u8, name, "log")) {
        if (argv.len == 0) return error.Usage;
        try w.writeAll(",\"text\":");
        try jsonString(w, try joinWords(arena, argv));
    } else if (eql(u8, name, "wait-frames")) {
        if (argv.len != 1) return error.Usage;
        try w.print(",\"frames\":{d}", .{try count(u32, argv[0])});
        wait.frames = try count(u32, argv[0]);
    } else if (eql(u8, name, "wait-seconds")) {
        if (argv.len != 1) return error.Usage;
        try w.print(",\"seconds\":{d}", .{try number(argv[0])});
        wait.seconds = try number(argv[0]);
    } else if (eql(u8, name, "profile")) {
        const frames = try a.option("--frames");
        const r = a.rest();
        if (r.len == 1 and eql(u8, r[0], "top")) {
            try w.writeAll(",\"action\":\"top\"");
            if (frames) |n| try w.print(",\"frames\":{d}", .{try count(u32, n)});
        } else if (frames) |n| {
            if (r.len != 0) return error.Usage;
            try w.print(",\"frames\":{d}", .{try count(u32, n)});
        } else if (r.len > 1) return error.Usage else if (r.len == 1) {
            const arg = r[0];
            if (std.fmt.parseUnsigned(u32, arg, 10)) |n| {
                try w.print(",\"n\":{d}", .{n});
            } else |_| {
                const action: []const u8 = if (eql(u8, arg, "gpu-sync-on")) "gpu_sync_on" else if (eql(u8, arg, "gpu-sync-off")) "gpu_sync_off" else if (eql(u8, arg, "gpu-split-on")) "gpu_split_on" else if (eql(u8, arg, "gpu-split-off")) "gpu_split_off" else if (eql(u8, arg, "uncap-on")) "uncap_on" else if (eql(u8, arg, "uncap-off")) "uncap_off" else if (eql(u8, arg, "gpu-passes-on")) "gpu_passes_on" else if (eql(u8, arg, "gpu-passes-off")) "gpu_passes_off" else if (eql(u8, arg, "gpu-passes-split-on")) "gpu_passes_split_on" else if (eql(u8, arg, "gpu-passes-split-off")) "gpu_passes_split_off" else arg;
                if (!(eql(u8, action, "show") or eql(u8, action, "hide") or eql(u8, action, "toggle") or eql(u8, action, "gpu_sync_on") or eql(u8, action, "gpu_sync_off") or eql(u8, action, "gpu_split_on") or eql(u8, action, "gpu_split_off") or eql(u8, action, "uncap_on") or eql(u8, action, "uncap_off") or eql(u8, action, "gpu_passes_on") or eql(u8, action, "gpu_passes_off") or eql(u8, action, "gpu_passes_split_on") or eql(u8, action, "gpu_passes_split_off"))) return error.Usage;
                try w.print(",\"action\":\"{s}\"", .{action});
            }
        }
    } else if (eql(u8, name, "zones") or eql(u8, name, "spikes")) {
        const spikes = eql(u8, name, "spikes");
        const frames = if (spikes) try a.option("--frames") else null;
        const threshold = if (spikes) try a.option("--ms") else null;
        if (a.rest().len != 0) return error.Usage;
        try w.print(",\"action\":\"{s}\"", .{name});
        if (frames) |n| try w.print(",\"frames\":{d}", .{try count(u32, n)});
        if (threshold) |raw| {
            const ms = try std.fmt.parseFloat(f64, raw);
            if (!std.math.isFinite(ms) or ms <= 0) return error.Usage;
            try w.print(",\"ms\":{d}", .{ms});
        }
    } else if (eql(u8, name, "capture")) {
        const out = try a.option("--out");
        const r = a.rest();
        if (r.len != 1) return error.Usage;
        const frames = try count(u32, r[0]);
        try w.writeAll(",\"action\":\"capture\"");
        try w.print(",\"frames\":{d}", .{frames});
        if (out) |path| {
            try w.writeAll(",\"out\":");
            try jsonString(w, path);
        }
        wait.frames = frames;
    } else if (eql(u8, name, "capture-spike")) {
        const ms = try a.option("--ms") orelse return error.Usage;
        const before = try a.option("--before");
        const out = try a.option("--out");
        if (a.rest().len != 0) return error.Usage;
        const threshold = try number(ms);
        if (threshold <= 0) return error.Usage;
        try w.writeAll(",\"action\":\"capture\"");
        try w.print(",\"ms\":{d}", .{threshold});
        if (before) |n| try w.print(",\"before\":{d}", .{try count(u32, n)});
        if (out) |path| {
            try w.writeAll(",\"out\":");
            try jsonString(w, path);
        }
        wait.unbounded = true;
    } else if (eql(u8, name, "expect") and isBudget(argv)) {
        const frames = try a.option("--frames");
        const agg = try a.option("--agg");
        const r = a.rest();
        // METRIC OP VALUE, or METRIC<VALUE in one word.
        var parts: [3][]const u8 = undefined;
        if (r.len == 3) parts = .{ r[0], r[1], r[2] } else if (r.len == 1) parts = splitBudget(r[0]) orelse return error.Usage else return error.Usage;
        const op: []const u8 = if (eql(u8, parts[1], "<")) "lt" else if (eql(u8, parts[1], "<=")) "le" else if (eql(u8, parts[1], ">")) "gt" else if (eql(u8, parts[1], ">=")) "ge" else if (eql(u8, parts[1], "==") or eql(u8, parts[1], "=")) "eq" else return error.Usage;
        try w.writeAll(",\"budget\":{\"metric\":");
        try jsonString(w, parts[0]);
        try w.print(",\"op\":\"{s}\",\"value\":{d}", .{ op, try number(parts[2]) });
        if (frames) |f| try w.print(",\"frames\":{d}", .{try count(u32, f)});
        if (agg) |g| {
            if (!(eql(u8, g, "avg") or eql(u8, g, "max") or eql(u8, g, "p95") or eql(u8, g, "last"))) return error.Usage;
            try w.print(",\"agg\":\"{s}\"", .{g});
        }
        try w.writeByte('}');
    } else if (eql(u8, name, "world")) {
        try worldCall(arena, &a, w);
    } else if (eql(u8, name, "wait-until") or eql(u8, name, "expect")) {
        const timeout = try a.option("--timeout-frames");
        const r = a.rest();
        if (r.len < 2) return error.Usage;
        if (eql(u8, r[0], "world")) {
            // world PATH [OP VALUE]: a bare path holds when the bool field is true.
            if (r.len != 2 and r.len != 4) return error.Usage;
            try w.writeAll(",\"world\":");
            try jsonString(w, r[1]);
            if (r.len == 4) {
                try w.writeAll(",\"op\":");
                try jsonString(w, r[2]);
                try w.writeAll(",\"value\":");
                try conditionJson(w, r[3]);
            }
        } else if (eql(u8, r[0], "query")) {
            if (r.len != 2 and r.len != 3) return error.Usage;
            try w.writeAll(",\"query\":");
            try jsonString(w, r[1]);
            if (r.len == 3) {
                try w.writeAll(",\"arg\":");
                try conditionJson(w, r[2]);
            }
        } else {
            const kind = if (eql(u8, r[0], "not-visible")) "not_visible" else if (eql(u8, r[0], "text")) "text_equals" else r[0];
            if (!eql(u8, kind, "visible") and !eql(u8, kind, "hidden") and !eql(u8, kind, "exists") and !eql(u8, kind, "not_visible") and !eql(u8, kind, "text_equals")) return error.Usage;
            try w.print(",\"{s}\":", .{kind});
            if (eql(u8, kind, "text_equals")) {
                if (r.len != 3) return error.Usage;
                try w.writeAll("{\"path\":");
                try jsonString(w, r[1]);
                try w.writeAll(",\"equals\":");
                try jsonString(w, r[2]);
                try w.writeByte('}');
            } else {
                if (r.len != 2) return error.Usage;
                try jsonString(w, r[1]);
            }
        }
        if (timeout) |t| try w.print(",\"timeout_frames\":{d}", .{try count(u32, t)});
        if (eql(u8, name, "wait-until")) wait.frames = if (timeout) |t| try count(u32, t) else 600;
    } else if (eql(u8, name, "shot")) {
        const remote = try a.option("--remote");
        const r = a.rest();
        if (remote != null and r.len != 0 or r.len > 1) return error.Usage;
        if (remote) |p| {
            try w.writeAll(",\"path\":");
            try jsonString(w, p);
        } else if (r.len == 1) save_to.* = r[0];
    } else if (eql(u8, name, "call")) {
        if (argv.len < 1) return error.Usage;
        try w.writeAll(",\"name\":");
        try jsonString(w, argv[0]);
        const words = argv[1..];
        if (words.len != 0 and eql(u8, words[0], "--json")) {
            if (words.len != 2) return error.Usage;
            const raw = words[1];
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return error.Usage;
            if (parsed != .object) return error.Usage;
            try w.writeAll(",\"args\":");
            try jsonString(w, raw);
        } else if (words.len != 0) {
            try w.writeAll(",\"args\":");
            try jsonString(w, try joinWords(arena, words));
        }
    } else if (eql(u8, name, "query")) {
        if (argv.len != 1) return error.Usage;
        try w.writeAll(",\"path\":");
        try jsonString(w, argv[0]);
    } else if (eql(u8, name, "tree")) {
        const depth = try a.option("--depth");
        const r = a.rest();
        if (r.len > 1) return error.Usage;
        if (r.len == 1) {
            try w.writeAll(",\"path\":");
            try jsonString(w, r[0]);
        }
        if (depth) |d| try w.print(",\"depth\":{d}", .{try count(u32, d)});
    } else if (eql(u8, name, "get")) {
        if (argv.len != 1) return error.Usage;
        try w.writeAll(",\"name\":");
        try jsonString(w, argv[0]);
    } else if (eql(u8, name, "step")) {
        if (argv.len != 1) return error.Usage;
        try w.print(",\"n\":{d}", .{try count(u32, argv[0])});
        wait.frames = try count(u32, argv[0]);
    } else if (eql(u8, name, "speed")) {
        if (argv.len != 1) return error.Usage;
        try w.print(",\"speed\":{d}", .{try number(argv[0])});
    } else if (eql(u8, name, "logs")) {
        if (argv.len > 1) return error.Usage;
        if (argv.len == 1) try w.print(",\"n\":{d}", .{try count(u32, argv[0])});
    } else if (eql(u8, name, "record")) {
        if (argv.len < 1 or argv.len > 2 or (eql(u8, argv[0], "start") != (argv.len == 2))) return error.Usage;
        try w.print(",\"action\":\"{s}\"", .{argv[0]});
        if (argv.len == 2) {
            try w.writeAll(",\"path\":");
            try jsonString(w, argv[1]);
        }
    } else if (eql(u8, name, "run")) {
        if (argv.len != 1) return error.Usage;
        const source = Io.Dir.cwd().readFileAlloc(io, argv[0], arena, .limited(wire.max_line)) catch |failure| {
            std.debug.print("gk-ctl: cannot read {s}: {s} (a script travels in one request of at most {d} bytes)\n", .{ argv[0], @errorName(failure), wire.max_line });
            return error.Usage;
        };
        try w.writeAll(",\"name\":");
        try jsonString(w, argv[0]);
        wait.unbounded = true;
        try w.writeAll(",\"source\":");
        try jsonString(w, source);
    } else if (eql(u8, name, "help")) {
        if (argv.len > 1) return error.Usage;
        if (argv.len == 1) {
            try w.writeAll(",\"name\":");
            try jsonString(w, argv[0]);
        }
    } else if (!(eql(u8, name, "hello") or eql(u8, name, "commands") or eql(u8, name, "pause") or eql(u8, name, "resume") or eql(u8, name, "quit"))) {
        return error.Usage;
    } else if (argv.len != 0) return error.Usage;
    try w.writeByte('}');
}

test "gk-ctl builds profiler query and capture requests" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();

    var read: Io.Writer.Allocating = .init(allocator);
    var save_to: ?[]const u8 = null;
    var wait: Wait = .{};
    try buildRequest(allocator, io, "profile", &.{ "--frames", "90" }, &read.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"frames\":90}", read.written());

    var top: Io.Writer.Allocating = .init(allocator);
    wait = .{};
    try buildRequest(allocator, io, "profile", &.{ "top", "--frames", "120" }, &top.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"top\",\"frames\":120}", top.written());

    var zones: Io.Writer.Allocating = .init(allocator);
    try buildRequest(allocator, io, "zones", &.{}, &zones.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"zones\"}", zones.written());

    var spikes: Io.Writer.Allocating = .init(allocator);
    try buildRequest(allocator, io, "spikes", &.{ "--frames", "45" }, &spikes.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"spikes\",\"frames\":45}", spikes.written());

    var split: Io.Writer.Allocating = .init(allocator);
    try buildRequest(allocator, io, "profile", &.{"gpu-split-on"}, &split.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"gpu_split_on\"}", split.written());

    var passes_split: Io.Writer.Allocating = .init(allocator);
    try buildRequest(allocator, io, "profile", &.{"gpu-passes-split-on"}, &passes_split.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"gpu_passes_split_on\"}", passes_split.written());
    var passes_off: Io.Writer.Allocating = .init(allocator);
    try buildRequest(allocator, io, "profile", &.{"gpu-passes-off"}, &passes_off.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"gpu_passes_off\"}", passes_off.written());

    // `gpu` alone is `get gpu`.
    const gpu_alias = dispatchProfile("gpu", &.{});
    try std.testing.expectEqualStrings("get", gpu_alias.name);
    try std.testing.expectEqual(@as(usize, 1), gpu_alias.args.len);
    try std.testing.expectEqualStrings("gpu", gpu_alias.args[0]);

    var count_capture: Io.Writer.Allocating = .init(allocator);
    wait = .{};
    try buildRequest(allocator, io, "capture", &.{ "120", "--out", "battle.gkprof" }, &count_capture.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":120,\"out\":\"battle.gkprof\"}", count_capture.written());
    try std.testing.expectEqual(@as(u64, 120), wait.frames);

    var spike: Io.Writer.Allocating = .init(allocator);
    wait = .{};
    try buildRequest(allocator, io, "capture-spike", &.{ "--ms", "19.5", "--before", "32", "--out", "spike.gkprof" }, &spike.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"capture\",\"ms\":19.5,\"before\":32,\"out\":\"spike.gkprof\"}", spike.written());
    try std.testing.expect(wait.unbounded);
}

test "gk-ctl dispatches profiler subcommands before building requests" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    const dispatched = dispatchProfile("profile", &.{ "capture", "120", "--out", "horde.gkprof" });
    try std.testing.expectEqualStrings("capture", dispatched.name);
    var request: Io.Writer.Allocating = .init(allocator);
    var save_to: ?[]const u8 = null;
    var wait: Wait = .{};
    try buildRequest(allocator, io, dispatched.name, dispatched.args, &request.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":120,\"out\":\"horde.gkprof\"}", request.written());

    const zones = dispatchProfile("profile", &.{"zones"});
    try std.testing.expectEqualStrings("zones", zones.name);
    var query: Io.Writer.Allocating = .init(allocator);
    try buildRequest(allocator, io, zones.name, zones.args, &query.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"zones\"}", query.written());

    const spike_alias = dispatchProfile("capture", &.{ "spike", "--ms", "19.5", "--before", "32" });
    try std.testing.expectEqualStrings("capture-spike", spike_alias.name);
    var spike: Io.Writer.Allocating = .init(allocator);
    try buildRequest(allocator, io, spike_alias.name, spike_alias.args, &spike.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"profile\",\"action\":\"capture\",\"ms\":19.5,\"before\":32}", spike.written());
}

// push

/// Raw bytes per `push` chunk; the game accepts at most 32 KiB, and the base64 text must fit one request line.
const push_chunk = 32 * 1024;

fn pushCommand(arena: std.mem.Allocator, io: Io, dir: []const u8, game: ?[]const u8, pid: ?u32, port: ?u16, token: ?[]const u8, timeout_s: u32, argv: []const []const u8) !u8 {
    var a = try Args.init(arena, argv);
    const as = try a.option("--name");
    const r = a.rest();
    if (r.len != 1) return error.Usage;
    const bytes = Io.Dir.cwd().readFileAlloc(io, r[0], arena, .limited(256 * 1024 * 1024)) catch |failure| {
        std.debug.print("gk-ctl: cannot read {s}: {s}\n", .{ r[0], @errorName(failure) });
        return error.Usage;
    };
    const file_name = as orelse std.fs.path.basename(r[0]);
    if (port != null and token != null) {
        const target: Target = .{ .addr = .{ .ip4 = .loopback(port.?) }, .token = token.? };
        return pushTo(arena, io, target, file_name, bytes, timeout_s) catch |failure| return connectionFailed(failure);
    }
    for (try candidates(arena, io, dir, game, pid)) |target| {
        return pushTo(arena, io, target, file_name, bytes, timeout_s) catch |failure| switch (failure) {
            error.AuthFailed, error.ConnectionRefused, error.Timeout, error.HostUnreachable, error.NetworkUnreachable, error.ConnectionResetByPeer, error.EndOfStream => continue,
            else => return connectionFailed(failure),
        };
    }
    std.debug.print("gk-ctl: no running game found in {s}/gk-ctl (start it with --gk-listen; --dir is its --gk-out)\n", .{dir});
    return 3;
}

/// Uploads `bytes` as asset pack `name` over one connection: `begin`, in-order `chunk`s, `end` with the content hash. The
/// last reply (the game's verdict, which says the pack is queued for its next frame) is printed.
fn pushTo(arena: std.mem.Allocator, io: Io, target: Target, name: []const u8, bytes: []const u8, timeout_s: u32) !u8 {
    const stream = try target.addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    setTimeouts(stream, timeout_s);
    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    const rbuf = try arena.alloc(u8, 64 * 1024);
    var reader = stream.reader(io, rbuf);
    const w = &writer.interface;

    try w.print("{{\"id\":1,\"token\":\"{s}\",\"cmd\":\"push\",\"action\":\"begin\",\"name\":", .{target.token});
    try jsonString(w, name);
    try w.print(",\"size\":{d}}}\n", .{bytes.len});
    try w.flush();
    var got = try readReply(arena, &reader.interface, timeout_s);
    var parsed = got.reply orelse return badReply();
    if (!parsed.ok) return finish(io, got.line, parsed, null, arena);

    const encoder = std.base64.standard.Encoder;
    var offset: usize = 0;
    var id: u32 = 2;
    while (offset < bytes.len) : (id += 1) {
        const piece = bytes[offset..@min(offset + push_chunk, bytes.len)];
        const text = try arena.alloc(u8, encoder.calcSize(piece.len));
        _ = encoder.encode(text, piece);
        try w.print("{{\"id\":{d},\"cmd\":\"push\",\"action\":\"chunk\",\"offset\":{d},\"data\":\"{s}\"}}\n", .{ id, offset, text });
        try w.flush();
        got = try readReply(arena, &reader.interface, timeout_s);
        parsed = got.reply orelse return badReply();
        if (!parsed.ok) return finish(io, got.line, parsed, null, arena);
        offset += piece.len;
    }
    try w.print("{{\"id\":{d},\"cmd\":\"push\",\"action\":\"end\",\"hash\":\"{x:0>16}\"}}\n", .{ id, std.hash.XxHash3.hash(0, bytes) });
    try w.flush();
    got = try readReply(arena, &reader.interface, timeout_s);
    parsed = got.reply orelse return badReply();
    return finish(io, got.line, parsed, null, arena);
}

/// An `expect` that names none of the node conditions is a budget.
fn isBudget(argv: []const []const u8) bool {
    if (argv.len != 0 and (std.mem.eql(u8, argv[0], "world") or std.mem.eql(u8, argv[0], "query"))) return false;
    for (argv) |word| {
        for ([_][]const u8{ "visible", "not-visible", "hidden", "exists", "text" }) |kind| if (std.mem.eql(u8, word, kind)) return false;
    }
    return argv.len != 0;
}

/// "frame_ms<16.6" into its metric, operator and value.
fn splitBudget(word: []const u8) ?[3][]const u8 {
    const at = std.mem.indexOfAny(u8, word, "<>=") orelse return null;
    var end = at + 1;
    if (end < word.len and word[end] == '=') end += 1;
    if (at == 0 or end >= word.len) return null;
    return .{ word[0..at], word[at..end], word[end..] };
}

// Talking to the game

/// Sends `request` (`{"cmd":...}`) with an id and the token, prints the reply and returns the exit code. A `shot`
/// reply is decoded into `save_to` instead of printed. A reply may take `timeout_s` seconds, plus what `wait` needs
/// at the game's frame rate, which a `hello` first tells.
fn exchange(arena: std.mem.Allocator, io: Io, target: Target, request: []const u8, save_to: ?[]const u8, timeout_s: u32, wait: Wait) !u8 {
    if (request.len < 2 or request[0] != '{') {
        std.debug.print("gk-ctl: a raw request is a JSON object\n", .{});
        return 1;
    }
    const stream = try target.addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    setTimeouts(stream, timeout_s);
    var wbuf: [1024]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    const rbuf = try arena.alloc(u8, 64 * 1024);
    var reader = stream.reader(io, rbuf);

    // The first message of a connection carries the token, later ones need not.
    var seconds = timeout_s;
    if (wait.frames != 0 or wait.seconds != 0) {
        try writer.interface.print("{{\"id\":0,\"token\":\"{s}\",\"cmd\":\"hello\"}}\n", .{target.token});
        try writer.interface.flush();
        const hello = try readReply(arena, &reader.interface, timeout_s);
        if (hello.reply) |h| {
            if (!h.ok) return finish(io, hello.line, h, null, arena);
            const hz: f64 = @floatFromInt(@max(h.hz orelse 60, 1));
            const extra = wait.seconds + @as(f64, @floatFromInt(wait.frames)) / hz;
            seconds = timeout_s +| @as(u32, @intFromFloat(@min(@ceil(extra), 1e9)));
            setTimeouts(stream, seconds);
        } else return badReply();
        try writer.interface.writeAll("{\"id\":1,");
    } else {
        try writer.interface.print("{{\"id\":1,\"token\":\"{s}\",", .{target.token});
    }
    try writer.interface.writeAll(request[1..]);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();

    const got = try readReply(arena, &reader.interface, seconds);
    const parsed = got.reply orelse return badReply();
    return finish(io, got.line, parsed, save_to, arena);
}

const Reply = struct {
    ok: bool = false,
    png_base64: ?[]const u8 = null,
    bytes: ?u64 = null,
    @"error": ?[]const u8 = null,
    code: ?[]const u8 = null,
    hint: ?[]const u8 = null,
    hz: ?u32 = null,
};

fn badReply() u8 {
    std.debug.print("gk-ctl: the game sent something that is not a reply\n", .{});
    return 2;
}

/// The longest reply line read: the base64 of the host's largest returned shot (64 MiB of PNG) plus its envelope. A line
/// grows in the arena as it arrives, so only a shot ever takes more than the read buffer.
const max_reply = 96 * 1024 * 1024;

fn readReply(arena: std.mem.Allocator, reader: *Io.Reader, waited_s: u32) !struct { line: []const u8, reply: ?Reply } {
    var text: Io.Writer.Allocating = .init(arena);
    _ = reader.streamDelimiterLimit(&text.writer, '\n', .limited(max_reply)) catch |failure| switch (failure) {
        error.ReadFailed => {
            std.debug.print("gk-ctl: no reply within {d} s (raise --timeout)\n", .{waited_s});
            return error.NoReply;
        },
        error.StreamTooLong => {
            std.debug.print("gk-ctl: the reply is longer than {d} bytes\n", .{max_reply});
            return failure;
        },
        error.WriteFailed => return error.OutOfMemory,
    };
    const line = text.written();
    // The delimiter is next, unless the game closed the connection first.
    _ = reader.takeByte() catch |failure| switch (failure) {
        error.EndOfStream => if (line.len == 0) return error.EndOfStream,
        error.ReadFailed => {
            std.debug.print("gk-ctl: no reply within {d} s (raise --timeout)\n", .{waited_s});
            return error.NoReply;
        },
    };
    return .{ .line = line, .reply = std.json.parseFromSliceLeaky(Reply, arena, line, .{ .ignore_unknown_fields = true }) catch null };
}

test "a reply line of a 4K shot (tens of MiB) is read whole, the next one after it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const shot = try allocator.alloc(u8, 24 * 1024 * 1024);
    @memset(shot, 'A');
    const wire_text = try std.fmt.allocPrint(allocator, "{{\"id\":1,\"ok\":true,\"png_base64\":\"{s}\"}}\n{{\"ok\":false}}\n", .{shot});
    var source: Io.Reader = .fixed(wire_text);
    const first = try readReply(allocator, &source, 1);
    try std.testing.expectEqual(shot.len, first.reply.?.png_base64.?.len);
    try std.testing.expect(first.reply.?.ok);
    const second = try readReply(allocator, &source, 1);
    try std.testing.expect(!second.reply.?.ok);
    try std.testing.expectError(error.EndOfStream, readReply(allocator, &source, 1));
}

/// Prints the reply (or saves its shot) and gives the exit code; a token the game refuses is an error to the caller.
fn finish(io: Io, line: []const u8, parsed: Reply, save_to: ?[]const u8, arena: std.mem.Allocator) !u8 {
    // This game does not take our token (an older run's file, or another game): let the caller try the next one.
    if (!parsed.ok) {
        if (parsed.code) |code| if (std.mem.eql(u8, code, @tagName(wire.Code.unauthorized))) return error.AuthFailed;
        if (parsed.code) |code| std.debug.print("gk-ctl: {s}\n", .{code});
        if (parsed.hint) |hint| std.debug.print("gk-ctl: {s}\n", .{hint});
    }
    if (save_to) |file| if (parsed.ok) {
        const decoder = std.base64.standard.Decoder;
        const encoded = parsed.png_base64 orelse return error.NoShot;
        const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(encoded));
        try decoder.decode(bytes, encoded);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = bytes });
        try print(io, "{{\"ok\":true,\"path\":{f},\"bytes\":{d}}}\n", .{ std.json.fmt(file, .{}), bytes.len });
        return 0;
    };
    try print(io, "{s}\n", .{line});
    return if (parsed.ok) 0 else 2;
}

/// Whether a process exists; a file left by a crashed game names one that does not. Where it cannot be told, yes.
fn pidAlive(pid: u32) bool {
    switch (builtin.os.tag) {
        .windows, .wasi => return true,
        .linux => if (!builtin.link_libc) {
            const e = std.os.linux.errno(std.os.linux.kill(@intCast(pid), @fromBackingInt(@intCast(0))));
            return e == .SUCCESS or e == .PERM;
        },
        else => {},
    }
    return std.c.kill(@intCast(pid), @fromBackingInt(@intCast(0))) == 0 or std.c._errno().* == @backingInt(std.c.E.PERM);
}

extern "ws2_32" fn setsockopt(s: Io.net.Socket.Handle, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;

/// A reply that does not come, or a game that does not read, ends in an error after `seconds` instead of a hang.
fn setTimeouts(stream: Io.net.Stream, seconds: u32) void {
    const handle = stream.socket.handle;
    switch (builtin.os.tag) {
        .windows => {
            // std declares no setsockopt for Winsock. The values are winsock2.h's SOL_SOCKET, SO_SNDTIMEO, SO_RCVTIMEO.
            const ms: u32 = seconds *| 1000;
            inline for (.{ 0x1005, 0x1006 }) |option|
                _ = setsockopt(handle, 0xffff, option, @ptrCast(&ms), @sizeOf(u32));
        },
        .linux => if (!builtin.link_libc) {
            const linux = std.os.linux;
            const tv: linux.timeval = .{ .sec = seconds, .usec = 0 };
            inline for (.{ linux.SO.RCVTIMEO, linux.SO.SNDTIMEO }) |option|
                _ = linux.setsockopt(handle, linux.SOL.SOCKET, option, @ptrCast(&tv), @sizeOf(linux.timeval));
            return;
        } else setLibc(handle, seconds),
        else => setLibc(handle, seconds),
    }
}

fn setLibc(handle: anytype, seconds: u32) void {
    const tv: std.c.timeval = .{ .sec = seconds, .usec = 0 };
    inline for (.{ std.c.SO.RCVTIMEO, std.c.SO.SNDTIMEO }) |option|
        _ = std.c.setsockopt(handle, std.c.SOL.SOCKET, option, &tv, @sizeOf(std.c.timeval));
}

fn print(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var stdout = Io.File.stdout().writer(io, &out_buf);
    try stdout.interface.print(fmt, args);
    try stdout.interface.flush();
}

/// Games whose discovery file reads, newest first, filtered by name or pid.
fn candidates(arena: std.mem.Allocator, io: Io, dir: []const u8, game: ?[]const u8, pid: ?u32) ![]const Target {
    const Found = struct { time: i96, target: Target };
    var found: std.ArrayList(Found) = .empty;
    const path = try std.fmt.allocPrint(arena, "{s}/gk-ctl", .{dir});
    var d = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zon")) continue;
        const text = d.readFileAllocOptions(io, entry.name, arena, .limited(8192), .of(u8), 0) catch continue;
        const info = wire.parseDiscovery(arena, arena, text) catch continue;
        if (pid) |p| if (info.pid != p) continue;
        if (!pidAlive(info.pid)) continue;
        if (game) |g| if (!std.mem.eql(u8, g, info.name) and !std.mem.startsWith(u8, entry.name, g)) continue;
        const stat = d.statFile(io, entry.name, .{}) catch continue;
        try found.append(arena, .{ .time = stat.mtime.nanoseconds, .target = .{ .addr = .{ .ip4 = .loopback(info.port) }, .token = info.token } });
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn newer(_: void, a: Found, b: Found) bool {
            return a.time > b.time;
        }
    }.newer);
    const targets = try arena.alloc(Target, found.items.len);
    for (targets, found.items) |*t, f| t.* = f.target;
    return targets;
}

fn waitReady(arena: std.mem.Allocator, io: Io, dir: []const u8, game: ?[]const u8, pid: ?u32, port: ?u16, token: ?[]const u8, seconds: u32, adb_package: ?[]const u8) !u8 {
    const hello = "{\"cmd\":\"hello\"}";
    var attempt: u32 = 0;
    // Bounded by elapsed time: one adb attempt runs several adb commands, so counting polls would stretch the wait.
    const started = std.Io.Clock.awake.now(io).nanoseconds;
    const limit_ns = @as(i96, seconds) * std.time.ns_per_s;
    while (attempt == 0 or std.Io.Clock.awake.now(io).nanoseconds - started < limit_ns) : (attempt += 1) {
        if (attempt != 0) try io.sleep(.fromMilliseconds(if (adb_package != null) adb_poll_ms else 100), .awake);
        if (adb_package) |package| {
            const found = adbConnect(arena, io, package, game, pid) catch |failure| return adbFailed(failure);
            if (found) |forwarded| {
                defer adbRemoveForward(arena, io, forwarded.local_port);
                const target: Target = .{ .addr = .{ .ip4 = .loopback(forwarded.local_port) }, .token = forwarded.token };
                if (exchange(arena, io, target, hello, null, 10, .{})) |code| return code else |_| {}
            }
            continue;
        }
        if (port != null and token != null) {
            const target: Target = .{ .addr = .{ .ip4 = .loopback(port.?) }, .token = token.? };
            if (exchange(arena, io, target, hello, null, 10, .{})) |code| return code else |_| continue;
        }
        for (try candidates(arena, io, dir, game, pid)) |target| {
            if (exchange(arena, io, target, hello, null, 10, .{})) |code| return code else |_| {}
        }
    }
    if (adb_package) |package| {
        std.debug.print("gk-ctl: no game answered within {d} s over adb ({s})\n", .{ seconds, package });
        if (adb_note.len != 0) std.debug.print("gk-ctl: adb said: {s}\n", .{adb_note});
        return 3;
    }
    std.debug.print("gk-ctl: no game answered within {d} s (is it running with --gk-listen? --dir is its --gk-out)\n", .{seconds});
    return 3;
}

// Android over adb (docs/host.md "Android dev loop"). The adb argument lists below are fixed words plus a validated package, a
// validated file name and numbers: adb joins them into one command line for the device's shell, so nothing the user typed that
// fails validation ever reaches it.

/// Between polls of `wait-ready` over adb: each poll is a few adb round trips, so it is slower than the local one.
const adb_poll_ms = 500;

const AdbSession = struct { local_port: u16, token: []const u8 };

/// What the last failing adb command said, for the message when no game was found.
var adb_note: []const u8 = "";

/// A Java package name: two or more `[A-Za-z][A-Za-z0-9_]*` segments.
fn validPackage(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    var segments: usize = 0;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |segment| : (segments += 1) {
        if (segment.len == 0 or !std.ascii.isAlphabetic(segment[0])) return false;
        for (segment[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return segments >= 2;
}

/// `dev.gabkit.*` (GabKit's own demos), or any valid package when the caller says it is the game's own id.
fn adbAllowed(package: []const u8, own: bool) bool {
    return validPackage(package) and (own or std.mem.startsWith(u8, package, "dev.gabkit."));
}

/// A discovery file name: `[A-Za-z0-9._-]+\.zon`. Anything else in the directory is ignored.
fn validDiscoveryName(name: []const u8) bool {
    const suffix = ".zon";
    if (name.len <= suffix.len or name.len > 128 or !std.mem.endsWith(u8, name, suffix)) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    return true;
}

/// The pids of `pidof`'s output: decimal numbers separated by whitespace.
fn parsePids(arena: std.mem.Allocator, text: []const u8) ![]const u32 {
    var pids: std.ArrayList(u32) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |word| try pids.append(arena, std.fmt.parseInt(u32, word, 10) catch continue);
    return pids.items;
}

/// The local port `adb forward tcp:0 tcp:N` prints.
fn parseForwardPort(text: []const u8) ?u16 {
    const port = std.fmt.parseInt(u16, std.mem.trim(u8, text, " \t\r\n"), 10) catch return null;
    return if (port == 0) null else port;
}

/// `$ANDROID_SERIAL`, which adb itself honours; null when unset.
var android_serial: ?[]const u8 = null;

/// Local ports of the forwards `adb forward --list` shows from device `serial` to `tcp:<remote_port>`: lines of
/// `<serial> tcp:<local> tcp:<remote>`. Other devices' forwards and a different port's are left alone.
fn parseStaleForwards(arena: std.mem.Allocator, list: []const u8, serial: []const u8, remote_port: u16) ![]const u16 {
    var found: std.ArrayList(u16) = .empty;
    const want = try std.fmt.allocPrint(arena, "tcp:{d}", .{remote_port});
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const line_serial = fields.next() orelse continue;
        if (!std.mem.eql(u8, line_serial, serial)) continue;
        const local = fields.next() orelse continue;
        const remote = fields.next() orelse continue;
        if (fields.next() != null or !std.mem.eql(u8, remote, want) or !std.mem.startsWith(u8, local, "tcp:")) continue;
        const port = std.fmt.parseInt(u16, local["tcp:".len..], 10) catch continue;
        if (port != 0) try found.append(arena, port);
    }
    return found.items;
}

fn adbListArgv(arena: std.mem.Allocator, package: []const u8) ![]const []const u8 {
    // `-1`: without a terminal, toybox `ls` on some devices (Xiaomi, Android 16) prints several names on one line.
    return arena.dupe([]const u8, &.{ "adb", "exec-out", "run-as", package, "ls", "-1t", "files/gk-ctl" });
}

fn adbCatArgv(arena: std.mem.Allocator, package: []const u8, file: []const u8) ![]const []const u8 {
    return arena.dupe([]const u8, &.{ "adb", "exec-out", "run-as", package, "cat", try std.fmt.allocPrint(arena, "files/gk-ctl/{s}", .{file}) });
}

fn adbPidofArgv(arena: std.mem.Allocator, package: []const u8) ![]const []const u8 {
    return arena.dupe([]const u8, &.{ "adb", "shell", "pidof", package });
}

/// Loopback only: `adb forward` binds 127.0.0.1 unless `-a` is given, which gk-ctl never passes.
fn adbForwardArgv(arena: std.mem.Allocator, remote_port: u16) ![]const []const u8 {
    return arena.dupe([]const u8, &.{ "adb", "forward", "tcp:0", try std.fmt.allocPrint(arena, "tcp:{d}", .{remote_port}) });
}

fn adbRemoveArgv(arena: std.mem.Allocator, local_port: u16) ![]const []const u8 {
    return arena.dupe([]const u8, &.{ "adb", "forward", "--remove", try std.fmt.allocPrint(arena, "tcp:{d}", .{local_port}) });
}

/// Runs one adb command; its stdout when it exits 0, else null with `adb_note` set to what it said.
fn adbOutput(arena: std.mem.Allocator, io: Io, argv: []const []const u8) !?[]const u8 {
    const result = std.process.run(arena, io, .{ .argv = argv }) catch |failure| {
        std.debug.print("gk-ctl: cannot run adb: {s} (is adb on PATH?)\n", .{@errorName(failure)});
        return error.AdbUnavailable;
    };
    switch (result.term) {
        .exited => |code| if (code == 0) return result.stdout,
        else => {},
    }
    const said = std.mem.trim(u8, if (result.stderr.len != 0) result.stderr else result.stdout, " \t\r\n");
    if (said.len != 0) adb_note = said[0..@min(said.len, 300)];
    return null;
}

/// Finds the newest live game of `package` through its discovery file in the app's `files/gk-ctl` (read with `run-as`, so the build
/// must be debuggable), then forwards its port to a free local one. Null when there is none.
fn adbConnect(arena: std.mem.Allocator, io: Io, package: []const u8, game: ?[]const u8, pid: ?u32) !?AdbSession {
    const listing = try adbOutput(arena, io, try adbListArgv(arena, package)) orelse return null;
    const running = try adbOutput(arena, io, try adbPidofArgv(arena, package)) orelse return null;
    const pids = try parsePids(arena, running);
    var names = std.mem.tokenizeAny(u8, listing, " \t\r\n");
    while (names.next()) |file| {
        if (!validDiscoveryName(file)) continue;
        const text = try adbOutput(arena, io, try adbCatArgv(arena, package, file)) orelse continue;
        if (text.len > 8192) continue;
        const info = wire.parseDiscovery(arena, arena, try arena.dupeSentinel(u8, text, 0)) catch continue;
        if (pid) |p| if (info.pid != p) continue;
        if (game) |g| if (!std.mem.eql(u8, g, info.name) and !std.mem.startsWith(u8, file, g)) continue;
        if (std.mem.indexOfScalar(u32, pids, info.pid) == null) continue;
        // A gk-ctl killed by SIGINT leaves its forward behind: drop every one to this port before making a new one.
        if (try adbDeviceSerial(arena, io)) |serial| {
            if (try adbOutput(arena, io, &.{ "adb", "forward", "--list" })) |list| {
                for (try parseStaleForwards(arena, list, serial, info.port)) |stale| adbRemoveForward(arena, io, stale);
            }
        }
        const printed = try adbOutput(arena, io, try adbForwardArgv(arena, info.port)) orelse continue;
        const local = parseForwardPort(printed) orelse continue;
        return .{ .local_port = local, .token = info.token };
    }
    return null;
}

/// The serial `adb forward --list` shows for the target device: `$ANDROID_SERIAL`, else `adb get-serialno`. Null when neither is
/// known ("unknown" with no or several devices), in which case no forward is removed.
fn adbDeviceSerial(arena: std.mem.Allocator, io: Io) !?[]const u8 {
    if (android_serial) |serial| if (serial.len != 0) return serial;
    const printed = try adbOutput(arena, io, &.{ "adb", "get-serialno" }) orelse return null;
    const serial = std.mem.trim(u8, printed, " \t\r\n");
    return if (serial.len == 0 or std.mem.eql(u8, serial, "unknown")) null else serial;
}

fn adbRemoveForward(arena: std.mem.Allocator, io: Io, local_port: u16) void {
    const argv = adbRemoveArgv(arena, local_port) catch return;
    _ = adbOutput(arena, io, argv) catch {};
}

fn adbNoGame(package: []const u8) u8 {
    std.debug.print("gk-ctl: no running game of {s} found over adb (start the dev app; the build must be debuggable for run-as)\n", .{package});
    if (adb_note.len != 0) std.debug.print("gk-ctl: adb said: {s}\n", .{adb_note});
    return 3;
}

fn adbFailed(failure: anyerror) u8 {
    if (failure != error.AdbUnavailable) std.debug.print("gk-ctl: adb: {s}\n", .{@errorName(failure)});
    return 3;
}

test "adb package names: Java packages under dev.gabkit, or the game's own with --adb-own" {
    try std.testing.expect(validPackage("dev.gabkit.consumer"));
    try std.testing.expect(validPackage("com.example.game_2"));
    for ([_][]const u8{ "", "dev", "dev..x", ".dev.x", "dev.x.", "1dev.x", "dev.1x", "dev.gabkit x", "dev.x;id", "dev.x$(id)", "dev.x`id`", "dev.x'y", "dev.x\"y", "dev.x|y", "dev.x&y", "dev.x\ny", "dev.x-y", "../x", "dev/x.y" }) |bad|
        try std.testing.expect(!validPackage(bad));
    try std.testing.expect(adbAllowed("dev.gabkit.consumer.sdk", false));
    try std.testing.expect(!adbAllowed("com.example.game", false));
    try std.testing.expect(adbAllowed("com.example.game", true));
    try std.testing.expect(!adbAllowed("com.example.game;id", true));
    try std.testing.expect(!adbAllowed("dev.gabkit", false));
}

test "stale adb forwards of the target device to the game's port are found by their local port" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = "R5CT tcp:41000 tcp:4021\nR5CT tcp:41001 tcp:4022\nR5CT tcp:41002 tcp:40210\nR5CT localabstract:x tcp:4021\n" ++
        "R5CT tcp:0 tcp:4021\nR5CT tcp:41003 tcp:4021\nOTHER tcp:41004 tcp:4021\nR5CT2 tcp:41005 tcp:4021\n\ngarbage\n";
    try std.testing.expectEqualSlices(u16, &.{ 41000, 41003 }, try parseStaleForwards(arena, list, "R5CT", 4021));
    try std.testing.expectEqualSlices(u16, &.{41004}, try parseStaleForwards(arena, list, "OTHER", 4021));
    try std.testing.expectEqual(@as(usize, 0), (try parseStaleForwards(arena, list, "NOPE", 4021)).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseStaleForwards(arena, "", "R5CT", 4021)).len);
}

test "adb discovery file names are plain .zon names" {
    var long_name: [204]u8 = undefined;
    @memset(long_name[0..200], 'a');
    @memcpy(long_name[200..], ".zon");
    try std.testing.expect(validDiscoveryName("GabKit_example-1234.zon"));
    try std.testing.expect(validDiscoveryName("a.b.zon"));
    for ([_][]const u8{ ".zon", "x.zo", "x.zon ", "a b.zon", "a;b.zon", "a/b.zon", "../x.zon", "a$b.zon", "a\nb.zon", "x.zon.sh", "" }) |bad|
        try std.testing.expect(!validDiscoveryName(bad));
    try std.testing.expect(!validDiscoveryName(&long_name));
}

test "adb argument lists keep every word apart and forward loopback only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cat = try adbCatArgv(a, "dev.gabkit.x", "game-1.zon");
    try std.testing.expectEqual(@as(usize, 6), cat.len);
    try std.testing.expectEqualStrings("files/gk-ctl/game-1.zon", cat[5]);
    const list = try adbListArgv(a, "dev.gabkit.x");
    try std.testing.expectEqualStrings("dev.gabkit.x", list[3]);
    try std.testing.expectEqualStrings("-1t", list[5]);
    const forward = try adbForwardArgv(a, 4021);
    try std.testing.expectEqualDeep(&[_][]const u8{ "adb", "forward", "tcp:0", "tcp:4021" }, forward);
    for ([_][]const []const u8{ cat, list, forward, try adbPidofArgv(a, "dev.gabkit.x"), try adbRemoveArgv(a, 5555) }) |argv| {
        for (argv) |word| try std.testing.expect(!std.mem.eql(u8, word, "-a") and !std.mem.startsWith(u8, word, "tcp:*"));
    }
    try std.testing.expectEqualDeep(&[_][]const u8{ "adb", "forward", "--remove", "tcp:5555" }, try adbRemoveArgv(a, 5555));
}

test "adb pidof and forward output parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const pids = try parsePids(arena.allocator(), "1234 5678\n");
    try std.testing.expectEqualSlices(u32, &.{ 1234, 5678 }, pids);
    try std.testing.expectEqual(@as(usize, 0), (try parsePids(arena.allocator(), "")).len);
    try std.testing.expectEqual(@as(?u16, 40123), parseForwardPort("40123\n"));
    try std.testing.expectEqual(@as(?u16, null), parseForwardPort("error: closed"));
    try std.testing.expectEqual(@as(?u16, null), parseForwardPort("0"));
    try std.testing.expectEqual(@as(?u16, null), parseForwardPort("99999"));
}

test "call json accepts only objects and help maps to filtered commands" {
    var test_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    var request: std.Io.Writer.Allocating = .init(arena);
    defer request.deinit();
    var save_to: ?[]const u8 = null;
    var wait: Wait = .{};
    try buildRequest(arena, io, "call", &.{ "apply", "--json", "{\"force\":true}" }, &request.writer, &save_to, &wait);
    try std.testing.expectEqualStrings(
        "{\"cmd\":\"call\",\"name\":\"apply\",\"args\":\"{\\\"force\\\":true}\"}",
        request.written(),
    );

    var help: std.Io.Writer.Allocating = .init(arena);
    defer help.deinit();
    try buildRequest(arena, io, "help", &.{"apply"}, &help.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"commands\",\"name\":\"apply\"}", help.written());

    request.clearRetainingCapacity();
    try buildRequest(arena, io, "call", &.{ "apply", "legacy", "--json", "{}" }, &request.writer, &save_to, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"call\",\"name\":\"apply\",\"args\":\"legacy --json {}\"}", request.written());
    request.clearRetainingCapacity();
    try std.testing.expectError(error.Usage, buildRequest(arena, io, "call", &.{ "apply", "--json", "[]" }, &request.writer, &save_to, &wait));
    try std.testing.expectError(error.Usage, buildRequest(arena, io, "call", &.{ "apply", "--json", "not-json" }, &request.writer, &save_to, &wait));
}

test "failure replies have one shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(Reply, arena.allocator(),
        \\{"ok":false,"error":"cannot apply","frame":10,"code":"rejected","hint":"Choose another item"}
    , .{ .ignore_unknown_fields = true });
    try std.testing.expect(!parsed.ok);
    try std.testing.expectEqualStrings("cannot apply", parsed.@"error".?);
    try std.testing.expectEqualStrings("rejected", parsed.code.?);
    try std.testing.expectEqualStrings("Choose another item", parsed.hint.?);

    for (std.enums.values(wire.Code)) |code| try std.testing.expect(code.hint().len != 0);
}

test "key names: editing keys stay keys, F-keys and the rest become raw SDL keycodes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    var save_to: ?[]const u8 = null;
    var wait: Wait = .{};
    const cases = [_]struct { args: []const []const u8, want: []const u8 }{
        .{ .args = &.{"escape"}, .want = "{\"cmd\":\"key\",\"key\":\"escape\"}" },
        .{ .args = &.{ "left", "--shift" }, .want = "{\"cmd\":\"key\",\"key\":\"left\",\"shift\":true}" },
        .{ .args = &.{"F1"}, .want = "{\"cmd\":\"key_raw\",\"code\":1073741882}" },
        .{ .args = &.{"f12"}, .want = "{\"cmd\":\"key_raw\",\"code\":1073741893}" },
        .{ .args = &.{"F13"}, .want = "{\"cmd\":\"key_raw\",\"code\":1073741928}" },
        .{ .args = &.{ "--ctrl", "F5", "--shift" }, .want = "{\"cmd\":\"key_raw\",\"code\":1073741886,\"mod\":65}" },
        .{ .args = &.{"Up"}, .want = "{\"cmd\":\"key_raw\",\"code\":1073741906}" },
        .{ .args = &.{"down"}, .want = "{\"cmd\":\"key_raw\",\"code\":1073741905}" },
        .{ .args = &.{ "tab", "--alt" }, .want = "{\"cmd\":\"key_raw\",\"code\":9,\"mod\":256}" },
        .{ .args = &.{"space"}, .want = "{\"cmd\":\"key_raw\",\"code\":32}" },
        .{ .args = &.{"pagedown"}, .want = "{\"cmd\":\"key_raw\",\"code\":1073741902}" },
    };
    for (cases) |c| {
        var request: Io.Writer.Allocating = .init(allocator);
        try buildRequest(allocator, io, "key", c.args, &request.writer, &save_to, &wait);
        try std.testing.expectEqualStrings(c.want, request.written());
    }
    // Not a key: F0, F25, F1x, and a bare "f".
    for ([_][]const u8{ "f0", "f25", "f1x", "f" }) |name| try std.testing.expect(rawKeyCode(name) == null);
}

test "set translates to the registered tune command" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    var request: Io.Writer = .fixed(&buffer);
    var destination: ?[]const u8 = null;
    var wait: Wait = .{};
    try buildRequest(arena.allocator(), std.testing.io, "set", &.{ "fog.density", "0.6" }, &request, &destination, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"call\",\"name\":\"tune.set\",\"args\":\"fog.density 0.6\"}", request.buffered());
}

test "finger and pinch become the live finger commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    var destination: ?[]const u8 = null;
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "finger", "down", "0", "Play/Stick" }, "{\"cmd\":\"finger_down\",\"finger\":0,\"target\":{\"path\":\"Play/Stick\"}}" },
        .{ &.{ "finger", "move", "1", "40,50", "--frames", "6" }, "{\"cmd\":\"finger_move\",\"finger\":1,\"target\":{\"x\":40,\"y\":50},\"frames\":6}" },
        .{ &.{ "finger", "up", "1" }, "{\"cmd\":\"finger_up\",\"finger\":1}" },
        .{ &.{ "finger", "cancel", "9" }, "{\"cmd\":\"finger_cancel\",\"finger\":9}" },
        .{ &.{ "pinch", "100,200", "80", "240", "--frames", "4" }, "{\"cmd\":\"pinch\",\"center\":{\"x\":100,\"y\":200},\"from_distance\":80,\"to_distance\":240,\"frames\":4}" },
    };
    for (cases) |case| {
        var request: Io.Writer = .fixed(&buffer);
        var wait: Wait = .{};
        try buildRequest(arena.allocator(), std.testing.io, case[0][0], case[0][1..], &request, &destination, &wait);
        try std.testing.expectEqualStrings(case[1], request.buffered());
    }
    var request: Io.Writer = .fixed(&buffer);
    var wait: Wait = .{};
    try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, "finger", &.{ "up", "10" }, &request, &destination, &wait));
    try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, "finger", &.{"tap"}, &request, &destination, &wait));
}

test "pad becomes the live pad commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    var destination: ?[]const u8 = null;
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "pad", "connect" }, "{\"cmd\":\"pad_connect\"}" },
        .{ &.{ "pad", "button", "dpad_left" }, "{\"cmd\":\"pad_button\",\"button\":\"dpad_left\"}" },
        .{ &.{ "pad", "button", "south", "--down" }, "{\"cmd\":\"pad_button\",\"button\":\"south\",\"down\":true}" },
        .{ &.{ "pad", "button", "south", "--up" }, "{\"cmd\":\"pad_button\",\"button\":\"south\",\"down\":false}" },
        .{ &.{ "pad", "axis", "left_x", "0.8" }, "{\"cmd\":\"pad_axis\",\"axis\":\"left_x\",\"amount\":0.8}" },
    };
    for (cases) |case| {
        var request: Io.Writer = .fixed(&buffer);
        var wait: Wait = .{};
        try buildRequest(arena.allocator(), std.testing.io, case[0][0], case[0][1..], &request, &destination, &wait);
        try std.testing.expectEqualStrings(case[1], request.buffered());
    }
    var request: Io.Writer = .fixed(&buffer);
    var wait: Wait = .{};
    try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, "pad", &.{"button"}, &request, &destination, &wait));
}

test "fresh is the engine's fresh command" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    var request: Io.Writer = .fixed(&buffer);
    var destination: ?[]const u8 = null;
    var wait: Wait = .{};
    try buildRequest(arena.allocator(), std.testing.io, "fresh", &.{}, &request, &destination, &wait);
    try std.testing.expectEqualStrings("{\"cmd\":\"call\",\"name\":\"engine.fresh\"}", request.buffered());
    try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, "fresh", &.{"x"}, &request, &destination, &wait));
}

test "gallery is the gallery plugin's actions, and gallery shots a run script" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { argv: []const []const u8, want: []const u8 }{
        .{ .argv = &.{"list"}, .want = "{\"cmd\":\"call\",\"name\":\"gallery.list\",\"args\":\"{}\"}" },
        .{ .argv = &.{"pause"}, .want = "{\"cmd\":\"call\",\"name\":\"gallery.pause\",\"args\":\"{}\"}" },
        .{ .argv = &.{ "scene", "sparks" }, .want = "{\"cmd\":\"call\",\"name\":\"gallery.scene\",\"args\":\"{\\\"name\\\":\\\"sparks\\\"}\"}" },
        .{ .argv = &.{"next"}, .want = "{\"cmd\":\"call\",\"name\":\"gallery.scene\",\"args\":\"{\\\"next\\\":true}\"}" },
        .{ .argv = &.{ "time", "0.8" }, .want = "{\"cmd\":\"call\",\"name\":\"gallery.time\",\"args\":\"{\\\"t\\\":0.8}\"}" },
        .{ .argv = &.{ "step", "-2" }, .want = "{\"cmd\":\"call\",\"name\":\"gallery.step\",\"args\":\"{\\\"frames\\\":-2}\"}" },
        .{ .argv = &.{ "show", "bolt", "1.5" }, .want = "{\"cmd\":\"call\",\"name\":\"gallery.show\",\"args\":\"{\\\"scene\\\":\\\"bolt\\\",\\\"time\\\":1.5}\"}" },
        .{ .argv = &.{"shot"}, .want = "{\"cmd\":\"call\",\"name\":\"gallery.shot\",\"args\":\"{}\"}" },
    };
    var buffer: [512]u8 = undefined;
    var destination: ?[]const u8 = null;
    for (cases) |case| {
        var request: Io.Writer = .fixed(&buffer);
        var wait: Wait = .{};
        try buildRequest(arena.allocator(), std.testing.io, "gallery", case.argv, &request, &destination, &wait);
        try std.testing.expectEqualStrings(case.want, request.buffered());
    }
    var request: Io.Writer = .fixed(&buffer);
    var wait: Wait = .{};
    try buildRequest(arena.allocator(), std.testing.io, "gallery", &.{ "shots", "out" }, &request, &destination, &wait);
    try std.testing.expect(wait.unbounded);
    try std.testing.expect(std.mem.startsWith(u8, request.buffered(), "{\"cmd\":\"run\",\"name\":\"gallery shots\",\"source\":\".{ .steps"));
    try std.testing.expect(std.mem.indexOf(u8, request.buffered(), "gallery.shots_ok") != null);
    request = .fixed(&buffer);
    try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, "gallery", &.{}, &request, &destination, &wait));
    try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, "gallery", &.{ "time", "x" }, &request, &destination, &wait));
    try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, "gallery", &.{ "scene" }, &request, &destination, &wait));
}

test "history, rewind and replay-to are the engine's history actions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { name: []const u8, argv: []const []const u8, want: []const u8 }{
        .{ .name = "history", .argv = &.{}, .want = "{\"cmd\":\"call\",\"name\":\"engine.history\",\"args\":\"{}\"}" },
        .{ .name = "history", .argv = &.{"--hashes"}, .want = "{\"cmd\":\"call\",\"name\":\"engine.history\",\"args\":\"{\\\"hashes\\\":true}\"}" },
        .{ .name = "history", .argv = &.{ "verify", "10", "90" }, .want = "{\"cmd\":\"call\",\"name\":\"engine.history.verify\",\"args\":\"{\\\"from\\\":10,\\\"to\\\":90}\"}" },
        .{ .name = "history", .argv = &.{ "diff", "120" }, .want = "{\"cmd\":\"call\",\"name\":\"engine.history.diff\",\"args\":\"{\\\"tick\\\":120}\"}" },
        .{ .name = "history", .argv = &.{ "save", "boss" }, .want = "{\"cmd\":\"call\",\"name\":\"engine.history.save\",\"args\":\"{\\\"name\\\":\\\"boss\\\"}\"}" },
        .{ .name = "mark", .argv = &.{ "too", "fast" }, .want = "{\"cmd\":\"call\",\"name\":\"playtest.mark\",\"args\":\"{\\\"note\\\":\\\"too fast\\\"}\"}" },
        .{ .name = "bookmark", .argv = &.{}, .want = "{\"cmd\":\"call\",\"name\":\"playtest.bookmark\",\"args\":\"{\\\"op\\\":\\\"list\\\"}\"}" },
        .{ .name = "bookmark", .argv = &.{ "jump", "before-boss" }, .want = "{\"cmd\":\"call\",\"name\":\"playtest.bookmark\",\"args\":\"{\\\"op\\\":\\\"jump\\\",\\\"name\\\":\\\"before-boss\\\"}\"}" },
        .{ .name = "bookmark", .argv = &.{"save"}, .want = "{\"cmd\":\"call\",\"name\":\"playtest.bookmark\",\"args\":\"{\\\"op\\\":\\\"save\\\"}\"}" },
        .{ .name = "rewind", .argv = &.{"-60"}, .want = "{\"cmd\":\"call\",\"name\":\"engine.rewind\",\"args\":\"{\\\"tick\\\":-60}\"}" },
        .{ .name = "replay-to", .argv = &.{"head"}, .want = "{\"cmd\":\"call\",\"name\":\"engine.replay\",\"args\":\"{\\\"tick\\\":\\\"head\\\"}\"}" },
        .{ .name = "replay-to", .argv = &.{ "300", "--check", "--stop-on-diverge" }, .want = "{\"cmd\":\"call\",\"name\":\"engine.replay\",\"args\":\"{\\\"tick\\\":300,\\\"check\\\":true,\\\"stop_on_diverge\\\":true}\"}" },
    };
    for (cases) |c| {
        var buffer: [512]u8 = undefined;
        var request: Io.Writer = .fixed(&buffer);
        var destination: ?[]const u8 = null;
        var wait: Wait = .{};
        try buildRequest(arena.allocator(), std.testing.io, c.name, c.argv, &request, &destination, &wait);
        try std.testing.expectEqualStrings(c.want, request.buffered());
    }
    const bad = [_]struct { name: []const u8, argv: []const []const u8 }{
        .{ .name = "rewind", .argv = &.{} },
        .{ .name = "rewind", .argv = &.{"soon"} },
        .{ .name = "replay-to", .argv = &.{} },
        .{ .name = "replay-to", .argv = &.{ "1", "2" } },
        .{ .name = "history", .argv = &.{"diff"} },
        .{ .name = "history", .argv = &.{ "verify", "1" } },
        .{ .name = "history", .argv = &.{"undo"} },
        .{ .name = "bookmark", .argv = &.{"jump"} },
        .{ .name = "bookmark", .argv = &.{"rename"} },
    };
    for (bad) |c| {
        var buffer: [512]u8 = undefined;
        var request: Io.Writer = .fixed(&buffer);
        var destination: ?[]const u8 = null;
        var wait: Wait = .{};
        try std.testing.expectError(error.Usage, buildRequest(arena.allocator(), std.testing.io, c.name, c.argv, &request, &destination, &wait));
    }
}

test "world commands become world.* calls and World conditions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    var save_to: ?[]const u8 = null;
    var wait: Wait = .{};
    const cases = [_]struct { name: []const u8, args: []const []const u8, want: []const u8 }{
        .{ .name = "world", .args = &.{ "get", "battle.wave" }, .want = "{\"cmd\":\"call\",\"name\":\"world.get\",\"args\":\"{\\\"path\\\":\\\"battle.wave\\\"}\"}" },
        .{ .name = "world", .args = &.{ "set", "units#12.hp", "50" }, .want = "{\"cmd\":\"call\",\"name\":\"world.set\",\"args\":\"{\\\"path\\\":\\\"units#12.hp\\\",\\\"value\\\":50}\"}" },
        .{ .name = "world", .args = &.{ "set", "units#12.team", "dogs" }, .want = "{\"cmd\":\"call\",\"name\":\"world.set\",\"args\":\"{\\\"path\\\":\\\"units#12.team\\\",\\\"value\\\":\\\"dogs\\\"}\"}" },
        .{ .name = "world", .args = &.{ "find", "units", "where", "hp", "<", "20", "and", "flags.burning" }, .want = "{\"cmd\":\"call\",\"name\":\"world.find\",\"args\":\"{\\\"table\\\":\\\"units\\\",\\\"where\\\":\\\"hp < 20 and flags.burning\\\"}\"}" },
        .{ .name = "world", .args = &.{ "set", "title", "1.50" }, .want = "{\"cmd\":\"call\",\"name\":\"world.set\",\"args\":\"{\\\"path\\\":\\\"title\\\",\\\"value\\\":\\\"1.50\\\"}\"}" },
        .{ .name = "world", .args = &.{ "set", "ratio", "1.5" }, .want = "{\"cmd\":\"call\",\"name\":\"world.set\",\"args\":\"{\\\"path\\\":\\\"ratio\\\",\\\"value\\\":1.5}\"}" },
        .{ .name = "world", .args = &.{ "set", "title", "007" }, .want = "{\"cmd\":\"call\",\"name\":\"world.set\",\"args\":\"{\\\"path\\\":\\\"title\\\",\\\"value\\\":\\\"007\\\"}\"}" },
        .{ .name = "world", .args = &.{"hash"}, .want = "{\"cmd\":\"call\",\"name\":\"world.hash\",\"args\":\"{}\"}" },
        .{ .name = "wait-until", .args = &.{ "world", "battle.wave", ">=", "3", "--timeout-frames", "600" }, .want = "{\"cmd\":\"wait_until\",\"world\":\"battle.wave\",\"op\":\">=\",\"value\":3,\"timeout_frames\":600}" },
        .{ .name = "expect", .args = &.{ "world", "ratio", ">=", "1.50" }, .want = "{\"cmd\":\"expect\",\"world\":\"ratio\",\"op\":\">=\",\"value\":1.5}" },
        .{ .name = "expect", .args = &.{ "world", "units#3.flags.burning" }, .want = "{\"cmd\":\"expect\",\"world\":\"units#3.flags.burning\"}" },
        .{ .name = "expect", .args = &.{ "world", "units#3.team", "==", "dogs" }, .want = "{\"cmd\":\"expect\",\"world\":\"units#3.team\",\"op\":\"==\",\"value\":\"dogs\"}" },
        .{ .name = "expect", .args = &.{ "query", "boss_alive" }, .want = "{\"cmd\":\"expect\",\"query\":\"boss_alive\"}" },
        .{ .name = "wait-until", .args = &.{ "query", "boss_alive" }, .want = "{\"cmd\":\"wait_until\",\"query\":\"boss_alive\"}" },
        .{ .name = "expect", .args = &.{ "query", "rune_ready", "fire" }, .want = "{\"cmd\":\"expect\",\"query\":\"rune_ready\",\"arg\":\"fire\"}" },
        .{ .name = "wait-until", .args = &.{ "query", "wave_at_least", "3", "--timeout-frames", "60" }, .want = "{\"cmd\":\"wait_until\",\"query\":\"wave_at_least\",\"arg\":3,\"timeout_frames\":60}" },
        .{ .name = "expect", .args = &.{ "query", "armed", "true" }, .want = "{\"cmd\":\"expect\",\"query\":\"armed\",\"arg\":true}" },
    };
    for (cases) |c| {
        var request: Io.Writer.Allocating = .init(allocator);
        wait = .{};
        try buildRequest(allocator, io, c.name, c.args, &request.writer, &save_to, &wait);
        try std.testing.expectEqualStrings(c.want, request.written());
    }
    var bad: Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Usage, buildRequest(allocator, io, "world", &.{ "set", "units#1.hp" }, &bad.writer, &save_to, &wait));
    try std.testing.expectError(error.Usage, buildRequest(allocator, io, "world", &.{ "spawn", "units", "[1]" }, &bad.writer, &save_to, &wait));
}

test "ui clip becomes the live clip command" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    var destination: ?[]const u8 = null;
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "ui", "clip", "list" }, "{\"cmd\":\"clip\",\"action\":\"list\"}" },
        .{ &.{ "ui", "clip", "list", "--on", "Card" }, "{\"cmd\":\"clip\",\"action\":\"list\",\"path\":\"Card\"}" },
        .{ &.{ "ui", "clip", "play", "intro" }, "{\"cmd\":\"clip\",\"action\":\"play\",\"name\":\"intro\"}" },
        .{ &.{ "ui", "clip", "play", "intro", "--at", "0.5", "--speed", "2", "--on", "Hud/Card" }, "{\"cmd\":\"clip\",\"action\":\"play\",\"name\":\"intro\",\"seconds\":0.5,\"speed\":2,\"path\":\"Hud/Card\"}" },
        .{ &.{ "ui", "clip", "seek", "intro", "0.25" }, "{\"cmd\":\"clip\",\"action\":\"seek\",\"name\":\"intro\",\"seconds\":0.25}" },
    };
    for (cases) |case| {
        var request: Io.Writer = .fixed(&buffer);
        var wait: Wait = .{};
        try buildRequest(arena.allocator(), std.testing.io, case[0][0], case[0][1..], &request, &destination, &wait);
        try std.testing.expectEqualStrings(case[1], request.buffered());
    }
    for ([_][]const []const u8{
        &.{ "ui", "clip" },
        &.{ "ui", "clip", "seek", "intro" },
        &.{ "ui", "clip", "play" },
        &.{ "ui", "clip", "list", "intro" },
        &.{ "ui", "clip", "rewind", "intro" },
        &.{ "ui", "clip", "seek", "intro", "x" },
    }) |argv| {
        var request: Io.Writer = .fixed(&buffer);
        var wait: Wait = .{};
        const err = buildRequest(arena.allocator(), std.testing.io, argv[0], argv[1..], &request, &destination, &wait);
        try std.testing.expect(std.meta.isError(err));
    }
}
