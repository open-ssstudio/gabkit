//! Records semantic actions and retains the recipe for each reversible edit.
const std = @import("std");
const CommandError = @import("command-error.zig").CommandError;
const host = @import("gk_host");
const model = @import("model.zig");
const Call = host.agent.format.Call;
const Step = host.agent.Step;
const a = std.heap.c_allocator;

pub const RecordingInfo = struct {
    // Bump when semantic scene commands change incompatibly.
    pub const command_version = 1;
    version: u32,
    fixed_hz: ?u16 = null,
};

pub const Journal = struct {
    fixed_hz: ?u16 = null,
    path: ?[]const u8 = null,
    data: std.heap.ArenaAllocator = .init(a),
    timeline: std.ArrayList(Step) = .empty,
    edits: std.ArrayList(Edit) = .empty,
    waiting: u32 = 0,
    prepared: bool = false,

    const Edit = struct { call: Call, next_id: usize, selection: ?model.Id };

    pub fn deinit(j: *Journal) void {
        j.edits.deinit(a);
        j.timeline.deinit(a);
        j.data.deinit();
    }

    pub fn prepare(j: *Journal, call: Call, edit: bool) !?Call {
        std.debug.assert(!j.prepared);
        if (j.path == null and !edit) return null;
        if (j.path != null) try j.timeline.ensureUnusedCapacity(a, 2);
        if (edit) try j.edits.ensureUnusedCapacity(a, 1);
        const args = try j.data.allocator().dupe(u8, call.args);
        j.prepared = true;
        return .{ .name = call.name, .args = args };
    }

    pub fn discard(j: *Journal, call: Call) void {
        std.debug.assert(j.prepared);
        j.prepared = false;
        j.data.allocator().free(call.args);
    }

    pub fn commit(j: *Journal, owned: Call, cursor: ?usize, next_id: usize, selection: ?model.Id) void {
        std.debug.assert(j.prepared);
        j.prepared = false;
        if (j.path != null) {
            if (j.waiting != 0) {
                j.timeline.appendAssumeCapacity(.{ .wait_frames = j.waiting });
                j.waiting = 0;
            }
            j.timeline.appendAssumeCapacity(.{ .call = owned });
        }
        if (cursor) |i| {
            j.edits.shrinkRetainingCapacity(i);
            j.edits.appendAssumeCapacity(.{ .call = owned, .next_id = next_id, .selection = selection });
        }
    }

    pub fn recordInitial(j: *Journal, mode: model.Mode, roots: []const [:0]const u8) !void {
        if (j.path == null) return;
        const args = try std.json.Stringify.valueAlloc(j.data.allocator(), .{ .mode = mode }, .{});
        try j.timeline.append(a, .{ .call = .{ .name = "set_mode", .args = args } });
        try j.openRoots(roots);
    }

    pub fn openRoots(j: *Journal, roots: []const [:0]const u8) !void {
        if (j.path == null or roots.len == 0) return;
        std.debug.assert(!j.prepared);
        for (roots) |path| {
            const payload = try std.json.Stringify.valueAlloc(j.data.allocator(), .{ .root = path }, .{});
            try j.timeline.append(a, .{ .call = .{ .name = "open_root", .args = payload } });
        }
    }

    fn flushTime(j: *Journal) !void {
        if (j.waiting == 0) return;
        try j.timeline.append(a, .{ .wait_frames = j.waiting });
        j.waiting = 0;
    }

    pub fn save(j: *Journal, io: std.Io) !void {
        const path = j.path orelse return;
        try j.flushTime();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var steps: std.ArrayList(Step) = .empty;
        const arena = j.data.allocator();
        try append(&steps, arena, "recording_info", RecordingInfo{
            .version = RecordingInfo.command_version,
            .fixed_hz = j.fixed_hz.?,
        });
        try steps.appendSlice(arena, j.timeline.items);
        try script(steps.items, &out.writer);
        if (std.fs.path.dirname(path)) |dir| if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(io, dir);
        try writeScript(io, .cwd(), path, out.written());
    }

    pub fn writeScript(io: std.Io, dir: std.Io.Dir, path: []const u8, contents: []const u8) !void {
        var file = try dir.createFileAtomic(io, path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, contents);
        try file.replace(io);
    }

    fn script(steps: []const Step, out: *std.Io.Writer) !void {
        var max_frames: u32 = 36000;
        for (steps) |step| if (step == .wait_frames) {
            max_frames +|= step.wait_frames;
        };
        try std.zon.stringify.serialize(host.agent.Script{ .steps = steps, .max_frames = max_frames }, .{ .whitespace = true }, out);
        try out.writeByte('\n');
    }

    fn append(steps: *std.ArrayList(Step), arena: std.mem.Allocator, name: []const u8, args: anytype) !void {
        try steps.append(arena, .{ .call = .{ .name = name, .args = try std.json.Stringify.valueAlloc(arena, args, .{}) } });
    }

    pub const max_id_gap = 4096;

    fn reserve(steps: *std.ArrayList(Step), arena: std.mem.Allocator, next: *usize, target: usize) !void {
        while (next.* < target) {
            next.* += @min(max_id_gap, target - next.*);
            try append(steps, arena, "reserve_ids", .{ .next_id = next.* });
        }
    }

    fn select(steps: *std.ArrayList(Step), arena: std.mem.Allocator, id: ?model.Id) !void {
        try append(steps, arena, "select_path", .{ .ref = if (id) |i| try std.fmt.allocPrint(arena, "#{d}", .{i}) else null });
    }

    pub fn history(j: *const Journal, w: anytype, as_script: bool, path: ?[]const u8, page: @import("queries.zig").Page, out: *std.Io.Writer) !void {
        try page.validate();
        if (!as_script) {
            if (path != null) return CommandError.InvalidArg;
            const total = j.edits.items.len;
            const start = @min(total, page.offset);
            const end = @min(total, start +| (page.limit orelse total));
            return std.json.Stringify.value(.{
                .cursor = w.model.cursor,
                .commands = j.edits.items[start..end],
                .total = total,
                .next_offset = page.next(total),
            }, .{}, out);
        }
        if (page.offset != 0 or page.limit != null) return CommandError.InvalidArg;

        var temporary = std.heap.ArenaAllocator.init(a);
        defer temporary.deinit();
        const arena = temporary.allocator();
        var steps: std.ArrayList(Step) = .empty;
        try append(&steps, arena, "recording_info", .{ .version = RecordingInfo.command_version });
        try append(&steps, arena, "set_mode", .{ .mode = w.model.mode });
        for (w.catalog.roots) |root| try append(&steps, arena, "open_root", .{ .root = root });
        var next_id: usize = 1;
        for (j.edits.items[0..w.model.cursor], w.model.history.items[0..w.model.cursor]) |edit, command| {
            try reserve(&steps, arena, &next_id, edit.next_id);
            try select(&steps, arena, edit.selection);
            try steps.append(arena, .{ .call = edit.call });
            for (command.changes) |change| next_id = @max(next_id, @as(usize, change.id) + 1);
        }
        try reserve(&steps, arena, &next_id, w.model.objects.items.len + 1);
        try select(&steps, arena, w.model.selection);
        var text: std.Io.Writer.Allocating = .init(arena);
        try script(steps.items, &text.writer);
        if (path) |dest| {
            const written = try w.writeHistory(arena, dest, text.written());
            return std.json.Stringify.value(.{ .path = written }, .{}, out);
        }
        try std.json.Stringify.value(.{ .script = text.written() }, .{}, out);
    }
};
