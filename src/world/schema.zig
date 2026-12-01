//! The type table of a world image: the layout signature text (registry.zig) parsed into nodes, plus the restore report.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { int, float, bool, void, @"enum", optional, array, vector, @"struct", @"union", text, table, list };

pub const no_slot: u16 = 0xffff;

pub const Member = struct {
    name: []const u8,
    /// Struct field or union variant type; null for an enum member.
    node: ?*Node = null,
    /// Enum member value, or the tag value of a union variant.
    value: i128 = 0,
    /// Index of the matching target field, resolved on first use.
    slot: u16 = no_slot,
    /// A restore with `on_field_error = .default` reset this member in at least one instance: its node may be partly
    /// resolved or of another kind, so `memory.startLacking(.start_like)` starts its unstarted containers like the live
    /// World's instead of walking it (`.take` walks only the struct nodes the read resolved).
    reset: bool = false,
};

pub const Node = struct {
    kind: Kind,
    /// The exact signature text of this subtree.
    text: []const u8,
    signed: bool = false,
    /// Integer, float and enum backing width in bits (whole bytes; 0 for an unsigned `u0`).
    bits: u16 = 0,
    /// Declared integer width (`u29`: 29); the wire width `bits` is this rounded up to whole bytes.
    declared: u16 = 0,
    /// Array and vector length, text capacity.
    len: u32 = 0,
    /// A non-exhaustive enum (signature ends in `_`): any value of its width is valid, not only the named ones.
    open: bool = false,
    /// Element, payload or row type; for a union, its tag enum.
    child: ?*Node = null,
    members: []Member = &.{},
    /// The fewest bytes one encoded value of this subtree can take (saturating). Zero means the value is always
    /// empty, so counts of it can be skipped without a loop.
    min_size: u64 = 0,
    resolved: bool = false,
    /// The subtree equals the target type exactly and holds no container: bytes are read without conversion.
    same: bool = false,
};

pub const ParseError = error{ BadImage, OutOfMemory };

pub const Parser = struct {
    text: []const u8,
    pos: usize = 0,
    depth: u32 = 0,
    arena: Allocator,

    pub fn parse(arena: Allocator, text: []const u8) ParseError!*Node {
        var p: Parser = .{ .text = text, .arena = arena };
        const n = try p.node();
        if (p.pos != text.len) return error.BadImage;
        fillMin(n);
        return n;
    }

    /// Fill `min_size` bottom-up over a parsed tree (depth is bounded by the parser).
    fn fillMin(n: *Node) void {
        if (n.child) |c| fillMin(c);
        for (n.members) |m| if (m.node) |c| fillMin(c);
        n.min_size = switch (n.kind) {
            .int, .float, .@"enum" => n.bits / 8,
            .bool => 1,
            .void => 0,
            .optional => 1,
            .array, .vector => n.len *| n.child.?.min_size,
            .@"struct" => blk: {
                var sum: u64 = 0;
                for (n.members) |m| sum +|= m.node.?.min_size;
                break :blk sum;
            },
            .@"union" => blk: {
                var least: u64 = std.math.maxInt(u64);
                for (n.members) |m| least = @min(least, m.node.?.min_size);
                if (n.members.len == 0) least = 0;
                break :blk @as(u64, n.child.?.bits / 8) +| least;
            },
            .text => 4,
            .list => 8,
            .table => 12,
        };
    }

    fn peek(p: *Parser) u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else 0;
    }

    fn eat(p: *Parser, c: u8) ParseError!void {
        if (p.peek() != c) return error.BadImage;
        p.pos += 1;
    }

    fn ident(p: *Parser) ParseError![]const u8 {
        const start = p.pos;
        while (p.pos < p.text.len) : (p.pos += 1) {
            const c = p.text[p.pos];
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
            if (!ok) break;
        }
        if (p.pos == start) return error.BadImage;
        return p.text[start..p.pos];
    }

    fn number(p: *Parser) ParseError!i128 {
        const start = p.pos;
        if (p.peek() == '-') p.pos += 1;
        while (p.pos < p.text.len and p.text[p.pos] >= '0' and p.text[p.pos] <= '9') p.pos += 1;
        return std.fmt.parseInt(i128, p.text[start..p.pos], 10) catch error.BadImage;
    }

    fn make(p: *Parser, kind: Kind, start: usize) ParseError!*Node {
        const n = try p.arena.create(Node);
        n.* = .{ .kind = kind, .text = p.text[start..p.pos] };
        return n;
    }

    fn intNode(p: *Parser, start: usize, name: []const u8) ParseError!*Node {
        const bits = std.fmt.parseInt(u16, name[1..], 10) catch return error.BadImage;
        const signed = name[0] == 'i';
        // `u0` is the tag of a single-variant enum: no bytes on the wire.
        if (bits > 64 or (bits == 0 and signed)) return error.BadImage;
        const n = try p.make(.int, start);
        n.signed = signed;
        n.declared = bits;
        n.bits = (bits + 7) / 8 * 8; // the wire width
        return n;
    }

    fn node(p: *Parser) ParseError!*Node {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 64) return error.BadImage;
        const start = p.pos;
        switch (p.peek()) {
            '{' => return p.structBody(start, .@"struct"),
            '?' => {
                p.pos += 1;
                const child = try p.node();
                const n = try p.make(.optional, start);
                n.child = child;
                return n;
            },
            '[' => {
                p.pos += 1;
                const len = try p.number();
                try p.eat(']');
                const child = try p.node();
                const n = try p.make(.array, start);
                n.len = std.math.cast(u32, len) orelse return error.BadImage;
                n.child = child;
                return n;
            },
            '@' => {
                p.pos += 1;
                if (!std.mem.eql(u8, try p.ident(), "Vector")) return error.BadImage;
                try p.eat('(');
                const len = try p.number();
                try p.eat(',');
                const child = try p.node();
                try p.eat(')');
                const n = try p.make(.vector, start);
                n.len = std.math.cast(u32, len) orelse return error.BadImage;
                n.child = child;
                return n;
            },
            else => {},
        }
        var name = try p.ident();
        // A list of a union row has no separator: `listunion(...)`.
        if (std.mem.eql(u8, name, "listunion")) {
            p.pos = start + 4;
            name = name[0..4];
        }
        if (std.mem.eql(u8, name, "bool")) return p.make(.bool, start);
        if (std.mem.eql(u8, name, "void")) return p.make(.void, start);
        if (std.mem.eql(u8, name, "f16") or std.mem.eql(u8, name, "f32") or std.mem.eql(u8, name, "f64")) {
            const n = try p.make(.float, start);
            n.bits = std.fmt.parseInt(u16, name[1..], 10) catch unreachable;
            return n;
        }
        if ((name[0] == 'u' or name[0] == 'i') and !std.mem.eql(u8, name, "union")) return p.intNode(start, name);
        if (std.mem.eql(u8, name, "text")) {
            try p.eat('(');
            const cap = try p.number();
            try p.eat(')');
            const n = try p.make(.text, start);
            n.len = std.math.cast(u32, cap) orelse return error.BadImage;
            return n;
        }
        if (std.mem.eql(u8, name, "table") or std.mem.eql(u8, name, "list")) {
            const row_start = p.pos;
            // A list row may also be a tagged union; a table row is always a struct.
            const row = if (name[0] == 'l' and p.peek() != '{') blk: {
                const u = try p.node();
                if (u.kind != .@"union") return error.BadImage;
                break :blk u;
            } else try p.structBody(row_start, .@"struct");
            const n = try p.make(if (name[0] == 't') .table else .list, start);
            n.child = row;
            return n;
        }
        if (std.mem.eql(u8, name, "enum")) {
            try p.eat('(');
            const backing = try p.node();
            if (backing.kind != .int) return error.BadImage;
            try p.eat(')');
            try p.eat('{');
            // Member values must fit the declared width: `u3` holds 0..7, `i4` -8..7.
            const lo: i128 = if (backing.signed) -(@as(i128, 1) << @intCast(backing.declared - 1)) else 0;
            const hi: i128 = (@as(i128, 1) << @intCast(if (backing.signed) backing.declared - 1 else backing.declared)) - 1;
            var list: std.ArrayList(Member) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var values: std.AutoHashMapUnmanaged(i128, void) = .empty;
            var open = false;
            while (p.peek() != '}') {
                if (list.items.len > 0) try p.eat(',');
                const mname = try p.ident();
                // A bare `_` closes a non-exhaustive enum: it is last and has no value.
                if (std.mem.eql(u8, mname, "_") and p.peek() != '=') {
                    if (p.peek() != '}') return error.BadImage;
                    open = true;
                    break;
                }
                if ((try seen.getOrPut(p.arena, mname)).found_existing) return error.BadImage;
                try p.eat('=');
                const value = try p.number();
                if (value < lo or value > hi) return error.BadImage;
                // A value twice would make one image tag mean two variants.
                if ((try values.getOrPut(p.arena, value)).found_existing) return error.BadImage;
                try list.append(p.arena, .{ .name = mname, .value = value });
            }
            p.pos += 1;
            const n = try p.make(.@"enum", start);
            n.bits = backing.bits;
            n.declared = backing.declared;
            n.signed = backing.signed;
            n.open = open;
            n.members = try list.toOwnedSlice(p.arena);
            return n;
        }
        if (std.mem.eql(u8, name, "union")) {
            try p.eat('(');
            const tag = try p.node();
            if (tag.kind != .@"enum") return error.BadImage;
            try p.eat(')');
            const body = try p.structBody(p.pos, .@"union");
            var tags: std.StringHashMapUnmanaged(i128) = .empty;
            for (tag.members) |tm| try tags.put(p.arena, tm.name, tm.value);
            for (body.members) |*m| m.value = tags.get(m.name) orelse return error.BadImage;
            body.child = tag;
            body.text = p.text[start..p.pos];
            return body;
        }
        return error.BadImage;
    }

    fn structBody(p: *Parser, start: usize, kind: Kind) ParseError!*Node {
        try p.eat('{');
        var list: std.ArrayList(Member) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        while (p.peek() != '}') {
            if (list.items.len > 0) try p.eat(';');
            const mname = try p.ident();
            // A name twice would map two image fields onto one slot of the World.
            if ((try seen.getOrPut(p.arena, mname)).found_existing) return error.BadImage;
            try p.eat(':');
            try list.append(p.arena, .{ .name = mname, .node = try p.node() });
        }
        p.pos += 1;
        const n = try p.make(kind, start);
        n.members = try list.toOwnedSlice(p.arena);
        return n;
    }
};

/// A growing list of paths in one fixed buffer, newline separated; extra entries are counted but not kept.
pub const PathList = struct {
    buf: [1536]u8 = undefined,
    len: usize = 0,
    count: u32 = 0,

    pub fn add(l: *PathList, path: []const u8) void {
        l.count += 1;
        if (l.len + path.len + 1 > l.buf.len) return;
        @memcpy(l.buf[l.len..][0..path.len], path);
        l.buf[l.len + path.len] = '\n';
        l.len += path.len + 1;
    }

    pub fn addPair(l: *PathList, a: []const u8, b: []const u8) void {
        var tmp: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{s} -> {s}", .{ a, b }) catch return l.add(a);
        l.add(s);
    }

    pub fn iterate(l: *const PathList) std.mem.SplitIterator(u8, .scalar) {
        return std.mem.splitScalar(u8, l.buf[0..l.len], '\n');
    }

    pub fn contains(l: *const PathList, path: []const u8) bool {
        var it = l.iterate();
        while (it.next()) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }
};

/// What a restore did to the image. Paths are dotted field names; array elements appear as `[]`.
pub const Report = struct {
    /// Fields of the image with no counterpart in the World: dropped.
    dropped: PathList = .{},
    /// Fields of the World the image lacked: set to their defaults.
    added: PathList = .{},
    /// `old -> new` pairs matched through `renamed`.
    renamed: PathList = .{},
    /// Fields whose type changed and were converted. A field whose type changed is listed here when the change is
    /// found, before its values are read, so a field that then could not migrate is in `reset` too.
    converted: PathList = .{},
    /// Fields that could not migrate and took the value their enclosing default gives them (`on_field_error =
    /// .default`), each listed once.
    reset: PathList = .{},
    /// The path of the conversion that failed, when the restore failed.
    failed: [160]u8 = undefined,
    failed_len: usize = 0,

    pub fn failedPath(r: *const Report) []const u8 {
        return r.failed[0..r.failed_len];
    }

    pub fn isClean(r: *const Report) bool {
        return r.dropped.count == 0 and r.added.count == 0 and r.renamed.count == 0 and r.converted.count == 0 and r.reset.count == 0;
    }
};
