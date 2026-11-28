//! A capture collects encoded frames in fixed storage. Only the final frame boundary opens a file.
const std = @import("std");
const data = @import("profile_capture.zig");
const timeline = @import("profile_timeline.zig");

pub const Request = union(enum) {
    frames: u32,
    spike: struct { ms: f64, before: u32 = 60 },
};
pub const Status = enum { idle, pending, ready, failed };
pub const max_frames = 4096;
const buffer_size = 32 * 1024 * 1024;
const unmapped = std.math.maxInt(u16);

pub const Capture = struct {
    request: Request = .{ .frames = 0 },
    status: Status = .idle,
    generation: u64 = 0,
    written: usize = 0,
    file_path: [1024]u8 = undefined,
    path_len: usize = 0,
    replace: bool = false,
    names: [timeline.max_names][]const u8 = undefined,
    threads: [timeline.max_threads][]const u8 = undefined,
    names_len: u16 = 0,
    threads_len: u8 = 0,
    name_map: [timeline.max_names]u16 = undefined,
    thread_map: [timeline.max_threads]u16 = undefined,
    writer: std.Io.Writer = undefined,
    scratch: [timeline.max_events]data.Event = undefined,
    buffer: [buffer_size]u8 = undefined,

    pub fn requestFile(c: *Capture, req: Request, out_dir: []const u8, basename: ?[]const u8, index: u64) ![]const u8 {
        if (c.status == .pending) return error.CapturePending;
        try validate(req, basename);
        var default_buf: [64]u8 = undefined;
        const file = basename orelse generated: {
            var suffix: u64 = undefined;
            std.Io.Threaded.global_single_threaded.io().random(std.mem.asBytes(&suffix));
            break :generated try std.fmt.bufPrint(&default_buf, "capture-{d}-{x:0>16}.gkprof", .{ index, suffix });
        };
        const path = try std.fmt.bufPrint(&c.file_path, "{s}/{s}", .{ out_dir, file });
        c.path_len = path.len;
        c.replace = basename != null;
        c.request = req;
        c.written = 0;
        c.names_len = 0;
        c.threads_len = 0;
        @memset(&c.name_map, unmapped);
        @memset(&c.thread_map, unmapped);
        c.writer = .fixed(&c.buffer);
        c.generation +%= 1;
        c.status = .pending;
        return path;
    }

    fn validate(req: Request, basename: ?[]const u8) !void {
        switch (req) {
            .frames => |count| if (count == 0 or count > max_frames) return error.InvalidFrameCount,
            .spike => |s| if (!std.math.isFinite(s.ms) or s.ms <= 0 or s.before > timeline.history_len) return error.InvalidSpike,
        }
        if (basename) |file| {
            if (file.len <= ".gkprof".len or !std.mem.endsWith(u8, file, ".gkprof") or
                std.mem.indexOfAny(u8, file, "/\\:\x00") != null or std.mem.indexOfAny(u8, file, "\r\n") != null)
                return error.InvalidCaptureName;
        }
    }

    pub fn add(c: *Capture, frame: data.Frame) !void {
        for (frame.events, c.scratch[0..frame.events.len]) |event, *copy| {
            copy.* = event;
            const name_id = &c.name_map[event.name];
            if (name_id.* == unmapped) {
                name_id.* = c.names_len;
                c.names[c.names_len] = timeline.name(event.name);
                c.names_len += 1;
            }
            copy.name = name_id.*;
            const thread_id = &c.thread_map[event.thread];
            if (thread_id.* == unmapped) {
                thread_id.* = c.threads_len;
                c.threads[c.threads_len] = timeline.threadName(event.thread);
                c.threads_len += 1;
            }
            copy.thread = @intCast(thread_id.*);
        }
        var mapped = frame;
        mapped.events = c.scratch[0..frame.events.len];
        try data.writeFrame(&c.writer, mapped);
        c.written += 1;
    }

    pub fn commit(c: *Capture) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir = std.Io.Dir.cwd();
        var file = try dir.createFileAtomic(io, c.file_path[0..c.path_len], .{ .make_path = true, .replace = c.replace });
        defer file.deinit(io);
        var buffer: [4096]u8 = undefined;
        var output = file.file.writerStreaming(io, &buffer);
        try data.writeHeader(&output.interface, c.threads[0..c.threads_len], c.names[0..c.names_len], c.written);
        try output.interface.writeAll(c.writer.buffered());
        try output.interface.flush();
        try file.file.sync(io);
        if (c.replace) try file.replace(io) else try file.link(io);
        c.status = .ready;
    }
};
