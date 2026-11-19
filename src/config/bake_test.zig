const std = @import("std");
const foundation = @import("gk_foundation");
const bake = @import("bake.zig");
const schema = @import("schema.zig");
const table = @import("table.zig");

const StrRef = schema.StrRef;
const RowRef = schema.RowRef;
const ChildList = schema.ChildList;
const testing = std.testing;

const Faction = struct {
    pub const key = .id;
    pub const table_name = "factions";
    id: StrRef,
    color: u32 = 0xFFFFFF,
};

const Skill = struct {
    pub const table_name = "skills";
    name: StrRef,
    power: u16 = 1,
};

const Kind = enum(u8) { melee, ranged, support };

const Unit = struct {
    pub const key = .id;
    pub const table_name = "units";
    id: StrRef,
    hp: f32,
    level: i16 = 1,
    flying: bool = false,
    kind: Kind = .melee,
    faction: RowRef(Faction) = .none,
    parent: RowRef(@This()) = .none,
    skills: ChildList(Skill) = .{},
};

const Item = struct {
    pub const key = .code;
    pub const table_name = "items";
    code: u32,
    cost: u32,
};

fn bakeOk(comptime S: type, src: []const u8, opts: bake.BakeOptions) ![]align(8) u8 {
    var d: foundation.ErrorDetail = .{};
    return bake.bakeWith(S, testing.allocator, src, opts, &d) catch |e| {
        std.debug.print("bake failed: {s}: {s}\n", .{ @errorName(e), d.message() });
        return e;
    };
}

fn bakeFails(comptime S: type, src: []const u8, opts: bake.BakeOptions, expect: anyerror, needle: []const u8) !void {
    var d: foundation.ErrorDetail = .{};
    const r = bake.bakeWith(S, testing.allocator, src, opts, &d);
    if (r) |b| {
        testing.allocator.free(b);
        return error.ExpectedFailure;
    } else |e| {
        try testing.expectEqual(expect, e);
        if (std.mem.indexOf(u8, d.message(), needle) == null) {
            std.debug.print("message '{s}' lacks '{s}'\n", .{ d.message(), needle });
            return error.WrongMessage;
        }
    }
}

const factions_json =
    \\[{"id":"Cats","color":255},{"id":"dogs"}]
;

test "bake and read back with children, refs and defaults" {
    const fb = try bakeOk(Faction, factions_json, .{});
    defer testing.allocator.free(fb);
    const src =
        \\[
        \\ {"id":"Hero","hp":120.5,"faction":"cats","skills":[{"name":"Slash","power":9},{"name":"Guard"}]},
        \\ {"id":"Orc","hp":50,"level":-3,"flying":true,"kind":"ranged","faction":"DOGS","parent":"hero"},
        \\ {"id":"Imp","hp":1,"skills":[{"name":"Slash"}]}
        \\]
    ;
    const ub = try bakeOk(Unit, src, .{ .deps = &.{bake.dep(Faction, fb)} });
    defer testing.allocator.free(ub);

    const T = table.Table(Unit, .{});
    const t = try T.load(ub);
    try testing.expectEqual(@as(usize, 3), t.len());
    try testing.expectEqual(@as(?u32, 1), t.find("orc"));
    try testing.expectEqual(@as(?u32, 0), t.find("HERO"));
    try testing.expectEqual(@as(?u32, null), t.find("nobody"));

    const hero = t.row(0);
    try testing.expectEqualStrings("Hero", t.str(hero.id));
    try testing.expectEqual(@as(f32, 120.5), hero.hp);
    try testing.expectEqual(@as(i16, 1), hero.level);
    try testing.expectEqual(@as(?u32, 0), hero.faction.index());
    const skills = t.child(.skills, hero.skills);
    try testing.expectEqual(@as(usize, 2), skills.len());
    try testing.expectEqualStrings("Guard", skills.str(skills.col(.name)[1]));
    try testing.expectEqual(@as(u16, 1), skills.col(.power)[1]);
    const imp_skills = t.child(.skills, t.row(2).skills);
    try testing.expectEqualStrings("Slash", imp_skills.str(imp_skills.row(0).name));

    const orc = t.row(1);
    try testing.expectEqual(Kind.ranged, orc.kind);
    try testing.expect(orc.flying);
    try testing.expectEqual(@as(?u32, 1), orc.faction.index());
    try testing.expectEqual(@as(?u32, 0), orc.parent.index()); // self reference
    try testing.expectEqual(@as(?u32, null), hero.parent.index());
    // string pool dedupes "Slash"
    try testing.expectEqual(skills.col(.name)[0].off, imp_skills.col(.name)[0].off);

    // deterministic
    const again = try bakeOk(Unit, src, .{ .deps = &.{bake.dep(Faction, fb)} });
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, ub, again);
    try testing.expect(t.contentVersion() != 0);
}

test "bake errors name row and column" {
    const fb = try bakeOk(Faction, factions_json, .{});
    defer testing.allocator.free(fb);
    const deps: bake.BakeOptions = .{ .deps = &.{bake.dep(Faction, fb)} };
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1},{\"id\":\"A\",\"hp\":2}]", deps, error.AlreadyExists, "duplicate key \"A\"");
    try bakeFails(Unit, "[{\"id\":\"a\"}]", deps, error.InvalidArgument, "missing field 'hp'");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1,\"zzz\":2}]", deps, error.InvalidArgument, "unknown field 'zzz'");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":\"x\"}]", deps, error.InvalidArgument, "row 1 column 'hp'");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1,\"level\":70000}]", deps, error.InvalidArgument, "column 'level'");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1,\"kind\":\"tank\"}]", deps, error.InvalidArgument, "not a value of");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1,\"faction\":\"bats\"}]", deps, error.NotFound, "no row with key \"bats\"");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1,\"parent\":\"b\"}]", deps, error.NotFound, "column 'parent'");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1,\"skills\":[{\"power\":2}]}]", deps, error.InvalidArgument, "units row 1 > skills row 1");
    try bakeFails(Unit, "[{\"id\":\"a\",\"hp\":1}]", .{}, error.SchemaMismatch, "no baked blob");
    try bakeFails(Unit, "{}", deps, error.InvalidArgument, "array");
    try bakeFails(Unit, "[1]", deps, error.InvalidArgument, "expected an object");
    try bakeFails(Unit, "[{", deps, error.InvalidArgument, "json");
}

test "int keys: sequential, ranges and sorted plans" {
    const T = table.Table(Item, .{});
    {
        const b = try bakeOk(Item, "[{\"code\":10,\"cost\":1},{\"code\":11,\"cost\":2},{\"code\":12,\"cost\":3}]", .{});
        defer testing.allocator.free(b);
        const t = try T.load(b);
        try testing.expectEqual(@as(?u32, 2), t.find(12));
        try testing.expectEqual(@as(?u32, null), t.find(13));
        try testing.expectEqual(@as(?u32, null), t.find(9));
        try testing.expectEqual(blob_kind(b), .sequential);
    }
    {
        const src =
            \\[{"code":5,"cost":0},{"code":6,"cost":1},{"code":7,"cost":2},{"code":8,"cost":3},
            \\ {"code":100,"cost":4},{"code":101,"cost":5},{"code":102,"cost":6},{"code":103,"cost":7}]
        ;
        const b = try bakeOk(Item, src, .{});
        defer testing.allocator.free(b);
        const t = try T.load(b);
        try testing.expectEqual(blob_kind(b), .ranges);
        try testing.expectEqual(@as(?u32, 5), t.find(101));
        try testing.expectEqual(@as(?u32, 0), t.find(5));
        try testing.expectEqual(@as(?u32, null), t.find(50));
        try testing.expectEqual(@as(?u32, null), t.find(104));
    }
    {
        const src = "[{\"code\":30,\"cost\":0},{\"code\":10,\"cost\":1},{\"code\":20,\"cost\":2}]";
        const b = try bakeOk(Item, src, .{});
        defer testing.allocator.free(b);
        const t = try T.load(b);
        try testing.expectEqual(blob_kind(b), .sorted);
        try testing.expectEqual(@as(?u32, 1), t.find(10));
        try testing.expectEqual(@as(?u32, 0), t.find(30));
        try testing.expectEqual(@as(?u32, null), t.find(15));
        try testing.expectEqual(@as(u32, 30), t.keyOf(0));
        const forced = try bakeOk(Item, "[{\"code\":1,\"cost\":0},{\"code\":2,\"cost\":1}]", .{ .index = .sorted });
        defer testing.allocator.free(forced);
        try testing.expectEqual(blob_kind(forced), .sorted);
        try testing.expectEqual(@as(?u32, 1), (try T.load(forced)).find(2));
    }
    try bakeFails(Item, "[{\"code\":1,\"cost\":0},{\"code\":1,\"cost\":1}]", .{}, error.AlreadyExists, "duplicate key 1");
    try bakeFails(Item, "[{\"code\":3,\"cost\":0},{\"code\":1,\"cost\":1}]", .{ .index = .sequential }, error.InvalidArgument, "not consecutive");
    // empty table
    const e = try bakeOk(Item, "[]", .{});
    defer testing.allocator.free(e);
    const et = try T.load(e);
    try testing.expectEqual(@as(usize, 0), et.len());
    try testing.expectEqual(@as(?u32, null), et.find(1));
}

fn blob_kind(b: []const u8) @import("blob.zig").PlanKind {
    return @import("blob.zig").readDesc(b, 48, 0).plan_kind;
}

test "csv input" {
    const csv = "id,color\r\nCats,255\r\n\"dogs, big\",\r\n\r\n";
    const b = try bakeOk(Faction, csv, .{ .format = .csv });
    defer testing.allocator.free(b);
    const t = try table.Table(Faction, .{}).load(b);
    try testing.expectEqual(@as(usize, 2), t.len());
    try testing.expectEqual(@as(u32, 255), t.row(0).color);
    try testing.expectEqual(@as(u32, 0xFFFFFF), t.row(1).color);
    try testing.expectEqualStrings("dogs, big", t.keyOf(1));
    try bakeFails(Faction, "id,color\nA\n", .{ .format = .csv }, error.InvalidArgument, "1 cells");
    try bakeFails(Faction, "id,color\nA,zz\n", .{ .format = .csv }, error.InvalidArgument, "column 'color'");
}

test "load rejects corruption and misalignment" {
    const b = try bakeOk(Item, "[{\"code\":1,\"cost\":2}]", .{});
    defer testing.allocator.free(b);
    const T = table.Table(Item, .{});
    _ = try T.load(b);

    // misaligned slice
    const big = try testing.allocator.alignedAlloc(u8, .@"8", b.len + 8);
    defer testing.allocator.free(big);
    @memcpy(big[1..][0..b.len], b);
    try testing.expectError(error.InvalidArgument, T.load(big[1..][0..b.len]));

    // wrong schema
    try testing.expectError(error.SchemaMismatch, table.Table(Skill, .{}).load(b));

    // flipped byte -> hash mismatch; without hash check, structure checks still hold
    const bad = try testing.allocator.alignedAlloc(u8, .@"8", b.len);
    defer testing.allocator.free(bad);
    @memcpy(bad, b);
    bad[b.len - 1] ^= 0xFF;
    try testing.expectError(error.CorruptData, T.load(bad));
    try testing.expectError(error.CorruptData, T.load(bad[0 .. bad.len - 1]));
    var d: foundation.ErrorDetail = .{};
    try testing.expectError(error.CorruptData, T.loadDetail(bad, &d));
    try testing.expect(std.mem.indexOf(u8, d.message(), "hash") != null);
    bad[0] = 'X';
    try testing.expectError(error.CorruptData, T.load(bad));
}

test "key enum emission" {
    const fb = try bakeOk(Faction, "[{\"id\":\"cats\"},{\"id\":\"big dogs\"}]", .{});
    defer testing.allocator.free(fb);
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try bake.emitKeyEnum(Faction, fb, "Faction", &aw.writer);
    const out = aw.written();
    try testing.expect(std.mem.indexOf(u8, out, "pub const Faction = enum(u32) {") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    cats = 0,") != null);
    try testing.expect(std.mem.indexOf(u8, out, "    @\"big dogs\" = 1,") != null);
}

test "load validates bool, enum and string ranges even with a forged hash" {
    const blob = @import("blob.zig");
    const Flags = struct { on: bool, kind: Kind, name: StrRef };
    const T = table.Table(Flags, .{});
    const b = try bakeOk(Flags, "[{\"on\":true,\"kind\":\"support\",\"name\":\"x\"}]", .{});
    defer testing.allocator.free(b);
    _ = try T.load(b);
    const desc = blob.readDesc(b, 48, 0);
    const bad = try testing.allocator.alignedAlloc(u8, .@"8", b.len);
    defer testing.allocator.free(bad);
    for (0..3) |col| {
        @memcpy(bad, b);
        const off = blob.rd32(bad, desc.cols_off + 4 * col);
        bad[off] = if (col == 2) 99 else 7; // bool 7, enum 7, string off 99
        blob.wr64(bad, 8, blob.contentHash(bad));
        try testing.expectError(error.CorruptData, T.load(bad));
    }
}

// Fixed-seed mutation fuzz: whatever a crafted blob does to the header, descriptors, index plans or columns,
// `load` must either reject it or yield a table whose `find` agrees with `keyOf` on every row.
fn fuzzTable(comptime S: type, good: []const u8, seed: u64, iters: usize) !void {
    // Returns normally only if some mutations were accepted too (so the post-load checks actually ran).
    const blob = @import("blob.zig");
    const T = table.Table(S, .{});
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const bad = try testing.allocator.alignedAlloc(u8, .@"8", good.len);
    defer testing.allocator.free(bad);
    const hdr = try blob.parseHeader(good);
    const desc_end = hdr.tables_off + hdr.table_count * blob.table_desc_size;
    var accepted: usize = 0;
    for (0..iters) |_| {
        @memcpy(bad, good);
        const edits = rnd.intRangeAtMost(usize, 1, 3);
        for (0..edits) |_| {
            // Bias toward the structural regions: header, descriptors, then anywhere (columns, plans, pool).
            const region = rnd.intRangeLessThan(usize, 0, 4);
            const pos = switch (region) {
                0 => rnd.intRangeLessThan(usize, 0, blob.header_size),
                1 => rnd.intRangeLessThan(usize, hdr.tables_off, desc_end),
                else => rnd.intRangeLessThan(usize, 0, good.len),
            };
            switch (rnd.intRangeLessThan(usize, 0, 4)) {
                0 => bad[pos] = rnd.int(u8),
                1 => bad[pos] ^= @as(u8, 1) << rnd.int(u3),
                2 => @memset(bad[pos..@min(bad.len, pos + 4)], 0xFF),
                else => {
                    const n = @min(bad.len - pos, 8);
                    @memset(bad[pos..][0..n], 0);
                    if (n > 0) bad[pos + n - 1] = 0x80;
                },
            }
        }
        // Mostly keep the hash valid so structural validation, not the hash, has to catch the damage.
        if (rnd.intRangeLessThan(usize, 0, 10) != 0) blob.wr64(bad, 8, blob.contentHash(bad));
        const t = T.load(bad) catch continue;
        accepted += 1;
        for (0..t.len()) |i| {
            std.mem.doNotOptimizeAway(t.row(i));
            const k = t.keyOf(i);
            try testing.expectEqual(@as(?u32, @intCast(i)), t.find(k));
        }
        if (comptime @typeInfo(T.Key) == .int) {
            for (0..8) |_| {
                const probe = rnd.int(T.Key);
                if (t.find(probe)) |r| try testing.expect(t.keyOf(r) == probe);
            }
            if (t.find(std.math.maxInt(T.Key))) |r| try testing.expect(t.keyOf(r) == std.math.maxInt(T.Key));
            if (t.find(std.math.minInt(T.Key))) |r| try testing.expect(t.keyOf(r) == std.math.minInt(T.Key));
        }
    }
    // The unmutated bytes must always pass (guards the harness itself).
    _ = try T.load(good);
    try testing.expect(accepted > 0);
}

test "fuzz: mutated blobs never crash load or find" {
    const Signed = struct {
        pub const key = .id;
        pub const table_name = "signed";
        id: i32,
        v: u8 = 0,
    };
    const iters = 4000;
    // sequential
    {
        const b = try bakeOk(Item, "[{\"code\":10,\"cost\":1},{\"code\":11,\"cost\":2},{\"code\":12,\"cost\":3}]", .{});
        defer testing.allocator.free(b);
        try fuzzTable(Item, b, 1, iters);
    }
    // ranges
    {
        const src =
            \\[{"code":5,"cost":0},{"code":6,"cost":1},{"code":7,"cost":2},{"code":8,"cost":3},
            \\ {"code":100,"cost":4},{"code":101,"cost":5},{"code":4294967295,"cost":6}]
        ;
        const b = try bakeOk(Item, src, .{ .index = .ranges });
        defer testing.allocator.free(b);
        try testing.expectEqual(blob_kind(b), .ranges);
        try fuzzTable(Item, b, 2, iters);
    }
    // sorted, signed keys at both extremes
    {
        const src = "[{\"id\":2147483647,\"v\":1},{\"id\":-2147483648,\"v\":2},{\"id\":0,\"v\":3},{\"id\":-7,\"v\":4}]";
        const b = try bakeOk(Signed, src, .{ .index = .sorted });
        defer testing.allocator.free(b);
        try fuzzTable(Signed, b, 3, iters);
        const r = try bakeOk(Signed, src, .{ .index = .ranges });
        defer testing.allocator.free(r);
        try fuzzTable(Signed, r, 4, iters);
    }
    // sequential at the top of the key range
    {
        const b = try bakeOk(Signed, "[{\"id\":2147483646},{\"id\":2147483647}]", .{});
        defer testing.allocator.free(b);
        try testing.expectEqual(blob_kind(b), .sequential);
        try fuzzTable(Signed, b, 5, iters);
    }
    // string keys with child lists
    {
        const src =
            \\[{"id":"Hero","hp":1,"skills":[{"name":"a"},{"name":"b"}]},{"id":"orc","hp":2,"skills":[{"name":"c"}]},
            \\ {"id":"Bat","hp":3,"kind":"ranged","faction":"cats"}]
        ;
        const fb = try bakeOk(Faction, factions_json, .{});
        defer testing.allocator.free(fb);
        const b = try bakeOk(Unit, src, .{ .deps = &.{bake.dep(Faction, fb)} });
        defer testing.allocator.free(b);
        try fuzzTable(Unit, b, 6, iters);
    }
}

const ScalarList = schema.ScalarList;
const R2 = struct {
    pub const key = .id;
    pub const table_name = "r2";

    const Lane = struct { Top: f32, Bottom: f32 };
    id: u8,
    ints: ScalarList(i16) = &.{ -2, 6 },
    floats: ScalarList(f32) = &.{},
    doubles: ScalarList(f64) = &.{},
    flags: ScalarList(bool) = &.{},
    kinds: ScalarList(Kind) = &.{},
    strings: ScalarList(StrRef) = &.{},
    refs: ScalarList(RowRef(Faction)) = &.{},
    peers: ScalarList(RowRef(@This())) = &.{},
    scalar: ?f32,
    flag: ?bool,
    kind: ?Kind = null,
    string: ?StrRef,
    ref: ?RowRef(Faction),
    peer: ?RowRef(@This()),
    lane: ?Lane,
    ordinary: u16 = 42,
};
const r2_json =
    \\[
    \\ {"id":1,"ints":[2,4,6],"floats":[0.6,0.25],"doubles":[1.5,2],"flags":[true,false],"kinds":["melee","support"],
    \\  "strings":["Bumper","LogRoller"],"refs":["DOGS","cats"],"peers":[3,2],"scalar":0,"flag":false,
    \\  "kind":"melee","string":"","ref":"Cats","peer":3,"lane":{"Top":0.048,"Bottom":0.129},"ordinary":null},
    \\ {"id":2,"ints":[],"scalar":null,"flag":null,"kind":null,"string":null,"ref":null,"peer":null,"lane":null},
    \\ {"id":3,"floats":[0.5]}
    \\]
;

fn expectR2Read(t: table.Table(R2, .{})) !void {
    try testing.expectEqual(@as(usize, 3), t.len());
    const first = t.row(0);
    try testing.expectEqualSlices(i16, &.{ 2, 4, 6 }, first.ints);
    try testing.expectEqualSlices(f32, &.{ 0.6, 0.25 }, first.floats);
    try testing.expectEqualSlices(f64, &.{ 1.5, 2 }, first.doubles);
    try testing.expectEqualSlices(bool, &.{ true, false }, first.flags);
    try testing.expectEqualSlices(Kind, &.{ .melee, .support }, first.kinds);
    try testing.expectEqualStrings("Bumper", t.str(first.strings[0]));
    try testing.expectEqualStrings("LogRoller", t.str(first.strings[1]));
    try testing.expectEqual(@as(?u32, 1), first.refs[0].index());
    try testing.expectEqual(@as(?u32, 0), first.refs[1].index());
    try testing.expectEqual(@as(?u32, 2), first.peers[0].index());
    try testing.expectEqual(@as(?u32, 1), first.peers[1].index());
    try testing.expectEqual(@as(?f32, 0), first.scalar);
    try testing.expectEqual(@as(?bool, false), first.flag);
    try testing.expectEqual(@as(?Kind, .melee), first.kind);
    try testing.expectEqualStrings("", t.str(first.string.?));
    try testing.expectEqual(@as(?u32, 0), first.ref.?.index());
    try testing.expectEqual(@as(?u32, 2), first.peer.?.index());
    try testing.expectEqual(R2.Lane{ .Top = 0.048, .Bottom = 0.129 }, first.lane.?);
    try testing.expectEqualSlices(f32, &.{0.048}, t.optionalChild(.lane, 0).?.col(.Top));
    try testing.expect(t.optionalChild(.lane, 1) == null);
    try testing.expectEqual(@as(u16, 42), first.ordinary);

    for (1..3) |i| {
        const r = t.row(i);
        inline for (.{ "scalar", "flag", "kind", "string", "ref", "peer", "lane" }) |field|
            try testing.expect(@field(r, field) == null);
    }
    try testing.expectEqualSlices(i16, &.{}, t.get(.ints, 1));
    try testing.expectEqualSlices(i16, &.{ -2, 6 }, t.get(.ints, 2));
    try testing.expectEqualSlices(f32, &.{0.5}, t.get(.floats, 2));
    try testing.expectEqual(@intFromPtr(first.floats.ptr) + first.floats.len * @sizeOf(f32), @intFromPtr(t.get(.floats, 2).ptr));
    try testing.expect(@intFromPtr(first.doubles.ptr) >= @intFromPtr(t.bytes.ptr));
    try testing.expect(@intFromPtr(first.doubles.ptr) + first.doubles.len * @sizeOf(f64) <= @intFromPtr(t.bytes.ptr) + t.bytes.len);
}

test "scalar lists and optional cells read back without an allocator" {
    const fb = try bakeOk(Faction, factions_json, .{});
    defer testing.allocator.free(fb);
    const opts: bake.BakeOptions = .{ .deps = &.{bake.dep(Faction, fb)} };
    const b = try bakeOk(R2, r2_json, opts);
    defer testing.allocator.free(b);
    try expectR2Read(try table.Table(R2, .{}).load(b));

    try bakeFails(R2, "[{\"id\":1,\"ints\":[1,65536]}]", opts, error.InvalidArgument, "r2 row 1 column 'ints'[1]");
    try bakeFails(R2, "[{\"id\":1,\"flags\":[null]}]", opts, error.InvalidArgument, "row 1 column 'flags'[0]");
    try bakeFails(R2, "[{\"id\":1,\"kinds\":[\"melee\",\"tank\"]}]", opts, error.InvalidArgument, "row 1 column 'kinds'[1]");
    try bakeFails(R2, "[{\"id\":1,\"refs\":[\"Cats\",\"bats\"]}]", opts, error.NotFound, "row 1 column 'refs'[1]");
    try bakeFails(R2, "[{\"id\":1,\"peers\":[1,2]}]", opts, error.NotFound, "row 1 column 'peers'[1]");
    try bakeFails(R2, "[{\"id\":1,\"lane\":[]}]", opts, error.InvalidArgument, "row 1 column 'lane'");
    try bakeFails(R2, "[{\"id\":1,\"lane\":{\"Top\":false,\"Bottom\":0}}]", opts, error.InvalidArgument, "r2 row 1 column 'lane' > " ++ @typeName(R2.Lane) ++ " row 1 column 'Top'");
}

test "f32 cells round the original token once" {
    const S = struct { plain: f32, list: ScalarList(f32), maybe: ?f32 };
    const token = "1.00000005960464477540000000000001";
    const b = try bakeOk(S, "[{\"plain\":" ++ token ++ ",\"list\":[" ++ token ++ "],\"maybe\":" ++ token ++ "}]", .{});
    defer testing.allocator.free(b);
    const row = (try table.Table(S, .{}).load(b)).row(0);

    const expected: u32 = 0x3f800001;
    try testing.expectEqual(expected, @as(u32, @bitCast(row.plain)));
    try testing.expectEqual(expected, @as(u32, @bitCast(row.list[0])));
    try testing.expectEqual(expected, @as(u32, @bitCast(row.maybe.?)));
}

test "list and optional column changes invalidate schema ids" {
    const Old = struct { value: u8 };
    const Optional = struct { value: ?u8 };
    const List = struct { value: ScalarList(u8) };
    const b = try bakeOk(Old, "[{\"value\":1}]", .{});
    defer testing.allocator.free(b);
    try testing.expectError(error.SchemaMismatch, table.Table(Optional, .{}).load(b));
    try testing.expectError(error.SchemaMismatch, table.Table(List, .{}).load(b));
    try testing.expect(table.Table(Optional, .{}).schema_id != table.Table(List, .{}).schema_id);
    for ([_]u16{ 1, 3 }) |version| {
        std.mem.writeInt(u16, b[4..6], version, .little);
        try testing.expectError(error.VersionMismatch, table.Table(Old, .{}).load(b));
    }
}

test "mutated list and optional blobs are safe to load and live apply" {
    const blob = @import("blob.zig");
    const LiveApply = @import("live_apply.zig");
    const T = table.Table(R2, .{});
    const fb = try bakeOk(Faction, factions_json, .{});
    defer testing.allocator.free(fb);
    const opts: bake.BakeOptions = .{ .deps = &.{bake.dep(Faction, fb)}, .index = .sorted };
    const b = try bakeOk(R2, r2_json, opts);
    defer testing.allocator.free(b);
    try fuzzTable(R2, b, 7, 1024);

    var reg = @import("registry.zig").ConfigRegistry.init(testing.allocator);
    defer reg.deinit();
    var d: foundation.ErrorDetail = .{};
    const old = try bakeOk(R2, "[{\"id\":1}]", opts);
    defer testing.allocator.free(old);
    try reg.register(R2, old, &d);
    const frame: LiveApply.Frame = .{ .id = "r2", .sha256 = LiveApply.hashBytes(b) };
    try testing.expectEqual(LiveApply.Decision.ack, LiveApply.apply(&reg, frame, b, &d));
    try expectR2Read(reg.get(R2).?);

    const bad = try testing.allocator.alignedAlloc(u8, .@"8", b.len);
    defer testing.allocator.free(bad);
    const desc = blob.readDesc(b, blob.header_size, 0);
    const fields: []const T.Field = &.{ .floats, .doubles, .flags, .kinds, .strings, .flag, .kind, .string, .lane, .scalar };
    for (fields, 0..) |field, i| {
        @memcpy(bad, b);
        const off = blob.rd32(b, desc.cols_off + 4 * @as(usize, @backingInt(field)));
        const corrupt_at = switch (i) {
            0 => off + 4, // list count
            1 => off, // list offset alignment
            2, 3, 4 => blob.rd32(b, off), // bool, enum, string elements
            9 => off + @sizeOf(f32), // presence
            else => off, // optional payload
        };
        bad[corrupt_at] ^= 0xFF;
        blob.wr64(bad, 8, blob.contentHash(bad));
        try testing.expectError(error.CorruptData, T.load(bad));
        const bad_frame: LiveApply.Frame = .{ .id = frame.id, .sha256 = LiveApply.hashBytes(bad) };
        try testing.expectEqual(LiveApply.Decision{ .reject = .invalid_blob }, LiveApply.apply(&reg, bad_frame, bad, &d));
    }
    const doubles = blob.rd32(b, desc.cols_off + 4 * @as(usize, @backingInt(T.Field.doubles)));
    const peers = blob.rd32(b, desc.cols_off + 4 * @as(usize, @backingInt(T.Field.peers)));
    @memcpy(bad, b);
    blob.wr32(bad, doubles, blob.header_size);
    blob.wr64(bad, 8, blob.contentHash(bad));
    try testing.expectError(error.CorruptData, T.load(bad));
    @memcpy(bad, b);
    blob.wr32(bad, peers + 4, 1 + (desc.plan_off - blob.rd32(b, peers)) / @sizeOf(u32));
    blob.wr64(bad, 8, blob.contentHash(bad));
    try testing.expectError(error.CorruptData, T.load(bad));
    try testing.expectEqual(@as(?u32, 1), reg.generation("r2"));
}

// Excerpts from snkrx's eight blocked config tables.
test "snkrx scalar-list table excerpts" {
    const Region = struct {
        pub const key = .id;
        id: StrRef,
        traps: ScalarList(enum(u8) { Bumper, LogRoller, SnapRoots, BloomPod }),
        enemies: ScalarList(enum(u8) { Mite, Splitter, Brute, Healer }),
        gimmicks: ScalarList(enum(u8) { SlowFloor, Wind }),
    };
    const UnitExcerpt = struct { id: StrRef, counters: ScalarList(enum(u8) { ShockWall }) };
    const EnemyExcerpt = struct { id: StrRef, traits: ScalarList(enum(u8) { FuseOnDeath }) };
    const BossExcerpt = struct { id: StrRef, phaseAt: ScalarList(f32) };
    const Synergy = struct { id: StrRef, tiers: ScalarList(i32) };
    const Den = struct { Key: StrRef, EnemyHpMul: ScalarList(f32), EnemyDamageMul: ScalarList(f32) };

    const a = testing.allocator;
    const region = try bakeOk(Region,
        \\[{"id":"Mossbank","traps":["Bumper","LogRoller","SnapRoots","BloomPod"],"enemies":["Mite","Splitter","Brute","Healer"],"gimmicks":["SlowFloor","Wind"]}]
    , .{});
    defer a.free(region);
    const r = (try table.Table(Region, .{}).load(region)).row(0);
    try testing.expectEqualSlices(@typeInfo(@TypeOf(r.traps)).pointer.child, &.{ .Bumper, .LogRoller, .SnapRoots, .BloomPod }, r.traps);
    try testing.expectEqual(.Healer, r.enemies[3]);
    try testing.expectEqual(.Wind, r.gimmicks[1]);

    const units = try bakeOk(UnitExcerpt,
        \\[{"id":"Lancer","counters":["ShockWall"]}]
    , .{});
    defer a.free(units);
    try testing.expectEqual(.ShockWall, (try table.Table(UnitExcerpt, .{}).load(units)).get(.counters, 0)[0]);

    const enemies = try bakeOk(EnemyExcerpt,
        \\[{"id":"Mite","traits":[]},{"id":"Bomber","traits":["FuseOnDeath"]}]
    , .{});
    defer a.free(enemies);
    const e = try table.Table(EnemyExcerpt, .{}).load(enemies);
    try testing.expectEqual(@as(usize, 0), e.get(.traits, 0).len);
    try testing.expectEqual(.FuseOnDeath, e.get(.traits, 1)[0]);

    const bosses = try bakeOk(BossExcerpt,
        \\[{"id":"Hive","phaseAt":[0.6,0.25]}]
    , .{});
    defer a.free(bosses);
    try testing.expectEqualSlices(f32, &.{ 0.6, 0.25 }, (try table.Table(BossExcerpt, .{}).load(bosses)).get(.phaseAt, 0));

    const synergies = try bakeOk(Synergy,
        \\[{"id":"Red","tiers":[2,4,6]}]
    , .{});
    defer a.free(synergies);
    try testing.expectEqualSlices(i32, &.{ 2, 4, 6 }, (try table.Table(Synergy, .{}).load(synergies)).get(.tiers, 0));

    const dens = try bakeOk(Den,
        \\[{"Key":"Gold","EnemyHpMul":[1.0,1.4,1.8,2.2,2.6,3.0,3.4,3.8,4.2,4.6],"EnemyDamageMul":[1.0,1.25,1.5,1.75,2.0,2.25,2.5,2.75,3.0,3.25]}]
    , .{});
    defer a.free(dens);
    const den = (try table.Table(Den, .{}).load(dens)).row(0);
    try testing.expectEqualSlices(f32, &.{ 1.0, 1.4, 1.8, 2.2, 2.6, 3.0, 3.4, 3.8, 4.2, 4.6 }, den.EnemyHpMul);
    try testing.expectEqualSlices(f32, &.{ 1.0, 1.25, 1.5, 1.75, 2.0, 2.25, 2.5, 2.75, 3.0, 3.25 }, den.EnemyDamageMul);
}

test "snkrx Formation and RuleNumber excerpts" {
    const Lane = struct { Top: f32, Bottom: f32 };
    const Trap = struct { Id: StrRef, Lane: ?Lane };
    const Region = struct {
        pub const key = .id;
        id: StrRef,
    };
    const Formation = struct {
        Id: u32,
        Boss: ?enum(u8) { Maw },
        BossX: ?f32,
        BossY: ?f32,
        Traps: ChildList(Trap) = .{},
        Links: ScalarList(i32),
    };
    const Level = struct { attack: ?f32, maxHp: ?f32, tempo: ?f32 };
    const RuleNumber = struct { key: StrRef, region: ?RowRef(Region), levels: ChildList(Level) };

    const a = testing.allocator;
    const formations = try bakeOk(Formation,
        \\[
        \\ {"Id":1,"Boss":null,"BossX":null,"BossY":null,"Traps":[{"Id":"LogRoller","Lane":{"Top":0.048,"Bottom":0.129}},{"Id":"SnapRoots","Lane":null}],"Links":[]},
        \\ {"Id":12,"Boss":"Maw","BossX":0.5,"BossY":0.17,"Links":[]}
        \\]
    , .{});
    defer a.free(formations);
    const f = try table.Table(Formation, .{}).load(formations);
    try testing.expect(f.get(.Boss, 0) == null and f.get(.BossX, 0) == null and f.get(.BossY, 0) == null);
    try testing.expectEqual(.Maw, f.get(.Boss, 1).?);
    try testing.expectEqual(@as(?f32, 0.5), f.get(.BossX, 1));
    try testing.expectEqual(@as(?f32, 0.17), f.get(.BossY, 1));
    const traps = f.child(.Traps, f.get(.Traps, 0));
    try testing.expectEqual(Lane{ .Top = 0.048, .Bottom = 0.129 }, traps.get(.Lane, 0).?);
    try testing.expectEqual(@as(?Lane, null), traps.get(.Lane, 1));
    try testing.expectEqual(@as(usize, 0), f.get(.Links, 0).len);

    const regions = try bakeOk(Region, "[{\"id\":\"Mossbank\"}]", .{});
    defer a.free(regions);
    const rules = try bakeOk(RuleNumber,
        \\[
        \\ {"key":"Fang","levels":[{"attack":0.04},{"attack":0.08},{"attack":0.14},{"attack":0.22}]},
        \\ {"key":"WardRegion0","region":"Mossbank","levels":[{"attack":0},{"attack":0},{"attack":0.05},{"attack":0.1}]}
        \\]
    , .{ .deps = &.{bake.dep(Region, regions)} });
    defer a.free(rules);
    const n = try table.Table(RuleNumber, .{}).load(rules);
    try testing.expect(n.get(.region, 0) == null);
    try testing.expectEqual(@as(?u32, 0), n.get(.region, 1).?.index());
    const levels = n.child(.levels, n.get(.levels, 1));
    try testing.expectEqual(@as(?f32, 0), levels.get(.attack, 0));
    try testing.expectEqual(@as(?f32, 0.1), levels.get(.attack, 3));
    try testing.expect(levels.get(.tempo, 0) == null);
}

test "scalar list payloads follow descriptor order across nested tables" {
    const Lane = struct { rates: ScalarList(f64) };
    const Track = struct { lane: ?Lane, flags: ScalarList(bool) };
    const b = try bakeOk(Track,
        \\[{"lane":{"rates":[0.5,0.1]},"flags":[true]},{"lane":null,"flags":[false]}]
    , .{});
    defer testing.allocator.free(b);
    const t = try table.Table(Track, .{}).load(b);
    try testing.expectEqualSlices(f64, &.{ 0.5, 0.1 }, t.optionalChild(.lane, 0).?.get(.rates, 0));
    try testing.expectEqualSlices(bool, &.{false}, t.get(.flags, 1));
}

test "scalar list defaults cannot publish unresolved reference ids" {
    const S = struct { refs: ScalarList(RowRef(Faction)) = &.{@fromBackingInt(@intCast(99))} };
    const fb = try bakeOk(Faction, factions_json, .{});
    defer testing.allocator.free(fb);
    try bakeFails(S, "[{}]", .{ .deps = &.{bake.dep(Faction, fb)} }, error.InvalidArgument, "row 1 column 'refs'[0]");
}
