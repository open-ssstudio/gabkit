//! Encodes frames on the recorder thread and publishes the completed file on a writer thread.
const std = @import("std");
const data = @import("profile_capture.zig");
const timeline = @import("profile_timeline.zig");

pub const Request = union(enum) {
    frames: u32,
    spike: struct { ms: f64, before: u32 = 60 },
};
pub const Status = enum(u8) { idle, pending, ready, failed };
pub const max_frames = 4096;
const pages = std.heap.page_allocator;
const no_events: []data.Event = &.{};
const unmapped = std.math.maxInt(u16);
const hostlog = @import("log.zig");

pub const Capture = struct {
    request: Request = .{ .frames = 0 },
    state: std.atomic.Value(Status) = .init(.idle),
    write_error: ?anyerror = null,
    worker: ?std.Thread = null,
    signal: std.Io.Event = .unset,
    reserved: bool = false,
    armed: bool = false,
    phase: std.atomic.Value(enum(u8) { encode, write, publish, cancelled }) = .init(.encode),
    truncated: bool = false,
    generation: u64 = 0,
    written: usize = 0,
    file_path: [1024]u8 = @splat(0),
    path_len: usize = 0,
    replace: bool = false,
    names: [timeline.max_names][]const u8 = @splat(&.{}),
    threads: [timeline.max_tracks][]const u8 = @splat(&.{}),
    names_len: u16 = 0,
    threads_len: u16 = 0,
    name_map: [timeline.max_names]u16 = @splat(0),
    thread_map: [timeline.max_tracks]u16 = @splat(0),
    writer: std.Io.Writer = .failing,
    scratch: []data.Event = no_events,
    buffer: []u8 = &.{},

    pub fn requestFile(c: *Capture, req: Request, out_dir: []const u8, basename: ?[]const u8, index: u64, config: timeline.Config, in_frame: bool) ![]const u8 {
        if (c.status() == .pending) return error.CapturePending;
        try validate(req, basename, config);
        var default_buf: [64]u8 = undefined;
        const file = basename orelse generated: {
            var suffix: u64 = undefined;
            std.Io.Threaded.global_single_threaded.io().random(std.mem.asBytes(&suffix));
            break :generated try std.fmt.bufPrint(&default_buf, "capture-{d}-{x:0>16}.gkprof", .{ index, suffix });
        };
        var path_buf: [1024]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ out_dir, file });
        if (!in_frame) try c.arm(config);
        @memcpy(c.file_path[0..path.len], path);
        c.path_len = path.len;
        c.replace = basename != null;
        c.request = req;
        c.reserved = in_frame;
        c.generation +%= 1;
        c.state.store(.pending, .monotonic);
        return c.file_path[0..path.len];
    }

    pub fn armReserved(c: *Capture, config: timeline.Config) void {
        if (!c.reserved) return;
        c.reserved = false;
        c.arm(config) catch |err| {
            c.write_error = err;
            c.state.store(.failed, .release);
        };
    }

    fn arm(c: *Capture, config: timeline.Config) !void {
        c.join();
        const buffer = try pages.alloc(u8, config.capture_bytes);
        errdefer pages.free(buffer);
        const scratch = try pages.alloc(data.Event, config.frame_events);
        errdefer pages.free(scratch);
        c.signal.reset();
        c.worker = try std.Thread.spawn(.{}, writeJob, .{c});
        c.written = 0;
        c.names_len = 0;
        c.threads_len = 0;
        @memset(&c.name_map, unmapped);
        @memset(&c.thread_map, unmapped);
        c.buffer = buffer;
        c.scratch = scratch;
        c.writer = .fixed(buffer);
        c.truncated = false;
        c.phase.store(.encode, .monotonic);
        c.armed = true;
    }

    fn validate(req: Request, basename: ?[]const u8, config: timeline.Config) !void {
        switch (req) {
            .frames => |count| if (count == 0 or count > max_frames) return error.InvalidFrameCount,
            .spike => |s| {
                if (!std.math.isFinite(s.ms) or s.ms <= 0 or s.before > timeline.history_len) return error.InvalidSpike;
                const frames = @min(s.before, config.history_frames) + 1;
                if (frames * data.frameByteBound(config.frame_events) > config.capture_bytes) return error.SpikeCaptureTooLarge;
            },
        }
        if (basename) |file| {
            if (file.len <= ".gkprof".len or !std.mem.endsWith(u8, file, ".gkprof") or
                std.mem.indexOfAny(u8, file, "/\\:\x00") != null or std.mem.indexOfAny(u8, file, "\r\n") != null)
                return error.InvalidCaptureName;
        }
    }

    pub fn add(c: *Capture, frame: data.Frame) bool {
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
        const end = c.writer.end;
        data.writeFrame(&c.writer, mapped) catch {
            c.writer.end = end;
            c.truncated = true;
            c.submit();
            return false;
        };
        c.written += 1;
        return true;
    }

    pub fn status(c: *const Capture) Status {
        return c.state.load(.acquire);
    }

    pub fn failure(c: *const Capture) ?anyerror {
        return if (c.status() == .failed) c.write_error else null;
    }

    pub fn submit(c: *Capture) void {
        c.armed = false;
        c.phase.store(.write, .monotonic);
        c.signal.set(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn cancel(c: *Capture) void {
        if (c.reserved) {
            c.reserved = false;
            c.state.store(.idle, .monotonic);
        } else if (c.armed) {
            c.armed = false;
            c.phase.store(.cancelled, .monotonic);
            c.signal.set(std.Io.Threaded.global_single_threaded.io());
            c.join();
        } else {
            _ = c.phase.cmpxchgStrong(.write, .cancelled, .acq_rel, .monotonic);
        }
    }

    pub fn join(c: *Capture) void {
        if (c.worker) |thread| {
            thread.join();
            c.worker = null;
        }
    }

    fn writeJob(c: *Capture) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        c.signal.waitUncancelable(io);
        const result: Status = if (c.phase.load(.acquire) == .cancelled) .idle else if (c.writeFile(io)) |published|
            if (published) .ready else .idle
        else |err| failed: {
            c.write_error = err;
            hostlog.scoped(.default).warn("profiler capture: {s}", .{hostlog.errorText(err)});
            break :failed .failed;
        };
        pages.free(c.buffer);
        pages.free(c.scratch);
        c.buffer = &.{};
        c.scratch = no_events;
        c.state.store(result, .release);
    }

    fn writeFile(c: *Capture, io: std.Io) !bool {
        const dir = std.Io.Dir.cwd();
        var file = try dir.createFileAtomic(io, c.file_path[0..c.path_len], .{ .make_path = true, .replace = c.replace });
        defer file.deinit(io);
        var buffer: [4096]u8 = undefined;
        var output = file.file.writerStreaming(io, &buffer);
        data.writeHeaderWithFlag(&output.interface, c.threads[0..c.threads_len], c.names[0..c.names_len], c.written, c.truncated) catch |err|
            return output.err orelse err;
        output.interface.writeAll(c.writer.buffered()) catch |err| return output.err orelse err;
        output.interface.flush() catch |err| return output.err orelse err;
        // The rename or link is irrevocable once this transition succeeds.
        if (c.phase.cmpxchgStrong(.write, .publish, .acq_rel, .acquire) != null) return false;
        if (c.replace) try file.replace(io) else try file.link(io);
        return true;
    }
};
