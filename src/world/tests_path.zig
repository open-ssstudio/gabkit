const std = @import("std");
const testing = std.testing;
const gk_world = @import("root.zig");
const path = gk_world.path;
const FixedString = @import("gk_collections").FixedString;

const Table = gk_world.Table;
const List = gk_world.List;

const Flags = packed struct(u8) {
    burning: bool = false,
    dead: bool = false,
    _pad: u6 = 0,
};

const Team = enum(u8) { cats, dogs };

const Unit = struct {
    flags: Flags = .{},
    pos: @Vector(2, f32) = @splat(0),
    hp: f32 = 100,
    level: u8 = 1,
    team: Team = .dogs,
    stats: [3]u16 = @splat(0),
    note: ?u32 = null,
    name: FixedString(8) = .{},
};

const Shot = struct { life: u16 = 30 };

const Mode = union(enum) { idle, boss: struct { rage: u8 = 0 } };

const Units = Table(Unit, 8);

const Battle = struct {
    focus: Units.Id = .{},
    wave: u32 = 0,
    gold: i16 = 0,
    ratio: f32 = 0.5,
    mode: Mode = .idle,
    boss_alive: bool = false,
};

const World = struct {
    battle: Battle = .{},
    units: Units = .{},
    shots: List(Shot, 4) = .{},
    title: FixedString(8) = .{},
};

fn getText(w: anytype, text: []const u8, buf: []u8) ![]const u8 {
    var out: std.Io.Writer = .fixed(buf);
    var d: path.Diag = .{};
    path.get(w, text, &out, &d) catch |e| {
        try testing.expect(d.len != 0);
        return e;
    };
    return out.buffered();
}

test "path syntax" {
    var d: path.Diag = .{};
    try path.validate("battle.wave", &d);
    try path.validate("units#12@3.flags.burning", &d);
    try path.validate("grid[4].cost", &d);
    try path.validate("", &d);
    try testing.expectError(error.BadPath, path.validate(".x", &d));
    try testing.expectError(error.BadPath, path.validate("a..b", &d));
    try testing.expectError(error.BadPath, path.validate("a#", &d));
    try testing.expectError(error.BadPath, path.validate("a[1", &d));
    try testing.expectError(error.BadPath, path.validate("a b", &d));
}

test "get reads scalars, vectors, text, containers and the whole row" {
    var w: World = .{};
    w.battle.wave = 3;
    w.battle.gold = -5;
    try w.title.set("hi");
    const id = try w.units.add(.{ .hp = 42, .team = .cats, .name = try FixedString(8).init("rex") });
    _ = id;
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("3", try getText(&w, "battle.wave", &buf));
    try testing.expectEqualStrings("-5", try getText(&w, "battle.gold", &buf));
    try testing.expectEqualStrings("0.5", try getText(&w, "battle.ratio", &buf));
    try testing.expectEqualStrings("\"hi\"", try getText(&w, "title", &buf));
    try testing.expectEqualStrings("42", try getText(&w, "units#0.hp", &buf));
    try testing.expectEqualStrings("\"cats\"", try getText(&w, "units#0.team", &buf));
    try testing.expectEqualStrings("\"rex\"", try getText(&w, "units#0.name", &buf));
    try testing.expectEqualStrings("[0,0]", try getText(&w, "units#0.pos", &buf));
    try testing.expectEqualStrings("0", try getText(&w, "units#0.pos[1]", &buf));
    try testing.expectEqualStrings("[0,0,0]", try getText(&w, "units#0.stats", &buf));
    try testing.expectEqualStrings("false", try getText(&w, "units#0.flags.burning", &buf));
    try testing.expectEqualStrings("null", try getText(&w, "units#0.note", &buf));
    try testing.expectEqualStrings("{\"count\":1,\"capacity\":8}", try getText(&w, "units", &buf));
    try testing.expectEqualStrings("{\"tag\":\"idle\"}", try getText(&w, "battle.mode", &buf));
    try testing.expect(std.mem.startsWith(u8, try getText(&w, "units#0", &buf), "{\"flags\":"));
    // Errors.
    try testing.expectError(error.BadPath, getText(&w, "battle.nope", &buf));
    try testing.expectError(error.BadPath, getText(&w, "units.hp", &buf));
    try testing.expectError(error.Absent, getText(&w, "units#5.hp", &buf));
    try testing.expectError(error.Absent, getText(&w, "battle.mode.boss.rage", &buf));
    try testing.expectError(error.BadPath, getText(&w, "battle.wave.x", &buf));
    try testing.expectError(error.BadPath, getText(&w, "units#0.stats[3]", &buf));
}

test "set converts like migration: range errors, names, whole numbers, no clamping" {
    var w: World = .{};
    _ = try w.units.add(.{});
    var d: path.Diag = .{};
    try path.set(&w, "battle.wave", "7", &d);
    try testing.expectEqual(@as(u32, 7), w.battle.wave);
    try testing.expectError(error.OutOfRange, path.set(&w, "battle.wave", "-1", &d));
    try testing.expectError(error.OutOfRange, path.set(&w, "battle.wave", "4294967296", &d));
    try testing.expectEqual(@as(u32, 7), w.battle.wave);
    try path.set(&w, "battle.gold", "-32768", &d);
    try testing.expectEqual(@as(i16, -32768), w.battle.gold);
    try testing.expectError(error.OutOfRange, path.set(&w, "battle.gold", "32768", &d));
    try testing.expectError(error.OutOfRange, path.set(&w, "battle.gold", "99999999999999999999999999999999999999999", &d));
    try path.set(&w, "battle.wave", "9.0", &d);
    try testing.expectEqual(@as(u32, 9), w.battle.wave);
    try testing.expectError(error.BadValue, path.set(&w, "battle.wave", "9.5", &d));
    try testing.expectError(error.BadValue, path.set(&w, "battle.wave", "abc", &d));
    try path.set(&w, "battle.ratio", "0.25", &d);
    try testing.expectEqual(@as(f32, 0.25), w.battle.ratio);
    try path.set(&w, "battle.boss_alive", "true", &d);
    try testing.expect(w.battle.boss_alive);
    try testing.expectError(error.BadValue, path.set(&w, "battle.boss_alive", "1", &d));
    // Rows: enums by name, text, vectors, arrays, optionals, flags.
    try path.set(&w, "units#0.team", "cats", &d);
    try testing.expectEqual(Team.cats, w.units.read(w.units.idAt(0).?).?.team);
    try path.set(&w, "units#0.team", "\"dogs\"", &d);
    try testing.expectEqual(Team.dogs, w.units.read(w.units.idAt(0).?).?.team);
    try testing.expectError(error.BadValue, path.set(&w, "units#0.team", "wolves", &d));
    try testing.expect(std.mem.indexOf(u8, d.text(), "cats, dogs") != null);
    try testing.expectError(error.OutOfRange, path.set(&w, "units#0.level", "256", &d));
    try path.set(&w, "units#0.level", "255", &d);
    try path.set(&w, "units#0.name", "\"abc\"", &d);
    try testing.expectEqualStrings("abc", w.units.read(w.units.idAt(0).?).?.name.slice());
    try testing.expectError(error.OutOfRange, path.set(&w, "units#0.name", "\"123456789\"", &d));
    try path.set(&w, "units#0.pos[1]", "4.5", &d);
    try path.set(&w, "units#0.stats[2]", "7", &d);
    try path.set(&w, "units#0.note", "12", &d);
    try path.set(&w, "units#0.flags.burning", "true", &d);
    var u = w.units.read(w.units.idAt(0).?).?;
    try testing.expectEqual(@as(f32, 4.5), u.pos[1]);
    try testing.expectEqual(@as(f32, 0), u.pos[0]);
    try testing.expectEqual(@as(u16, 7), u.stats[2]);
    try testing.expectEqual(@as(?u32, 12), u.note);
    try testing.expect(u.flags.burning and !u.flags.dead);
    try path.set(&w, "units#0.note", "null", &d);
    u = w.units.read(w.units.idAt(0).?).?;
    try testing.expectEqual(@as(?u32, null), u.note);
    try path.set(&w, "units#0.flags", "burning|dead", &d);
    u = w.units.read(w.units.idAt(0).?).?;
    try testing.expect(u.flags.burning and u.flags.dead);
    // Containers and structs are not settable.
    try testing.expectError(error.BadValue, path.set(&w, "battle", "1", &d));
    try testing.expectError(error.BadValue, path.set(&w, "units", "1", &d));
}

test "entities: generation is checked, dead rows are absent" {
    var w: World = .{};
    const a = try w.units.add(.{ .hp = 1 });
    var d: path.Diag = .{};
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("1", try getText(&w, "units#0@1.hp", &buf));
    try testing.expect(w.units.remove(a));
    try testing.expectError(error.Absent, getText(&w, "units#0.hp", &buf));
    const b = try w.units.add(.{ .hp = 2 });
    try testing.expectEqual(@as(u32, 2), b.generation);
    try testing.expectError(error.Absent, getText(&w, "units#0@1.hp", &buf));
    try testing.expectError(error.Absent, path.set(&w, "units#0@1.hp", "5", &d));
    try testing.expect(std.mem.indexOf(u8, d.text(), "stale") != null);
    try path.set(&w, "units#0@2.hp", "5", &d);
    try testing.expectEqual(@as(f32, 5), w.units.read(b).?.hp);
}

test "check: comparisons, enum names, bare flags, failure text" {
    var w: World = .{};
    w.battle.wave = 2;
    _ = try w.units.add(.{ .team = .cats });
    var d: path.Diag = .{};
    try testing.expect(try path.check(&w, "battle.wave", .ge, .{ .int = 2 }, &d));
    try testing.expect(!try path.check(&w, "battle.wave", .ge, .{ .int = 3 }, &d));
    try testing.expectEqualStrings("battle.wave is 2, expected >= 3", d.text());
    try testing.expect(try path.check(&w, "battle.wave", .lt, .{ .float = 2.5 }, &d));
    try testing.expect(try path.check(&w, "battle.wave", .ne, .{ .int = 5 }, &d));
    try testing.expect(try path.check(&w, "units#0.team", .eq, .{ .name = "cats" }, &d));
    try testing.expect(!try path.check(&w, "units#0.team", .eq, .{ .name = "dogs" }, &d));
    try testing.expectEqualStrings("units#0.team is cats, expected == dogs", d.text());
    try testing.expectError(error.BadValue, path.check(&w, "units#0.team", .lt, .{ .name = "dogs" }, &d));
    try testing.expectError(error.BadValue, path.check(&w, "units#0.team", .eq, .{ .name = "wolves" }, &d));
    try testing.expect(!try path.check(&w, "units#0.flags.burning", .eq, .none, &d));
    try testing.expectEqualStrings("units#0.flags.burning is false, expected true", d.text());
    try testing.expect(!try path.check(&w, "battle.boss_alive", .eq, .none, &d));
    try testing.expect(try path.check(&w, "battle.boss_alive", .eq, .{ .flag = false }, &d));
    try testing.expectError(error.BadValue, path.check(&w, "battle.wave", .eq, .none, &d));
    try testing.expectError(error.BadValue, path.check(&w, "battle.wave", .eq, .{ .name = "x" }, &d));
    try testing.expectError(error.BadPath, path.check(&w, "battle.waves", .eq, .{ .int = 1 }, &d));
    try testing.expect(try path.check(&w, "units", .eq, .{ .int = 1 }, &d));
    try testing.expect(try path.check(&w, "title", .eq, .{ .name = "" }, &d));
}

fn findText(w: anytype, table: []const u8, where: []const u8, buf: []u8, d: *path.Diag) ![]const u8 {
    var out: std.Io.Writer = .fixed(buf);
    try path.find(w, table, where, &out, d);
    return out.buffered();
}

test "find: and, comparisons, enum names, bare flags" {
    var w: World = .{};
    var d: path.Diag = .{};
    _ = try w.units.add(.{ .hp = 10, .team = .cats });
    _ = try w.units.add(.{ .hp = 50, .team = .dogs, .flags = .{ .burning = true } });
    _ = try w.units.add(.{ .hp = 90, .team = .dogs, .flags = .{ .burning = true } });
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("{\"table\":\"units\",\"ids\":[\"units#1@1\",\"units#2@1\"],\"count\":2,\"truncated\":false}", try findText(&w, "units", "flags.burning", &buf, &d));
    try testing.expectEqualStrings("{\"table\":\"units\",\"ids\":[\"units#0@1\"],\"count\":1,\"truncated\":false}", try findText(&w, "units", "hp<20", &buf, &d));
    try testing.expectEqualStrings("{\"table\":\"units\",\"ids\":[\"units#2@1\"],\"count\":1,\"truncated\":false}", try findText(&w, "units", "team == dogs and flags.burning and hp >= 60", &buf, &d));
    try testing.expectEqualStrings("{\"table\":\"units\",\"ids\":[\"units#0@1\"],\"count\":1,\"truncated\":false}", try findText(&w, "units", "team != dogs", &buf, &d));
    try testing.expectEqualStrings("{\"table\":\"units\",\"ids\":[],\"count\":0,\"truncated\":false}", try findText(&w, "units", "hp > 1000", &buf, &d));
    try testing.expect(std.mem.indexOf(u8, try findText(&w, "units", "stats[1] == 0", &buf, &d), "\"count\":3") != null);
    try testing.expectError(error.BadPath, findText(&w, "units", "nope > 1", &buf, &d));
    try testing.expectError(error.BadValue, findText(&w, "units", "team == wolves", &buf, &d));
    try testing.expectError(error.BadValue, findText(&w, "units", "hp <", &buf, &d));
    try testing.expectError(error.BadValue, findText(&w, "units", "hp < 3 or hp > 4", &buf, &d));
    try testing.expectError(error.BadPath, findText(&w, "battle", "wave > 1", &buf, &d));
    // Lists.
    _ = try w.shots.push(.{ .life = 5 });
    _ = try w.shots.push(.{ .life = 50 });
    try testing.expectEqualStrings("{\"table\":\"shots\",\"ids\":[\"shots#1\"],\"count\":1,\"truncated\":false}", try findText(&w, "shots", "life > 10", &buf, &d));
}

test "spawn, despawn and count" {
    var w: World = .{};
    var d: path.Diag = .{};
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var arena_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&arena_buf);
    try path.spawn(&w, "units", "{\"hp\":30,\"team\":\"cats\",\"pos\":[1,2],\"flags\":{\"burning\":true},\"name\":\"bo\",\"stats\":[0,0,9]}", fba.allocator(), &out, &d);
    try testing.expectEqualStrings("{\"id\":\"units#0@1\"}", out.buffered());
    const u = w.units.read(w.units.idAt(0).?).?;
    try testing.expectEqual(@as(f32, 30), u.hp);
    try testing.expectEqual(Team.cats, u.team);
    try testing.expectEqual(@as(f32, 2), u.pos[1]);
    try testing.expect(u.flags.burning);
    try testing.expectEqualStrings("bo", u.name.slice());
    try testing.expectEqual(@as(u16, 9), u.stats[2]);
    try testing.expectEqual(@as(u8, 1), u.level);
    // A bad row adds nothing.
    out = .fixed(&buf);
    fba.reset();
    try testing.expectError(error.OutOfRange, path.spawn(&w, "units", "{\"level\":300}", fba.allocator(), &out, &d));
    try testing.expectError(error.BadPath, path.spawn(&w, "units", "{\"nope\":1}", fba.allocator(), &out, &d));
    try testing.expectError(error.BadValue, path.spawn(&w, "units", "[1]", fba.allocator(), &out, &d));
    try testing.expectEqual(@as(u32, 1), w.units.count());
    // Empty object and empty text give a default row.
    out = .fixed(&buf);
    fba.reset();
    try path.spawn(&w, "units", "", fba.allocator(), &out, &d);
    try testing.expectEqual(@as(u32, 2), w.units.count());
    // Full.
    for (0..6) |_| {
        out = .fixed(&buf);
        fba.reset();
        try path.spawn(&w, "units", "{}", fba.allocator(), &out, &d);
    }
    fba.reset();
    try testing.expectError(error.CapacityExceeded, path.spawn(&w, "units", "{}", fba.allocator(), &out, &d));
    out = .fixed(&buf);
    try path.count(&w, "units", &out, &d);
    try testing.expectEqualStrings("{\"count\":8,\"capacity\":8}", out.buffered());
    try path.despawn(&w, "units#0", &d);
    try testing.expectEqual(@as(u32, 7), w.units.count());
    try testing.expectError(error.Absent, path.despawn(&w, "units#0", &d));
    try testing.expectError(error.BadPath, path.despawn(&w, "battle.wave", &d));
    // Lists.
    out = .fixed(&buf);
    fba.reset();
    try path.spawn(&w, "shots", "{\"life\":7}", fba.allocator(), &out, &d);
    try testing.expectEqualStrings("{\"id\":\"shots#0\"}", out.buffered());
    try path.despawn(&w, "shots#0", &d);
    try testing.expectEqual(@as(u32, 0), w.shots.n);
}

test "list pages the World by path" {
    var w: World = .{};
    var d: path.Diag = .{};
    for (0..5) |i| _ = try w.units.add(.{ .hp = @floatFromInt(i) });
    _ = w.units.remove(w.units.idAt(1).?);
    var out: [4]path.Entry = undefined;
    const root = try path.list(&w, "", 0, &out, &d);
    try testing.expectEqual(@as(u32, 4), root.total);
    try testing.expectEqualStrings(".battle", out[0].suffixText());
    try testing.expectEqualStrings(".units", out[1].suffixText());
    try testing.expectEqualStrings("4 of 8", out[1].valueText());
    try testing.expect(out[1].kind == .table);
    const page = try path.list(&w, "units", 1, out[0..2], &d);
    try testing.expectEqual(@as(u32, 4), page.total);
    try testing.expectEqual(@as(u32, 2), page.count);
    try testing.expectEqualStrings("#2@1", out[0].suffixText());
    try testing.expectEqualStrings("#3@1", out[1].suffixText());
    const row = try path.list(&w, "units#0", 0, &out, &d);
    try testing.expect(row.total > 4);
    try testing.expectEqualStrings(".flags", out[0].suffixText());
}

test "set takes quoted flags and ids as a JSON string sends them, and refuses mask bits that are no flag" {
    var w: World = .{};
    const id = try w.units.add(.{});
    _ = id;
    var d: path.Diag = .{};
    try path.set(&w, "units#0.flags", "\"burning|dead\"", &d);
    try testing.expect(w.units.read(w.units.idAt(0).?).?.flags.burning and w.units.read(w.units.idAt(0).?).?.flags.dead);
    try path.set(&w, "units#0.flags", "\"none\"", &d);
    try testing.expect(!w.units.read(w.units.idAt(0).?).?.flags.burning);
    try path.set(&w, "units#0.flags", "1", &d);
    try testing.expect(w.units.read(w.units.idAt(0).?).?.flags.burning);
    // Bit 7 is padding, not a flag.
    try testing.expectError(error.BadValue, path.set(&w, "units#0.flags", "128", &d));
    try testing.expect(std.mem.indexOf(u8, d.text(), "no flag") != null);
    try path.set(&w, "battle.focus", "\"3:1\"", &d);
    try testing.expectEqual(@as(u32, 3), w.battle.focus.index);
    try testing.expectEqual(@as(u32, 1), w.battle.focus.generation);
    try path.set(&w, "battle.focus", "\"none\"", &d);
    try testing.expect(w.battle.focus.isNone());
    try path.set(&w, "battle.focus", "2:0", &d);
    try testing.expectEqual(@as(u32, 2), w.battle.focus.index);
}

test "a null optional differs from any value and satisfies no ordering" {
    var w: World = .{};
    _ = try w.units.add(.{});
    var d: path.Diag = .{};
    try testing.expect(try path.check(&w, "units#0.note", .ne, .{ .int = 5 }, &d));
    try testing.expect(!try path.check(&w, "units#0.note", .lt, .{ .int = 5 }, &d));
    try testing.expect(!try path.check(&w, "units#0.note", .eq, .{ .int = 5 }, &d));
    try testing.expect(try path.check(&w, "units#0.note", .ne, .{ .float = 2.5 }, &d));
}

test "list skips dead words by popcount and gives the same page as a walk" {
    const Big = struct { n: u32 = 0 };
    const W = struct { rows: Table(Big, 1000) = .{} };
    var w: W = .{};
    var ids: [300]@TypeOf(w.rows).Id = undefined;
    for (&ids, 0..) |*slot, i| slot.* = try w.rows.add(.{ .n = @intCast(i) });
    // Free two whole words and some singles.
    for (64..192) |i| _ = w.rows.remove(ids[i]);
    for ([_]usize{ 3, 200, 299 }) |i| _ = w.rows.remove(ids[i]);
    var out: [4]path.Entry = undefined;
    var d: path.Diag = .{};
    const live: u32 = 300 - 128 - 3;
    const first = try path.list(&w, "rows", 0, &out, &d);
    try testing.expectEqual(live, first.total);
    try testing.expectEqualStrings("#0@1", out[0].suffixText());
    try testing.expectEqualStrings("#4@1", out[3].suffixText());
    // Live row 61 is slot 62 + 1 (3 is dead): 0,1,2,4,...; row 62 is slot 63, row 63 is slot 192.
    const page = try path.list(&w, "rows", 62, &out, &d);
    try testing.expectEqual(@as(u32, 4), page.count);
    try testing.expectEqualStrings("#63@1", out[0].suffixText());
    try testing.expectEqualStrings("#192@1", out[1].suffixText());
    const tail = try path.list(&w, "rows", live - 2, &out, &d);
    try testing.expectEqual(@as(u32, 2), tail.count);
    try testing.expectEqualStrings("#298@1", out[1].suffixText());
    const past = try path.list(&w, "rows", live, &out, &d);
    try testing.expectEqual(@as(u32, 0), past.count);
}

test "numbers and bools sent as JSON strings convert like the bare value" {
    var w: World = .{};
    var d: path.Diag = .{};
    try path.set(&w, "battle.ratio", "\"1.50\"", &d);
    try testing.expectEqual(@as(f32, 1.5), w.battle.ratio);
    try path.set(&w, "battle.wave", "\"7\"", &d);
    try testing.expectEqual(@as(u32, 7), w.battle.wave);
    try path.set(&w, "battle.boss_alive", "\"true\"", &d);
    try testing.expect(w.battle.boss_alive);
    try testing.expectError(error.OutOfRange, path.set(&w, "battle.wave", "\"-1\"", &d));
}

test "the quoted string \"null\" is not null" {
    var w: World = .{};
    _ = try w.units.add(.{ .note = 5 });
    var d: path.Diag = .{};
    try testing.expectError(error.BadValue, path.set(&w, "units#0.note", "\"null\"", &d));
    try testing.expectEqual(@as(?u32, 5), w.units.read(w.units.idAt(0).?).?.note);
    try path.set(&w, "units#0.note", "null", &d);
    try testing.expectEqual(@as(?u32, null), w.units.read(w.units.idAt(0).?).?.note);
    try path.set(&w, "battle.focus", "\"3:1\"", &d);
    try testing.expectError(error.BadValue, path.set(&w, "battle.focus", "\"null\"", &d));
    try testing.expectEqual(@as(u32, 3), w.battle.focus.index);
    try path.set(&w, "battle.focus", "null", &d);
    try testing.expect(w.battle.focus.isNone());
}

// -- packed structs ----------------------------------------------------------------------------------------------

const Inner = packed struct { lo: u3 = 0, hi: u5 = 0 };
const Bits = packed struct { a: u4 = 0, b: u12 = 0, flag: bool = false, inner: Inner = .{}, kind: Team = .cats };

const PRow = struct { hp: u8 = 1, bits: Bits = .{}, tail: u8 = 7 };

const PWorld = struct {
    bits: Bits = .{},
    rows: Table(PRow, 4) = .{},
    items: List(PRow, 4) = .{},
};

test "packed structs: get reads the whole struct and a field, nested and in rows" {
    var w: PWorld = .{};
    w.bits = .{ .a = 5, .b = 300, .flag = true, .inner = .{ .lo = 2, .hi = 17 }, .kind = .dogs };
    _ = try w.rows.add(.{ .bits = .{ .a = 9, .b = 4000 } });
    _ = try w.items.push(.{ .bits = .{ .inner = .{ .hi = 3 } } });
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("{\"a\":5,\"b\":300,\"flag\":true,\"inner\":{\"lo\":2,\"hi\":17},\"kind\":\"dogs\"}", try getText(&w, "bits", &buf));
    try testing.expectEqualStrings("300", try getText(&w, "bits.b", &buf));
    try testing.expectEqualStrings("true", try getText(&w, "bits.flag", &buf));
    try testing.expectEqualStrings("17", try getText(&w, "bits.inner.hi", &buf));
    try testing.expectEqualStrings("\"dogs\"", try getText(&w, "bits.kind", &buf));
    try testing.expectEqualStrings("4000", try getText(&w, "rows#0.bits.b", &buf));
    try testing.expectEqualStrings("{\"lo\":0,\"hi\":0}", try getText(&w, "rows#0.bits.inner", &buf));
    try testing.expectEqualStrings("3", try getText(&w, "items#0.bits.inner.hi", &buf));
    try testing.expect(std.mem.indexOf(u8, try getText(&w, "rows#0", &buf), "\"bits\":{\"a\":9,\"b\":4000,") != null);
    try testing.expectError(error.BadPath, getText(&w, "bits.nope", &buf));
}

test "packed structs: set changes one field and leaves its neighbours" {
    var w: PWorld = .{};
    w.bits = .{ .a = 5, .b = 300, .flag = true, .inner = .{ .lo = 2, .hi = 17 }, .kind = .dogs };
    const id = try w.rows.add(.{ .bits = .{ .a = 9, .b = 4000 } });
    _ = try w.items.push(.{ .bits = .{ .a = 1 } });
    var d: path.Diag = .{};
    try path.set(&w, "bits.b", "77", &d);
    try testing.expectEqual(Bits{ .a = 5, .b = 77, .flag = true, .inner = .{ .lo = 2, .hi = 17 }, .kind = .dogs }, w.bits);
    try path.set(&w, "bits.inner.hi", "31", &d);
    try testing.expectEqual(@as(u5, 31), w.bits.inner.hi);
    try testing.expectEqual(@as(u3, 2), w.bits.inner.lo);
    try testing.expectEqual(@as(u12, 77), w.bits.b);
    try path.set(&w, "bits.kind", "cats", &d);
    try testing.expect(w.bits.kind == .cats and w.bits.flag and w.bits.a == 5);
    // Out of range changes nothing.
    try testing.expectError(error.OutOfRange, path.set(&w, "bits.a", "16", &d));
    try testing.expectEqual(@as(u4, 5), w.bits.a);
    // Rows of a table and of a list.
    try path.set(&w, "rows#0.bits.a", "3", &d);
    const row = w.rows.read(id).?;
    try testing.expectEqual(@as(u4, 3), row.bits.a);
    try testing.expectEqual(@as(u12, 4000), row.bits.b);
    try testing.expectEqual(@as(u8, 7), row.tail);
    try path.set(&w, "items#0.bits.inner.lo", "6", &d);
    const item = w.items.read(0).?;
    try testing.expectEqual(@as(u3, 6), item.bits.inner.lo);
    try testing.expectEqual(@as(u4, 1), item.bits.a);
}

test "packed structs: conditions and find on a packed field" {
    var w: PWorld = .{};
    w.bits = .{ .a = 5, .b = 300, .flag = true };
    _ = try w.rows.add(.{ .bits = .{ .b = 10 } });
    _ = try w.rows.add(.{ .bits = .{ .b = 2000, .inner = .{ .hi = 9 } } });
    _ = try w.items.push(.{ .bits = .{ .flag = true } });
    var d: path.Diag = .{};
    try testing.expect(try path.check(&w, "bits.b", .ge, .{ .int = 300 }, &d));
    try testing.expect(!try path.check(&w, "bits.b", .gt, .{ .int = 300 }, &d));
    try testing.expectEqualStrings("bits.b is 300, expected > 300", d.text());
    try testing.expect(try path.check(&w, "bits.flag", .eq, .none, &d));
    try testing.expect(try path.check(&w, "bits.kind", .eq, .{ .name = "cats" }, &d));
    try testing.expect(try path.check(&w, "rows#1.bits.inner.hi", .eq, .{ .int = 9 }, &d));
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("{\"table\":\"rows\",\"ids\":[\"rows#1@1\"],\"count\":1,\"truncated\":false}", try findText(&w, "rows", "bits.b > 100", &buf, &d));
    try testing.expectEqualStrings("{\"table\":\"rows\",\"ids\":[\"rows#1@1\"],\"count\":1,\"truncated\":false}", try findText(&w, "rows", "bits.inner.hi == 9", &buf, &d));
    try testing.expectEqualStrings("{\"table\":\"items\",\"ids\":[\"items#0\"],\"count\":1,\"truncated\":false}", try findText(&w, "items", "bits.flag", &buf, &d));
}

test "packed structs: the World listing shows them like plain structs" {
    var w: PWorld = .{};
    w.bits = .{ .a = 5, .b = 300 };
    _ = try w.rows.add(.{});
    var d: path.Diag = .{};
    var out: [8]path.Entry = undefined;
    const root = try path.list(&w, "", 0, &out, &d);
    try testing.expectEqual(@as(u32, 3), root.total);
    try testing.expectEqualStrings(".bits", out[0].suffixText());
    try testing.expect(out[0].kind == .object);
    const bits = try path.list(&w, "bits", 0, &out, &d);
    try testing.expectEqual(@as(u32, 5), bits.total);
    try testing.expectEqualStrings(".a", out[0].suffixText());
    try testing.expectEqualStrings("5", out[0].valueText());
    try testing.expect(out[0].editable);
    try testing.expectEqualStrings(".b", out[1].suffixText());
    try testing.expectEqualStrings("300", out[1].valueText());
    try testing.expectEqualStrings(".inner", out[3].suffixText());
    try testing.expect(out[3].kind == .object);
    const inner = try path.list(&w, "bits.inner", 0, &out, &d);
    try testing.expectEqual(@as(u32, 2), inner.total);
    const row = try path.list(&w, "rows#0", 0, &out, &d);
    try testing.expectEqual(@as(u32, 3), row.total);
    try testing.expectEqualStrings(".bits", out[1].suffixText());
}
