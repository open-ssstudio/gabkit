//! `--gk-record`: real input becomes a script. A gesture becomes `tap`, `long_press` or `drag` as the shell's pointer
//! tracker classified it when the finger lifted (a drag keeps its end points and duration, not its path); idle frames
//! become `wait_frames`. Replay serialises input, one step per frame at least, so two events in the same frame replay
//! a frame apart. Steps do not nest, so a key typed while a press is held is written before that press.
const std = @import("std");
const script = @import("script.zig");
const app = @import("../app.zig");
const input = @import("../../root.zig").input;
const Vec2 = input.Vec2;

pub const Recorder = struct {
    /// Owns the step list and every string in it.
    arena: std.heap.ArenaAllocator,
    steps: std.ArrayList(script.RecordedStep) = .empty,
    /// The frame at which the next appended step starts when replayed; the first pump runs at frame 1.
    cursor: u32 = 1,
    press: ?Press = null,

    const Press = struct { frame: u32, at: Vec2, from: script.Target };

    pub fn init(gpa: std.mem.Allocator) Recorder {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(r: *Recorder) void {
        r.arena.deinit();
    }

    fn target(r: *Recorder, pos: Vec2, name: ?[]const u8) !script.Target {
        if (name) |n| return .{ .path = try r.arena.allocator().dupe(u8, n) };
        return .{ .x = pos.x, .y = pos.y };
    }

    /// Appends the idle wait before a step that wants to start at `frame`; returns the frame it really starts at.
    fn place(r: *Recorder, frame: u32) !u32 {
        if (frame > r.cursor) try r.steps.append(r.arena.allocator(), .{ .wait_frames = frame - r.cursor });
        return @max(frame, r.cursor);
    }

    pub fn down(r: *Recorder, frame: u32, pos: Vec2, name: ?[]const u8) !void {
        r.press = .{ .frame = frame, .at = pos, .from = try r.target(pos, name) };
    }

    /// `kind` is the tracker's classification of the finished press.
    pub fn up(r: *Recorder, frame: u32, pos: Vec2, kind: input.InputType) !void {
        const p = r.press orelse return;
        r.press = null;
        const frames = @max(1, frame -| p.frame);
        const start = try r.place(p.frame);
        const step: script.RecordedStep = switch (kind) {
            // A swipe is a distance and a direction: coordinates keep them where node centres would not.
            .swipe, .drag => .{ .drag = .{ .from = .{ .x = p.at.x, .y = p.at.y }, .to = .{ .x = pos.x, .y = pos.y }, .frames = frames } },
            .long_press => .{ .long_press = .{ .target = p.from, .frames = frames } },
            // A tap replays as one frame down; its real duration only moves the next step's wait.
            .tap, .none => .{ .tap = p.from },
        };
        try r.steps.append(r.arena.allocator(), step);
        r.cursor = start + (if (step == .tap) 2 else frames + 1);
    }

    pub fn key(r: *Recorder, frame: u32, code: u32, mod: u16) !void {
        const start = try r.place(frame);
        const mapped = app.mapKey(code, mod, false);
        try r.steps.append(r.arena.allocator(), if (mapped) |k|
            .{ .key = .{ .key = k.key, .shift = k.shift, .ctrl = k.ctrl, .alt = k.alt } }
        else
            .{ .key_raw = .{ .code = code, .mod = mod } });
        r.cursor = start + 1;
    }

    /// Records one input of a real pad at `frame`, as a `pad` step.
    pub fn pad(r: *Recorder, frame: u32, step: script.PadStep) !void {
        const start = try r.place(frame);
        try r.steps.append(r.arena.allocator(), .{ .pad = step });
        r.cursor = start + 1;
    }

    pub fn text(r: *Recorder, frame: u32, bytes: []const u8) !void {
        const start = try r.place(frame);
        try r.steps.append(r.arena.allocator(), .{ .text = try r.arena.allocator().dupe(u8, bytes) });
        r.cursor = start + 1;
    }

    /// Writes the recording as a `.zon` script.
    pub fn write(r: *const Recorder, w: *std.Io.Writer, seed: ?u64) !void {
        try std.zon.stringify.serialize(script.Recorded{ .version = script.version, .seed = seed, .steps = r.steps.items }, .{ .emit_default_optional_fields = false }, w);
        try w.writeByte('\n');
    }
};
