//! Minimal XML reader for Gum project files (.gumx/.gucx/.gusx/.gutx).
//!
//! Strict enough to reject malformed nesting; supports elements, attributes, text, the five predefined entities,
//! numeric character references, CDATA, comments, processing instructions and DOCTYPE (skipped). Namespaces are not
//! interpreted: `xsi:type` is just an attribute named `xsi:type`. Everything is allocated in the caller's arena
//! (slices point into the source unless an entity had to be decoded).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `TooDeep`: elements nested beyond `max_depth`.
pub const Error = error{ XmlSyntax, TooDeep, OutOfMemory };

pub const max_depth = 256;

pub const Attr = struct { name: []const u8, value: []const u8 };

pub const Node = struct {
    name: []const u8 = "",
    attrs: []const Attr = &.{},
    children: []const Node = &.{},
    /// Concatenated character data directly inside this element, whitespace-trimmed.
    text: []const u8 = "",

    pub fn attr(self: Node, name: []const u8) ?[]const u8 {
        for (self.attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    pub fn child(self: Node, name: []const u8) ?*const Node {
        for (self.children) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// Text of the first child element called `name`, or null.
    pub fn childText(self: Node, name: []const u8) ?[]const u8 {
        return if (self.child(name)) |c| c.text else null;
    }

    pub fn iter(self: Node, name: []const u8) Iter {
        return .{ .items = self.children, .name = name };
    }

    pub const Iter = struct {
        items: []const Node,
        name: []const u8,
        i: usize = 0,

        pub fn next(it: *Iter) ?*const Node {
            while (it.i < it.items.len) {
                const n = &it.items[it.i];
                it.i += 1;
                if (std.mem.eql(u8, n.name, it.name)) return n;
            }
            return null;
        }
    };
};

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    depth: u16 = 0,

    fn eof(p: *Parser) bool {
        return p.pos >= p.src.len;
    }

    fn startsWith(p: *Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }

    fn skipWs(p: *Parser) void {
        while (p.pos < p.src.len and std.ascii.isWhitespace(p.src[p.pos])) p.pos += 1;
    }

    fn skipPast(p: *Parser, terminator: []const u8) Error!void {
        const i = std.mem.indexOfPos(u8, p.src, p.pos, terminator) orelse return error.XmlSyntax;
        p.pos = i + terminator.len;
    }

    fn isNameChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':';
    }

    fn name(p: *Parser) Error![]const u8 {
        const start = p.pos;
        while (p.pos < p.src.len and isNameChar(p.src[p.pos])) p.pos += 1;
        if (p.pos == start) return error.XmlSyntax;
        return p.src[start..p.pos];
    }

    /// Skips prolog items between nodes: `<?..?>`, `<!--..-->`, `<!DOCTYPE ..>`.
    fn skipMisc(p: *Parser) Error!void {
        while (true) {
            p.skipWs();
            if (p.startsWith("<?")) {
                try p.skipPast("?>");
            } else if (p.startsWith("<!--")) {
                try p.skipPast("-->");
            } else if (p.startsWith("<!DOCTYPE")) {
                try p.skipPast(">");
            } else return;
        }
    }

    fn decode(p: *Parser, raw: []const u8) Error![]const u8 {
        if (std.mem.indexOfScalar(u8, raw, '&') == null) return raw;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] != '&') {
                try out.append(p.arena, raw[i]);
                i += 1;
                continue;
            }
            const semi = std.mem.indexOfScalarPos(u8, raw, i, ';') orelse return error.XmlSyntax;
            const ent = raw[i + 1 .. semi];
            i = semi + 1;
            if (std.mem.eql(u8, ent, "lt")) {
                try out.append(p.arena, '<');
            } else if (std.mem.eql(u8, ent, "gt")) {
                try out.append(p.arena, '>');
            } else if (std.mem.eql(u8, ent, "amp")) {
                try out.append(p.arena, '&');
            } else if (std.mem.eql(u8, ent, "quot")) {
                try out.append(p.arena, '"');
            } else if (std.mem.eql(u8, ent, "apos")) {
                try out.append(p.arena, '\'');
            } else if (ent.len > 1 and ent[0] == '#') {
                const cp = (if (ent[1] == 'x' or ent[1] == 'X')
                    std.fmt.parseInt(u21, ent[2..], 16)
                else
                    std.fmt.parseInt(u21, ent[1..], 10)) catch return error.XmlSyntax;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return error.XmlSyntax;
                try out.appendSlice(p.arena, buf[0..n]);
            } else return error.XmlSyntax;
        }
        return out.items;
    }

    fn element(p: *Parser) Error!Node {
        if (p.depth >= max_depth) return error.TooDeep;
        p.depth += 1;
        defer p.depth -= 1;
        if (p.eof() or p.src[p.pos] != '<') return error.XmlSyntax;
        p.pos += 1;
        var node: Node = .{ .name = try p.name() };
        var attrs: std.ArrayList(Attr) = .empty;
        while (true) {
            p.skipWs();
            if (p.eof()) return error.XmlSyntax;
            const c = p.src[p.pos];
            if (c == '/') {
                if (!p.startsWith("/>")) return error.XmlSyntax;
                p.pos += 2;
                node.attrs = attrs.items;
                return node;
            }
            if (c == '>') {
                p.pos += 1;
                break;
            }
            const an = try p.name();
            p.skipWs();
            if (p.eof() or p.src[p.pos] != '=') return error.XmlSyntax;
            p.pos += 1;
            p.skipWs();
            if (p.eof()) return error.XmlSyntax;
            const q = p.src[p.pos];
            if (q != '"' and q != '\'') return error.XmlSyntax;
            const end = std.mem.indexOfScalarPos(u8, p.src, p.pos + 1, q) orelse return error.XmlSyntax;
            const val = try p.decode(p.src[p.pos + 1 .. end]);
            p.pos = end + 1;
            try attrs.append(p.arena, .{ .name = an, .value = val });
        }
        node.attrs = attrs.items;

        var kids: std.ArrayList(Node) = .empty;
        var text: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.eof()) return error.XmlSyntax;
            if (p.startsWith("</")) {
                p.pos += 2;
                const en = try p.name();
                if (!std.mem.eql(u8, en, node.name)) return error.XmlSyntax;
                p.skipWs();
                if (p.eof() or p.src[p.pos] != '>') return error.XmlSyntax;
                p.pos += 1;
                break;
            } else if (p.startsWith("<!--")) {
                try p.skipPast("-->");
            } else if (p.startsWith("<![CDATA[")) {
                p.pos += 9;
                const e = std.mem.indexOfPos(u8, p.src, p.pos, "]]>") orelse return error.XmlSyntax;
                try text.appendSlice(p.arena, p.src[p.pos..e]);
                p.pos = e + 3;
            } else if (p.startsWith("<?")) {
                try p.skipPast("?>");
            } else if (p.src[p.pos] == '<') {
                try kids.append(p.arena, try p.element());
            } else {
                const e = std.mem.indexOfScalarPos(u8, p.src, p.pos, '<') orelse return error.XmlSyntax;
                try text.appendSlice(p.arena, try p.decode(p.src[p.pos..e]));
                p.pos = e;
            }
        }
        node.children = kids.items;
        node.text = std.mem.trim(u8, text.items, " \t\r\n");
        return node;
    }
};

/// Parses `src` and returns the root element. All memory comes from `arena`; `src` must outlive the result.
pub fn parse(arena: Allocator, src: []const u8) Error!Node {
    var p: Parser = .{ .arena = arena, .src = src };
    // UTF-8 BOM
    if (p.startsWith("\xEF\xBB\xBF")) p.pos = 3;
    try p.skipMisc();
    const root = try p.element();
    try p.skipMisc();
    if (!p.eof()) return error.XmlSyntax;
    return root;
}

test "parse elements, attributes, text, entities" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try parse(a,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<!-- c -->
        \\<Root xmlns:xsi="http://x" a='1'>
        \\  <Value xsi:type="xsd:string">a &amp; b &#65;&#x42;</Value>
        \\  <Empty x="&lt;y&gt;"/>
        \\  <Item Name="i1"/><Item Name="i2"></Item>
        \\</Root>
    );
    try std.testing.expectEqualStrings("Root", root.name);
    try std.testing.expectEqualStrings("1", root.attr("a").?);
    const v = root.child("Value").?;
    try std.testing.expectEqualStrings("xsd:string", v.attr("xsi:type").?);
    try std.testing.expectEqualStrings("a & b AB", v.text);
    try std.testing.expectEqualStrings("<y>", root.child("Empty").?.attr("x").?);
    var it = root.iter("Item");
    try std.testing.expectEqualStrings("i1", it.next().?.attr("Name").?);
    try std.testing.expectEqualStrings("i2", it.next().?.attr("Name").?);
    try std.testing.expect(it.next() == null);
}

test "parse rejects mismatched tags and trailing junk" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectError(error.XmlSyntax, parse(a, "<a><b></a></b>"));
    try std.testing.expectError(error.XmlSyntax, parse(a, "<a/>junk"));
    try std.testing.expectError(error.XmlSyntax, parse(a, "<a x=1/>"));
    try std.testing.expectError(error.XmlSyntax, parse(a, "<a>&bogus;</a>"));
}

fn nested(a: Allocator, depth: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..depth) |_| try out.appendSlice(a, "<a>");
    for (0..depth) |_| try out.appendSlice(a, "</a>");
    return out.items;
}

test "parse limits element depth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try parse(a, try nested(a, max_depth));
    try std.testing.expectError(error.TooDeep, parse(a, try nested(a, max_depth + 1)));
}
