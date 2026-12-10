//! Live control requests: one JSON object per line, parsed without touching the heap and mapped onto the scripted
//! steps, so a live command runs exactly like the same step in a script. See docs/formats/agent-control.md.
const std = @import("std");
const app = @import("../app.zig");
const script = @import("script.zig");
const pad = @import("../pad.zig");
const world_path = @import("gk_world").path;

pub const Cmd = enum {
    // The scripted steps
    tap,
    long_press,
    drag,
    hover,
    wheel,
    finger_down,
    finger_move,
    finger_up,
    finger_cancel,
    pinch,
    key,
    key_raw,
    pad_connect,
    pad_disconnect,
    pad_button,
    pad_axis,
    text,
    wait_frames,
    wait_seconds,
    wait_until,
    expect,
    shot,
    call,
    log,
    clip,
    // Live only
    hello,
    query,
    tree,
    pause,
    @"resume",
    step,
    speed,
    logs,
    commands,
    get,
    record,
    run,
    cancel,
    quit,
    profile,
    /// Uploads a file in pieces (a changed asset pack for hot reload); needs an asset reloader in the game.
    push,
};

/// The part every request has. Parsed first so even a request whose arguments are wrong gets a reply with its `id`.
pub const Envelope = struct {
    id: ?i64 = null,
    token: ?[]const u8 = null,
    cmd: []const u8 = "",
};

/// Every argument any command takes; each command reads the fields it documents and ignores the rest.
pub const Request = struct {
    target: ?script.Target = null,
    from: ?script.Target = null,
    to: ?script.Target = null,
    frames: ?u32 = null,
    seconds: ?f32 = null,
    /// `wheel`: the values `Event.wheel` carries (SDL's sign: positive `dy` is away from the user).
    dx: ?f32 = null,
    dy: ?f32 = null,
    /// `finger_down`, `finger_move`, `finger_up`, `finger_cancel`: the agent finger, 0 to 9. The point is `target`.
    finger: ?u8 = null,
    /// `pinch`: the centre, and the distance in drawable pixels between fingers 0 and 1 at the start and the end.
    center: ?script.Target = null,
    from_distance: ?f32 = null,
    to_distance: ?f32 = null,
    key: ?app.Key = null,
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    code: ?u32 = null,
    mod: u16 = 0,
    /// `pad_button`, and `pad_axis` with its `amount` (-1 to 1; a trigger 0 to 1): the agent's pad.
    button: ?pad.Button = null,
    /// `pad_button`: true holds the button down, false lets it go; absent presses it (down, up on the next frame).
    down: ?bool = null,
    axis: ?pad.Axis = null,
    amount: ?f32 = null,
    text: ?[]const u8 = null,
    visible: ?[]const u8 = null,
    hidden: ?[]const u8 = null,
    not_visible: ?[]const u8 = null,
    exists: ?[]const u8 = null,
    text_equals: ?script.TextCheck = null,
    timeout_frames: ?u32 = null,
    name: ?[]const u8 = null,
    /// `call` payload text: legacy words, or serialized JSON-object text for a registered action.
    args: []const u8 = "",
    path: ?[]const u8 = null,
    source: ?[]const u8 = null,
    action: ?[]const u8 = null,
    n: ?u32 = null,
    /// `profile`: a frame window, capture spike threshold, and optional output basename.
    ms: ?f64 = null,
    before: ?u32 = null,
    out: ?[]const u8 = null,
    depth: ?u32 = null,
    speed: ?f32 = null,
    /// `expect` of a performance budget.
    budget: ?script.Budget = null,
    /// `wait_until` and `expect` on the World: a path (`battle.wave`), `op` (`>=`, `==`, `lt`, ...; default `==`) and `value`
    /// (a number, a string for an enum name or text, or a bool; none for a bare boolean path). `query` names a registered World query.
    world: ?[]const u8 = null,
    op: ?[]const u8 = null,
    value: ?std.json.Value = null,
    query: ?[]const u8 = null,
    /// `wait_until` and `expect` of a `query` that takes an argument: a string (an enum name or text), a number or a bool.
    arg: ?std.json.Value = null,
    /// `push`: the whole file's size (begin), where this chunk starts (chunk), the chunk as base64 (chunk) and the
    /// xxHash3-64 of the whole file as 16 hex digits (end; optional).
    size: ?u64 = null,
    offset: ?u64 = null,
    data: ?[]const u8 = null,
    hash: ?[]const u8 = null,
};

const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed };

/// Strings without escapes alias `line`; others, and the parser's own state, come from `scratch`.
pub fn parseEnvelope(scratch: std.mem.Allocator, line: []const u8) !Envelope {
    return std.json.parseFromSliceLeaky(Envelope, scratch, line, options);
}

pub fn parseRequest(scratch: std.mem.Allocator, line: []const u8) !Request {
    return std.json.parseFromSliceLeaky(Request, scratch, line, options);
}

pub const Mapped = union(enum) { step: script.Step, bad: []const u8 };

/// The scripted step for `cmd`, checked with the script validator. Strings alias `r`.
pub fn toStep(cmd: Cmd, r: *const Request) Mapped {
    const step: script.Step = switch (cmd) {
        .tap => .{ .tap = r.target orelse return bad("tap needs a target") },
        .long_press => blk: {
            var p: script.LongPress = .{ .target = r.target orelse return bad("long_press needs a target") };
            if (r.frames) |f| p.frames = f;
            break :blk .{ .long_press = p };
        },
        .drag => blk: {
            var d: script.Drag = .{ .from = r.from orelse return bad("drag needs from and to"), .to = r.to orelse return bad("drag needs from and to") };
            if (r.frames) |f| d.frames = f;
            break :blk .{ .drag = d };
        },
        .hover => .{ .hover = r.target orelse return bad("hover needs a target") },
        .wheel => .{ .wheel = .{ .target = r.target orelse return bad("wheel needs a target"), .dx = r.dx orelse 0, .dy = r.dy orelse 0 } },
        .finger_down => .{ .finger_down = .{ .finger = r.finger orelse return bad("finger_down needs a finger"), .at = r.target orelse return bad("finger_down needs a target") } },
        .finger_move => .{ .finger_move = .{ .finger = r.finger orelse return bad("finger_move needs a finger"), .to = r.target orelse return bad("finger_move needs a target"), .frames = r.frames orelse 1 } },
        .finger_up => .{ .finger_up = .{ .finger = r.finger orelse return bad("finger_up needs a finger") } },
        .finger_cancel => .{ .finger_cancel = r.finger orelse return bad("finger_cancel needs a finger") },
        .pinch => .{ .pinch = .{
            .center = r.center orelse return bad("pinch needs a center"),
            .from = r.from_distance orelse return bad("pinch needs from_distance and to_distance"),
            .to = r.to_distance orelse return bad("pinch needs from_distance and to_distance"),
            .frames = r.frames orelse 10,
        } },
        .key => .{ .key = .{ .key = r.key orelse return bad("key needs a key"), .shift = r.shift, .ctrl = r.ctrl, .alt = r.alt } },
        .key_raw => .{ .key_raw = .{ .code = r.code orelse return bad("key_raw needs a code"), .mod = r.mod } },
        .pad_connect => .{ .pad = .connect },
        .pad_disconnect => .{ .pad = .disconnect },
        .pad_button => blk: {
            const button = r.button orelse return bad("pad_button needs a button");
            break :blk .{ .pad = if (r.down) |down| (if (down) .{ .button_down = button } else .{ .button_up = button }) else .{ .button = button } };
        },
        .pad_axis => .{ .pad = .{ .axis = .{ .axis = r.axis orelse return bad("pad_axis needs an axis"), .value = r.amount orelse return bad("pad_axis needs an amount") } } },
        .text => .{ .text = r.text orelse return bad("text needs text") },
        .wait_frames => .{ .wait_frames = r.frames orelse return bad("wait_frames needs frames") },
        .wait_seconds => .{ .wait_seconds = r.seconds orelse return bad("wait_seconds needs seconds") },
        .wait_until => blk: {
            var w: script.WaitUntil = .{ .visible = r.visible, .hidden = r.hidden, .exists = r.exists, .text_equals = r.text_equals };
            switch (queryCond(r)) {
                .none => {},
                .cond => |q| w.query_cond = q,
                .bad => |message| return bad(message),
            }
            switch (worldCond(r)) {
                .none => {},
                .cond => |c| w.world = c,
                .bad => |message| return bad(message),
            }
            if (r.timeout_frames) |t| w.timeout_frames = t;
            break :blk .{ .wait_until = w };
        },
        .expect => .{ .expect = blk: {
            if (@as(u8, @intFromBool(r.visible != null)) + @intFromBool(r.not_visible != null) + @intFromBool(r.exists != null) + @intFromBool(r.text_equals != null) + @intFromBool(r.budget != null) + @intFromBool(r.world != null) + @intFromBool(r.query != null) != 1)
                return bad("set exactly one of visible, not_visible, exists, text_equals, budget, world, query");
            if (r.budget) |b| break :blk .{ .budget = b };
            switch (queryCond(r)) {
                .none => {},
                .cond => |q| break :blk .{ .query_cond = q },
                .bad => |message| return bad(message),
            }
            switch (worldCond(r)) {
                .none => {},
                .cond => |c| break :blk .{ .world = c },
                .bad => |message| return bad(message),
            }
            if (r.visible) |p| break :blk .{ .visible = p };
            if (r.not_visible) |p| break :blk .{ .not_visible = p };
            if (r.exists) |p| break :blk .{ .exists = p };
            break :blk .{ .text = r.text_equals.? };
        } },
        .shot => .{ .shot = r.path orelse return bad("shot needs a path") },
        .call => .{ .call = .{ .name = r.name orelse return bad("call needs a name"), .args = r.args } },
        .log => .{ .log = r.text orelse return bad("log needs text") },
        .clip => blk: {
            const action = std.meta.stringToEnum(script.ClipStep.Action, r.action orelse return bad("clip needs an action: play, seek or list")) orelse return bad("clip action is play, seek or list");
            break :blk .{ .clip = .{
                .action = action,
                .name = r.name orelse return bad("clip needs a name"),
                .at = r.seconds orelse 0,
                .on = r.path,
                .speed = r.speed orelse 1,
            } };
        },
        else => unreachable,
    };
    if (script.validate(.{ .steps = &.{step} })) |problem| return bad(problem.message);
    return .{ .step = step };
}

const WorldResult = union(enum) { none, cond: script.WorldCond, bad: []const u8 };
const QueryResult = union(enum) { none, cond: script.QueryCond, bad: []const u8 };

/// The World query call of a `wait_until` or `expect` request: `none` when it has no `query`. `arg` follows `value`'s forms.
fn queryCond(r: *const Request) QueryResult {
    const name = r.query orelse {
        if (r.arg != null) return .{ .bad = "arg belongs to a query: set query too" };
        return .none;
    };
    var q: script.QueryCond = .{ .name = name };
    if (r.arg) |v| switch (v) {
        .integer => |i| q.arg = .{ .kind = .int, .int = i },
        .float => |f| q.arg = .{ .kind = .float, .float = f },
        .number_string => |text| switch (world_path.Value.parse(text)) {
            .int => |i| q.arg = .{ .kind = .int, .int = i },
            .float => |f| q.arg = .{ .kind = .float, .float = f },
            else => return .{ .bad = "arg is not a number this build can read" },
        },
        .string => |text| q.arg = .{ .kind = .name, .text = text, .quoted = true },
        .bool => |b| q.arg = .{ .kind = .flag, .int = @intFromBool(b) },
        else => return .{ .bad = "arg must be a number, a string or a bool" },
    };
    return .{ .cond = q };
}

/// The World condition of a `wait_until` or `expect` request: `none` when it has no `world` path.
fn worldCond(r: *const Request) WorldResult {
    const path = r.world orelse return .none;
    var c: script.WorldCond = .{ .path = path };
    if (r.op) |text| c.op = world_path.Op.parse(text) orelse return .{ .bad = "op must be one of ==, !=, <, <=, >, >= (or eq, ne, lt, le, gt, ge)" };
    if (r.value) |v| switch (v) {
        .integer => |i| c.literal = .{ .kind = .int, .int = i },
        .float => |f| c.literal = .{ .kind = .float, .float = f },
        .number_string => |text| switch (world_path.Value.parse(text)) {
            .int => |i| c.literal = .{ .kind = .int, .int = i },
            .float => |f| c.literal = .{ .kind = .float, .float = f },
            else => return .{ .bad = "value is not a number this build can compare" },
        },
        .string => |text| c.literal = .{ .kind = .name, .text = text },
        .bool => |b| c.literal = .{ .kind = .flag, .int = @intFromBool(b) },
        .null => c.literal = .{ .kind = .name, .text = "null" },
        else => return .{ .bad = "value must be a number, a string or a bool" },
    };
    return .{ .cond = c };
}

fn bad(message: []const u8) Mapped {
    return .{ .bad = message };
}

/// A string as a JSON string literal, for `{f}`. Bytes that are not valid UTF-8 (a node's text, a log line, a cut name)
/// become U+FFFD, so a reply is always valid UTF-8.
pub const Json = struct {
    s: []const u8,

    pub fn format(j: Json, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.unicode.utf8ValidateSlice(j.s)) return std.json.Stringify.encodeJsonString(j.s, .{}, w);
        try w.writeByte('"');
        var run_start: usize = 0;
        var i: usize = 0;
        while (i < j.s.len) {
            const n = std.unicode.utf8ByteSequenceLength(j.s[i]) catch 0;
            if (n != 0 and i + n <= j.s.len and std.unicode.utf8ValidateSlice(j.s[i..][0..n])) {
                i += n;
                continue;
            }
            try std.json.Stringify.encodeJsonStringChars(j.s[run_start..i], .{}, w);
            try w.writeAll("\u{fffd}");
            i += 1;
            run_start = i;
        }
        try std.json.Stringify.encodeJsonStringChars(j.s[run_start..], .{}, w);
        try w.writeByte('"');
    }
};

// Tests

fn parse(arena: *std.heap.ArenaAllocator, line: []const u8) !struct { Envelope, Request } {
    return .{ try parseEnvelope(arena.allocator(), line), try parseRequest(arena.allocator(), line) };
}

test "a request parses without allocating from the heap and aliases its line" {
    var scratch: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const line = "{\"id\":7,\"token\":\"t\",\"cmd\":\"tap\",\"target\":{\"path\":\"Shop/Claim\"},\"unknown\":[1,2]}";
    const env = try parseEnvelope(fba.allocator(), line);
    const req = try parseRequest(fba.allocator(), line);
    try std.testing.expectEqual(@as(?i64, 7), env.id);
    try std.testing.expectEqualStrings("tap", env.cmd);
    try std.testing.expectEqualStrings("Shop/Claim", req.target.?.path.?);
    try std.testing.expect(@intFromPtr(req.target.?.path.?.ptr) >= @intFromPtr(line.ptr) and @intFromPtr(req.target.?.path.?.ptr) < @intFromPtr(line.ptr) + line.len);
}

test "profile capture fields parse additively" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const req = try parseRequest(arena.allocator(), "{\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":120,\"ms\":18.5,\"before\":30,\"out\":\"battle.gkprof\",\"future\":true}");
    try std.testing.expectEqual(@as(?u32, 120), req.frames);
    try std.testing.expectEqual(@as(?f64, 18.5), req.ms);
    try std.testing.expectEqual(@as(?u32, 30), req.before);
    try std.testing.expectEqualStrings("battle.gkprof", req.out.?);
}

test "every scripted command maps onto its step and is validated" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, std.meta.Tag(script.Step) };
    const cases = [_]Case{
        .{ "{\"cmd\":\"tap\",\"target\":{\"x\":1,\"y\":2}}", .tap },
        .{ "{\"cmd\":\"long_press\",\"target\":{\"path\":\"A\"},\"frames\":9}", .long_press },
        .{ "{\"cmd\":\"drag\",\"from\":{\"x\":0,\"y\":0},\"to\":{\"path\":\"B\"}}", .drag },
        .{ "{\"cmd\":\"hover\",\"target\":{\"path\":\"A\"}}", .hover },
        .{ "{\"cmd\":\"wheel\",\"target\":{\"x\":1,\"y\":2},\"dy\":-3}", .wheel },
        .{ "{\"cmd\":\"finger_down\",\"finger\":2,\"target\":{\"x\":1,\"y\":2}}", .finger_down },
        .{ "{\"cmd\":\"finger_move\",\"finger\":2,\"target\":{\"path\":\"A\"},\"frames\":6}", .finger_move },
        .{ "{\"cmd\":\"finger_up\",\"finger\":2}", .finger_up },
        .{ "{\"cmd\":\"finger_cancel\",\"finger\":2}", .finger_cancel },
        .{ "{\"cmd\":\"pinch\",\"center\":{\"x\":5,\"y\":6},\"from_distance\":80,\"to_distance\":240,\"frames\":4}", .pinch },
        .{ "{\"cmd\":\"key\",\"key\":\"backspace\",\"shift\":true}", .key },
        .{ "{\"cmd\":\"key_raw\",\"code\":97}", .key_raw },
        .{ "{\"cmd\":\"pad_connect\"}", .pad },
        .{ "{\"cmd\":\"pad_button\",\"button\":\"south\"}", .pad },
        .{ "{\"cmd\":\"pad_button\",\"button\":\"south\",\"down\":true}", .pad },
        .{ "{\"cmd\":\"pad_axis\",\"axis\":\"left_x\",\"amount\":0.5}", .pad },
        .{ "{\"cmd\":\"text\",\"text\":\"hi\\n\"}", .text },
        .{ "{\"cmd\":\"wait_frames\",\"frames\":3}", .wait_frames },
        .{ "{\"cmd\":\"wait_seconds\",\"seconds\":0.5}", .wait_seconds },
        .{ "{\"cmd\":\"wait_until\",\"hidden\":\"Popup\",\"timeout_frames\":30}", .wait_until },
        .{ "{\"cmd\":\"expect\",\"text_equals\":{\"path\":\"C\",\"equals\":\"3\"}}", .expect },
        .{ "{\"cmd\":\"shot\",\"path\":\"a.png\"}", .shot },
        .{ "{\"cmd\":\"call\",\"name\":\"reset\",\"args\":\"x\"}", .call },
        .{ "{\"cmd\":\"log\",\"text\":\"hello\"}", .log },
        .{ "{\"cmd\":\"clip\",\"action\":\"seek\",\"name\":\"intro\",\"seconds\":0.4,\"path\":\"Card\"}", .clip },
    };
    for (cases) |case| {
        const env, const req = try parse(&arena, case[0]);
        const cmd = std.meta.stringToEnum(Cmd, env.cmd).?;
        const mapped = toStep(cmd, &req);
        try std.testing.expectEqual(case[1], std.meta.activeTag(mapped.step));
    }
    const env, const req = try parse(&arena, cases[1][0]);
    try std.testing.expectEqual(@as(u32, 9), toStep(std.meta.stringToEnum(Cmd, env.cmd).?, &req).step.long_press.frames);
    _ = try parse(&arena, "{\"cmd\":\"drag\",\"from\":{\"x\":0,\"y\":0},\"to\":{\"x\":1,\"y\":1}}");

    for ([_][]const u8{
        "{\"cmd\":\"tap\"}",
        "{\"cmd\":\"tap\",\"target\":{\"path\":\"A\",\"x\":1}}",
        "{\"cmd\":\"wait_until\"}",
        "{\"cmd\":\"expect\",\"visible\":\"A\",\"exists\":\"B\"}",
        "{\"cmd\":\"long_press\",\"target\":{\"x\":1,\"y\":1},\"frames\":0}",
        "{\"cmd\":\"wait_seconds\",\"seconds\":-1}",
        "{\"cmd\":\"finger_down\",\"target\":{\"x\":1,\"y\":2}}",
        "{\"cmd\":\"pad_button\"}",
        "{\"cmd\":\"pad_axis\",\"axis\":\"left_x\"}",
        "{\"cmd\":\"finger_up\",\"finger\":10}",
        "{\"cmd\":\"finger_move\",\"finger\":0,\"target\":{\"x\":1,\"y\":2},\"frames\":0}",
        "{\"cmd\":\"pinch\",\"center\":{\"x\":1,\"y\":2},\"from_distance\":80}",
        "{\"cmd\":\"clip\",\"name\":\"intro\"}",
        "{\"cmd\":\"clip\",\"action\":\"rewind\",\"name\":\"intro\"}",
        "{\"cmd\":\"clip\",\"action\":\"play\"}",
        "{\"cmd\":\"clip\",\"action\":\"seek\",\"name\":\"intro\",\"seconds\":-1}",
    }) |line| {
        const e, const r = try parse(&arena, line);
        try std.testing.expect(toStep(std.meta.stringToEnum(Cmd, e.cmd).?, &r) == .bad);
    }
}

test "a query request carries its argument as the script's literal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, script.Literal.Kind, []const u8, i64 };
    for ([_]Case{
        .{ "{\"cmd\":\"expect\",\"query\":\"rune_ready\"}", .none, "", 0 },
        .{ "{\"cmd\":\"expect\",\"query\":\"rune_ready\",\"arg\":\"fire\"}", .name, "fire", 0 },
        .{ "{\"cmd\":\"expect\",\"query\":\"wave_at\",\"arg\":3}", .int, "", 3 },
        .{ "{\"cmd\":\"expect\",\"query\":\"armed\",\"arg\":true}", .flag, "", 1 },
    }) |case| {
        const env, const req = try parse(&arena, case[0]);
        const q = toStep(std.meta.stringToEnum(Cmd, env.cmd).?, &req).step.expect.query_cond;
        try std.testing.expect(q.arg.kind == case[1]);
        try std.testing.expectEqualStrings(case[2], q.arg.text);
        try std.testing.expectEqual(case[3], q.arg.int);
    }
    const env, const req = try parse(&arena, "{\"cmd\":\"wait_until\",\"query\":\"q\",\"arg\":\"x\",\"timeout_frames\":5}");
    const w = toStep(std.meta.stringToEnum(Cmd, env.cmd).?, &req).step.wait_until;
    try std.testing.expectEqualStrings("q", w.query_cond.?.name);
    try std.testing.expectEqual(@as(u32, 5), w.timeout_frames);
    for ([_][]const u8{
        "{\"cmd\":\"expect\",\"arg\":1}",
        "{\"cmd\":\"expect\",\"query\":\"q\",\"arg\":[1]}",
    }) |line| {
        const e, const r = try parse(&arena, line);
        try std.testing.expect(toStep(std.meta.stringToEnum(Cmd, e.cmd).?, &r) == .bad);
    }
}

test "malformed, mistyped and oversized requests are errors, never crashes" {
    var scratch: [8192]u8 = undefined;
    for ([_][]const u8{
        "",                                   "{",               "}",                        "[]",               "null",                "42",               "\"cmd\"", "{\"cmd\":5}", "{\"cmd\":\"tap\",\"target\":5}", "{\"id\":\"x\",\"cmd\":\"tap\"}",
        "{\"cmd\":\"key\",\"key\":\"nope\"}", "{\"frames\":-1}", "{\"frames\":99999999999}", "{\"cmd\":\"tap\"", "{\"cmd\":\"tap\"}}}", "\xff\xfe{\"cmd\"",
    }) |line| {
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        _ = parseEnvelope(fba.allocator(), line) catch continue;
        _ = parseRequest(fba.allocator(), line) catch continue;
    }
    // A line that does not fit the scratch space fails with OutOfMemory, not a crash.
    var small: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&small);
    try std.testing.expectError(error.OutOfMemory, parseRequest(fba.allocator(), "{\"text\":\"a\\nbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}"));
}

test "generated garbage lines never crash the parser" {
    var prng: std.Random.DefaultPrng = .init(0x9a7);
    const random = prng.random();
    const alphabet = "{}[]\":,\\ \n\t0123456789.-eE+truefalsnl\x00\xc3\xa9\xff cmdtapid";
    var scratch: [16384]u8 = undefined;
    var line: [512]u8 = undefined;
    for (0..4000) |_| {
        const len = random.uintLessThan(usize, line.len);
        for (line[0..len]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        _ = parseEnvelope(fba.allocator(), line[0..len]) catch {};
        _ = parseRequest(fba.allocator(), line[0..len]) catch {};
    }
}

test "invalid UTF-8 in a json string becomes U+FFFD" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{Json{ .s = "a\xffb\xc3" ++ "\xc3\xa9\xe2\x82" }});
    try std.testing.expectEqualStrings("\"a\u{fffd}b\u{fffd}\xc3\xa9\u{fffd}\u{fffd}\"", w.buffered());
    try std.testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
}

test "json strings are escaped" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{Json{ .s = "a\"b\\c\n" }});
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\"", w.buffered());
}
