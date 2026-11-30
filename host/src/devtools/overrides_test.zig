const std = @import("std");
const tune = @import("tune.zig");
const overrides = @import("overrides.zig");

const Settings = struct {
    density: f32 = 0.5,
    count: u64 = 0,
    enabled: bool = false,
    mode: enum { low, high } = .low,
    tint: [3]f32 = .{ 0, 0, 0 },

    pub const tune = .{
        .density = .{ .min = 0, .max = 2 },
        .count = .{ .max = 18446744073709551615 },
        .tint = .{ .color = true, .min = 0, .max = 1 },
    };
};

test "save and reload only non-default overrides and export their diff" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = "tune/overrides.json";
    var value: Settings = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try tune.register(&registry, "fog", &value);
    try registry.set("fog.count", .{ .int = std.math.maxInt(u64) });
    try registry.set("fog.mode", .{ .choice = 1 });
    try std.testing.expect(registry.apply());
    var cache: overrides.Cache = .{};
    var buffer: [512]u8 = undefined;
    if (try cache.saveFile(&registry, dir.dir, io, path, &buffer)) |stat|
        try std.testing.expectEqual(stat.inode, (try dir.dir.statFile(io, path, .{})).inode);
    try std.testing.expect(registry.find("fog.count").?.from_file);
    try std.testing.expect(registry.find("fog.mode").?.from_file);
    try std.testing.expect(!registry.find("fog.density").?.from_file);
    const json = try dir.dir.readFile(io, path, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, json, "fog.density") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "18446744073709551615") != null);
    var copy: Settings = .{};
    var other_rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var other: tune.Registry = .init(&other_rows);
    try tune.register(&other, "fog", &copy);
    var other_cache: overrides.Cache = .{};
    try other_cache.loadFile(&other, dir.dir, io, path, .{});
    try std.testing.expect(other.apply());
    try std.testing.expectEqual(value, copy);

    var diff: std.Io.Writer = .fixed(&buffer);
    try overrides.write(&registry, &diff, .{ .format = .diff });
    try std.testing.expectEqualStrings("fog.count: 0 -> 18446744073709551615\nfog.mode: \"low\" -> \"high\"\n", diff.buffered());
}

test "diagnose JSON writes and reset only omitted rows owned by the previous file" {
    const Reports = struct {
        unknown: usize = 0,
        invalid: usize = 0,
        clamped: usize = 0,
        fn notify(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (problem == .clamped_value) self.clamped += 1;
            if (problem == .unknown_path and std.mem.eql(u8, path, "fog.unknown")) self.unknown += 1;
            if (problem == .invalid_value and std.mem.eql(u8, path, "fog.enabled")) self.invalid += 1;
        }
    };
    var value: Settings = .{ .count = 9, .enabled = true };
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try tune.register(&registry, "fog", &value);
    var reports: Reports = .{};
    var cache: overrides.Cache = .{};
    try cache.load(&registry,
        \\{"fog.density":99,"fog.enabled":2,"fog.tint":[0.5,2,-1],"fog.unknown":0}
    , .{ .ctx = &reports, .report = Reports.notify });
    try std.testing.expectEqual(@as(f32, 0.5), value.density);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 2), value.density);
    try std.testing.expectEqual(@as(u64, 9), value.count);
    try std.testing.expect(value.enabled);
    try std.testing.expectEqual([3]f32{ 0.5, 1, 0 }, value.tint);
    try std.testing.expectEqual(@as(usize, 0), reports.unknown);
    cache.reportUnknown(&registry, &.{}, .{ .ctx = &reports, .report = Reports.notify });
    try std.testing.expectEqual(@as(usize, 1), reports.unknown);
    cache.reportUnknown(&registry, &.{}, .{ .ctx = &reports, .report = Reports.notify });
    try std.testing.expectEqual(@as(usize, 1), reports.unknown);
    try std.testing.expectEqual(@as(usize, 1), reports.invalid);
    try std.testing.expectError(error.InvalidOverrides, cache.load(&registry, "{", .{}));
    try std.testing.expect(!registry.apply());
    try std.testing.expectEqual(@as(usize, 2), reports.clamped);
    value.count = 1000;
    value.density = 1.25;
    try cache.load(&registry, "{}", .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 0.5), value.density);
    try std.testing.expectEqual(@as(u64, 1000), value.count);
    value.density = 1.25;
    try cache.load(&registry, "{\"fog.count\":100000}", .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 1.25), value.density);
    try std.testing.expectEqual(@as(u64, 100000), value.count);
}

test "unknown overrides are reported once per load content and retained for late registration" {
    const Reports = struct {
        unknown: usize = 0,
        fn notify(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            if (problem != .unknown_path or !std.mem.eql(u8, path, "late.count")) return;
            const reports: *@This() = @ptrCast(@alignCast(ctx.?));
            reports.unknown += 1;
        }
    };
    var cache: overrides.Cache = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    var reports: Reports = .{};
    const diagnostics: overrides.Diagnostics = .{ .ctx = &reports, .report = Reports.notify };
    for ([_][]const u8{ "{\"late.count\":7}", "{\"late.count\":7}", "{\"late.count\":8}" }, [_]usize{ 1, 1, 2 }) |source, count| {
        try cache.load(&registry, source, diagnostics);
        cache.reportUnknown(&registry, &.{}, diagnostics);
        try std.testing.expectEqual(count, reports.unknown);
    }
    var late: struct { count: u32 = 0 } = .{};
    try registry.addTunables("late", &late);
    cache.stageNewRows(registry.storage[0..registry.count], diagnostics);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(u32, 8), late.count);
}

test "JSON saves shortest field-width floats and skips non-finite changes" {
    var values: struct {
        scalar: f32 = 0,
        vector: [2]f32 = .{ 0, 0 },
        unchanged_nan: f32 = @bitCast(@as(u32, 0x7fc00001)),
        bad: f64 = 0,
        large: f64 = 0,
    } = .{ .scalar = 0.6, .vector = .{ 0.6, 0.7 }, .bad = std.math.inf(f64), .large = 1e200 };
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try registry.addTunables("game", &values);
    try std.testing.expect(!registry.find("game.unchanged_nan").?.changed());
    values.unchanged_nan = @bitCast(@as(u32, 0x7fc00002));
    try std.testing.expect(registry.find("game.unchanged_nan").?.changed());
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const Reports = struct {
        nan: bool = false,
        inf: bool = false,

        fn report(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (problem != .non_finite) return;
            if (std.mem.eql(u8, path, "game.unchanged_nan")) self.nan = true;
            if (std.mem.eql(u8, path, "game.bad")) self.inf = true;
        }
    };
    var reports: Reports = .{};
    try overrides.write(&registry, &out, .{ .format = .json, .diagnostics = .{ .ctx = &reports, .report = Reports.report } });
    try std.testing.expect(reports.nan and reports.inf);
    try std.testing.expectEqualStrings("{\n  \"game.scalar\": 0.6,\n  \"game.vector\": [0.6,0.7],\n  \"game.large\": 1e200\n}\n", out.buffered());
}

test "capacity supports saving, reloading and exporting 1000 edited tunables" {
    @setEvalBranchQuota(100_000);
    const Batch = struct {
        a: u32 = 0,
        b: u32 = 0,
        c: u32 = 0,
        d: u32 = 0,
        e: u32 = 0,
        f: u32 = 0,
        g: u32 = 0,
        h: u32 = 0,
        i: u32 = 0,
        j: u32 = 0,
        k: u32 = 0,
        l: u32 = 0,
        m: u32 = 0,
        n: u32 = 0,
        o: u32 = 0,
        p: u32 = 0,
        q: u32 = 0,
        r: u32 = 0,
        s: u32 = 0,
        t: u32 = 0,
        u: u32 = 0,
        v: u32 = 0,
        w: u32 = 0,
        x: u32 = 0,
        y: u32 = 0,
    };
    const Group = struct {
        layer0: Batch = .{},
        layer1: Batch = .{},
        layer2: Batch = .{},
        layer3: Batch = .{},
        layer4: Batch = .{},
        layer5: Batch = .{},
        layer6: Batch = .{},
        layer7: Batch = .{},
        layer8: Batch = .{},
        layer9: Batch = .{},
    };
    var values: [4]Group = @splat(.{});
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    inline for (&values, 0..) |*batch, i| {
        try registry.addTunables(std.fmt.comptimePrint("group{d}", .{i}), batch);
    }
    try std.testing.expectEqual(1000, registry.rows().len);
    for (registry.rows(), 1..) |row, i| try registry.set(row.meta.path, .{ .int = i });
    try std.testing.expect(registry.apply());

    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var cache: overrides.Cache = .{};
    var buffer: [overrides.max_file_bytes + 1]u8 = undefined;
    _ = try cache.saveFile(&registry, temp.dir, io, "settings.json", &buffer);

    var copy: [4]Group = @splat(.{});
    var other_rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var other: tune.Registry = .init(&other_rows);
    inline for (&copy, 0..) |*batch, i| {
        try other.addTunables(std.fmt.comptimePrint("group{d}", .{i}), batch);
    }
    var other_cache: overrides.Cache = .{};
    try other_cache.loadFile(&other, temp.dir, io, "settings.json", .{});
    try std.testing.expect(other.apply());
    try std.testing.expectEqualDeep(values, copy);
    try overrides.save(&other, temp.dir, io, "settings.diff", .{ .format = .diff });
    const diff = try temp.dir.readFile(io, "settings.diff", &buffer);
    try std.testing.expectEqual(1000, std.mem.count(u8, diff, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, diff, "group3.layer9.y: 0 -> 1000\n"));

    var extra: struct { value: u8 = 0 } = .{};
    inline for (0..24) |i| {
        try registry.addTunables(std.fmt.comptimePrint("extra{d}", .{i}), &extra);
    }
    try std.testing.expectError(error.TooManyTunables, registry.addTunables("full", &extra));
    try std.testing.expectEqual(1024, registry.rows().len);
}

test "saving preserves the existing file's unowned members verbatim and in order" {
    const Reports = struct {
        count: usize = 0,
        typo_data: bool = false,
        later_count: bool = false,

        fn notify(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            const reports: *@This() = @ptrCast(@alignCast(ctx.?));
            reports.count += 1;
            if (problem == .unknown_path and std.mem.eql(u8, path, "typo.data")) reports.typo_data = true;
            if (problem == .unknown_path and std.mem.eql(u8, path, "later.count")) reports.later_count = true;
        }
    };
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var settings: Settings = .{};
    var rows: [tune.Registry.default_capacity]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try registry.addTunables("fog", &settings);
    var cache: overrides.Cache = .{};
    var buffer: [overrides.max_file_bytes + 1]u8 = undefined;
    const path = "settings.json";
    try temp.dir.writeFile(io, .{ .sub_path = path, .data =
        \\{"fog.count":99,"late.\u0063ount"  :  7,"typo.data": { "inner": ["\u0061", 1.00e+02] },"later.count":8}
    });
    try cache.loadFile(&registry, temp.dir, io, path, .{});
    try std.testing.expect(registry.apply());
    settings.count = 0;
    _ = try cache.saveFile(&registry, temp.dir, io, path, &buffer);
    const want =
        \\{
        \\  "late.\u0063ount"  :  7,
        \\  "typo.data": { "inner": ["\u0061", 1.00e+02] },
        \\  "later.count":8
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(want, try temp.dir.readFile(io, path, &buffer));
    _ = try cache.saveFile(&registry, temp.dir, io, path, &buffer);
    try std.testing.expectEqualStrings(want, try temp.dir.readFile(io, path, &buffer));

    var reports: Reports = .{};
    const diagnostics: overrides.Diagnostics = .{ .ctx = &reports, .report = Reports.notify };
    cache.reportUnknown(&registry, &.{"late"}, diagnostics);
    try std.testing.expectEqual(2, reports.count);
    try std.testing.expect(reports.typo_data and reports.later_count);

    try temp.dir.writeFile(io, .{ .sub_path = path, .data = "{" });
    try std.testing.expectError(error.InvalidOverrides, cache.saveFile(&registry, temp.dir, io, path, &buffer));
    try std.testing.expectEqualStrings("{", try temp.dir.readFile(io, path, &buffer));

    var late: struct { count: u32 = 0 } = .{};
    const previous = registry.count;
    try registry.addTunables("late", &late);
    cache.stageNewRows(registry.storage[previous..registry.count], .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(7, late.count);
}

test "overrides count only top-level members when reserving the document index" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var cache: overrides.Cache = .{};
    var registry: tune.Registry = .{};
    var bytes: [overrides.max_file_bytes + 1]u8 = undefined;
    const prefix = "{\"late.payload\":\"";
    const size = 55_000;
    @memcpy(bytes[0..prefix.len], prefix);
    @memset(bytes[prefix.len..size], ':');
    @memcpy(bytes[size..][0..2], "\"}");
    const path = "settings.json";
    try temp.dir.writeFile(io, .{ .sub_path = path, .data = bytes[0 .. size + 2] });
    try cache.loadFile(&registry, temp.dir, io, path, .{});
    _ = try cache.saveFile(&registry, temp.dir, io, path, &bytes);
    const saved = try temp.dir.readFile(io, path, &bytes);
    try std.testing.expectEqual(size - prefix.len + 1, std.mem.count(u8, saved, ":"));
}

test "save refuses an editor change to a registered override before reload" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = "overrides.json";
    var settings: struct { count: u32 = 0 } = .{};
    var rows: [1]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try registry.addTunables("g", &settings);
    var cache: overrides.Cache = .{};
    try temp.dir.writeFile(io, .{ .sub_path = path, .data = "{\"g.count\":3}" });
    try cache.loadFile(&registry, temp.dir, io, path, .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(3, settings.count);

    const editor = "{\"g.count\":9,\"g.v\":2}";
    try temp.dir.writeFile(io, .{ .sub_path = path, .data = editor });
    var bytes: [128]u8 = undefined;
    try std.testing.expectError(error.OverridesChanged, cache.saveFile(&registry, temp.dir, io, path, &bytes));
    try std.testing.expectEqualStrings(editor, try temp.dir.readFile(io, path, &bytes));
    try std.testing.expectEqual(3, settings.count);
    try cache.loadFile(&registry, temp.dir, io, path, .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(9, settings.count);
    _ = try cache.saveFile(&registry, temp.dir, io, path, &bytes);
    try std.testing.expect(std.mem.indexOf(u8, try temp.dir.readFile(io, path, &bytes), "\"g.v\":2") != null);
}

test "save fits a near-limit minified file with preserved members" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = "overrides.json";
    var settings: struct { count: u32 = 0 } = .{};
    var rows: [1]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try registry.addTunables("g", &settings);
    var cache: overrides.Cache = .{};
    var input: [overrides.max_file_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&input);
    try writer.writeAll("{\"g.count\":3");
    for (0..3000) |i| try writer.print(",\"late.v{d}\":\"\\u0031\"", .{i});
    try writer.writeByte('}');
    const original = writer.buffered();
    try temp.dir.writeFile(io, .{ .sub_path = path, .data = original });
    try cache.loadFile(&registry, temp.dir, io, path, .{});
    try std.testing.expect(registry.apply());
    settings.count = 9;

    var bytes: [overrides.max_file_bytes + 1]u8 = undefined;
    _ = try cache.saveFile(&registry, temp.dir, io, path, &bytes);
    const saved = try temp.dir.readFile(io, path, &bytes);
    try std.testing.expect(std.mem.startsWith(u8, saved, "{\"g.count\":9,"));
    try std.testing.expectEqualStrings(original[12..], saved[12..]);
}

test "declared prefixes report remaining unknown keys when their rows arrive" {
    const Reports = struct {
        typos: usize = 0,
        unrelated: usize = 0,

        fn notify(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            if (problem != .unknown_path) return;
            const reports: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, "combat.dammage")) reports.typos += 1;
            if (std.mem.eql(u8, path, "combat_ui.scale")) reports.unrelated += 1;
        }
    };
    var reports: Reports = .{};
    const diagnostics: overrides.Diagnostics = .{ .ctx = &reports, .report = Reports.notify };
    const declared = &.{"combat"};
    var cache: overrides.Cache = .{};
    var rows: [2]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    const source = "{\"combat.damage\":7,\"combat.dammage\":9,\"combat_ui.scale\":2}";
    try cache.load(&registry, source, diagnostics);
    cache.reportUnknown(&registry, declared, diagnostics);
    try std.testing.expectEqual(Reports{ .unrelated = 1 }, reports);

    var combat: struct { damage: u32 = 0 } = .{};
    try registry.addTunables("combat", &combat);
    cache.stageNewRows(registry.storage[0..registry.count], diagnostics);
    cache.reportUnknown(&registry, declared, diagnostics);
    try std.testing.expectEqual(Reports{ .typos = 1, .unrelated = 1 }, reports);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(7, combat.damage);

    var more: struct { speed: u32 = 0 } = .{};
    try registry.addTunables("combat", &more);
    cache.stageNewRows(registry.storage[1..registry.count], diagnostics);
    cache.reportUnknown(&registry, declared, diagnostics);
    try cache.load(&registry, source, diagnostics);
    cache.reportUnknown(&registry, declared, diagnostics);
    try std.testing.expectEqual(Reports{ .typos = 1, .unrelated = 1 }, reports);
}

test "reload keeps unsaved edits to rows whose file value did not change" {
    var settings: struct { count: u32 = 0, speed: u32 = 0, v: u32 = 0 } = .{};
    var rows: [3]tune.Row = undefined;
    var registry: tune.Registry = .init(&rows);
    try registry.addTunables("g", &settings);
    var cache: overrides.Cache = .{};
    try cache.load(&registry, "{\"g.count\":3,\"g.speed\":1}", .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(1, settings.speed);

    try registry.set("g.speed", .{ .int = 2 });
    try std.testing.expect(registry.apply());
    // An editor adds g.v. The reload applies it and keeps the unsaved speed.
    try cache.load(&registry, "{\"g.count\":3,\"g.speed\":1,\"g.v\":2}", .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(3, settings.count);
    try std.testing.expectEqual(2, settings.speed);
    try std.testing.expectEqual(2, settings.v);

    // A changed value still wins over the edit, and a removed key resets its row.
    try cache.load(&registry, "{\"g.count\":3,\"g.speed\":5}", .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(5, settings.speed);
    try std.testing.expectEqual(0, settings.v);
}
