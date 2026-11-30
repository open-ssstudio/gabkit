//! The gk-dev watcher's `.gk-dev/status.zon` for the toolbar's build slot (docs/dev-loop.md "What the game shows"). The watcher
//! tells the game where the file is with `GK_DEV_STATUS`; `Dev` polls it here a few times a second and nothing allocates: the
//! file is read into fixed buffers and scanned for the few fields the slot needs, which is cheaper and more tolerant than a ZON
//! parse (a long error list cannot overflow it, and a file this reader cannot make sense of is left alone).
const std = @import("std");
const Watch = @import("../file_watch.zig").Watch;
const wire = @import("../agent/wire.zig");

/// The environment variable the watcher sets for the game: the absolute path of `status.zon`.
pub const env_name = "GK_DEV_STATUS";

const win32 = struct {
    extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buffer: ?[*]u16, size: u32) callconv(.winapi) u32;
    /// 32 K is the most a Windows variable can hold; a status path is far shorter, and a longer one reads as unset.
    var wide: [1024]u16 = undefined;
    var wtf8: [3 * 1024]u8 = undefined;
};

/// The status file path from the environment, or null when the variable is unset. The slice is static storage: it
/// outlives `SDL_Quit` (`SDL_getenv` does see the parent's variables, but `std.c.getenv` is kept because its slice
/// stays valid after SDL is shut down). On Windows the C runtime's copy is in the ANSI code page, which garbles a
/// non-ASCII project path, so the wide variable is read and converted to WTF-8, which `Dir` opens.
pub fn pathFromEnv() ?[]const u8 {
    if (comptime @import("builtin").os.tag == .windows) {
        const name = std.unicode.utf8ToUtf16LeStringLiteral(env_name);
        const n = win32.GetEnvironmentVariableW(name, &win32.wide, win32.wide.len);
        // 0 is unset; a result of the buffer's size or more is the size needed, which did not fit.
        if (n == 0 or n >= win32.wide.len) return null;
        return win32.wtf8[0..std.unicode.wtf16LeToWtf8(&win32.wtf8, win32.wide[0..n])];
    }
    return std.mem.span(std.c.getenv(env_name) orelse return null);
}
/// The head of the file holds `.build`, `.ok` and the first errors; the tail holds `.building`, the last field.
pub const head_bytes = 16 << 10;
const tail_bytes = 128;
/// The first error as `file:line: message`, cut to this many bytes.
pub const text_bytes = 192;
pub const poll_interval_ns = 250 * std.time.ns_per_ms;

pub const State = enum { building, ok, failed };

pub const Update = struct {
    /// The build the slot shows: the one in flight while `.building`, else the last finished.
    number: u32,
    state: State,
    /// For `.failed`, the first error as `file:line: message`; empty otherwise. Valid until the next `poll`.
    text: []const u8,
};

pub const Result = union(enum) {
    /// Nothing new: the file did not change, is missing, or `poll` ran too soon.
    idle,
    update: Update,
    /// The file changed but is not a status file the reader understands; reported once until a good read.
    malformed: []const u8,
};

pub const Poller = struct {
    watch: ?Watch = null,
    head: [head_bytes]u8 = undefined,
    tail: [tail_bytes]u8 = undefined,
    text: [text_bytes]u8 = undefined,
    bad: bool = false,

    /// Watches `path` (borrowed) in `dir`. A file already there is read by the first `poll`.
    pub fn start(p: *Poller, dir: std.Io.Dir, path: []const u8) void {
        p.watch = .{ .path = path, .dir = dir, .interval_ns = poll_interval_ns };
        p.bad = false;
    }

    pub fn poll(p: *Poller, io: std.Io, now_ns: u64) Result {
        const watch = &(p.watch orelse return .idle);
        if (!watch.poll(io, now_ns)) return .idle;
        const file = p.read(io, watch) catch |err| switch (err) {
            // Replaced or removed between the look and the read: the next change brings it back.
            error.FileNotFound => return .idle,
            else => return p.fail(@errorName(err)),
        };
        const update = p.parse(file.head, file.tail) orelse return p.fail("not a gk-dev status file");
        p.bad = false;
        return .{ .update = update };
    }

    fn fail(p: *Poller, reason: []const u8) Result {
        if (p.bad) return .idle;
        p.bad = true;
        return .{ .malformed = reason };
    }

    const Read = struct { head: []const u8, tail: []const u8 };

    fn read(p: *Poller, io: std.Io, watch: *const Watch) !Read {
        const file = try watch.dir.openFile(io, watch.path, .{});
        defer file.close(io);
        const size = try file.length(io);
        const n = try file.readPositionalAll(io, &p.head, 0);
        if (size <= n) return .{ .head = p.head[0..n], .tail = p.head[0..n] };
        const t: usize = @min(tail_bytes, size);
        const m = try file.readPositionalAll(io, p.tail[0..t], size - t);
        return .{ .head = p.head[0..n], .tail = p.tail[0..m] };
    }

    /// Null when `.build`, `.ok` or `.building` is missing or not a number or boolean.
    fn parse(p: *Poller, head: []const u8, tail: []const u8) ?Update {
        const build = std.math.cast(u32, number(head, ".build = ") orelse return null) orelse return null;
        const ok = boolean(head, ".ok = ") orelse return null;
        const building = blk: {
            const at = std.mem.lastIndexOf(u8, tail, ".building = ") orelse return null;
            break :blk boolean(tail[at..], ".building = ") orelse return null;
        };
        if (building) return .{ .number = build +| 1, .state = .building, .text = "" };
        if (ok) return .{ .number = build, .state = .ok, .text = "" };
        return .{ .number = build, .state = .failed, .text = p.firstError(head) };
    }

    fn firstError(p: *Poller, head: []const u8) []const u8 {
        const list = std.mem.indexOf(u8, head, ".errors = .{") orelse return "";
        const rest = head[list + ".errors = .{".len ..];
        if (std.mem.indexOfNone(u8, rest, " \t\r\n,")) |first| if (rest[first] == '}') return "";
        var w: std.Io.Writer = .fixed(&p.text);
        const file = string(rest, ".file = ");
        const line = number(rest, ".line = ") orelse 0;
        const message = string(rest, ".message = ");
        // A fixed writer keeps what fitted when a print fails, so `cut` says whether the text was cut.
        var cut = false;
        if (file.len != 0) w.print("{s}:{d}: ", .{ file.slice(), line }) catch {
            cut = true;
        };
        w.print("{s}", .{message.slice()}) catch {
            cut = true;
        };
        const kept = if (cut) wire.trimUtf8(w.buffered()) else w.buffered();
        // The label and the console line are one line: a control byte (a decoded newline or tab) becomes a space.
        for (p.text[0..kept.len]) |*c| {
            if (c.* < 0x20 or c.* == 0x7f) c.* = ' ';
        }
        return p.text[0..kept.len];
    }
};

/// A string literal read out of a status file, unescaped into a small fixed buffer (longer text is cut).
const Str = struct {
    bytes: [text_bytes]u8 = undefined,
    len: usize = 0,
    /// The literal did not fit or did not parse to its end, so the last character may be partial.
    cut: bool = false,

    fn slice(s: *const Str) []const u8 {
        const text = s.bytes[0..s.len];
        return if (s.cut) wire.trimUtf8(text) else text;
    }
};

fn field(text: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    return text[at + key.len ..];
}

fn number(text: []const u8, key: []const u8) ?u64 {
    const rest = field(text, key) orelse return null;
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
}

fn boolean(text: []const u8, key: []const u8) ?bool {
    const rest = field(text, key) orelse return null;
    if (std.mem.startsWith(u8, rest, "true")) return true;
    if (std.mem.startsWith(u8, rest, "false")) return false;
    return null;
}

fn string(text: []const u8, key: []const u8) Str {
    var out: Str = .{};
    const rest = field(text, key) orelse return out;
    if (rest.len == 0 or rest[0] != '"') return out;
    var end: usize = 1;
    while (end < rest.len and rest[end] != '"') end += if (rest[end] == '\\') 2 else 1;
    var w: std.Io.Writer = .fixed(&out.bytes);
    // An unterminated literal (a cut file) or a bad escape keeps what was read.
    if (end < rest.len) {
        _ = std.zig.string_literal.parseWrite(&w, rest[0 .. end + 1]) catch {
            out.cut = true;
        };
        out.len = w.buffered().len;
    } else {
        const raw = rest[1..@min(rest.len, 1 + text_bytes)];
        @memcpy(out.bytes[0..raw.len], raw);
        out.len = raw.len;
        out.cut = true;
    }
    return out;
}

const sample_failed =
    \\.{
    \\    .build = 12,
    \\    .ok = false,
    \\    .errors = .{
    \\        .{ .file = "src/game.zig", .line = 41, .column = 13, .message = "use of undeclared identifier \"hp\"" },
    \\        .{ .file = "src/other.zig", .line = 2, .column = 1, .message = "second" },
    \\    },
    \\    .bin = "/home/me/mygame/.gk-dev/out/dev/bin/mygame",
    \\    .finished = 1795000000123456789,
    \\    .started = 1795000000023456789,
    \\    .building = false,
    \\}
    \\
;

fn expectParse(p: *Poller, text: []const u8, number_: u32, state: State, message: []const u8) !void {
    const update = p.parse(text, text) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(number_, update.number);
    try std.testing.expectEqual(state, update.state);
    try std.testing.expectEqualStrings(message, update.text);
}

test "devtools build status reads the watcher's states" {
    var p: Poller = .{};
    try expectParse(&p, sample_failed, 12, .failed, "src/game.zig:41: use of undeclared identifier \"hp\"");
    const building = try std.mem.replaceOwned(u8, std.testing.allocator, sample_failed, ".building = false", ".building = true");
    defer std.testing.allocator.free(building);
    try expectParse(&p, building, 13, .building, "");
    try expectParse(&p, ".{ .build = 3, .ok = true, .errors = .{}, .bin = \"x\", .finished = 1, .started = 1, .building = false }\n", 3, .ok, "");
    // A failure with no parsed error (the watcher's own message has no file) shows the message alone.
    try expectParse(&p, ".{ .build = 4, .ok = false, .errors = .{ .{ .file = \"\", .line = 0, .column = 0, .message = \"the nested build ended\" } }, .building = false }", 4, .failed, "the nested build ended");
    // A failed build with an empty error list has no detail.
    try expectParse(&p, ".{ .build = 5, .ok = false, .errors = .{}, .building = false }", 5, .failed, "");
}

test "devtools build status leaves a file it cannot read alone" {
    var p: Poller = .{};
    try std.testing.expect(p.parse("", "") == null);
    try std.testing.expect(p.parse(".{ .build = 1, .ok = true,", ".{ .build = 1, .ok = true,") == null);
    try std.testing.expect(p.parse(".{ .build = x, .ok = true, .building = false }", ".{ .build = x, .ok = true, .building = false }") == null);
    try std.testing.expect(p.parse(".{ .build = 1, .ok = maybe, .building = false }", ".{ .build = 1, .ok = maybe, .building = false }") == null);
}

test "devtools build status cuts a long error at a character boundary and reads a file larger than its buffer" {
    var p: Poller = .{};
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    try big.appendSlice(std.testing.allocator, ".{ .build = 7, .ok = false, .errors = .{\n.{ .file = \"a.zig\", .line = 9, .column = 1, .message = \"");
    for (0..150) |_| try big.appendSlice(std.testing.allocator, "\xc3\xa9");
    try big.appendSlice(std.testing.allocator, "\" },\n");
    for (0..head_bytes / 40) |_| try big.appendSlice(std.testing.allocator, ".{ .file = \"b.zig\", .line = 1, .column = 1, .message = \"more\" },\n");
    try big.appendSlice(std.testing.allocator, "},\n.bin = \"x\", .finished = 1, .started = 1, .building = true }\n");
    try std.testing.expect(big.items.len > head_bytes);
    const head = big.items[0..head_bytes];
    const tail = big.items[big.items.len - tail_bytes ..];
    const update = p.parse(head, tail).?;
    try std.testing.expectEqual(State.building, update.state);
    try std.testing.expectEqual(@as(u32, 8), update.number);
    // With `.building = false` the cut message is valid UTF-8 and begins with the location.
    const failed = try std.mem.replaceOwned(u8, std.testing.allocator, big.items, ".building = true", ".building = false");
    defer std.testing.allocator.free(failed);
    const result = p.parse(failed[0..head_bytes], failed[failed.len - tail_bytes ..]).?;
    try std.testing.expectEqual(State.failed, result.state);
    try std.testing.expect(std.mem.startsWith(u8, result.text, "a.zig:9: "));
    try std.testing.expect(std.unicode.utf8ValidateSlice(result.text));
    try std.testing.expect(result.text.len <= text_bytes);
}

test "devtools build status keeps a message with an invalid byte whole and drops control bytes" {
    var p: Poller = .{};
    // A Latin-1 path: the invalid byte is in the middle and nothing is cut, so nothing is lost.
    try expectParse(&p, ".{ .build = 2, .ok = false, .errors = .{ .{ .file = \"caf\\xe9/a.zig\", .line = 3, .column = 1, .message = \"bad name\" } }, .building = false }", 2, .failed, "caf\xe9/a.zig:3: bad name");
    // A decoded newline, tab and carriage return are blanks in the one-line label.
    try expectParse(&p, ".{ .build = 3, .ok = false, .errors = .{ .{ .file = \"a.zig\", .line = 1, .column = 1, .message = \"one\\ntwo\\tthree\\r\\x01end\" } }, .building = false }", 3, .failed, "a.zig:1: one two three  end");
    // A cut message with an invalid byte early on still loses only the partial character at the cut.
    var big: [400]u8 = undefined;
    @memset(&big, 'x');
    big[3] = 0xe9;
    big[big.len - 1] = 0xc3;
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(std.testing.allocator);
    try doc.appendSlice(std.testing.allocator, ".{ .build = 4, .ok = false, .errors = .{ .{ .file = \"\", .line = 0, .column = 0, .message = \"");
    try doc.appendSlice(std.testing.allocator, &big);
    try doc.appendSlice(std.testing.allocator, "\" } }, .building = false }");
    const update = p.parse(doc.items, doc.items).?;
    try std.testing.expectEqual(@as(usize, text_bytes), update.text.len);
    try std.testing.expectEqual(@as(u8, 0xe9), update.text[3]);
}

test "devtools build status polls the file, reports a bad one once and treats a missing one as nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var p: Poller = .{};
    p.start(tmp.dir, "status.zon");
    var now: u64 = 0;
    try std.testing.expect(p.poll(io, now) == .idle); // missing
    now += poll_interval_ns;
    try tmp.dir.writeFile(io, .{ .sub_path = "status.zon", .data = sample_failed });
    const first = p.poll(io, now);
    try std.testing.expectEqual(State.failed, first.update.state);
    try std.testing.expect(p.poll(io, now + 1) == .idle); // too soon
    now += poll_interval_ns;
    try std.testing.expect(p.poll(io, now) == .idle); // unchanged
    now += poll_interval_ns;
    try tmp.dir.writeFile(io, .{ .sub_path = "status.zon", .data = ".{ .build = " });
    try std.testing.expect(p.poll(io, now) == .malformed);
    now += poll_interval_ns;
    try tmp.dir.writeFile(io, .{ .sub_path = "status.zon", .data = ".{ .build = 12" });
    try std.testing.expect(p.poll(io, now) == .idle); // still bad: reported once
    now += poll_interval_ns;
    try tmp.dir.writeFile(io, .{ .sub_path = "status.zon", .data = ".{ .build = 13, .ok = true, .errors = .{}, .building = false }\n" });
    try std.testing.expectEqual(@as(u32, 13), p.poll(io, now).update.number);
}
