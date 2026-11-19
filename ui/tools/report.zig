const std = @import("std");

pub const Kind = enum { gum_bake, standard, property, combination, exposure, hierarchy, font };

pub const Report = struct {
    out: *std.Io.Writer,
    summary: ?*std.Io.Writer = null,
    counts: std.EnumArray(Kind, usize) = .initFill(0),

    pub fn add(r: *Report, kind: Kind, comptime fmt: []const u8, args: anytype) !void {
        try r.note(kind, fmt, args);
        if (r.summary) |writer| try writer.print("[{s}] " ++ fmt ++ "\n", .{@tagName(kind)} ++ args);
    }

    pub fn note(r: *Report, kind: Kind, comptime fmt: []const u8, args: anytype) !void {
        r.counts.getPtr(kind).* += 1;
        try r.out.print("[{s}] " ++ fmt ++ "\n", .{@tagName(kind)} ++ args);
    }
};
