//! Horizontal grid cursor (HorizontalGridCursor): scalar layout state the host steps through to place items.

const std = @import("std");

pub const GridCursor = struct {
    element_width: f32,
    element_height: f32,
    total_width: f32,
    h_padding: f32,
    v_padding: f32,
    spacing: f32,
    max_element: i32,
    upper_center: bool,
    max_horizontal_element: i32,

    current_x: f32,
    current_y: f32,
    start_x: f32,
    current_content_height: f32,
    current_index: i32,

    pub fn init(element_width: f32, element_height: f32, total_width: f32, h_padding: f32, v_padding: f32, spacing: f32, upper_center: bool, max_element: i32) GridCursor {
        const elements = floorToInt(((total_width - h_padding * 2) + spacing) / (element_width + spacing));
        const cols = @max(1, @min(max_element, elements));
        const colsf: f32 = @floatFromInt(cols);
        const start_x: f32 = if (upper_center)
            (total_width - h_padding / 2) / 2 - (colsf * (element_width + spacing) - spacing) / 2
        else
            (total_width - colsf * (element_width + spacing) + spacing) / 2;
        return .{
            .element_width = element_width,
            .element_height = element_height,
            .total_width = total_width,
            .h_padding = h_padding,
            .v_padding = v_padding,
            .spacing = spacing,
            .max_element = max_element,
            .upper_center = upper_center,
            .max_horizontal_element = cols,
            .current_x = start_x,
            .current_y = -v_padding,
            .start_x = start_x,
            .current_content_height = v_padding + element_height,
            .current_index = 0,
        };
    }

    /// Jumps to cell `index` (index 0 is a no-op, as in the original).
    pub fn stepTo(self: *GridCursor, index: i32) void {
        if (index == 0) return;
        const row: f32 = @floatFromInt(@divTrunc(index, self.max_horizontal_element));
        const col: f32 = @floatFromInt(@rem(index, self.max_horizontal_element));
        self.current_index = index;
        self.current_x = self.start_x + col * (self.element_width + self.spacing);
        self.current_y = -self.v_padding - row * (self.element_height + self.spacing);
    }

    pub fn reset(self: *GridCursor) void {
        self.current_content_height = self.v_padding + self.element_height;
        if (self.upper_center) {
            const cols: f32 = @floatFromInt(self.max_horizontal_element);
            self.start_x = self.total_width / 2 - (cols * (self.element_width + self.spacing) - self.spacing) / 2;
        } else {
            self.start_x = self.h_padding;
        }
        self.current_x = self.start_x;
        // The original resets Y with the horizontal padding.
        self.current_y = -self.h_padding;
        self.current_index = 0;
    }

    pub const Pos = struct { x: f32, y: f32 };

    /// Position of the next cell; advances the cursor.
    pub fn next(self: *GridCursor) Pos {
        if (self.current_index > 0) {
            if (@rem(self.current_index, self.max_horizontal_element) == 0) {
                if (self.upper_center) {
                    const leftover = self.max_element - self.current_index;
                    if (leftover < self.max_horizontal_element) {
                        const lf: f32 = @floatFromInt(leftover);
                        self.start_x = self.total_width / 2 - (lf * (self.element_width + self.spacing) - self.spacing) / 2;
                    }
                }
                self.current_y -= (self.spacing + self.element_height);
                self.current_x = self.start_x;
                self.current_content_height += self.spacing + self.element_height;
            } else {
                self.current_x += self.spacing + self.element_width;
            }
        }
        self.current_index += 1;
        return .{ .x = self.current_x, .y = self.current_y };
    }

    pub fn contentHeight(self: GridCursor) f32 {
        return self.current_content_height + self.h_padding;
    }

    pub fn finalContentHeight(self: GridCursor, total_elements: i32) f32 {
        const rows: f32 = @ceil(@as(f32, @floatFromInt(total_elements)) / @as(f32, @floatFromInt(self.max_horizontal_element)));
        return self.v_padding + rows * (self.element_height + self.spacing) - self.spacing + self.v_padding;
    }
};

fn floorToInt(v: f32) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@floor(v), -2147483648.0, 2147483520.0));
}

fn bits(f: f32) i32 {
    return if (std.math.isNan(f)) 0x7FC00000 else @bitCast(f);
}

// Golden: native-golden.json `grid-*` (HorizontalGridState(10, 12, 70, 3, 5, 2, anchor, 8)).
const grid0_cols: i32 = 5;
const grid0_rows = [_][3]i32{ .{ 1086324736, -1063256064, 1101004800 }, .{ 1099956224, -1063256064, 1101004800 }, .{ 1106247680, -1063256064, 1101004800 }, .{ 1109917696, -1063256064, 1101004800 }, .{ 1113063424, -1063256064, 1101004800 }, .{ 1086324736, -1047003136, 1107820544 }, .{ 1099956224, -1047003136, 1107820544 }, .{ 1106247680, -1047003136, 1107820544 }, .{ 1109917696, -1047003136, 1107820544 } };
const grid0_step0 = [_]i32{ 1113063424, -1047003136 };
const grid0_step6 = [_]i32{ 1106247680, -1047003136 };
const grid0_reset = [_]i32{ 1077936128, -1069547520, 1101004800, 1108344832 };
const grid1_cols: i32 = 5;
const grid1_rows = [_][3]i32{ .{ 1084751872, -1063256064, 1101004800 }, .{ 1099563008, -1063256064, 1101004800 }, .{ 1105854464, -1063256064, 1101004800 }, .{ 1109721088, -1063256064, 1101004800 }, .{ 1112866816, -1063256064, 1101004800 }, .{ 1099956224, -1047003136, 1107820544 }, .{ 1106247680, -1047003136, 1107820544 }, .{ 1109917696, -1047003136, 1107820544 }, .{ 1113063424, -1047003136, 1107820544 } };
const grid1_step0 = [_]i32{ 1115947008, -1047003136 };
const grid1_step6 = [_]i32{ 1109917696, -1047003136 };
const grid1_reset = [_]i32{ 1086324736, -1069547520, 1101004800, 1108344832 };

fn runGrid(upper_center: bool, cols: i32, rows: []const [3]i32, step0: [2]i32, step6: [2]i32, reset_g: [4]i32) !void {
    var g = GridCursor.init(10, 12, 70, 3, 5, 2, upper_center, 8);
    try std.testing.expectEqual(cols, g.max_horizontal_element);
    for (rows) |r| {
        const p = g.next();
        try std.testing.expectEqual(r[0], bits(p.x));
        try std.testing.expectEqual(r[1], bits(p.y));
        try std.testing.expectEqual(r[2], bits(g.contentHeight()));
    }
    g.stepTo(0);
    var p = g.next();
    try std.testing.expectEqual(step0, [2]i32{ bits(p.x), bits(p.y) });
    g.stepTo(6);
    p = g.next();
    try std.testing.expectEqual(step6, [2]i32{ bits(p.x), bits(p.y) });
    g.reset();
    p = g.next();
    try std.testing.expectEqual(reset_g, [4]i32{ bits(p.x), bits(p.y), bits(g.contentHeight()), bits(g.finalContentHeight(8)) });
}

test "grid upper-left matches golden" {
    try runGrid(false, grid0_cols, &grid0_rows, grid0_step0, grid0_step6, grid0_reset);
}

test "grid upper-center matches golden" {
    try runGrid(true, grid1_cols, &grid1_rows, grid1_step0, grid1_step6, grid1_reset);
}

test "grid cursor copies are independent" {
    const original = GridCursor.init(10, 12, 70, 3, 5, 2, true, 8);
    var copy = original;
    _ = copy.next();
    _ = copy.next();
    var o = original;
    const p = o.next();
    try std.testing.expectEqual(grid1_rows[0][0], bits(p.x));
}
