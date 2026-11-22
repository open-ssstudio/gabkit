const std = @import("std");
const api = @import("../text_api.zig");
const numfmt = @import("gk_numfmt");
const Allocator = std.mem.Allocator;

pub const object_character = "\u{fffc}";
pub const version: u16 = 1;

pub fn Named(comptime T: type) type {
    return struct { name: []const u8, value: T };
}

pub const Names = struct {
    styles: []const Named(api.StyleId) = &.{},
    palette: []const Named(api.Tint) = &.{},
    icons: []const Named(api.Icon) = &.{},
    fx: []const Named(u16) = &.{},
};

pub const Arguments = [10]?[]const u8;
pub const Slot = struct { index: u8, cp_start: u32, cp_end: u32 };

pub const Attributed = struct {
    text: []const u8,
    attrs: api.Attributes,
    /// Link IDs start at one and index this table. Names borrow the markup or builder input.
    links: []const []const u8,
    slots: []const Slot,
};

const Tag = enum { b, i, style, color, size, icon, link, fx, nobr };
pub const Frame = struct { style: api.RichStyle, tag: ?Tag = null };

pub const Buffers = struct {
    text: []u8,
    runs: []api.StyleRun,
    styles: []api.RichStyle,
    /// Scratch slots for style interning. Provide two slots per entry in styles.
    style_lookup: []u32,
    objects: []api.Object,
    links: [][]const u8,
    slots: []Slot,
    stack: []Frame,
    /// Optional parallel table recording the markup byte offset of each run start.
    offsets: ?[]usize = null,
};

pub const BuilderError = error{ NoSpace, InvalidUtf8, InvalidValue, EmptyStack };

pub const Builder = struct {
    buffers: Buffers,
    bytes: usize = 0,
    cp: u32 = 0,
    runs: usize = 0,
    styles: usize = 0,
    objects: usize = 0,
    links: usize = 0,
    slots: usize = 0,
    depth: usize = 0,
    current: api.RichStyle = .{},
    has_style: bool = true,
    offset: usize = 0,

    pub fn init(buffers: Buffers) Builder {
        @memset(buffers.style_lookup, 0);
        return .{ .buffers = buffers };
    }

    pub fn result(b: *const Builder) Attributed {
        return .{
            .text = b.buffers.text[0..b.bytes],
            .attrs = .{
                .runs = b.buffers.runs[0..b.runs],
                .styles = b.buffers.styles[0..b.styles],
                .objects = b.buffers.objects[0..b.objects],
            },
            .links = b.buffers.links[0..b.links],
            .slots = b.buffers.slots[0..b.slots],
        };
    }

    pub fn push(b: *Builder, value: api.RichStyle) BuilderError!void {
        if (!positive(value.size) or value.link > b.links) return error.InvalidValue;
        try b.pushFrame(value, null);
    }

    fn pushFrame(b: *Builder, value: api.RichStyle, tag: ?Tag) BuilderError!void {
        if (b.depth == b.buffers.stack.len) return error.NoSpace;
        b.buffers.stack[b.depth] = .{ .style = b.current, .tag = tag };
        b.depth += 1;
        b.current = value;
    }

    pub fn pushColor(b: *Builder, value: api.Tint) BuilderError!void {
        var style = b.current;
        style.tint = value;
        try b.push(style);
    }

    pub fn pushStyle(b: *Builder, value: api.StyleId) BuilderError!void {
        var style = b.current;
        style.font_style = value;
        try b.push(style);
    }

    pub fn pushLink(b: *Builder, name: []const u8) BuilderError!void {
        try b.pushLinkFrame(name, null);
    }

    fn pushLinkFrame(b: *Builder, name: []const u8, tag: ?Tag) BuilderError!void {
        if (!validName(name)) return error.InvalidValue;
        var style = b.current;
        for (b.buffers.links[0..b.links], 1..) |stored, id| {
            if (std.mem.eql(u8, name, stored)) {
                style.link = @intCast(id);
                return b.pushFrame(style, tag);
            }
        }
        if (b.links == @min(b.buffers.links.len, std.math.maxInt(u16))) return error.NoSpace;
        style.link = @intCast(b.links + 1);
        try b.pushFrame(style, tag);
        b.buffers.links[b.links] = name;
        b.links += 1;
    }

    pub fn pop(b: *Builder) BuilderError!void {
        if (b.depth == 0) return error.EmptyStack;
        b.depth -= 1;
        b.current = b.buffers.stack[b.depth].style;
    }

    pub fn text(b: *Builder, value: []const u8) BuilderError!void {
        const count = std.unicode.utf8CountCodepoints(value) catch return error.InvalidUtf8;
        try b.append(value, count);
    }

    pub fn icon(b: *Builder, value: api.Icon) BuilderError!void {
        if (!validIcon(value)) return error.InvalidValue;
        if (b.objects == b.buffers.objects.len) return error.NoSpace;
        const cp = b.cp;
        try b.append(object_character, 1);
        b.buffers.objects[b.objects] = .{ .cp = cp, .icon = value };
        b.objects += 1;
    }

    /// Insert the supplied UTF-8 literally. Null preserves a template slot as its three ASCII characters.
    pub fn argument(b: *Builder, index: u8, value: ?[]const u8) BuilderError!void {
        return b.argumentSpec(index, "", value);
    }

    /// Like `argument` for a slot written `{n:SPEC}` (`spec` is the text after the colon, empty for `{n}`). Null
    /// preserves the template slot as that literal text, so the formatter can read the specifier back from it.
    pub fn argumentSpec(b: *Builder, index: u8, spec: []const u8, value: ?[]const u8) BuilderError!void {
        if (index > 9 or spec.len > numfmt.Spec.max_len) return error.InvalidValue;
        std.debug.assert(spec.len == 0 or numfmt.Spec.parse(spec) != null);
        if (b.slots == b.buffers.slots.len) return error.NoSpace;
        const start = b.cp;
        var placeholder: [4 + numfmt.Spec.max_len]u8 = undefined;
        placeholder[0] = '{';
        placeholder[1] = '0' + index;
        var n: usize = 2;
        if (spec.len != 0) {
            placeholder[n] = ':';
            @memcpy(placeholder[n + 1 ..][0..spec.len], spec);
            n += 1 + spec.len;
        }
        placeholder[n] = '}';
        try b.text(value orelse placeholder[0 .. n + 1]);
        b.buffers.slots[b.slots] = .{ .index = index, .cp_start = start, .cp_end = b.cp };
        b.slots += 1;
    }

    fn append(b: *Builder, value: []const u8, count: usize) BuilderError!void {
        if (count == 0) return;
        if (value.len > b.buffers.text.len - b.bytes or count > std.math.maxInt(u32) - b.cp)
            return error.NoSpace;
        const end = b.cp + @as(u32, @intCast(count));
        if (b.has_style) try b.appendRun(end);
        @memcpy(b.buffers.text[b.bytes..][0..value.len], value);
        b.bytes += value.len;
        b.cp = end;
    }

    fn appendRun(b: *Builder, end: u32) BuilderError!void {
        if (b.runs != 0) {
            const last = &b.buffers.runs[b.runs - 1];
            if (last.cp_end == b.cp and std.meta.eql(b.buffers.styles[last.style_id], b.current)) {
                last.cp_end = end;
                return;
            }
        }
        if (b.runs == b.buffers.runs.len or (b.buffers.offsets != null and b.runs == b.buffers.offsets.?.len))
            return error.NoSpace;
        const id = try b.internStyle();
        b.buffers.runs[b.runs] = .{ .cp_start = b.cp, .cp_end = end, .style_id = id };
        if (b.buffers.offsets) |offsets| offsets[b.runs] = b.offset;
        b.runs += 1;
    }

    fn internStyle(b: *Builder) BuilderError!u32 {
        const lookup_table = b.buffers.style_lookup;
        if (lookup_table.len == 0) return error.NoSpace;
        const style = b.current;
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hash, .{
            style.font_style, style.tint,   @as(u32, @bitCast(style.size)), style.link,   style.fx,
            style.bold,       style.italic, style.underline,                style.strike, style.nobr,
        });
        var index: usize = @intCast(hash.final() % lookup_table.len);
        for (0..lookup_table.len) |_| {
            const slot = &lookup_table[index];
            if (slot.* == 0) {
                if (b.styles == b.buffers.styles.len or b.styles == std.math.maxInt(u32)) return error.NoSpace;
                const id: u32 = @intCast(b.styles);
                b.buffers.styles[id] = style;
                b.styles += 1;
                slot.* = id + 1;
                return id;
            }
            const id = slot.* - 1;
            if (std.meta.eql(b.buffers.styles[id], style)) return id;
            index = (index + 1) % lookup_table.len;
        }
        return error.NoSpace;
    }
};

pub fn positive(value: f32) bool {
    return value > 0 and std.math.isFinite(value);
}

pub fn validIcon(value: api.Icon) bool {
    return value.advance >= 0 and std.math.isFinite(value.advance) and positive(value.width) and
        positive(value.height) and std.math.isFinite(value.bearing[0]) and std.math.isFinite(value.bearing[1]);
}

pub fn validName(value: []const u8) bool {
    for (value) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._-:", ch) == null) return false;
    }
    return value.len != 0;
}

fn lookup(comptime T: type, values: []const Named(T), name: []const u8) ?T {
    for (values) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.value;
    return null;
}

pub const Capacity = struct {
    text: usize,
    runs: usize,
    styles: usize,
    objects: usize,
    links: usize,
    slots: usize,
    depth: usize,

    /// Upper bounds for parsing. Exact output may require less storage.
    pub fn markup(input: []const u8, args: Arguments) error{OutOfMemory}!Capacity {
        const tags = std.mem.countScalar(u8, input, '<');
        const slots = std.mem.countScalar(u8, input, '{');
        var bytes = input.len;
        if (input.len >= 3) for (0..input.len - 2) |i| {
            if (input[i] == '{') if (slotAt(input[i..])) |found| {
                bytes = std.math.add(usize, bytes, if (args[found.index]) |value| value.len else 0) catch return error.OutOfMemory;
            };
        };
        const runs = std.math.add(usize, tags, 1) catch return error.OutOfMemory;
        return .{
            .text = bytes,
            .runs = runs,
            .styles = runs,
            .objects = std.mem.count(u8, input, "<icon="),
            .links = std.mem.count(u8, input, "<link="),
            .slots = slots,
            .depth = tags,
        };
    }

    pub fn alloc(n: Capacity, arena: Allocator) Allocator.Error!Buffers {
        return .{
            .text = try arena.alloc(u8, n.text),
            .runs = try arena.alloc(api.StyleRun, n.runs),
            .styles = try arena.alloc(api.RichStyle, n.styles),
            .style_lookup = try arena.alloc(u32, std.math.mul(usize, n.styles, 2) catch return error.OutOfMemory),
            .objects = try arena.alloc(api.Object, n.objects),
            .links = try arena.alloc([]const u8, n.links),
            .slots = try arena.alloc(Slot, n.slots),
            .stack = try arena.alloc(Frame, n.depth),
            .offsets = try arena.alloc(usize, n.runs),
        };
    }
};

pub const Reason = enum {
    invalid_utf8,
    bad_escape,
    bad_argument,
    /// `{n:SPEC}` with a SPEC outside the number-specifier grammar.
    bad_specifier,
    /// One argument index written with two different specifiers in the same string.
    conflicting_specifier,
    unterminated_tag,
    unknown_tag,
    bad_tag,
    bad_value,
    mismatched_close,
    unclosed_tag,
    unknown_style,
    unknown_color,
    unknown_icon,
    unknown_fx,
};

pub const Diagnostic = struct { offset: usize, reason: Reason };
pub const ParseError = error{ InvalidMarkup, NoSpace };

fn fail(diag: *Diagnostic, offset: usize, reason: Reason) ParseError {
    diag.* = .{ .offset = offset, .reason = reason };
    return error.InvalidMarkup;
}

pub const SlotText = numfmt.SlotText;
pub const slotAt = numfmt.slotAt;

fn color(value: []const u8) ?api.Tint {
    if (value.len != 7 and value.len != 9) return null;
    var rgba = api.white;
    for (0..(value.len - 1) / 2) |i| {
        const hi = std.fmt.charToDigit(value[1 + 2 * i], 16) catch return null;
        const lo = std.fmt.charToDigit(value[2 + 2 * i], 16) catch return null;
        rgba[i] = hi * 16 + lo;
    }
    return rgba;
}

fn size(value: []const u8) ?f32 {
    const percent = std.mem.endsWith(u8, value, "%");
    if (!percent and !std.mem.endsWith(u8, value, "em")) return null;
    const number = value[0 .. value.len - @as(usize, if (percent) 1 else 2)];
    var digits: usize = 0;
    var dots: usize = 0;
    for (number) |ch| {
        if (std.ascii.isDigit(ch)) {
            digits += 1;
        } else if (ch == '.') {
            dots += 1;
        } else return null;
    }
    if (digits == 0 or dots > 1) return null;
    const factor = (std.fmt.parseFloat(f32, number) catch return null) / @as(f32, if (percent) 100 else 1);
    return if (positive(factor)) factor else null;
}

fn parseTag(b: *Builder, raw: []const u8, names: Names, diag: *Diagnostic, offset: usize, missing: ?*std.ArrayList(Diagnostic)) ParseError!void {
    const closing = std.mem.startsWith(u8, raw, "/");
    const self_closing = std.mem.endsWith(u8, raw, "/");
    if (raw.len == 0 or (closing and self_closing)) return fail(diag, offset, .bad_tag);
    const body = raw[@intFromBool(closing) .. raw.len - @intFromBool(self_closing)];
    const sep = std.mem.indexOfScalar(u8, body, '=');
    const tag = std.meta.stringToEnum(Tag, body[0 .. sep orelse body.len]) orelse return fail(diag, offset, .unknown_tag);
    const has_value = switch (tag) {
        .style, .color, .size, .icon, .link, .fx => true,
        else => false,
    };
    if (closing) {
        if (sep != null or tag == .icon) return fail(diag, offset, .bad_tag);
        if (b.depth == 0 or b.buffers.stack[b.depth - 1].tag != tag) return fail(diag, offset, .mismatched_close);
        b.pop() catch unreachable;
        return;
    }
    if (self_closing != (tag == .icon) or has_value != (sep != null)) return fail(diag, offset, .bad_tag);
    const value = if (sep) |i| body[i + 1 ..] else "";
    if (has_value and tag != .size and !(tag == .color and std.mem.startsWith(u8, value, "#")) and !validName(value))
        return fail(diag, offset, .bad_value);

    var style = b.current;
    switch (tag) {
        .b => style.bold = true,
        .i => style.italic = true,
        .nobr => style.nobr = true,
        .style => style.font_style = lookup(api.StyleId, names.styles, value) orelse try unknown(?api.StyleId, null, diag, offset, .unknown_style, missing),
        .color => style.tint = if (value[0] == '#')
            color(value) orelse return fail(diag, offset, .bad_value)
        else
            lookup(api.Tint, names.palette, value) orelse try unknown(api.Tint, api.white, diag, offset, .unknown_color, missing),
        .size => style.size = size(value) orelse return fail(diag, offset, .bad_value),
        .fx => style.fx = lookup(u16, names.fx, value) orelse try unknown(u16, 0, diag, offset, .unknown_fx, missing),
        .icon => {
            const spec = lookup(api.Icon, names.icons, value) orelse try unknown(api.Icon, .{ .id = 0 }, diag, offset, .unknown_icon, missing);
            return b.icon(spec) catch |err| switch (err) {
                error.NoSpace => error.NoSpace,
                else => fail(diag, offset, .bad_value),
            };
        },
        .link => return b.pushLinkFrame(value, tag) catch |err| switch (err) {
            error.NoSpace => error.NoSpace,
            else => unreachable,
        },
    }
    b.pushFrame(style, tag) catch return error.NoSpace;
}

fn unknown(comptime T: type, fallback: T, diag: *Diagnostic, offset: usize, reason: Reason, missing: ?*std.ArrayList(Diagnostic)) ParseError!T {
    const list = missing orelse return fail(diag, offset, reason);
    list.appendAssumeCapacity(.{ .offset = offset, .reason = reason });
    return fallback;
}

/// Output and optional run offsets borrow buffers. Link names borrow input.
pub fn parse(input: []const u8, names: Names, args: Arguments, buffers: Buffers, diag: *Diagnostic) ParseError!Attributed {
    return parseTracked(input, names, args, buffers, diag, null);
}

/// For an argument, `name` is the text between the braces: `0` for `{0}`, `0:P` for `{0:P}`.
pub const Token = struct { offset: usize, end: usize, kind: enum { icon, link, argument }, name: []const u8 };

pub const Tracking = struct {
    tokens: std.ArrayList(Token) = .empty,
    missing: std.ArrayList(Diagnostic) = .empty,
};

/// The tracked lists must have capacity for each opening angle bracket/brace and each tag, respectively.
pub fn parseTracked(input: []const u8, names: Names, args: Arguments, buffers: Buffers, diag: *Diagnostic, tracking: ?*Tracking) ParseError!Attributed {
    var b = Builder.init(buffers);
    var offset: usize = 0;
    var style_offset: usize = 0;
    // The specifier first seen for each argument index; every other use of the index must match.
    var specs: [10]?[]const u8 = @splat(null);
    while (offset < input.len) {
        b.offset = style_offset;
        switch (input[offset]) {
            '<' => {
                const stop = std.mem.indexOfScalarPos(u8, input, offset + 1, '>') orelse return fail(diag, offset, .unterminated_tag);
                const raw = input[offset + 1 .. stop];
                const depth = b.depth;
                b.offset = offset;
                try parseTag(&b, raw, names, diag, offset, if (tracking) |t| &t.missing else null);
                if (depth != b.depth) style_offset = offset;
                if (tracking) |t| {
                    const list = &t.tokens;
                    if (std.mem.startsWith(u8, raw, "icon="))
                        list.appendAssumeCapacity(.{ .offset = offset, .end = stop + 1, .kind = .icon, .name = raw[5 .. raw.len - 1] });
                    if (std.mem.startsWith(u8, raw, "link="))
                        list.appendAssumeCapacity(.{ .offset = offset, .end = stop + 1, .kind = .link, .name = raw[5..] });
                }
                offset = stop + 1;
            },
            '\\' => {
                if (offset + 1 >= input.len or std.mem.indexOfScalar(u8, "<{\\", input[offset + 1]) == null)
                    return fail(diag, offset, .bad_escape);
                b.append(input[offset + 1 ..][0..1], 1) catch return error.NoSpace;
                offset += 2;
            },
            '{' => {
                const found = slotAt(input[offset..]) orelse {
                    const colon = offset + 2 < input.len and std.ascii.isDigit(input[offset + 1]) and input[offset + 2] == ':';
                    return fail(diag, offset, if (colon) .bad_specifier else .bad_argument);
                };
                const index = found.index;
                if (specs[index]) |previous| {
                    if (!std.mem.eql(u8, previous, found.spec)) return fail(diag, offset, .conflicting_specifier);
                } else specs[index] = found.spec;
                b.argumentSpec(index, found.spec, args[index]) catch |err| switch (err) {
                    error.NoSpace => return error.NoSpace,
                    error.InvalidUtf8 => return fail(diag, offset, .invalid_utf8),
                    else => unreachable,
                };
                if (tracking) |t| t.tokens.appendAssumeCapacity(.{ .offset = offset, .end = offset + found.len, .kind = .argument, .name = input[offset + 1 ..][0 .. found.len - 2] });
                offset += found.len;
            },
            else => {
                const len = std.unicode.utf8ByteSequenceLength(input[offset]) catch return fail(diag, offset, .invalid_utf8);
                if (len > input.len - offset) return fail(diag, offset, .invalid_utf8);
                const bytes = input[offset..][0..len];
                _ = std.unicode.utf8Decode(bytes) catch return fail(diag, offset, .invalid_utf8);
                b.append(bytes, 1) catch return error.NoSpace;
                offset += len;
            },
        }
    }
    if (b.depth != 0) return fail(diag, input.len, .unclosed_tag);
    return b.result();
}

/// Resolve the slots of a parsed template into a second set of buffers. Each replacement inherits
/// the style at the opening brace. Replacements and existing text are copied literally.
pub fn substitute(template: Attributed, args: Arguments, buffers: Buffers) BuilderError!Attributed {
    if (template.links.len > buffers.links.len or template.links.len > std.math.maxInt(u16)) return error.NoSpace;
    const view = std.unicode.Utf8View.init(template.text) catch return error.InvalidUtf8;
    var it = view.iterator();
    var b = Builder.init(buffers);
    @memcpy(buffers.links[0..template.links.len], template.links);
    b.links = template.links.len;
    var run: usize = 0;
    var slot: usize = 0;
    var object: usize = 0;
    var cp: u32 = 0;
    while (true) {
        const runs = template.attrs.runs;
        while (run < runs.len and runs[run].cp_end <= cp) : (run += 1) {}
        b.has_style = run < runs.len and runs[run].cp_start <= cp;
        if (b.has_style) {
            if (runs[run].style_id >= template.attrs.styles.len) return error.InvalidValue;
            b.current = template.attrs.styles[runs[run].style_id];
        }
        if (slot < template.slots.len and template.slots[slot].cp_start == cp) {
            const entry = template.slots[slot];
            // The slot's text is the template's literal `{n}` or `{n:SPEC}`.
            const width = entry.cp_end -| cp;
            if (entry.index > 9 or width < 3 or width > 4 + numfmt.Spec.max_len) return error.InvalidValue;
            var literal: [4 + numfmt.Spec.max_len]u8 = undefined;
            for (literal[0..width]) |*byte| {
                const ch = it.nextCodepoint() orelse return error.InvalidValue;
                if (ch > 0x7f) return error.InvalidValue;
                byte.* = @intCast(ch);
            }
            const found = slotAt(literal[0..width]) orelse return error.InvalidValue;
            if (found.index != entry.index or found.len != width) return error.InvalidValue;
            try b.argumentSpec(entry.index, found.spec, args[entry.index]);
            cp = entry.cp_end;
            slot += 1;
            continue;
        }
        const bytes = it.nextCodepointSlice() orelse break;
        if (object < template.attrs.objects.len and template.attrs.objects[object].cp == cp) {
            if (!std.mem.eql(u8, object_character, bytes)) return error.InvalidValue;
            try b.icon(template.attrs.objects[object].icon);
            object += 1;
        } else try b.append(bytes, 1);
        cp += 1;
    }
    if (slot != template.slots.len or object != template.attrs.objects.len) return error.InvalidValue;
    return b.result();
}
