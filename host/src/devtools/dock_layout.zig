//! The dev shell's saved layout: which side the dock is on, its width, the tab order, the open tab and the console
//! drawer's height. A tiny JSON file next to the overrides file; a missing or damaged file gives the defaults.
const std = @import("std");

pub const file_name = "devtools-layout.json";
pub const max_file_bytes = 512;

pub const Tab = enum(u8) { tunables, profiler, world };
pub const Side = enum(u8) { left, right };

pub const min_dock = 300;
pub const max_dock = 720;
pub const min_drawer = 120;
pub const max_drawer = 900;

pub const Layout = struct {
    side: Side = .right,
    dock_width: u16 = 340,
    dock_open: bool = true,
    drawer_height: u16 = 260,
    active: Tab = .tunables,
    order: [3]Tab = .{ .tunables, .profiler, .world },

    /// Moves `tab` to position `to` in the order, shifting the ones between.
    pub fn move(l: *Layout, tab: Tab, to: usize) void {
        const from = std.mem.indexOfScalar(Tab, &l.order, tab).?;
        const target = @min(to, l.order.len - 1);
        if (from == target) return;
        if (from < target) {
            std.mem.copyForwards(Tab, l.order[from..target], l.order[from + 1 .. target + 1]);
        } else {
            std.mem.copyBackwards(Tab, l.order[target + 1 .. from + 1], l.order[target..from]);
        }
        l.order[target] = tab;
    }

    pub fn clamp(l: *Layout) void {
        l.dock_width = std.math.clamp(l.dock_width, min_dock, max_dock);
        l.drawer_height = std.math.clamp(l.drawer_height, min_drawer, max_drawer);
        var seen: [3]bool = @splat(false);
        var valid = true;
        for (l.order) |tab| {
            if (seen[@intFromEnum(tab)]) valid = false;
            seen[@intFromEnum(tab)] = true;
        }
        if (!valid) l.order = .{ .tunables, .profiler, .world };
    }

    pub fn write(l: Layout, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\"version\":1,\"side\":\"{t}\",\"dock_width\":{d},\"dock_open\":{},\"drawer_height\":{d},\"active\":\"{t}\",\"order\":[\"{t}\",\"{t}\",\"{t}\"]}}\n", .{
            l.side, l.dock_width, l.dock_open, l.drawer_height, l.active, l.order[0], l.order[1], l.order[2],
        });
    }

    const Wire = struct {
        version: u32 = 1,
        side: ?[]const u8 = null,
        dock_width: ?u32 = null,
        dock_open: ?bool = null,
        drawer_height: ?u32 = null,
        active: ?[]const u8 = null,
        order: ?[]const []const u8 = null,
    };

    /// Unknown or damaged input leaves the defaults for the fields it cannot supply.
    pub fn parse(bytes: []const u8) Layout {
        var l: Layout = .{};
        var scratch: [2048]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const wire = std.json.parseFromSliceLeaky(Wire, fixed.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch return l;
        if (wire.side) |name| if (std.meta.stringToEnum(Side, name)) |side| {
            l.side = side;
        };
        if (wire.dock_width) |n| l.dock_width = @intCast(@min(n, max_dock));
        if (wire.dock_open) |open| l.dock_open = open;
        if (wire.drawer_height) |n| l.drawer_height = @intCast(@min(n, max_drawer));
        if (wire.active) |name| if (std.meta.stringToEnum(Tab, name)) |tab| {
            l.active = tab;
        };
        if (wire.order) |names| if (names.len == l.order.len) {
            var order: [3]Tab = undefined;
            for (&order, names) |*out, name| out.* = std.meta.stringToEnum(Tab, name) orelse return clamped(l);
            l.order = order;
        };
        return clamped(l);
    }

    fn clamped(l: Layout) Layout {
        var copy = l;
        copy.clamp();
        return copy;
    }
};

test "a layout round-trips and a damaged file gives the defaults" {
    var l: Layout = .{ .side = .left, .dock_width = 400, .dock_open = false, .drawer_height = 300, .active = .profiler };
    l.move(.world, 0);
    try std.testing.expectEqualSlices(Tab, &.{ .world, .tunables, .profiler }, &l.order);
    var buffer: [max_file_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try l.write(&w);
    try std.testing.expect(std.meta.eql(l, Layout.parse(w.buffered())));
    try std.testing.expect(std.meta.eql(Layout{}, Layout.parse("not json")));
    try std.testing.expect(std.meta.eql(Layout{}, Layout.parse("")));
    const odd = Layout.parse("{\"dock_width\":5,\"drawer_height\":99999,\"order\":[\"world\",\"world\",\"tunables\"],\"side\":\"up\"}");
    try std.testing.expectEqual(@as(u16, min_dock), odd.dock_width);
    try std.testing.expectEqual(@as(u16, max_drawer), odd.drawer_height);
    try std.testing.expectEqual(Side.right, odd.side);
    try std.testing.expectEqualSlices(Tab, &.{ .tunables, .profiler, .world }, &odd.order);
}

test "move shifts the tabs between" {
    var l: Layout = .{};
    l.move(.tunables, 2);
    try std.testing.expectEqualSlices(Tab, &.{ .profiler, .world, .tunables }, &l.order);
    l.move(.tunables, 1);
    try std.testing.expectEqualSlices(Tab, &.{ .profiler, .tunables, .world }, &l.order);
    l.move(.world, 9);
    try std.testing.expectEqualSlices(Tab, &.{ .profiler, .tunables, .world }, &l.order);
}
