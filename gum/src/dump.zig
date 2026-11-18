//! Text dumps for tools and tests: a layout table and a draw list in the JSON shape `gum-shot --json` reads.

const std = @import("std");
const Io = std.Io;
const draw = @import("draw.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");

/// One line per node: indentation by depth, name, kind, local rect, absolute origin. Hidden nodes are flagged.
pub fn layoutTable(w: *Io.Writer, t: *tree.Tree) Io.Writer.Error!void {
    try layoutNode(w, t.root, 0, 0, 0);
}

fn layoutNode(w: *Io.Writer, n: *const tree.Node, depth: usize, ax: f32, ay: f32) Io.Writer.Error!void {
    const x = ax + n.x;
    const y = ay + n.y;
    try w.splatByteAll(' ', depth * 2);
    try w.print("{s} [{s}] x={d:.2} y={d:.2} w={d:.2} h={d:.2} abs=({d:.2},{d:.2})", .{ n.name, @tagName(n.kind), n.x, n.y, n.w, n.h, x, y });
    if (!n.p.visible) try w.writeAll(" hidden");
    if (n.kind == .text) try w.print(" text=\"{s}\"", .{n.p.text});
    try w.writeByte('\n');
    for (n.children.items) |c| try layoutNode(w, c, depth + 1, x, y);
}

fn rect(w: *Io.Writer, r: draw.Rect) Io.Writer.Error!void {
    try w.print("[{d},{d},{d},{d}]", .{ r.x, r.y, r.w, r.h });
}

fn color(w: *Io.Writer, c: draw.Color) Io.Writer.Error!void {
    try w.print("[{d},{d},{d},{d}]", .{ c.r, c.g, c.b, c.a });
}

/// `{"textures": [...], "commands": [...]}` as read by gum-shot (rects are [x,y,w,h], tints [r,g,b,a]).
pub fn drawJson(w: *Io.Writer, list: draw.CommandList) Io.Writer.Error!void {
    try w.writeAll("{\"textures\":[");
    for (list.textures, 0..) |t, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("\"{s}\"", .{t});
    }
    try w.writeAll("],\"commands\":[\n");
    for (list.commands, 0..) |c, i| {
        if (i != 0) try w.writeAll(",\n");
        switch (c) {
            .quad => |q| {
                try w.print("{{\"quad\":{{\"texture\":{d},\"src\":", .{q.texture});
                try rect(w, q.src);
                try w.writeAll(",\"dst\":");
                try rect(w, q.dst);
                try w.writeAll(",\"tint\":");
                try color(w, q.tint);
                try w.writeAll("}}");
            },
            .nine_slice => |q| {
                try w.print("{{\"nine_slice\":{{\"texture\":{d},\"src\":", .{q.texture});
                try rect(w, q.src);
                try w.print(",\"border\":{d},\"dst_border\":{d},\"dst\":", .{ q.border, q.dst_border });
                try rect(w, q.dst);
                try w.writeAll(",\"tint\":");
                try color(w, q.tint);
                try w.writeAll("}}");
            },
            .scissor_push => |r| {
                try w.writeAll("{\"scissor_push\":");
                try rect(w, r);
                try w.writeByte('}');
            },
            .scissor_pop => try w.writeAll("\"scissor_pop\""),
        }
    }
    try w.writeAll("\n]}\n");
}
