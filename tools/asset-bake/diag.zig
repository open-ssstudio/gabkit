//! One diagnostics format for every kind: `path: error: message` or `path:line:col: error: message`, where `path`
//! is relative to the asset root. All problems of a run are collected, sorted by path (then by order of discovery)
//! and printed together.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Severity = enum { err, warn };

pub const Diag = struct {
    severity: Severity,
    /// `path` or `path:line:col`.
    location: []const u8,
    message: []const u8,
    seq: u32,
};

pub const Diags = struct {
    a: Allocator,
    list: std.ArrayList(Diag) = .empty,
    errors: u32 = 0,
    warnings: u32 = 0,

    pub fn init(a: Allocator) Diags {
        return .{ .a = a };
    }

    pub fn add(d: *Diags, severity: Severity, location: []const u8, comptime fmt: []const u8, args: anytype) void {
        const message = std.fmt.allocPrint(d.a, fmt, args) catch @panic("out of memory");
        d.addMessage(severity, location, message);
    }

    pub fn addMessage(d: *Diags, severity: Severity, location: []const u8, message: []const u8) void {
        d.list.append(d.a, .{
            .severity = severity,
            .location = d.a.dupe(u8, location) catch @panic("out of memory"),
            .message = d.a.dupe(u8, std.mem.trim(u8, message, " \r\n")) catch @panic("out of memory"),
            .seq = @intCast(d.list.items.len),
        }) catch @panic("out of memory");
        switch (severity) {
            .err => d.errors += 1,
            .warn => d.warnings += 1,
        }
    }

    pub fn err(d: *Diags, location: []const u8, comptime fmt: []const u8, args: anytype) void {
        d.add(.err, location, fmt, args);
    }

    pub fn warn(d: *Diags, location: []const u8, comptime fmt: []const u8, args: anytype) void {
        d.add(.warn, location, fmt, args);
    }

    /// Splits text that already holds `location: severity: message` lines (std.zon diagnostics, other tools) into
    /// diagnostics; lines without that shape become `fallback` messages.
    pub fn addTextLines(d: *Diags, fallback_location: []const u8, default: Severity, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        // A `note:` line (std.zon prints the list of supported fields before the error) belongs to the next diagnostic.
        var note: []const u8 = "";
        const first = d.list.items.len;
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r");
            if (line.len == 0) continue;
            if (std.mem.find(u8, line, ": note: ")) |at| {
                const text_of_note = line[at + ": note: ".len ..];
                if (d.list.items.len > first) {
                    // The note follows its diagnostic.
                    const last = &d.list.items[d.list.items.len - 1];
                    last.message = std.fmt.allocPrint(d.a, "{s} ({s})", .{ last.message, text_of_note }) catch @panic("out of memory");
                } else note = text_of_note;
            } else if (std.mem.find(u8, line, ": error: ")) |at| {
                d.addWithNote(.err, line[0..at], line[at + ": error: ".len ..], &note);
            } else if (std.mem.find(u8, line, ": warning: ")) |at| {
                d.addWithNote(.warn, line[0..at], line[at + ": warning: ".len ..], &note);
            } else {
                const body = if (std.mem.startsWith(u8, line, "error: ")) line["error: ".len..] else line;
                d.addWithNote(default, fallback_location, body, &note);
            }
        }
    }

    fn addWithNote(d: *Diags, severity: Severity, location: []const u8, message: []const u8, note: *[]const u8) void {
        if (note.len == 0) return d.addMessage(severity, location, message);
        const joined = std.fmt.allocPrint(d.a, "{s} ({s})", .{ message, note.* }) catch @panic("out of memory");
        note.* = "";
        d.addMessage(severity, location, joined);
    }

    pub fn sort(d: *Diags) void {
        std.mem.sort(Diag, d.list.items, {}, struct {
            fn less(_: void, x: Diag, y: Diag) bool {
                return switch (std.mem.order(u8, x.location, y.location)) {
                    .lt => true,
                    .gt => false,
                    .eq => x.seq < y.seq,
                };
            }
        }.less);
    }

    pub fn write(d: *Diags, w: *std.Io.Writer) std.Io.Writer.Error!void {
        d.sort();
        for (d.list.items) |item| {
            try w.print("{s}: {s}: {s}\n", .{ item.location, if (item.severity == .err) "error" else "warning", item.message });
        }
    }
};

/// Collects what third-party bakers print through `std.log` (sprite-bake reports with `std.log.err`) so the run can
/// re-issue it in the common format under the asset's path. The executable routes its `logFn` here.
pub var capture: ?*std.ArrayList(u8) = null;

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (capture) |buf| {
        const text = std.fmt.allocPrint(std.heap.page_allocator, format ++ "\n", args) catch return;
        defer std.heap.page_allocator.free(text);
        const tag = switch (level) {
            .err => "error: ",
            .warn => "warning: ",
            else => return,
        };
        buf.appendSlice(std.heap.page_allocator, tag) catch return;
        buf.appendSlice(std.heap.page_allocator, text) catch return;
        return;
    }
    std.log.defaultLog(level, scope, format, args);
}

test "diagnostics sort by location and keep discovery order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = Diags.init(arena.allocator());
    d.err("b.png", "second", .{});
    d.warn("a.png", "first", .{});
    d.err("b.png", "third", .{});
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try d.write(&out.writer);
    try std.testing.expectEqualStrings("a.png: warning: first\nb.png: error: second\nb.png: error: third\n", out.written());
    try std.testing.expectEqual(@as(u32, 2), d.errors);
}

test "text lines are split into diagnostics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = Diags.init(arena.allocator());
    d.addTextLines("ui/x.ui", .err, "x.ui.zon:3:4: error: unknown field\nplain failure\n");
    try std.testing.expectEqual(@as(usize, 2), d.list.items.len);
    try std.testing.expectEqualStrings("x.ui.zon:3:4", d.list.items[0].location);
    try std.testing.expectEqualStrings("ui/x.ui", d.list.items[1].location);
}
