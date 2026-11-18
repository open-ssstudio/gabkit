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
