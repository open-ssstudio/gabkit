//! The scripted-run format: a `.zon` file parsed into `Script` at startup. See docs/host.md "Agent control".
const std = @import("std");
const app = @import("../app.zig");
const max_fingers = @import("../../root.zig").input.max_fingers;
const profiler = @import("../profiler.zig");
const media = @import("media.zig");
const pad = @import("../pad.zig");
const gk_world = @import("gk_world");
const world_path = gk_world.path;
const Zoir = std.zig.Zoir;

/// Where to press: the centre of the node at `path`, or `x`, `y` in drawable pixels. Set exactly one form.
pub const Target = struct {
    /// Relative to a registered screen's root, `/` separated; prefix the screen name when it was registered with one.
    path: ?[]const u8 = null,
    x: ?f32 = null,
    y: ?f32 = null,
};

pub const LongPress = struct { target: Target, frames: u32 = 30 };
/// Press at `from`, move in a straight line over `frames` frames, release at `to`.
pub const Drag = struct { from: Target, to: Target, frames: u32 = 10 };
/// Scroll the mouse wheel at `target`: `dx` and `dy` are the values `Event.wheel` carries (SDL's sign), with `flipped` false.
pub const Wheel = struct { target: Target, dx: f32 = 0, dy: f32 = 0 };
/// A finger the agent holds is named by its index (0 to 9); it is not the slot `Event.finger` reports.
pub const FingerDown = struct { finger: u8, at: Target };
/// Moves a held finger in a straight line to `to`, one step per frame, reaching it in `frames` frames.
pub const FingerMove = struct { finger: u8, to: Target, frames: u32 = 1 };
pub const FingerUp = struct { finger: u8 };
/// One finger of a `fingers` step: put down at `from` (absent: it is already held and moves from where it is), moved to
/// `to`, and lifted there when `up`.
pub const FingerTrack = struct { finger: u8, from: ?Target = null, to: Target, up: bool = true };
/// Tracks that move in lock step over `frames` frames. A track with a `from` goes down on the step's first frame.
pub const Fingers = struct { frames: u32 = 10, tracks: []const FingerTrack };
/// Fingers 0 and 1, put down on a horizontal line centred on `center`, `from` pixels apart, moved to `to` apart over
/// `frames` frames and lifted. A spread (`to` above `from`) zooms in, a squeeze zooms out.
pub const Pinch = struct { center: Target, from: f32, to: f32, frames: u32 = 10 };
pub const KeyPress = struct { key: app.Key, shift: bool = false, ctrl: bool = false, alt: bool = false };
/// An SDL keycode (`SDLK_*`) and `SDL_Keymod` bits, delivered as a raw `.sdl` key event unless `mapKey` claims it.
pub const RawKey = struct { code: u32, mod: u16 = 0 };

/// One input of the agent's pad (`pad.agent_id`): it reaches the game as the `Event.sdl` gamepad events SDL would send.
pub const PadStep = union(enum) {
    /// The pad plugs in. Any other pad step plugs it in first when it is not.
    connect,
    /// The pad goes away, which lets go of everything it held.
    disconnect,
    /// A press: down now, up on the next frame.
    button: pad.Button,
    /// The button goes down and stays down (a hold, and the repeat of a held direction), or comes up.
    button_down: pad.Button,
    /// The button comes up after a `button_down`.
    button_up: pad.Button,
    /// An axis moves to `value` and stays: -1 to 1 for a stick axis (y grows downward), 0 to 1 for a trigger.
    axis: struct { axis: pad.Axis, value: f32 },
};
pub const TextCheck = struct { path: []const u8, equals: []const u8 };
pub const Call = struct { name: []const u8, args: []const u8 = "" };

/// What a World condition compares with, parsed from a ZON literal (see `WorldCond.value`).
pub const Literal = struct {
    pub const Kind = enum { none, int, float, name, flag };
    kind: Kind = .none,
    int: i64 = 0,
    float: f64 = 0,
    /// An enum name, or the text of a text field.
    text: []const u8 = "",
    /// Written as a string (`"dogs"`), not an enum literal (`.dogs`); a script written back keeps its spelling.
    quoted: bool = false,

    /// `{f}`: the literal as a script writes it.
    pub fn format(l: Literal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (l.kind) {
            .none => try w.writeAll("none"),
            .int => try w.print("{d}", .{l.int}),
            .float => try w.print("{d}", .{l.float}),
            .flag => try w.writeAll(if (l.int != 0) "true" else "false"),
            .name => if (l.quoted) try w.print("\"{s}\"", .{l.text}) else try w.print(".{s}", .{l.text}),
        }
    }
};

/// A condition on the World, read by path (docs/world.md "Paths"): `.{ .path = "battle.wave", .op = .ge, .value = 3 }`.
/// `value` is a number, an enum name (`.boss` or `"boss"`), a flags field's names (`"burning|frozen"`), a string (the text of a text field) or `true` or `false`; a bare boolean path (`.{ .path = "units#3.flags.burning" }`)
/// has none and holds when the field is true. Comparisons: eq, ne, lt, le, gt, ge.
pub const WorldCond = struct {
    path: []const u8,
    op: world_path.Op = .eq,
    /// The raw literal, resolved into `literal` by `parse`; a request built in code sets `literal` and leaves this null.
    value: ?Zoir.Node.Index = null,
    literal: Literal = .{},

    /// The value `check` compares with.
    pub fn target(c: WorldCond) world_path.Value {
        return switch (c.literal.kind) {
            .none => .none,
            .int => .{ .int = c.literal.int },
            .float => .{ .float = c.literal.float },
            .name => .{ .name = c.literal.text },
            .flag => .{ .flag = c.literal.int != 0 },
        };
    }

    /// Null when it can run.
    fn problem(c: WorldCond) ?[]const u8 {
        var d: world_path.Diag = .{};
        world_path.validate(c.path, &d) catch return "the World path is not valid (examples: battle.wave, units#3.hp)";
        if (c.path.len == 0) return "a World condition needs a path";
        if (c.value != null and c.literal.kind == .none) return "value must be a number, an enum name (.name or \"name\"), a string or true or false";
        return null;
    }
};

/// A call of a World query the game registered (`engine.worldQuery`): `"boss_alive"`, or with an argument
/// `.{ .name = "rune_ready", .arg = .fire }`. `arg` is an enum name, an integer, a bool or a string; `kind == .none` is no argument.
pub const QueryCond = struct {
    name: []const u8,
    arg: Literal = .{},
    /// `.arg` is written but is not a number, an enum literal, a string or a bool (`null`, a struct, an integer past i64);
    /// `validate` refuses it, so it never reads as "no argument".
    arg_unreadable: bool = false,
};

/// Exactly one condition field is set.
pub const WaitUntil = struct {
    visible: ?[]const u8 = null,
    /// Holds when the node is invisible or does not exist.
    hidden: ?[]const u8 = null,
    exists: ?[]const u8 = null,
    text_equals: ?TextCheck = null,
    /// A World field compares true: `.{ .world = .{ .path = "battle.wave", .op = .ge, .value = 3 } }`.
    world: ?WorldCond = null,
    /// A named query the game registered (`engine.worldQuery`) answers true. The raw ZON node (a string, or
    /// `.{ .name, .arg }`), which `parse` resolves into `query_cond`; a request built in code sets `query_cond` and leaves this null.
    query: ?Zoir.Node.Index = null,
    query_cond: ?QueryCond = null,
    timeout_frames: u32 = 600,
};

/// A performance budget over the newest `frames` finished frames, `agg` of `metric` compared with `value`:
/// `.{ .metric = "frame_ms", .op = .lt, .value = 16.6 }`. Metrics: frame_ms, cpu_ms, gpu_ms (approximate),
/// fence_wait_ms, present_wait_ms (blocked in acquire or present; cpu_ms excludes it), setup_ms, prepare_ms, staging_ms, acquire_ms, encode_ms, submit_ms, ticks, draws, vertices, quads,
/// instances, uploads, upload_bytes, textures_created, texture_bytes_created, texture_bytes_resident, atlas_pages,
/// material_switches, post_passes, light_passes, lights, lights_dropped, shadow_occluders_dropped, shadow_segments_dropped,
/// light_contributors_skipped, command_buffers, submits, violations, allocs,
/// alloc_bytes, frees, free_bytes, the hardware counters (ipc, cycles, instructions, l1d_loads, l1d_miss, l1d_miss_pct,
/// llc_ref, llc_miss, llc_miss_pct, dtlb_miss, branches, branch_miss, branch_miss_pct; unavailable off Linux or without a
/// PMU), `scope:NAME` (a `profiler.scope` in milliseconds), `zone:NAME` (zone time in ms),
/// and `plot:NAME` (the latest plot value). Needs the profiler
/// (`-Dprofiler`, on in Debug).
pub const Budget = struct {
    metric: []const u8,
    op: profiler.Op,
    value: f64,
    /// Frames the aggregate spans, 1 to `profiler.ring_len`.
    frames: u32 = 60,
    agg: profiler.Agg = .avg,
};

pub const Expect = union(enum) {
    visible: []const u8,
    not_visible: []const u8,
    exists: []const u8,
    text: TextCheck,
    budget: Budget,
    world: WorldCond,
    /// The raw ZON node of a query (see `WaitUntil.query`); `parse` replaces it with `query_cond`.
    query: Zoir.Node.Index,
    query_cond: QueryCond,
};

/// Start writing every drawn frame as `DIR/frame_000000.png`, ... and the mixer's output as `DIR/audio.wav` (docs/host.md
/// "Capture video and audio"). `dir` is relative to `--gk-out` like a `shot` path.
pub const MediaStart = struct {
    dir: []const u8,
    /// An image for every Nth drawn frame (1: all of them). The audio is continuous either way.
    every: u32 = 1,
    video: bool = true,
    audio: bool = true,
};

/// Plays a UI clip, or poses it at a time and holds it there (docs/formats/agent-script.md, `clip`; `gk-ctl ui clip`).
pub const ClipStep = struct {
    /// What the step does with the clip.
    pub const Action = enum {
        /// Starts the clip at `at` seconds and lets it run with the game's time.
        play,
        /// Poses the clip at `at` seconds and holds it there: the clip is started paused when it is not playing.
        seek,
    };
    /// Whether to play the clip or pose it.
    action: Action = .play,
    /// A clip of the screen, or of the component instance `on`.
    name: []const u8,
    /// Seconds into the clip. Without it `play` lets the clip pick its start (the beginning, or the end for a negative
    /// speed) and `seek` poses it at 0.
    at: ?f32 = null,
    /// A node path (as for a target): the root of a component instance or runtime item, whose document's clip to use.
    /// Without it the first screen with a clip of that name is used.
    on: ?[]const u8 = null,
    /// Clip seconds per second, for `play`.
    speed: f32 = 1,
};

/// A step that injects input takes at least one frame, so the next step sees what the game did with it.
pub const Step = union(enum) {
    wait_frames: u32,
    wait_seconds: f32,
    tap: Target,
    long_press: LongPress,
    drag: Drag,
    /// Mouse at the target with no button down (`Event.hover`); needs `Config.hover_and_wheel`.
    hover: Target,
    /// `Event.wheel` at the target; needs `Config.hover_and_wheel`.
    wheel: Wheel,
    /// Multi-finger input, delivered as `Event.finger`; needs `Config.fingers`.
    finger_down: FingerDown,
    finger_move: FingerMove,
    finger_up: FingerUp,
    finger_cancel: u8,
    fingers: Fingers,
    pinch: Pinch,
    key: KeyPress,
    key_raw: RawKey,
    /// Input of the agent's pad, delivered as SDL gamepad events (`Event.sdl`).
    pad: PadStep,
    text: []const u8,
    wait_until: WaitUntil,
    expect: Expect,
    shot: []const u8,
    /// Capture a fixed number of frames or the frames around a frame-time spike.
    capture: profiler.CaptureRequest,
    /// Begin writing frames and audio; takes no frame, so the next step may start in the same frame.
    media_start: MediaStart,
    /// End the capture and close the files (a run that ends with one open ends it).
    media_stop,
    call: Call,
    /// A UI clip played or posed. Takes no frame: the next step may start in the same frame.
    clip: ClipStep,
    log: []const u8,
    quit,
};

/// The steps `--gk-record` writes: the part of `Step` that serialises (a World condition's raw literal does not).
pub const RecordedStep = union(enum) {
    wait_frames: u32,
    tap: Target,
    long_press: LongPress,
    drag: Drag,
    key: KeyPress,
    key_raw: RawKey,
    text: []const u8,
    /// Real pad input, kept by `--gk-record`.
    pad: PadStep,
};

/// A recording as a script file.
pub const Recorded = struct {
    version: ?u32 = null,
    seed: ?u64 = null,
    steps: []const RecordedStep,
};

/// The only script version this host reads; see docs/formats/agent-script.md.
pub const version = 1;

pub const Script = struct {
    /// Format version; absent means 1. A higher one is rejected.
    version: ?u32 = null,
    /// Exposed as `ctx.agent_seed`; `--gk-seed` overrides it.
    seed: ?u64 = null,
    /// The run fails when it has not finished after this many frames, a hang guard.
    max_frames: u32 = 36000,
    steps: []const Step,
};

/// Longest `text` step: it travels as one SDL text event.
pub const max_text = 1023;

/// `step` is one-based; 0 means the script as a whole.
pub const Problem = struct { step: usize, message: []const u8 };

/// Seconds above this cannot be a frame count at any `Config.hz` (a u16).
const max_wait_seconds = 65535;

/// Parses `source`; results live in `arena`. On `error.ParseZon`, `diagnostics` formats with line and column.
pub fn parse(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8, diagnostics: *std.zon.parse.Diagnostics) error{ OutOfMemory, ParseZon }!Script {
    // The World conditions' values are literals of any scalar kind, which a ZON type cannot say, so they are read as
    // raw nodes and resolved here, while the tree is alive.
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(gpa);
    const script = try std.zon.parse.fromZoir(Script, .{ .arena = arena, .ast = &ast, .zoir = &zoir, .diagnostics = diagnostics });
    for (@constCast(script.steps)) |*step| switch (step.*) {
        .wait_until => |*w| {
            if (w.world) |*c| try resolve(c, &ast, &zoir, arena);
            if (w.query) |node| {
                w.query_cond = try resolveQuery(node, &ast, &zoir, arena);
                w.query = null;
            }
        },
        .expect => |*e| switch (e.*) {
            .world => |*c| try resolve(c, &ast, &zoir, arena),
            .query => |node| e.* = .{ .query_cond = try resolveQuery(node, &ast, &zoir, arena) },
            else => {},
        },
        else => {},
    };
    return script;
}

/// Writes `script` as ZON that `parse` reads back. Apart from the two cases below it writes what
/// `std.zon.stringify.serialize(script, .{ .whitespace = true })` writes (every field, nulls included; a container wraps
/// above two fields), so scene-edit's journal files are byte-identical to what they were. `std.zon.stringify` cannot do
/// the job itself because a World condition and a query each keep a raw ZON node beside the resolved value: a World
/// condition is written from its literal, and a query from `query_cond` under the key `query` (a bare name when it has
/// no arg, so a script without an arg is unchanged). A test pins the plain-query text against the old string field.
pub fn serialize(script: Script, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var s: std.zon.Serializer = .{ .writer = w };
    try emit(&s, script);
}

fn emit(s: *std.zon.Serializer, v: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(v);
    if (T == WorldCond) {
        const has_value = v.literal.kind != .none;
        var st = try s.beginStruct(.{ .whitespace_style = .{ .fields = if (has_value) 3 else 2 } });
        try st.field("path", v.path, .{});
        try st.field("op", v.op, .{});
        switch (v.literal.kind) {
            .none => {},
            .int => try st.field("value", v.literal.int, .{}),
            .float => try st.field("value", v.literal.float, .{}),
            .flag => try st.field("value", v.literal.int != 0, .{}),
            .name => if (v.literal.quoted) try st.field("value", v.literal.text, .{}) else {
                try st.fieldPrefix("value");
                try s.ident(v.literal.text);
            },
        }
        return st.end();
    }
    // The raw node of a query is replaced by `query_cond` when a script is parsed and has no text of its own.
    if (T == Zoir.Node.Index) return s.value(null, .{});
    if (T == QueryCond) {
        if (v.arg.kind == .none) return s.value(v.name, .{});
        var st = try s.beginStruct(.{ .whitespace_style = .{ .fields = 2 } });
        try st.field("name", v.name, .{});
        try st.fieldPrefix("arg");
        try emitLiteral(s, v.arg);
        return st.end();
    }
    switch (@typeInfo(T)) {
        .optional => if (v) |x| try emit(s, x) else try s.value(null, .{}),
        // A query is written under `query` from its resolved `query_cond`; the raw node has no text of its own.
        .@"struct" => |info| {
            const queried = comptime @hasField(T, "query_cond");
            var st = try s.beginStruct(.{ .whitespace_style = .{ .fields = info.field_names.len - @intFromBool(queried) } });
            inline for (info.field_names) |name| {
                if (comptime queried and std.mem.eql(u8, name, "query_cond")) continue;
                try st.fieldPrefix(name);
                if (comptime queried and std.mem.eql(u8, name, "query")) try emit(s, v.query_cond) else try emit(s, @field(v, name));
            }
            try st.end();
        },
        .@"union" => switch (v) {
            inline else => |payload, tag| if (@TypeOf(payload) == void) try s.writer.print(".{s}", .{@tagName(tag)}) else {
                var st = try s.beginStruct(.{ .whitespace_style = .{ .fields = 1 } });
                try st.fieldPrefix(if (comptime std.mem.eql(u8, @tagName(tag), "query_cond")) "query" else @tagName(tag));
                try emit(s, payload);
                try st.end();
            },
        },
        .pointer => |info| if (info.size == .slice and info.child != u8) {
            var t = try s.beginTuple(.{ .whitespace_style = .{ .fields = v.len } });
            for (v) |item| {
                try t.fieldPrefix();
                try emit(s, item);
            }
            try t.end();
        } else try s.value(v, .{}),
        else => try s.value(v, .{}),
    }
}

fn emitLiteral(s: *std.zon.Serializer, l: Literal) std.Io.Writer.Error!void {
    switch (l.kind) {
        .none => try s.value(null, .{}),
        .int => try s.value(l.int, .{}),
        .float => try s.value(l.float, .{}),
        .flag => try s.value(l.int != 0, .{}),
        .name => if (l.quoted) try s.value(l.text, .{}) else try s.ident(l.text),
    }
}

/// Reads the literal behind `c.value`; one that is not a number, an enum literal, a string or a bool stays `.none` and `validate` says so.
fn resolve(c: *WorldCond, ast: *const std.zig.Ast, zoir: *const Zoir, arena: std.mem.Allocator) error{OutOfMemory}!void {
    const node = c.value orelse return;
    c.literal = try readLiteral(node, ast, zoir, arena);
}

/// A query node: `"name"` or `.{ .name = "name", .arg = literal }`. Anything else leaves the name empty, which `validate` refuses.
fn resolveQuery(node: Zoir.Node.Index, ast: *const std.zig.Ast, zoir: *const Zoir, arena: std.mem.Allocator) error{OutOfMemory}!QueryCond {
    switch (node.get(zoir)) {
        .string_literal => {
            const l = try readLiteral(node, ast, zoir, arena);
            return .{ .name = l.text };
        },
        .struct_literal => |st| {
            var q: QueryCond = .{ .name = "" };
            for (st.names, 0..) |field, i| {
                const key = field.get(zoir);
                const val = st.vals.at(@intCast(i));
                if (std.mem.eql(u8, key, "name")) {
                    const l = try readLiteral(val, ast, zoir, arena);
                    if (l.kind == .name and l.quoted) q.name = l.text;
                } else if (std.mem.eql(u8, key, "arg")) {
                    q.arg = try readLiteral(val, ast, zoir, arena);
                    q.arg_unreadable = q.arg.kind == .none;
                } else return .{ .name = "" };
            }
            return q;
        },
        else => return .{ .name = "" },
    }
}

fn readLiteral(node: Zoir.Node.Index, ast: *const std.zig.Ast, zoir: *const Zoir, arena: std.mem.Allocator) error{OutOfMemory}!Literal {
    return switch (node.get(zoir)) {
        .true => .{ .kind = .flag, .int = 1 },
        .false => .{ .kind = .flag, .int = 0 },
        .int_literal => |i| switch (i) {
            .small => |n| .{ .kind = .int, .int = n },
            .big => |b| if (b.toInt(i64)) |n| .{ .kind = .int, .int = n } else |_| .{},
        },
        .float_literal => |f| .{ .kind = .float, .float = @floatCast(f) },
        .enum_literal => |name| .{ .kind = .name, .text = try arena.dupe(u8, name.get(zoir)) },
        // A string is an enum or flag name, or the text a text field holds: `.value = "dogs"`.
        // (`parse` reads string literals from the tree, as `fromZoir` does, so the node's own text is empty.)
        .string_literal => blk: {
            var aw: std.Io.Writer.Allocating = .init(arena);
            const result = std.zig.ZonGen.parseStrLit(ast, node.getAstNode(zoir), &aw.writer) catch return error.OutOfMemory;
            switch (result) {
                .success => break :blk .{ .kind = .name, .text = aw.written(), .quoted = true },
                .failure => break :blk .{},
            }
        },
        else => .{},
    };
}

threadlocal var problem_buf: [192]u8 = undefined;

/// The reason a query call cannot run, or null. The text lives in a thread-local buffer until the next call.
fn queryProblem(q: QueryCond) ?[]const u8 {
    if (q.name.len == 0) return query_problem;
    if (q.arg_unreadable) return std.fmt.bufPrint(&problem_buf, "query \"{s}\": the arg cannot be read (it is an enum name, a number that fits i64, a bool or a string)", .{q.name}) catch "the arg of a query cannot be read";
    return null;
}

const query_problem = "a query is a name (\"boss_alive\") or .{ .name = \"rune_ready\", .arg = .fire }";

/// The first step that cannot run, one-based; `null` when the script is well formed.
pub fn validate(script: Script) ?Problem {
    if ((script.version orelse version) != version) return .{ .step = 0, .message = "unsupported script version (this host reads version 1)" };
    for (script.steps, 1..) |step, n| {
        const message: ?[]const u8 = switch (step) {
            .tap => |t| targetProblem(t),
            .long_press => |p| targetProblem(p.target) orelse if (p.frames == 0) "frames must be at least 1" else null,
            .drag => |d| targetProblem(d.from) orelse targetProblem(d.to) orelse if (d.frames == 0) "frames must be at least 1" else null,
            .hover => |t| targetProblem(t),
            .wheel => |w| targetProblem(w.target) orelse
                if (!std.math.isFinite(w.dx) or !std.math.isFinite(w.dy)) "dx and dy must be finite" else if (w.dx == 0 and w.dy == 0) "dx or dy must be non-zero" else null,
            .finger_down => |f| fingerProblem(f.finger) orelse targetProblem(f.at),
            .finger_move => |m| fingerProblem(m.finger) orelse targetProblem(m.to) orelse if (m.frames == 0) "frames must be at least 1" else null,
            .finger_up => |f| fingerProblem(f.finger),
            .finger_cancel => |f| fingerProblem(f),
            .fingers => |f| fingersProblem(f),
            .pinch => |p| targetProblem(p.center) orelse
                if (!std.math.isFinite(p.from) or !std.math.isFinite(p.to) or p.from < 0 or p.to < 0) "from and to must be finite and not negative" else if (p.frames == 0) "frames must be at least 1" else null,
            .text => |t| if (t.len > max_text) "text is longer than 1023 bytes" else null,
            .pad => |q| switch (q) {
                .axis => |m| if (!std.math.isFinite(m.value) or m.value < -1 or m.value > 1) "an axis value must be between -1 and 1" else null,
                else => null,
            },
            .clip => |c| if (c.name.len == 0) "clip needs a name" else if (c.at != null and !(std.math.isFinite(c.at.?) and c.at.? >= 0)) "at must be finite and not negative" else if (!std.math.isFinite(c.speed)) "speed must be finite" else if (c.on) |on| (if (on.len == 0) "on is a node path" else null) else null,
            .wait_seconds => |s| if (!std.math.isFinite(s) or s < 0 or s > max_wait_seconds) "seconds must be between 0 and 65535" else null,
            .key => |k| switch (k.key) {
                // mapKey does not take Alt+letter for a shortcut (AltGr typing), so it would arrive as a raw key.
                .select_all, .copy, .paste, .cut => if (k.alt) "alt with select_all, copy, paste or cut is not a shortcut" else null,
                else => null,
            },
            .expect => |e| switch (e) {
                .world => |c| c.problem(),
                .query => "a query must be resolved by script.parse",
                .query_cond => |q| queryProblem(q),
                .budget => |b| if (!profiler.enabled) "the profiler is not compiled in; build with -Dprofiler=true" else if (!profiler.knownMetric(b.metric)) "unknown budget metric (see script.Budget)" else if (!std.math.isFinite(b.value)) "budget value must be finite" else if (b.frames == 0 or b.frames > profiler.ring_len) "budget frames must be between 1 and 240" else null,
                else => null,
            },
            .capture => |request| captureProblem(request),
            .media_start => |m| if (!media.enabled) "media_start: " ++ media.off_message else if (m.dir.len == 0 or m.dir.len > media.max_dir) "dir must be 1 to 900 bytes" else if (m.every == 0) "every must be at least 1" else if (!m.video and !m.audio) "set video or audio" else null,
            .media_stop => if (!media.enabled) "media_stop: " ++ media.off_message else null,
            .wait_until => |w| blk: {
                const set = @as(u8, @intFromBool(w.visible != null)) + @intFromBool(w.hidden != null) +
                    @intFromBool(w.exists != null) + @intFromBool(w.text_equals != null) + @intFromBool(w.world != null) + @intFromBool(w.query != null or w.query_cond != null);
                if (set != 1) break :blk "set exactly one of visible, hidden, exists, text_equals, world, query";
                if (w.world) |c| break :blk c.problem();
                if (w.query != null) break :blk "a query must be resolved by script.parse";
                if (w.query_cond) |q| break :blk queryProblem(q);
                break :blk null;
            },
            else => null,
        };
        if (message) |m| return .{ .step = n, .message = m };
    }
    return null;
}

fn captureProblem(request: profiler.CaptureRequest) ?[]const u8 {
    if (!profiler.enabled) return "the profiler is not compiled in; build with -Dprofiler=true";
    return switch (request) {
        .frames => |frames| if (frames == 0 or frames > profiler.max_capture_frames) "capture frames must be between 1 and 4096" else null,
        .spike => |spike| if (!std.math.isFinite(spike.ms) or spike.ms <= 0) "capture spike ms must be finite and greater than 0" else if (spike.before > profiler.ring_len) "capture before must be at most 240" else null,
    };
}

fn fingerProblem(finger: u8) ?[]const u8 {
    return if (finger >= max_fingers) "finger must be 0 to 9" else null;
}

fn fingersProblem(f: Fingers) ?[]const u8 {
    if (f.frames == 0) return "frames must be at least 1";
    if (f.tracks.len == 0 or f.tracks.len > max_fingers) return "tracks must hold 1 to 10 fingers";
    var seen: u16 = 0;
    for (f.tracks) |t| {
        if (fingerProblem(t.finger)) |m| return m;
        const bit = @as(u16, 1) << @intCast(t.finger);
        if (seen & bit != 0) return "a finger appears in two tracks";
        seen |= bit;
        if (t.from) |from| if (targetProblem(from)) |m| return m;
        if (targetProblem(t.to)) |m| return m;
    }
    return null;
}

fn targetProblem(t: Target) ?[]const u8 {
    if (t.path != null) return if (t.x != null or t.y != null) "a target has either a path or x and y, not both" else null;
    return if (t.x == null or t.y == null) "a target needs a path, or both x and y" else null;
}

fn parseText(source: [:0]const u8, diagnostics: *std.zon.parse.Diagnostics, arena: std.mem.Allocator) !Script {
    return parse(std.testing.allocator, arena, source, diagnostics);
}

test "a script with every step kind parses" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const script = try parseText(
        \\.{
        \\    .seed = 7,
        \\    .steps = .{
        \\        .{ .wait_frames = 2 },
        \\        .{ .wait_seconds = 0.5 },
        \\        .{ .tap = .{ .path = "Page/Button" } },
        \\        .{ .tap = .{ .x = 10, .y = 20.5 } },
        \\        .{ .long_press = .{ .target = .{ .path = "A" }, .frames = 40 } },
        \\        .{ .drag = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .path = "B" } } },
        \\        .{ .key = .{ .key = .backspace, .shift = true } },
        \\        .{ .key_raw = .{ .code = 97 } },
        \\        .{ .text = "hi" },
        \\        .{ .wait_until = .{ .visible = "Done", .timeout_frames = 30 } },
        \\        .{ .expect = .{ .text = .{ .path = "Counter", .equals = "3" } } },
        \\        .{ .expect = .{ .not_visible = "Popup" } },
        \\        .{ .shot = "a.png" },
        \\        .{ .call = .{ .name = "reset" } },
        \\        .{ .log = "hello" },
        \\        .quit,
        \\    },
        \\}
    , &diagnostics, arena.allocator());
    try std.testing.expectEqual(@as(?u64, 7), script.seed);
    try std.testing.expectEqual(@as(u32, 36000), script.max_frames);
    try std.testing.expectEqual(@as(usize, 16), script.steps.len);
    try std.testing.expectEqualStrings("Page/Button", script.steps[2].tap.path.?);
    try std.testing.expectEqual(@as(u32, 10), script.steps[5].drag.frames);
    try std.testing.expectEqual(app.Key.backspace, script.steps[6].key.key);
    try std.testing.expectEqual(@as(u32, 30), script.steps[9].wait_until.timeout_frames);
    try std.testing.expect(script.steps[15] == .quit);
    try std.testing.expectEqual(@as(?Problem, null), validate(script));
}

test "hover and wheel steps parse and validate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const script = try parseText(
        \\.{ .steps = .{
        \\    .{ .hover = .{ .path = "Button" } },
        \\    .{ .wheel = .{ .target = .{ .x = 10, .y = 20 }, .dy = -3 } },
        \\} }
    , &diagnostics, arena.allocator());
    try std.testing.expectEqualStrings("Button", script.steps[0].hover.path.?);
    try std.testing.expectEqual(@as(f32, -3), script.steps[1].wheel.dy);
    try std.testing.expectEqual(@as(f32, 0), script.steps[1].wheel.dx);
    try std.testing.expectEqual(@as(?Problem, null), validate(script));
    const empty = [_]Step{.{ .wheel = .{ .target = .{ .path = "A" } } }};
    try std.testing.expectEqual(@as(usize, 1), validate(.{ .steps = &empty }).?.step);
    const nan = [_]Step{.{ .wheel = .{ .target = .{ .path = "A" }, .dy = std.math.nan(f32) } }};
    try std.testing.expect(validate(.{ .steps = &nan }) != null);
    const both = [_]Step{.{ .hover = .{ .path = "A", .x = 1 } }};
    try std.testing.expect(validate(.{ .steps = &both }) != null);
}

test "pad steps parse and validate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const script = try parseText(
        \\.{ .steps = .{
        \\    .{ .pad = .connect },
        \\    .{ .pad = .{ .button = .dpad_down } },
        \\    .{ .pad = .{ .axis = .{ .axis = .left_x, .value = -0.5 } } },
        \\    .{ .pad = .disconnect },
        \\    .{ .pad = .{ .button_down = .south } },
        \\    .{ .pad = .{ .button_up = .south } },
        \\} }
    , &diagnostics, arena.allocator());
    try std.testing.expectEqual(pad.Button.dpad_down, script.steps[1].pad.button);
    try std.testing.expectEqual(pad.Button.south, script.steps[4].pad.button_down);
    try std.testing.expectEqual(@as(f32, -0.5), script.steps[2].pad.axis.value);
    try std.testing.expectEqual(@as(?Problem, null), validate(script));
    const loud = [_]Step{.{ .pad = .{ .axis = .{ .axis = .left_x, .value = 2 } } }};
    try std.testing.expectEqual(@as(usize, 1), validate(.{ .steps = &loud }).?.step);
}

test "finger steps parse, serialise and validate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const source =
        \\.{ .steps = .{
        \\    .{ .finger_down = .{ .finger = 0, .at = .{ .x = 10, .y = 20 } } },
        \\    .{ .finger_move = .{ .finger = 0, .to = .{ .path = "A" }, .frames = 5 } },
        \\    .{ .finger_up = .{ .finger = 0 } },
        \\    .{ .finger_cancel = 3 },
        \\    .{ .fingers = .{ .frames = 8, .tracks = .{
        \\        .{ .finger = 0, .from = .{ .x = 1, .y = 2 }, .to = .{ .x = 3, .y = 4 } },
        \\        .{ .finger = 1, .to = .{ .x = 5, .y = 6 }, .up = false },
        \\    } } },
        \\    .{ .pinch = .{ .center = .{ .x = 50, .y = 60 }, .from = 80, .to = 240 } },
        \\} }
    ;
    const script = try parseText(source, &diagnostics, arena.allocator());
    try std.testing.expectEqual(@as(usize, 6), script.steps.len);
    try std.testing.expectEqual(@as(u32, 5), script.steps[1].finger_move.frames);
    try std.testing.expectEqual(@as(u8, 3), script.steps[3].finger_cancel);
    try std.testing.expectEqual(@as(usize, 2), script.steps[4].fingers.tracks.len);
    try std.testing.expect(script.steps[4].fingers.tracks[0].up and !script.steps[4].fingers.tracks[1].up);
    try std.testing.expectEqual(@as(u32, 10), script.steps[5].pinch.frames);
    try std.testing.expectEqual(@as(?Problem, null), validate(script));

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try serialize(script, &out.writer);
    const text = try std.testing.allocator.dupeSentinel(u8, out.written(), 0);
    defer std.testing.allocator.free(text);
    const again = try parseText(text, &diagnostics, arena.allocator());
    try std.testing.expectEqual(@as(usize, 6), again.steps.len);
    try std.testing.expectEqual(@as(f32, 240), again.steps[5].pinch.to);

    const bad_finger = [_]Step{.{ .finger_up = .{ .finger = 10 } }};
    try std.testing.expectEqual(@as(usize, 1), validate(.{ .steps = &bad_finger }).?.step);
    const no_frames = [_]Step{.{ .finger_move = .{ .finger = 0, .to = .{ .x = 0, .y = 0 }, .frames = 0 } }};
    try std.testing.expect(validate(.{ .steps = &no_frames }) != null);
    const twice = [_]FingerTrack{ .{ .finger = 2, .to = .{ .x = 0, .y = 0 } }, .{ .finger = 2, .to = .{ .x = 1, .y = 1 } } };
    try std.testing.expect(validate(.{ .steps = &.{.{ .fingers = .{ .tracks = &twice } }} }) != null);
    try std.testing.expect(validate(.{ .steps = &.{.{ .fingers = .{ .tracks = &.{} } }} }) != null);
    const nan_pinch = [_]Step{.{ .pinch = .{ .center = .{ .x = 0, .y = 0 }, .from = std.math.nan(f32), .to = 1 } }};
    try std.testing.expect(validate(.{ .steps = &nan_pinch }) != null);
}

test "capture steps parse count and spike requests" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try parseText(
        \\.{ .steps = .{
        \\    .{ .capture = .{ .frames = 120 } },
        \\    .{ .capture = .{ .spike = .{ .ms = 18.5, .before = 30 } } },
        \\} }
    , &diagnostics, arena.allocator());
    try std.testing.expectEqual(@as(u32, 120), parsed.steps[0].capture.frames);
    try std.testing.expectEqual(@as(f64, 18.5), parsed.steps[1].capture.spike.ms);
    try std.testing.expectEqual(@as(u32, 30), parsed.steps[1].capture.spike.before);
    try std.testing.expectEqual(if (profiler.enabled) @as(?Problem, null) else @as(?Problem, .{ .step = 1, .message = "the profiler is not compiled in; build with -Dprofiler=true" }), validate(parsed));

    for ([_]Step{
        .{ .capture = .{ .frames = 0 } },
        .{ .capture = .{ .frames = 4097 } },
        .{ .capture = .{ .spike = .{ .ms = 0 } } },
        .{ .capture = .{ .spike = .{ .ms = 12, .before = 241 } } },
    }) |step| try std.testing.expect(validate(.{ .steps = &.{step} }) != null);
}

test "media steps parse and validate" {
    if (comptime !media.enabled) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try parseText(
        \\.{ .steps = .{
        \\    .{ .media_start = .{ .dir = "clip", .every = 2, .audio = false } },
        \\    .media_stop,
        \\} }
    , &diagnostics, arena.allocator());
    try std.testing.expectEqualStrings("clip", parsed.steps[0].media_start.dir);
    try std.testing.expectEqual(@as(u32, 2), parsed.steps[0].media_start.every);
    try std.testing.expect(parsed.steps[0].media_start.video and !parsed.steps[0].media_start.audio);
    try std.testing.expectEqual(@as(?Problem, null), validate(parsed));
    for ([_]MediaStart{ .{ .dir = "" }, .{ .dir = "c", .every = 0 }, .{ .dir = "c", .video = false, .audio = false } }) |bad| {
        try std.testing.expectEqual(@as(usize, 1), validate(.{ .steps = &.{.{ .media_start = bad }} }).?.step);
    }
}

test "a syntax or type error reports the line and column" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    try std.testing.expectError(error.ParseZon, parseText(
        \\.{
        \\    .steps = .{ .{ .tap = .{ .path = 5 } } },
        \\}
    , &diagnostics, arena.allocator()));
    var out: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try w.print("{f}", .{diagnostics.fmt("smoke.zon")});
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "smoke.zon:2:") != null);

    try std.testing.expectError(error.ParseZon, parseText(".{ .steps = .{ .{ .tapp = .{} } } }", &diagnostics, arena.allocator()));
}

test "validation names the offending step" {
    const bad = [_]Step{
        .{ .tap = .{ .path = "A" } },
        .{ .tap = .{ .path = "A", .x = 1 } },
    };
    try std.testing.expectEqual(@as(usize, 2), validate(.{ .steps = &bad }).?.step);
    const both = [_]Step{.{ .wait_until = .{ .visible = "A", .hidden = "B" } }};
    try std.testing.expectEqual(@as(usize, 1), validate(.{ .steps = &both }).?.step);
    const none = [_]Step{.{ .tap = .{ .x = 1 } }};
    try std.testing.expect(validate(.{ .steps = &none }) != null);
}

test "versions, absurd waits and alt shortcuts are rejected" {
    const parsed_steps = [_]Step{.{ .quit = {} }};
    try std.testing.expectEqual(@as(?Problem, null), validate(.{ .version = 1, .steps = &parsed_steps }));
    try std.testing.expectEqual(@as(usize, 0), validate(.{ .version = 2, .steps = &parsed_steps }).?.step);
    for ([_]f32{ 70000, std.math.inf(f32), std.math.nan(f32), -1 }) |seconds| {
        const waits = [_]Step{.{ .wait_seconds = seconds }};
        try std.testing.expectEqual(@as(usize, 1), validate(.{ .steps = &waits }).?.step);
    }
    const shortcut = [_]Step{.{ .key = .{ .key = .paste, .alt = true } }};
    try std.testing.expect(validate(.{ .steps = &shortcut }) != null);
    const word = [_]Step{.{ .key = .{ .key = .left, .alt = true } }};
    try std.testing.expectEqual(@as(?Problem, null), validate(.{ .steps = &word }));
}

test "a script without a version is version 1 and a higher one is rejected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const plain = try parseText(".{ .steps = .{} }", &diagnostics, arena.allocator());
    try std.testing.expectEqual(@as(?u32, null), plain.version);
    try std.testing.expectEqual(@as(?Problem, null), validate(plain));
    const future = try parseText(".{ .version = 2, .steps = .{} }", &diagnostics, arena.allocator());
    try std.testing.expect(validate(future) != null);
}

test "emit writes what std.zon.stringify writes for the same shapes (scene-edit's journals stay byte-identical)" {
    const recorded: Recorded = .{ .seed = 4, .steps = &.{
        .{ .wait_frames = 3 },
        .{ .tap = .{ .path = "Menu/Play" } },
        .{ .tap = .{ .x = 1, .y = 2 } },
        .{ .drag = .{ .from = .{ .x = 1, .y = 2 }, .to = .{ .path = "B" } } },
        .{ .long_press = .{ .target = .{ .path = "A" }, .frames = 9 } },
        .{ .text = "hello \"there\"" },
        .{ .key = .{ .key = .enter, .ctrl = true } },
    } };
    var mine: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer mine.deinit();
    var theirs: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer theirs.deinit();
    var s: std.zon.Serializer = .{ .writer = &mine.writer };
    try emit(&s, recorded);
    try std.zon.stringify.serialize(recorded, .{ .whitespace = true }, &theirs.writer);
    try std.testing.expectEqualStrings(theirs.written(), mine.written());
    // The null optionals are written, as stringify's default does.
    try std.testing.expect(std.mem.indexOf(u8, mine.written(), ".version = null") != null);
}

test "a query arg that cannot be read is a problem naming the query, not 'no arg'" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const bad = [_][:0]const u8{
        ".{ .steps = .{ .{ .expect = .{ .query = .{ .name = \"rune_ready\", .arg = null } } } } }",
        ".{ .steps = .{ .{ .expect = .{ .query = .{ .name = \"rune_ready\", .arg = .{ .x = 1 } } } } } }",
        ".{ .steps = .{ .{ .wait_until = .{ .query = .{ .name = \"rune_ready\", .arg = 99999999999999999999 } } } } }",
    };
    for (bad) |source| {
        const script = try parseText(source, &diagnostics, arena.allocator());
        const problem = validate(script) orelse return error.TestExpectedProblem;
        try std.testing.expectEqual(@as(usize, 1), problem.step);
        try std.testing.expect(std.mem.indexOf(u8, problem.message, "query \"rune_ready\": the arg cannot be read") != null);
    }
    // Readable args, and no arg at all, stay fine.
    const good = [_][:0]const u8{
        ".{ .steps = .{ .{ .expect = .{ .query = .{ .name = \"q\", .arg = .fire } } } } }",
        ".{ .steps = .{ .{ .expect = .{ .query = .{ .name = \"q\" } } } } }",
        ".{ .steps = .{ .{ .expect = .{ .query = \"q\" } } } }",
        ".{ .steps = .{ .{ .wait_until = .{ .query = .{ .name = \"q\", .arg = -5 } } } } }",
    };
    for (good) |source| {
        const script = try parseText(source, &diagnostics, arena.allocator());
        try std.testing.expectEqual(@as(?Problem, null), validate(script));
    }
}

test "a plain query serialises exactly as it did when it was a string field" {
    // The shapes before the query could take an argument: `query` a plain string in both forms.
    const OldWait = struct {
        visible: ?[]const u8 = null,
        hidden: ?[]const u8 = null,
        exists: ?[]const u8 = null,
        text_equals: ?TextCheck = null,
        world: ?u8 = null, // the old field's text is `null` here too; WorldCond cannot go through std's serializer
        query: ?[]const u8 = null,
        timeout_frames: u32 = 600,
    };
    const OldStep = union(enum) { wait_until: OldWait, expect: union(enum) { query: []const u8 } };
    const OldScript = struct { version: ?u32 = null, seed: ?u64 = null, max_frames: u32 = 36000, steps: []const OldStep };
    const old: OldScript = .{ .steps = &.{
        .{ .wait_until = .{ .query = "x", .timeout_frames = 5 } },
        .{ .expect = .{ .query = "x" } },
    } };
    const now: Script = .{ .steps = &.{
        .{ .wait_until = .{ .query_cond = .{ .name = "x" }, .timeout_frames = 5 } },
        .{ .expect = .{ .query_cond = .{ .name = "x" } } },
    } };
    var theirs: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer theirs.deinit();
    var mine: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer mine.deinit();
    try std.zon.stringify.serialize(old, .{ .whitespace = true }, &theirs.writer);
    try serialize(now, &mine.writer);
    try std.testing.expectEqualStrings(theirs.written(), mine.written());
    // And the text parses back to the same call.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const again = try parseText(try arena.allocator().dupeSentinel(u8, mine.written(), 0), &diagnostics, arena.allocator());
    try std.testing.expectEqualStrings("x", again.steps[0].wait_until.query_cond.?.name);
    try std.testing.expectEqualStrings("x", again.steps[1].expect.query_cond.name);
}
