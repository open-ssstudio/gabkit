const std = @import("std");
const api = @import("../text_api.zig");
const rich = @import("rich.zig");
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;

const magic = "GKRT";
const counts = .{ "text", "runs", "styles", "objects", "links", "slots" };
const Sizes = struct {
    text: u32,
    runs: u32,
    styles: u32,
    objects: u32,
    links: u32,
    slots: u32,

    fn minimum(s: Sizes) u64 {
        return 30 + @as(u64, s.text) + 12 * @as(u64, s.runs) + 17 * @as(u64, s.styles) +
            29 * @as(u64, s.objects) + 4 * @as(u64, s.links) + 9 * @as(u64, s.slots);
    }
};

pub const Error = error{ NoSpace, InvalidData, UnsupportedVersion };

fn sizesOf(from: rich.Attributed) Error!Sizes {
    return .{
        .text = std.math.cast(u32, from.text.len) orelse return error.NoSpace,
        .runs = std.math.cast(u32, from.attrs.runs.len) orelse return error.NoSpace,
        .styles = std.math.cast(u32, from.attrs.styles.len) orelse return error.NoSpace,
        .objects = std.math.cast(u32, from.attrs.objects.len) orelse return error.NoSpace,
        .links = std.math.cast(u16, from.links.len) orelse return error.NoSpace,
        .slots = std.math.cast(u32, from.slots.len) orelse return error.NoSpace,
    };
}

pub fn encodedSize(value: rich.Attributed) Error!usize {
    var total = std.math.cast(usize, (try sizesOf(value)).minimum()) orelse return error.NoSpace;
    for (value.links) |name| {
        if (name.len > std.math.maxInt(u32)) return error.NoSpace;
        total = std.math.add(usize, total, name.len) catch return error.NoSpace;
    }
    return total;
}

pub fn encode(value: rich.Attributed, dest: []u8) Error![]const u8 {
    const len = try encodedSize(value);
    if (dest.len < len) return error.NoSpace;
    var writer: Writer = .fixed(dest[0..len]);
    write(&writer, value, try sizesOf(value)) catch unreachable;
    std.debug.assert(writer.end == len);
    return writer.buffered();
}

fn write(w: *Writer, value: rich.Attributed, sizes: Sizes) Writer.Error!void {
    try w.writeAll(magic);
    try w.writeInt(u16, rich.version, .little);
    inline for (counts) |field| try w.writeInt(u32, @field(sizes, field), .little);
    try w.writeAll(value.text);
    for (value.attrs.runs) |run| {
        try w.writeInt(u32, run.cp_start, .little);
        try w.writeInt(u32, run.cp_end, .little);
        try w.writeInt(u32, run.style_id, .little);
    }
    for (value.attrs.styles) |style| {
        const Flags = packed struct(u8) { font_style: bool, bold: bool, italic: bool, underline: bool, strike: bool, nobr: bool, reserved: u2 = 0 };
        try w.writeByte(@bitCast(Flags{
            .font_style = style.font_style != null,
            .bold = style.bold,
            .italic = style.italic,
            .underline = style.underline,
            .strike = style.strike,
            .nobr = style.nobr,
        }));
        try w.writeInt(u32, style.font_style orelse 0, .little);
        try w.writeAll(&style.tint);
        try w.writeInt(u32, @bitCast(style.size), .little);
        try w.writeInt(u16, style.link, .little);
        try w.writeInt(u16, style.fx, .little);
    }
    for (value.attrs.objects) |obj| {
        const icon = obj.icon;
        try w.writeInt(u32, obj.cp, .little);
        try w.writeInt(u32, icon.id, .little);
        try w.writeInt(u32, @bitCast(icon.advance), .little);
        try w.writeInt(u32, @bitCast(icon.width), .little);
        try w.writeInt(u32, @bitCast(icon.height), .little);
        for (icon.bearing) |v| try w.writeInt(u32, @bitCast(v), .little);
        try w.writeByte(@backingInt(icon.align_to) | (@as(u8, @intFromBool(icon.inherit_tint)) << 2));
    }
    for (value.links) |link| {
        try w.writeInt(u32, @intCast(link.len), .little);
        try w.writeAll(link);
    }
    for (value.slots) |slot| {
        try w.writeByte(slot.index);
        try w.writeInt(u32, slot.cp_start, .little);
        try w.writeInt(u32, slot.cp_end, .little);
    }
}

fn header(reader: *Reader) (Error || Reader.Error)!Sizes {
    if (!std.mem.eql(u8, try reader.take(4), magic)) return error.InvalidData;
    if ((try reader.takeInt(u16, .little)) != rich.version) return error.UnsupportedVersion;
    var result: Sizes = undefined;
    inline for (counts) |field| @field(result, field) = try reader.takeInt(u32, .little);
    if (result.minimum() - 30 > reader.bufferedLen() or result.links > std.math.maxInt(u16)) return error.InvalidData;
    return result;
}

pub fn capacity(bytes: []const u8) Error!rich.Capacity {
    var reader: Reader = .fixed(bytes);
    const sizes = header(&reader) catch |err| return wireError(err);
    return .{
        .text = 0,
        .runs = sizes.runs,
        .objects = sizes.objects,
        .links = sizes.links,
        .slots = sizes.slots,
        .depth = 0,
        .styles = sizes.styles,
    };
}

/// Text and link names borrow the wire bytes. The records borrow the caller's buffers.
pub fn decode(bytes: []const u8, buffers: rich.Buffers) Error!rich.Attributed {
    var reader: Reader = .fixed(bytes);
    return read(&reader, buffers) catch |err| return wireError(err);
}

fn wireError(err: (Error || Reader.Error)) Error {
    return switch (err) {
        error.NoSpace, error.InvalidData, error.UnsupportedVersion => |e| e,
        else => error.InvalidData,
    };
}

fn read(r: *Reader, b: rich.Buffers) (Error || Reader.Error)!rich.Attributed {
    const n = try header(r);
    if (n.runs > b.runs.len or n.styles > b.styles.len or n.objects > b.objects.len or n.links > b.links.len or n.slots > b.slots.len)
        return error.NoSpace;
    const utf8 = try r.take(n.text);
    const view = std.unicode.Utf8View.init(utf8) catch return error.InvalidData;
    const cp_count = std.unicode.utf8CountCodepoints(utf8) catch unreachable;
    const runs = b.runs[0..n.runs];
    const styles = b.styles[0..n.styles];
    const objects = b.objects[0..n.objects];
    const links = b.links[0..n.links];
    const slots = b.slots[0..n.slots];

    var end: u32 = 0;
    for (runs) |*run| {
        run.* = .{ .cp_start = try r.takeInt(u32, .little), .cp_end = try r.takeInt(u32, .little), .style_id = try r.takeInt(u32, .little) };
        if (run.cp_start < end or run.cp_end <= run.cp_start or run.cp_end > cp_count or run.style_id >= styles.len)
            return error.InvalidData;
        end = run.cp_end;
    }
    for (styles) |*style| {
        const flags = try r.takeByte();
        if (flags & 0xc0 != 0) return error.InvalidData;
        const id = try r.takeInt(u32, .little);
        if (flags & 1 == 0 and id != 0) return error.InvalidData;
        style.* = .{
            .font_style = if (flags & 1 != 0) id else null,
            .tint = (try r.take(4))[0..4].*,
            .size = @bitCast(try r.takeInt(u32, .little)),
            .link = try r.takeInt(u16, .little),
            .fx = try r.takeInt(u16, .little),
            .bold = flags & 2 != 0,
            .italic = flags & 4 != 0,
            .underline = flags & 8 != 0,
            .strike = flags & 16 != 0,
            .nobr = flags & 32 != 0,
        };
        if (!rich.positive(style.size) or style.link > links.len) return error.InvalidData;
    }
    var it = view.iterator();
    var cp: u32 = 0;
    for (objects) |*obj| {
        obj.* = .{
            .cp = try r.takeInt(u32, .little),
            .icon = .{
                .id = try r.takeInt(u32, .little),
                .advance = @bitCast(try r.takeInt(u32, .little)),
                .width = @bitCast(try r.takeInt(u32, .little)),
                .height = @bitCast(try r.takeInt(u32, .little)),
                .bearing = .{ @bitCast(try r.takeInt(u32, .little)), @bitCast(try r.takeInt(u32, .little)) },
            },
        };
        const flags = try r.takeByte();
        if (flags > 6 or flags & 3 == 3 or !rich.validIcon(obj.icon) or obj.cp < cp or obj.cp >= cp_count)
            return error.InvalidData;
        obj.icon.align_to = @fromBackingInt(@intCast(flags & 3));
        obj.icon.inherit_tint = flags & 4 != 0;
        while (cp < obj.cp) : (cp += 1) _ = it.nextCodepoint();
        if (it.nextCodepoint() != 0xfffc) return error.InvalidData;
        cp += 1;
    }
    for (links) |*name| {
        name.* = try r.take(try r.takeInt(u32, .little));
        if (!rich.validName(name.*)) return error.InvalidData;
    }
    end = 0;
    for (slots) |*slot| {
        slot.* = .{ .index = try r.takeByte(), .cp_start = try r.takeInt(u32, .little), .cp_end = try r.takeInt(u32, .little) };
        if (slot.index > 9 or slot.cp_start < end or slot.cp_end < slot.cp_start or slot.cp_end > cp_count)
            return error.InvalidData;
        end = slot.cp_end;
    }
    if (r.bufferedLen() != 0) return error.InvalidData;
    return .{ .text = utf8, .attrs = .{ .runs = runs, .styles = styles, .objects = objects }, .links = links, .slots = slots };
}
