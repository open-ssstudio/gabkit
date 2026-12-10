//! Game windows of the dev tools. A game registers one with `dev.window`: a callback that fills a `Rows` buffer with
//! lines of text, editable values and buttons. The dev tools run the callback only while the window is open, at most
//! ten times a second, or at once after input in the window, and show the rows in a property grid.
//!
//! This file has no UI dependency: the panel (`panel.zig`) turns the rows into grid rows. Everything here is fixed
//! storage, made once by `dev.window`, so a run of the callback allocates nothing.
const std = @import("std");

/// A game gets this many windows; the four built-in ones make up the other slots of the window set.
pub const max_windows = 8;
/// The slots the dev tools reserve for game windows: the game's, and one each for the Bookmarks and Motions windows the dev
/// tools add themselves.
pub const window_slots = max_windows + 2;
/// The most rows one window can ask for.
pub const max_rows = 64;
/// The longest line of text, in bytes. A longer one is cut.
pub const line_bytes = 96;
/// Labels are cut at this many bytes.
pub const label_bytes = 40;
/// Seconds between two runs of a window's callback while nothing happens in it.
pub const interval: f32 = 0.1;
/// The longest window name: letters, digits and underscores.
pub const max_name_bytes = 32;

/// The options of a game window.
pub const Options = struct {
    /// The title bar text and the name in the View menu. The window's name when empty.
    title: []const u8 = "",
    /// How many rows the window can show. A callback that adds more has the extra rows counted, not shown.
    rows: u16 = 24,
    /// The first-run width in pixels.
    width: f32 = 280,
};

/// The range of a number row, in the value's own units. A bound left null is the limit of the value's type (an
/// integer) or no limit (a float). A float steps by 0.1 and an integer by 1 when `step` is 0. A range that is not
/// finite, or whose `min` is not below its `max`, is ignored.
pub const Range = struct { min: ?f64 = null, max: ?f64 = null, step: f32 = 0 };

fn sanitize(range: Range) Range {
    var r = range;
    if (r.min) |m| if (!std.math.isFinite(m)) {
        r.min = null;
    };
    if (r.max) |m| if (!std.math.isFinite(m)) {
        r.max = null;
    };
    if (r.min != null and r.max != null and !(r.min.? < r.max.?)) {
        r.min = null;
        r.max = null;
    }
    if (!(std.math.isFinite(r.step) and r.step >= 0)) r.step = 0;
    return r;
}

/// What an edit writes back into the game's value.
pub const Edit = union(enum) { bool: bool, int: i64, float: f64, choice: u32 };

/// What a row is: a line of text, a value the player can change, or a button.
pub const Shape = enum { text, value, button };
/// The kind of value in a value row.
pub const Number = enum { bool, int, float, choice };

/// One row as the callback left it.
pub const Slot = struct {
    shape: Shape = .text,
    number: Number = .float,
    len: u8 = 0,
    /// The line of a text row, or the label of a value or button row.
    text: [line_bytes]u8 = undefined,
    target: ?*anyopaque = null,
    write: ?*const fn (*anyopaque, Edit) void = null,
    /// The value the game holds now.
    current: Edit = .{ .float = 0 },
    range: Range = .{},
    items: []const []const u8 = &.{},

    /// The text of the row.
    pub fn line(s: *const Slot) []const u8 {
        return s.text[0..s.len];
    }

    /// The edit with a number brought into the row's range. An integer keeps every bit up to 64: the range is compared
    /// as a real number, never through a 32-bit float.
    pub fn fit(s: *const Slot, e: Edit) Edit {
        switch (e) {
            .int => |v| {
                var out = v;
                if (s.range.min) |m| if (@as(f64, @floatFromInt(out)) < m) {
                    out = floatToInt(@ceil(m));
                };
                if (s.range.max) |m| if (@as(f64, @floatFromInt(out)) > m) {
                    out = floatToInt(@floor(m));
                };
                return .{ .int = out };
            },
            .float => |v| {
                if (!std.math.isFinite(v)) return e;
                return .{ .float = std.math.clamp(v, s.range.min orelse v, s.range.max orelse v) };
            },
            else => return e,
        }
    }

    fn set(s: *Slot, bytes: []const u8) void {
        s.len = @intCast(utf8Prefix(bytes, @min(bytes.len, s.text.len)));
        @memcpy(s.text[0..s.len], bytes[0..s.len]);
    }
};

fn floatToInt(v: f64) i64 {
    return @intFromFloat(std.math.clamp(v, -9.2e18, 9.2e18));
}

/// The longest prefix of `bytes` up to `limit` bytes that does not cut a UTF-8 sequence.
pub fn utf8Prefix(bytes: []const u8, limit: usize) usize {
    var n = @min(bytes.len, limit);
    if (n == bytes.len) return n;
    while (n != 0 and bytes[n] & 0xc0 == 0x80) n -= 1;
    return n;
}

/// The rows of one window. A game's callback fills it from the top on every run.
pub const Rows = struct {
    slots: []Slot,
    len: usize = 0,
    /// Rows past the capacity that the last run asked for.
    dropped: usize = 0,
    /// A click the panel queued on a button row, until the next run reads it.
    click: ?struct { index: usize, label: u64 } = null,

    /// A line of text: `r.text("Wave {d} of {d}", .{ wave, waves })`. Cut at `line_bytes`.
    pub fn text(r: *Rows, comptime fmt: []const u8, args: anytype) void {
        const s = r.next() orelse return;
        var w: std.Io.Writer = .fixed(&s.text);
        w.print(fmt, args) catch {};
        s.* = .{ .shape = .text, .len = @intCast(utf8Prefix(s.text[0..w.end], w.end)), .text = s.text };
    }

    /// An editable value: `r.value("Spawn rate", &director.rate)`. `ptr` points at a bool, an integer, a float or an
    /// enum. An edit writes the pointer when the panel handles the input, between ticks.
    pub fn value(r: *Rows, label: []const u8, ptr: anytype) void {
        r.valueIn(label, ptr, .{});
    }

    /// `value` with a drag range and step for a number.
    pub fn valueIn(r: *Rows, label: []const u8, ptr: anytype, range: Range) void {
        const T = comptime valueType(@TypeOf(ptr));
        const s = r.next() orelse return;
        s.* = .{ .shape = .value, .text = s.text, .target = ptr, .write = Writer(T).write, .range = sanitize(range) };
        s.set(label[0..utf8Prefix(label, label_bytes)]);
        switch (@typeInfo(T)) {
            .bool => {
                s.number = .bool;
                s.current = .{ .bool = ptr.* };
            },
            .int => {
                s.number = .int;
                s.current = .{ .int = @intCast(ptr.*) };
                // A range with no whole number in it (2.2 to 2.8) is no range.
                if (s.range.min != null and s.range.max != null and @ceil(s.range.min.?) > @floor(s.range.max.?)) {
                    s.range.min = null;
                    s.range.max = null;
                }
                s.range.min = s.range.min orelse @as(f64, @floatFromInt(std.math.minInt(T)));
                s.range.max = s.range.max orelse @as(f64, @floatFromInt(std.math.maxInt(T)));
            },
            .float => {
                s.number = .float;
                s.current = .{ .float = @floatCast(ptr.*) };
            },
            .@"enum" => {
                s.number = .choice;
                s.current = .{ .choice = choiceOf(T, ptr.*) };
                s.items = &Names(T).list;
            },
            else => unreachable,
        }
    }

    /// A button. It is true on the run after the click, once: `if (r.button("Skip wave")) game.skip = true;`.
    pub fn button(r: *Rows, label: []const u8) bool {
        const index = r.len;
        const s = r.next() orelse return false;
        s.* = .{ .shape = .button, .text = s.text };
        s.set(label[0..utf8Prefix(label, label_bytes)]);
        if (r.click) |c| if (c.index == index and c.label == hash(s.line())) {
            r.click = null;
            return true;
        };
        return false;
    }

    fn next(r: *Rows) ?*Slot {
        if (r.len == r.slots.len) {
            r.dropped += 1;
            return null;
        }
        r.len += 1;
        return &r.slots[r.len - 1];
    }

    /// Starts a run.
    pub fn begin(r: *Rows) void {
        r.len = 0;
        r.dropped = 0;
    }

    /// Ends a run: rows past the capacity become a note in the last slot, and a click nobody read is dropped.
    pub fn end(r: *Rows) void {
        r.click = null;
        if (r.dropped == 0 or r.len == 0) return;
        const s = &r.slots[r.len - 1];
        var w: std.Io.Writer = .fixed(&s.text);
        w.print("{d} more rows not shown", .{r.dropped + 1}) catch {};
        s.* = .{ .shape = .text, .len = @intCast(w.end), .text = s.text };
    }

    /// Queues a click on row `index` for the next run: the button there answers true once.
    pub fn queueClick(r: *Rows, index: usize) void {
        if (index < r.len and r.slots[index].shape == .button) r.click = .{ .index = index, .label = hash(r.slots[index].line()) };
    }

    /// Writes an edit into the game's value of row `index`.
    pub fn edit(r: *Rows, index: usize, e: Edit) void {
        if (index >= r.len) return;
        const s = &r.slots[index];
        if (s.shape != .value) return;
        if (s.write) |write| write(s.target.?, s.fit(e));
    }
};

/// A hash of a label, used to tell that a row is still the same row.
pub fn hash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

fn valueType(comptime P: type) type {
    const info = @typeInfo(P);
    if (info != .pointer or info.pointer.size != .one or info.pointer.attrs.@"const")
        @compileError("a dev window value takes a pointer to a bool, integer, float or enum");
    const T = info.pointer.child;
    switch (@typeInfo(T)) {
        .bool, .float => {},
        .int => |i| if (i.bits > 64 or (i.signedness == .unsigned and i.bits > 63)) @compileError("a dev window integer takes at most 64 bits signed or 63 unsigned"),
        .@"enum" => |e| if (e.field_names.len == 0) @compileError("a dev window enum needs at least one field"),
        else => @compileError("a dev window value takes a pointer to a bool, integer, float or enum"),
    }
    return T;
}

fn Names(comptime E: type) type {
    return struct {
        const list = blk: {
            const field_names = @typeInfo(E).@"enum".field_names;
            var names: [field_names.len][]const u8 = undefined;
            for (field_names, 0..) |name, i| names[i] = name;
            break :blk names;
        };
    };
}

fn choiceOf(comptime E: type, v: E) u32 {
    inline for (@typeInfo(E).@"enum".field_values, 0..) |value, i| {
        if (@intFromEnum(v) == value) return i;
    }
    return 0;
}

fn Writer(comptime T: type) type {
    return struct {
        fn write(target: *anyopaque, e: Edit) void {
            const ptr: *T = @ptrCast(@alignCast(target));
            switch (@typeInfo(T)) {
                .bool => if (e == .bool) {
                    ptr.* = e.bool;
                },
                .int => if (e == .int) {
                    ptr.* = std.math.cast(T, e.int) orelse if (e.int < 0) std.math.minInt(T) else std.math.maxInt(T);
                },
                .float => if (e == .float) {
                    ptr.* = @floatCast(e.float);
                },
                .@"enum" => if (e == .choice) {
                    inline for (@typeInfo(T).@"enum".field_values, 0..) |value, i| {
                        if (i == e.choice) ptr.* = @enumFromInt(value);
                    }
                },
                else => unreachable,
            }
        }
    };
}

/// One registered window: its name and title, the fixed row buffer and the game's callback. `dev.window` makes it.
pub const Window = struct {
    name_buf: [max_name_bytes]u8 = undefined,
    name_len: u8 = 0,
    title_buf: [max_name_bytes + 8]u8 = undefined,
    title_len: u8 = 0,
    width: f32 = 280,
    rows: Rows,
    context: *anyopaque,
    run: *const fn (*anyopaque, *Rows) void,
    /// Seconds since the last run: a window starts due, so it fills at once when it opens.
    clock: f32 = interval,
    /// Input reached the window: run at the next boundary whatever the clock says.
    wake: bool = true,
    /// What the callback does is not a change to the game's state: a click on a button does not run the history's cut check and
    /// the game's touch hook. Only the dev tools' own windows set it.
    passive: bool = false,

    /// The key of the window in the layout file.
    pub fn name(w: *const Window) []const u8 {
        return w.name_buf[0..w.name_len];
    }

    /// The title shown in the title bar and the View menu.
    pub fn title(w: *const Window) []const u8 {
        return w.title_buf[0..w.title_len];
    }

    /// Runs the callback when due: `dt` seconds have passed and the clock reached `interval`, or input woke the window.
    /// True when it ran.
    pub fn tick(w: *Window, dt: f32) bool {
        w.clock += dt;
        if (w.clock < interval and !w.wake) return false;
        w.clock = 0;
        w.wake = false;
        w.refresh();
        return true;
    }

    /// Runs the callback now, whatever the clock says: the rows then point at what the game holds at this moment.
    pub fn refresh(w: *Window) void {
        w.rows.begin();
        w.run(w.context, &w.rows);
        w.rows.end();
    }
};

/// Why `dev.window` refused a registration.
pub const Error = error{ InvalidWindowName, DuplicateWindow, TooManyWindows, TooLate, OutOfMemory, DevtoolsNotInitialized };

/// A name is letters, digits and underscores: it keys the layout file.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

const testing = std.testing;

test "devtools game rows fill, cap and queue a button click" {
    var slots: [4]Slot = undefined;
    var rows: Rows = .{ .slots = &slots };
    var rate: f32 = 0.5;
    var wave: u8 = 3;
    var skipped: u32 = 0;
    const Mode = enum { calm, rush };
    var mode: Mode = .rush;
    try testing.expectEqual(@as(u32, 1), choiceOf(Mode, mode));
    const draw = struct {
        fn f(r: *Rows, rate_: *f32, wave_: *u8, mode_: *Mode, skipped_: *u32) void {
            r.text("Wave {d} of {d}", .{ wave_.*, 10 });
            r.value("Rate", rate_);
            r.value("Wave", wave_);
            r.value("Mode", mode_);
            if (r.button("Skip")) skipped_.* += 1;
        }
    }.f;
    rows.begin();
    draw(&rows, &rate, &wave, &mode, &skipped);
    rows.end();
    // Four slots: the button is the fifth row and does not fit, so the last slot says so.
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqual(@as(usize, 1), rows.dropped);
    try testing.expectEqualStrings("Wave 3 of 10", rows.slots[0].line());
    try testing.expectEqual(Shape.value, rows.slots[1].shape);
    try testing.expectEqual(Number.float, rows.slots[1].number);
    try testing.expectEqual(Number.int, rows.slots[2].number);
    try testing.expectEqual(@as(i64, 3), rows.slots[2].current.int);
    try testing.expectEqualStrings("2 more rows not shown", rows.slots[3].line());
    try testing.expectEqual(Shape.text, rows.slots[3].shape);
}

test "devtools game rows edits write the game's value and a click is read once" {
    var slots: [8]Slot = undefined;
    var rows: Rows = .{ .slots = &slots };
    var rate: f32 = 0.5;
    var count: u8 = 250;
    var on = false;
    const Mode = enum { calm, rush };
    var mode: Mode = .calm;
    var skipped: u32 = 0;
    const fill = struct {
        fn f(r: *Rows, a: *f32, b: *u8, c: *bool, d: *Mode, hits: *u32) void {
            r.value("Rate", a);
            r.value("Count", b);
            r.value("On", c);
            r.value("Mode", d);
            if (r.button("Skip wave")) hits.* += 1;
        }
    }.f;
    rows.begin();
    fill(&rows, &rate, &count, &on, &mode, &skipped);
    rows.end();
    rows.edit(0, .{ .float = 1.25 });
    rows.edit(1, .{ .int = 400 });
    rows.edit(2, .{ .bool = true });
    rows.edit(3, .{ .choice = 1 });
    try testing.expectEqual(@as(f32, 1.25), rate);
    try testing.expectEqual(@as(u8, 255), count);
    try testing.expect(on);
    try testing.expectEqual(Mode.rush, mode);
    // A wrong tag and a text row change nothing.
    rows.edit(0, .{ .bool = true });
    try testing.expectEqual(@as(f32, 1.25), rate);
    rows.edit(4, .{ .int = 1 });
    // The click is queued, read by the next run once, and a run that does not ask for it drops it.
    rows.queueClick(4);
    rows.begin();
    fill(&rows, &rate, &count, &on, &mode, &skipped);
    rows.end();
    try testing.expectEqual(@as(u32, 1), skipped);
    rows.begin();
    fill(&rows, &rate, &count, &on, &mode, &skipped);
    rows.end();
    try testing.expectEqual(@as(u32, 1), skipped);
    rows.queueClick(4);
    rows.begin();
    rows.text("nothing here", .{});
    rows.end();
    rows.begin();
    fill(&rows, &rate, &count, &on, &mode, &skipped);
    rows.end();
    try testing.expectEqual(@as(u32, 1), skipped);
}

test "devtools game rows numbers keep their value: no default range, exact integers, bad ranges ignored" {
    var slots: [9]Slot = undefined;
    var rows: Rows = .{ .slots = &slots };
    var gold: u32 = 3;
    var score: i64 = 1;
    var wide: u8 = 7;
    var speed: f32 = 1;
    var huge: f64 = 0;
    var capped: i32 = 5;
    var broken: i32 = 5;
    var between: i32 = 5;
    rows.begin();
    rows.value("Gold", &gold);
    rows.value("Score", &score);
    rows.value("Wide", &wide);
    rows.value("Speed", &speed);
    rows.value("Huge", &huge);
    rows.valueIn("Capped", &capped, .{ .min = 0, .max = 10 });
    rows.valueIn("Broken", &broken, .{ .min = 9, .max = 2 });
    rows.valueIn("Nan", &speed, .{ .min = std.math.nan(f64), .max = std.math.inf(f64), .step = -1 });
    rows.valueIn("Between", &between, .{ .min = 2.2, .max = 2.8 });
    rows.end();
    // The old default of plus or minus 100000 is gone: values above it are written as they are.
    rows.edit(0, .{ .int = 250_000 });
    try testing.expectEqual(@as(u32, 250_000), gold);
    rows.edit(0, .{ .int = 1 << 30 });
    try testing.expectEqual(@as(u32, 1 << 30), gold);
    rows.edit(0, .{ .int = -4 });
    try testing.expectEqual(@as(u32, 0), gold);
    rows.edit(1, .{ .int = (1 << 62) + 1 });
    try testing.expectEqual(@as(i64, (1 << 62) + 1), score);
    rows.edit(2, .{ .int = 1000 });
    try testing.expectEqual(@as(u8, 255), wide);
    rows.edit(4, .{ .float = 1e300 });
    try testing.expectEqual(@as(f64, 1e300), huge);
    rows.edit(5, .{ .int = 99 });
    try testing.expectEqual(@as(i32, 10), capped);
    rows.edit(5, .{ .int = -99 });
    try testing.expectEqual(@as(i32, 0), capped);
    // A range with min at or above max, or not finite, does not clamp and never panics.
    rows.edit(6, .{ .int = 100 });
    try testing.expectEqual(@as(i32, 100), broken);
    rows.edit(7, .{ .float = 12345.5 });
    try testing.expectEqual(@as(f32, 12345.5), speed);
    try testing.expectEqual(@as(f32, 0), rows.slots[7].range.step);
    rows.edit(8, .{ .int = 40 });
    try testing.expectEqual(@as(i32, 40), between);
    try testing.expect(rows.slots[7].range.min == null and rows.slots[7].range.max == null);
    // The integer's own limits are the default range, so the panel can show them.
    try testing.expectEqual(@as(f64, 255), rows.slots[2].range.max.?);
}

test "devtools game rows cut long text and labels at a character boundary" {
    var slots: [2]Slot = undefined;
    var rows: Rows = .{ .slots = &slots };
    rows.begin();
    const long_text = "éééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééé";
    rows.text("{s}", .{long_text});
    var v: bool = false;
    const long_label = "éééééééééééééééééééééééééééééé";
    rows.value(long_label, &v);
    rows.end();
    try testing.expect(rows.slots[0].len <= line_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(rows.slots[0].line()));
    try testing.expect(rows.slots[1].len <= label_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(rows.slots[1].line()));
}

test "devtools game window runs on the interval or when woken" {
    var slots: [2]Slot = undefined;
    var runs: u32 = 0;
    const Fill = struct {
        fn run(context: *anyopaque, r: *Rows) void {
            const n: *u32 = @ptrCast(@alignCast(context));
            n.* += 1;
            r.text("run {d}", .{n.*});
        }
    };
    var w: Window = .{ .rows = .{ .slots = &slots }, .context = &runs, .run = Fill.run };
    try testing.expect(w.tick(0.0));
    try testing.expect(!w.tick(0.05));
    try testing.expect(w.tick(0.06));
    try testing.expect(!w.tick(0.01));
    w.wake = true;
    try testing.expect(w.tick(0.0));
    try testing.expectEqual(@as(u32, 3), runs);
    try testing.expectEqualStrings("run 3", w.rows.slots[0].line());
}
