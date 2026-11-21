//! `--gk-record`: real input becomes a script. Gestures turn into `tap`, `long_press` and `drag` steps (a drag keeps its
//! end points and duration, not its path); idle frames become `wait_frames`. Replay serialises input, one step per
//! frame at least, so two events in the same frame replay a frame apart.
const std = @import("std");
const script = @import("script.zig");
const app = @import("../app.zig");
const Vec2 = @import("../../root.zig").input.Vec2;

pub const Recorder = struct {
    /// Owns the step list and every string in it.
    arena: std.heap.ArenaAllocator,
    steps: std.ArrayList(script.Step) = .empty,
    /// The frame at which the next appended step starts when replayed; the first pump runs at frame 1.
    cursor: u32 = 1,
    press: ?Press = null,

    const Press = struct { frame: u32, at: Vec2, from: script.Target, moved: bool = false };
    /// A press that strays further than this (drawable pixels) is a drag.
    const slop = 12;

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

    pub fn move(r: *Recorder, pos: Vec2) void {
        const p = &(r.press orelse return);
        if (@abs(pos.x - p.at.x) > slop or @abs(pos.y - p.at.y) > slop) p.moved = true;
    }

    pub fn up(r: *Recorder, frame: u32, pos: Vec2, name: ?[]const u8) !void {
        const p = r.press orelse return;
        r.press = null;
        const frames = @max(1, frame -| p.frame);
        const start = try r.place(p.frame);
        try r.steps.append(r.arena.allocator(), if (p.moved)
            .{ .drag = .{ .from = p.from, .to = try r.target(pos, name), .frames = frames } }
        else if (frames == 1)
            .{ .tap = p.from }
        else
            .{ .long_press = .{ .target = p.from, .frames = frames } });
        r.cursor = start + frames + 1;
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

    pub fn text(r: *Recorder, frame: u32, bytes: []const u8) !void {
        const start = try r.place(frame);
        try r.steps.append(r.arena.allocator(), .{ .text = try r.arena.allocator().dupe(u8, bytes) });
        r.cursor = start + 1;
    }

    /// Writes the recording as a `.zon` script.
    pub fn write(r: *const Recorder, w: *std.Io.Writer, seed: ?u64) !void {
        try std.zon.stringify.serialize(script.Script{ .seed = seed, .steps = r.steps.items }, .{ .emit_default_optional_fields = false }, w);
        try w.writeByte('\n');
    }
};
