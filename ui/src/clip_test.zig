const std = @import("std");
const zon = @import("zon.zig");
const bake = @import("bake.zig");
const uib = @import("uib.zig");

const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x18";

/// A screen whose nodes the clip sources below animate: Root (0), Row (1) with A (2) and B (3), Bar (4) with a fill,
/// Sparks (5) with particles that wait for a burst, Box (6) with a pixel width, Sky (7) with a tile.
fn screen(comptime clips: []const u8) [:0]const u8 {
    return screen_head ++ clips ++ "\n}";
}

const screen_head =
    \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "Row", .children = .{ .{ .name = "A" }, .{ .name = "B" } } },
    \\    .{ .name = "Bar", .sprite = .{ .tex = "sheet.png" }, .fill = .{ .kind = .from_start } },
    \\    .{ .name = "Sparks", .particles = .{ .effect = "sparks", .play = false } },
    \\    .{ .name = "Box", .size = .{ .w = 40, .h = .{ .percent = 50 } } },
    \\    .{ .name = "Sky", .size = .{ .w = 40, .h = 40 }, .sprite = .{ .tex = "sheet.png" }, .tile = .{} },
    \\  } },
    \\
;

const Baked = struct {
    arena: std.heap.ArenaAllocator,
    diag: zon.Diagnostics,
    model: ?uib.Model,

    fn deinit(b: *Baked) void {
        b.arena.deinit();
    }

    fn errors(b: *const Baked) []const []const u8 {
        return b.diag.messages.items;
    }
};

fn bakeSource(source: [:0]const u8) !Baked {
    return bakeAll(&.{source});
}

/// Bakes one document per source: the first is Hud.ui.zon, the others Doc1.ui.zon and on.
fn bakeAll(sources: []const [:0]const u8) !Baked {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out: Baked = .{ .arena = .init(gpa), .diag = undefined, .model = null };
    errdefer out.arena.deinit();
    out.diag = .{ .arena = out.arena.allocator() };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = png });
    const palette = try bake.readPalette(&out.diag, "palette.json", "{\"gold\":\"ffcc00\"}");
    const inputs = try out.arena.allocator().alloc(bake.Input, sources.len);
    for (sources, inputs, 0..) |source, *input, i| {
        const path = if (i == 0) "Hud.ui.zon" else try std.fmt.allocPrint(out.arena.allocator(), "Doc{d}.ui.zon", .{i});
        input.* = .{ .path = path, .document = zon.parse(gpa, path, source, &out.diag) catch |err| switch (err) {
            error.ParseZon => return out,
            else => return err,
        } };
    }
    out.model = bake.build(gpa, &out.diag, io, tmp.dir, inputs, palette) catch |err| switch (err) {
        error.BakeFailed => null,
        else => return err,
    };
    return out;
}

test "clips bake marks, uses, stagger and steps into sorted flat records that read back unchanged" {
    var b = try bakeSource(screen(
        \\  .events = .{ "land", "chime" },
        \\  .curves = .{ .lift = .{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } },
        \\  .clips = .{
        \\    .pop = .{
        \\      .length = 1,
        \\      .marks = .{ .settle = .{ "hit", 0.25 }, .hit = 0.25 },
        \\      .pivots = .{ .Bar = .{ 0.5, 1 }, .@"" = .{ 0.5, 0.5 } },
        \\      .tracks = .{
        \\        .{ "Bar", .scale, .{ .{ .at = "hit", .dur = 0.25, .to = 1, .curve = "lift" }, .{ .dur = 0.25, .to = 1.5, .ease = .out_back } } },
        \\        .{ "Bar", .fill_amount, .{.{ .at = "settle", .to = 0.5 }} },
        \\        .{ "", .rotation, .{.{ .dur = 0.5, .shake = .{ .amount = 3, .hz = 20 } }} },
        \\        .{ "Bar", .tint, .{.{ .dur = 0.5, .from = "gold", .to = "#00000080" }} },
        \\      },
        \\      .keys = .{ .{ .at = "settle", .event = "chime" }, .{ .at = 0.1, .event = "land", .burst = "Sparks" } },
        \\      .then = "row",
        \\    },
        \\    .fade = .{ .length = 0.2, .tracks = .{.{ "", .alpha, .{ .{ .to = 0 }, .{ .at = 0.1, .dur = 0.1, .to = 255 } } }} },
        \\    .row = .{ .length = 1, .reduced = "fade", .uses = .{.{ .clip = "fade", .on = .{ "Row/B", "Row/A" }, .at = 0.5, .stagger = 0.25 }} },
        \\  },
    ));
    defer b.deinit();
    for (b.errors()) |message| std.debug.print("{s}\n", .{message});
    const model = b.model.?;
    const doc = model.documents[0];
    try std.testing.expectEqual(@as(usize, 3), doc.clip_names.len);
    try std.testing.expectEqualStrings("row", doc.clip_names[2]);
    try std.testing.expectEqualStrings("chime", doc.events[1]);
    const clips = doc.clips(model);
    const pop = clips[0];
    try std.testing.expectEqual(@as(u32, 2), pop.then);
    try std.testing.expectEqual(uib.no_index, pop.reduced);
    try std.testing.expectEqual(@as(u32, 1), clips[2].reduced);

    // Tracks sort by node then target: Root rotation, Bar scale, Bar tint, Bar fill_amount.
    const tracks = pop.tracks.of(uib.Track, model.tracks);
    try std.testing.expectEqual(@as(usize, 4), tracks.len);
    try std.testing.expectEqual(@as(u32, 0), tracks[0].node);
    try std.testing.expectEqual(uib.ClipTarget.rotation, tracks[0].target);
    try std.testing.expectEqual(@as(u32, 4), tracks[1].node);
    try std.testing.expectEqual(uib.ClipTarget.scale, tracks[1].target);
    try std.testing.expectEqual(uib.ClipTarget.tint, tracks[2].target);
    try std.testing.expectEqual(uib.ClipTarget.fill_amount, tracks[3].target);

    const shake = model.blocks[tracks[0].blocks.start];
    try std.testing.expectEqual(uib.BlockKind.shake, shake.kind);
    try std.testing.expect(shake.seed != 0);
    try std.testing.expectEqual(@as(f32, 3), shake.to[0]);

    // Blocks sort by start; the first tween captures, the next starts from the one before.
    const scale = tracks[1].blocks.of(uib.Block, model.blocks);
    try std.testing.expectEqual(@as(f32, 0), scale[0].start);
    try std.testing.expect(scale[0].capture);
    try std.testing.expectEqual(@as(f32, 0.25), scale[1].start);
    try std.testing.expect(!scale[1].capture);
    try std.testing.expectEqual(@as(f32, 1.5), scale[1].from[0]);
    try std.testing.expect(scale[1].ease == .custom_curve);
    try std.testing.expectEqual(@as(u32, 0), scale[1].curve);

    const tint = model.blocks[tracks[2].blocks.start];
    try std.testing.expectEqual([4]f32{ 1, 0.8, 0, 1 }, tint.from);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 128.0 / 255.0 }, tint.to);

    const fill = model.blocks[tracks[3].blocks.start];
    try std.testing.expectEqual(@as(f32, 0.5), fill.start);
    try std.testing.expectEqual(@as(f32, 0), fill.duration);

    // Keys sort by time and the burst resolves to the particle node.
    const keys = pop.keys.of(uib.ClipKey, model.clip_keys);
    try std.testing.expectEqual(@as(u32, 0), keys[0].event);
    try std.testing.expectEqual(@as(u32, 5), keys[0].burst);
    try std.testing.expectEqual(@as(f32, 0.5), keys[1].time);
    try std.testing.expectEqual(uib.no_index, keys[1].burst);

    const pivots = pop.pivots.of(uib.Pivot, model.pivots);
    try std.testing.expectEqual(@as(u32, 0), pivots[0].node);
    try std.testing.expectEqual(@as(u32, 4), pivots[1].node);

    // The staggered use expands into one alpha track per node, shifted by the stagger in list order.
    const row = clips[2].tracks.of(uib.Track, model.tracks);
    try std.testing.expectEqual(@as(usize, 2), row.len);
    try std.testing.expectEqual(@as(u32, 2), row[0].node);
    try std.testing.expectEqual(@as(u32, 3), row[1].node);
    try std.testing.expectEqual(@as(f32, 0.75), model.blocks[row[0].blocks.start].start);
    try std.testing.expectEqual(@as(f32, 0.5), model.blocks[row[1].blocks.start].start);
    const steps = row[1].blocks.of(uib.Block, model.blocks);
    try std.testing.expectEqual(@as(f32, 0), steps[1].from[0]);

    const gpa = std.testing.allocator;
    const bytes = try uib.write(gpa, model);
    defer gpa.free(bytes);
    try std.testing.expectEqual(uib.clip_version, std.mem.readInt(u16, bytes[4..6], .little));
    try std.testing.expectEqualDeep(model, try uib.read(gpa, b.arena.allocator(), bytes));
}

test "every clip rule reports the clip, track and block it breaks" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ ".clips = .{ .a = .{ .length = 0 } }", "the length must be a positive" },
        .{ ".clips = .{ .@\"a/b\" = .{ .length = 1 } }", "invalid clip name 'a/b'" },
        .{ ".clips = .{ .a = .{ .length = 1, .then = \"b\" } }", "then names no clip 'b'" },
        .{ ".clips = .{ .a = .{ .length = 1, .loop = true, .then = \"b\" }, .b = .{ .length = 1 } }", "loops, so it has no then" },
        .{ ".clips = .{ .a = .{ .length = 1, .reduced = \"b\" }, .b = .{ .length = 1, .reduced = \"a\" } }", "has a reduced variant of its own" },
        .{ ".clips = .{ .a = .{ .length = 1, .marks = .{ .x = \"y\", .y = \"x\" } } }", "mark 'x' is defined through itself" },
        .{ ".clips = .{ .a = .{ .length = 1, .marks = .{ .x = \"z\" } } }", "no mark 'z'" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"Nope\", .alpha, .{.{ .to = 1 }} }} } }", "no node 'Nope'" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .at = 0.5, .dur = 1, .to = 1 }} }} } }", "clip 'a', track '' .alpha, block 0: runs from 0.5 to 1.5 s" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{ .{ .dur = 0.5, .to = 1 }, .{ .at = 0.25, .to = 2 } } }} } }", "block 1: starts at 0.25s, before the tween of clip 'a', track '' .alpha, block 0 ends at 0.5s; a track plays one tween at a time: start it at 0.5 or later" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{ .{ .at = 0.5, .to = 0 }, .{ .at = 0.5, .dur = 0.5, .to = 2 } } }} } }", "block 1: starts at 0.5s like the tween of clip 'a', track '' .alpha, block 0; a track plays one tween at a time: drop a step at that time and give the tween its value as `from`" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .dur = 1, .from = -0, .to = 1 }} }} } }", "'-0' is ambiguous: write 0, or -0.0" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{ .{ \"\", .alpha, .{.{ .to = 1 }} }, .{ \"\", .alpha, .{.{ .to = 2 }} } } } }", "the clip already has this track" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{ .{ \"\", .scale, .{.{ .to = 1 }} }, .{ \"\", .scale_x, .{.{ .to = 2 }} } } } }", "write the same value of one node" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .to = 300 }} }} } }", "alpha must be 0 to 255" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .squash, .{.{ .to = 0 }} }} } }", "squash must be above 0" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .offset, .{.{ .to = 1 }} }} } }", "to must be a pair for .offset" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .tint, .{.{ .to = \"teal\" }} }} } }", "'teal' is not #RRGGBB" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .visible, .{.{ .dur = 0.5, .to = true }} }} } }", "takes step blocks only" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .tint, .{.{ .dur = 0.5, .wobble = .{ .amount = 1, .hz = 2 } }} }} } }", ".tint takes tween blocks only" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .wobble = .{ .amount = 1, .hz = 2 } }} }} } }", "a .wobble block needs dur" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .dur = 1, .ring = .{ .amount = 1, .hz = 2, .decay = 0 } }} }} } }", "decay must be above 0" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .dur = 1, .shake = .{ .amount = 1, .hz = 0 } }} }} } }", "hz must be above 0" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .to = 1, .ease = .out_quad }} }} } }", "a step (no dur) takes no from, ease or curve" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .dur = 1, .to = 1, .curve = \"nope\" }} }} } }", "no curve 'nope'" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .dur = 1, .to = 1, .ease = .custom_curve }} }} } }", "other than unset and custom_curve" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"Row\", .fill_amount, .{.{ .to = 1 }} }} } }", "the node has no .fill" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"Box\", .h, .{.{ .to = 1 }} }} } }", "height is not a pixel size" },
        .{ ".clips = .{ .a = .{ .length = 1, .uses = .{.{ .clip = \"a\", .on = \"Row\" }} } }", "uses 'a', which uses it again" },
        .{ ".clips = .{ .a = .{ .length = 1, .loop = true }, .b = .{ .length = 1, .uses = .{.{ .clip = \"a\", .on = \"Row\" }} } }", "a looping clip cannot be used" },
        .{ ".clips = .{ .a = .{ .length = 1, .then = \"c\" }, .c = .{ .length = 1 }, .b = .{ .length = 1, .uses = .{.{ .clip = \"a\", .on = \"Row\" }} } }", "a use drops then" },
        .{ ".clips = .{ .a = .{ .length = 1 }, .b = .{ .length = 1, .uses = .{.{ .clip = \"a\", .on = .{ \"Row/A\", \"Row/B\" }, .stagger = 0.5 }} } }", "runs from 0 to 1.5 s" },
        .{ ".clips = .{ .a = .{ .length = 1 }, .b = .{ .length = 1, .uses = .{.{ .clip = \"a\", .on = \"Row/A\", .stagger = 0.5 }} } }", "stagger needs a list of nodes" },
        .{ ".clips = .{ .a = .{ .length = 1, .keys = .{.{ .event = \"boom\" }} } }", "no event 'boom'" },
        .{ ".events = .{ \"boom\" }, .clips = .{ .a = .{ .length = 1, .keys = .{.{ .event = \"boom\", .burst = \"Row\" }} } }", "needs .particles with .play = false" },
        .{ ".events = .{ \"boom\", \"boom\" }", "duplicate event 'boom'" },
        .{ ".curves = .{ .c = .{ .{ .time = 1, .value = 0 }, .{ .time = 0, .value = 1 } } }", "strictly increasing times" },
        .{ ".clips = .{ .u = .{ .length = 0.5, .tracks = .{.{ \"\", .alpha, .{.{ .at = 0.499969482421875, .dur = 3.0517578125e-05, .to = 1 }} }} }, .t = .{ .length = 1, .uses = .{.{ .clip = \"u\", .on = \"Row\", .at = 0.50004 }} } }", "has no time to run" },
        .{ ".clips = .{ .a = .{ .length = 1, .marks = .{ .x = 3e38, .y = .{ \"x\", 3e38 } } } }", "mark 'y' is not a finite number of seconds" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{ .{ \"Box\", .w, .{.{ .to = 1 }} }, .{ \"Box\", .offset_x, .{.{ .to = 1 }} }, .{ \"Box\", .offset, .{.{ .to = .{ 1, 1 } }} } } } }", "write the same value of one node" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .dur = 1, .to = 1, .ring = .{ .amount = 1, .hz = 2, .decay = 1 } }} }} } }", "a block is one of a tween" },
    };
    inline for (cases) |case| {
        var b = try bakeSource(screen(case[0]));
        defer b.deinit();
        const found = for (b.errors()) |message| {
            if (std.mem.indexOf(u8, message, case[1]) != null) break true;
        } else false;
        if (!found) {
            std.debug.print("expected '{s}' for {s}, got:\n", .{ case[1], case[0] });
            for (b.errors()) |message| std.debug.print("  {s}\n", .{message});
        }
        try std.testing.expect(found);
        try std.testing.expect(b.model == null);
        // Every case is on line 9 of the screen source, and points inside it, never at the file's start.
        for (b.errors()) |message| if (!std.mem.startsWith(u8, message, "Hud.ui.zon:9:")) {
            std.debug.print("not on line 9: {s}\n", .{message});
            return error.TestUnexpectedResult;
        };
    }
}

test "a negative zero written -0.0 bakes" {
    var b = try bakeSource(screen(".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .offset_x, .{.{ .dur = 1, .from = -0.0, .to = 1 }} }} } }"));
    defer b.deinit();
    try std.testing.expectEqual(@as(usize, 0), b.errors().len);
    try std.testing.expectEqual(@as(f32, 0), b.model.?.blocks[0].from[0]);
}

test "uses nest at most four deep" {
    var b = try bakeSource(screen(
        \\  .clips = .{
        \\    .a = .{ .length = 1, .uses = .{.{ .clip = "b", .on = "" }} },
        \\    .b = .{ .length = 1, .uses = .{.{ .clip = "c", .on = "" }} },
        \\    .c = .{ .length = 1, .uses = .{.{ .clip = "d", .on = "" }} },
        \\    .d = .{ .length = 1, .uses = .{.{ .clip = "e", .on = "" }} },
        \\    .e = .{ .length = 1, .uses = .{.{ .clip = "f", .on = "" }} },
        \\    .f = .{ .length = 1, .tracks = .{.{ "", .alpha, .{.{ .to = 1 }} }} },
        \\  },
    ));
    defer b.deinit();
    try std.testing.expect(b.model == null);
    try std.testing.expect(std.mem.indexOf(u8, b.errors()[0], "uses nest deeper than 4") != null);
}

fn clipRecords(model: uib.Model, name: []const u8) !struct { []const uib.Track, uib.Clip } {
    var found: ?uib.Document = null;
    for (model.documents) |doc| if (std.mem.eql(u8, doc.name, "Hud")) {
        found = doc;
    };
    const doc = found.?;
    for (doc.clip_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) {
        const clip = doc.clips(model)[i];
        return .{ clip.tracks.of(uib.Track, model.tracks), clip };
    };
    return error.NoSuchClip;
}

fn expectSameTracks(a: uib.Model, b: uib.Model, name: []const u8) !void {
    const left, _ = try clipRecords(a, name);
    const right, _ = try clipRecords(b, name);
    try std.testing.expect(left.len != 0);
    try std.testing.expectEqual(left.len, right.len);
    for (left, right) |l, r| {
        try std.testing.expectEqual(l.node, r.node);
        try std.testing.expectEqual(l.target, r.target);
        try std.testing.expectEqualDeep(l.blocks.of(uib.Block, a.blocks), r.blocks.of(uib.Block, b.blocks));
    }
}

test "a use of Doc/clip bakes the same tracks as a copy of that clip in the document" {
    var lib = try bakeSource(screen(
        \\  .clips = .{
        \\    .intro = .{ .length = 0.5, .uses = .{.{ .clip = "GkMotion/pop_in", .on = .{ "Row/A", "Row/B" }, .at = 0.1, .stagger = 0.1 }} },
        \\  },
    ));
    defer lib.deinit();
    for (lib.errors()) |message| std.debug.print("{s}\n", .{message});
    var local = try bakeSource(screen(
        \\  .clips = .{
        \\    .pop_in = .{ .length = 0.18, .marks = .{ .overshoot = 0.1 }, .tracks = .{
        \\      .{ "", .scale, .{
        \\        .{ .dur = 0.1, .from = 0.7, .to = 1.1, .ease = .out_cubic },
        \\        .{ .at = "overshoot", .dur = 0.08, .to = 1.0, .ease = .in_out_quad },
        \\      } },
        \\    } },
        \\    .intro = .{ .length = 0.5, .uses = .{.{ .clip = "pop_in", .on = .{ "Row/A", "Row/B" }, .at = 0.1, .stagger = 0.1 }} },
        \\  },
    ));
    defer local.deinit();
    for (local.errors()) |message| std.debug.print("{s}\n", .{message});
    try expectSameTracks(lib.model.?, local.model.?, "intro");
    // The library is a reference: it adds no document, no clip and no name to the game's model.
    try std.testing.expectEqual(@as(usize, 1), lib.model.?.documents.len);
    try std.testing.expectEqual(@as(usize, 1), lib.model.?.documents[0].clip_names.len);
    try std.testing.expectEqualStrings("intro", lib.model.?.documents[0].clip_names[0]);
}

test "every GkMotion clip bakes through a use" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const library = try zon.parse(gpa, "GkMotion.ui.zon", @embedFile("lib/GkMotion.ui.zon"), &diag);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, screen_head);
    try text.appendSlice(gpa, "  .clips = .{\n");
    for (library.clips) |clip| {
        // Every clip of its own length on its own node, with a spare second.
        try text.print(gpa, "    .@\"use_{s}\" = .{{ .length = {d}, .uses = .{{.{{ .clip = \"GkMotion/{s}\", .on = \"Row/A\" }}}} }},\n", .{ clip.name, clip.length + 1, clip.name });
    }
    try text.appendSlice(gpa, "  },\n}");
    const source = try gpa.dupeSentinel(u8, text.items, 0);
    defer gpa.free(source);
    var b = try bakeSource(source);
    defer b.deinit();
    for (b.errors()) |message| std.debug.print("{s}\n", .{message});
    const model = b.model.?;
    try std.testing.expectEqual(library.clips.len, model.documents[0].clip_names.len);
    for (library.clips) |clip| {
        const name = try std.fmt.allocPrint(arena.allocator(), "use_{s}", .{clip.name});
        const tracks, _ = try clipRecords(model, name);
        try std.testing.expect(tracks.len != 0);
    }
}

test "the motion standard's example clips bake" {
    // The "Using it" example of docs/ui-motion-standard.md.
    var b = try bakeSource(
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
        \\  .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "Panel" },
        \\    .{ .name = "Slots", .children = .{ .{ .name = "A" }, .{ .name = "B" }, .{ .name = "C" } } },
        \\    .{ .name = "Button" },
        \\  } },
        \\  .clips = .{
        \\    .open = .{ .length = 1.0, .uses = .{
        \\        .{ .clip = "GkMotion/slide_in", .on = "Panel" },
        \\        .{ .clip = "GkMotion/pop_in", .on = .{ "Slots/A", "Slots/B", "Slots/C" }, .at = 0.3, .stagger = 0.2 },
        \\    } },
        \\    .cta = .{ .length = 0.25, .then = "pulse", .uses = .{.{ .clip = "GkMotion/cta", .on = "Button" }} },
        \\    .pulse = .{ .length = 2.4, .loop = true, .uses = .{.{ .clip = "GkMotion/cta_pulse", .on = "Button" }} },
        \\  },
        \\}
    );
    defer b.deinit();
    for (b.errors()) |message| std.debug.print("{s}\n", .{message});
    const model = b.model.?;
    try std.testing.expectEqual(@as(usize, 3), model.documents[0].clip_names.len);
    const open, _ = try clipRecords(model, "open");
    try std.testing.expectEqual(@as(usize, 2 + 3), open.len);
    const pulse, const record = try clipRecords(model, "pulse");
    try std.testing.expect(record.loop and pulse.len == 1);
}

test "a project document named like a library wins, and its curves and marks resolve in it" {
    var b = try bakeAll(&.{
        screen(
            \\  .clips = .{
            \\    .a = .{ .length = 1, .uses = .{.{ .clip = "GkMotion/ease_in", .on = "Row/A", .at = 0.25 }} },
            \\    .b = .{ .length = 1, .uses = .{.{ .clip = "GkMotion/pop_in", .on = "Row/B" }} },
            \\  },
        ),
        \\.{ .name = "GkMotion", .kind = .component, .root = .{ .name = "S" },
        \\  .curves = .{ .c = .{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } },
        \\  .clips = .{
        \\    .ease_in = .{ .length = 0.5, .marks = .{ .late = 0.25 }, .tracks = .{.{ "", .alpha, .{.{ .at = "late", .dur = 0.25, .to = 200, .curve = "c" }} }} },
        \\    .pop_in = .{ .length = 0.2, .tracks = .{.{ "", .scale, .{.{ .dur = 0.2, .from = 0.5, .to = 1, .ease = .linear }} }} },
        \\  },
        \\}
        ,
    });
    defer b.deinit();
    for (b.errors()) |message| std.debug.print("{s}\n", .{message});
    const model = b.model.?;
    const a, _ = try clipRecords(model, "a");
    const blocks = a[0].blocks.of(uib.Block, model.blocks);
    try std.testing.expectEqual(@as(f32, 0.5), blocks[0].start);
    try std.testing.expectEqual(@as(usize, 2), model.curves[blocks[0].curve].keys.len);
    // The game's own pop_in is not there: the project document's version is, 0.5 to 1 over 0.2 s, not the built-in beat.
    const pop, _ = try clipRecords(model, "b");
    const pop_blocks = pop[0].blocks.of(uib.Block, model.blocks);
    try std.testing.expectEqual(@as(usize, 1), pop_blocks.len);
    try std.testing.expectEqual(@as(f32, 0.5), pop_blocks[0].from[0]);
}

test "a use of Doc/clip reports a missing document, a missing clip and a library clip that has keys" {
    const library =
        \\.{ .name = "Fx", .kind = .component, .root = .{ .name = "S" }, .events = .{"boom"},
        \\  .clips = .{
        \\    .keyed = .{ .length = 1, .keys = .{.{ .event = "boom" }} },
        \\    .wraps = .{ .length = 1, .uses = .{.{ .clip = "keyed", .on = "" }} },
        \\    .quiet = .{ .length = 1, .tracks = .{.{ "", .alpha, .{.{ .to = 1 }} }} },
        \\  },
        \\}
    ;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "Nowhere/x", "no document 'Nowhere'" },
        .{ "GkMotion/nope", "document 'GkMotion' has no clip 'nope'" },
        .{ "Fx/keyed", "has keys" },
        .{ "Fx/wraps", "has keys" },
        .{ "Fx/missing", "document 'Fx' has no clip 'missing'" },
    };
    inline for (cases) |case| {
        var b = try bakeAll(&.{ screen(".clips = .{ .a = .{ .length = 1, .uses = .{.{ .clip = \"" ++ case[0] ++ "\", .on = \"Row\" }} } },"), library });
        defer b.deinit();
        try std.testing.expect(b.model == null);
        var found = false;
        for (b.errors()) |message| found = found or std.mem.indexOf(u8, message, case[1]) != null;
        if (!found) {
            std.debug.print("{s}: expected '{s}', got:\n", .{ case[0], case[1] });
            for (b.errors()) |message| std.debug.print("{s}\n", .{message});
        }
        try std.testing.expect(found);
    }
    // Only the library clips a use reaches are checked for third-document uses.
    const fx_nested =
        \\.{ .name = "Fx", .kind = .component, .root = .{ .name = "S" },
        \\  .clips = .{
        \\    .quiet = .{ .length = 1, .tracks = .{.{ "", .alpha, .{.{ .to = 1 }} }} },
        \\    .nested = .{ .length = 1, .uses = .{.{ .clip = "Third/x", .on = "" }} },
        \\  },
        \\}
    ;
    const third =
        \\.{ .name = "Third", .kind = .component, .root = .{ .name = "T" },
        \\  .clips = .{ .x = .{ .length = 1, .tracks = .{.{ "", .alpha, .{.{ .to = 1 }} }} } },
        \\}
    ;
    var reach = try bakeAll(&.{ screen(".clips = .{ .a = .{ .length = 1, .uses = .{.{ .clip = \"Fx/quiet\", .on = \"Row\" }} } },"), fx_nested, third });
    defer reach.deinit();
    for (reach.errors()) |message| std.debug.print("{s}\n", .{message});
    try std.testing.expect(reach.model != null);
    var nested = try bakeAll(&.{ screen(".clips = .{ .a = .{ .length = 1, .uses = .{.{ .clip = \"Fx/nested\", .on = \"Row\" }} } },"), fx_nested, third });
    defer nested.deinit();
    try std.testing.expect(nested.model == null);
    try std.testing.expectEqual(@as(usize, 1), nested.errors().len);
    try std.testing.expect(std.mem.indexOf(u8, nested.errors()[0], "cannot use 'Third/x' of another document") != null);
    // A project document used as a library reports its own problems once, not again for each use.
    var broken = try bakeAll(&.{
        screen(".clips = .{ .a = .{ .length = 1, .uses = .{.{ .clip = \"Fx/quiet\", .on = \"Row\" }} }, .b = .{ .length = 1, .uses = .{.{ .clip = \"Fx/quiet\", .on = \"Row\" }} } },"),
        \\.{ .name = "Fx", .kind = .component, .root = .{ .name = "S" },
        \\  .clips = .{ .quiet = .{ .length = 0 } },
        \\}
        ,
    });
    defer broken.deinit();
    try std.testing.expect(broken.model == null);
    var length_problems: usize = 0;
    for (broken.errors()) |message| {
        if (std.mem.indexOf(u8, message, "the length must be a positive") != null) length_problems += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), length_problems);
    var ok = try bakeAll(&.{ screen(".clips = .{ .a = .{ .length = 1, .uses = .{.{ .clip = \"Fx/quiet\", .on = \"Row\" }} } },"), library });
    defer ok.deinit();
    for (ok.errors()) |message| std.debug.print("{s}\n", .{message});
    try std.testing.expect(ok.model != null);
}

test "a shake seed left out is the same every bake and differs per track" {
    const source = screen(
        \\  .clips = .{ .a = .{ .length = 1, .tracks = .{
        \\    .{ "Row", .rotation, .{.{ .dur = 1, .shake = .{ .amount = 1, .hz = 9 } }} },
        \\    .{ "Bar", .rotation, .{.{ .dur = 1, .shake = .{ .amount = 1, .hz = 9 } }} },
        \\    .{ "Box", .rotation, .{.{ .dur = 1, .shake = .{ .amount = 1, .hz = 9, .seed = 42 } }} },
        \\  } } },
    );
    var one = try bakeSource(source);
    defer one.deinit();
    var two = try bakeSource(source);
    defer two.deinit();
    const blocks = one.model.?.blocks;
    try std.testing.expectEqual(blocks[0].seed, two.model.?.blocks[0].seed);
    try std.testing.expect(blocks[0].seed != blocks[1].seed);
    try std.testing.expectEqual(@as(u32, 42), blocks[2].seed);
}

test "tracks with high targets share a node with other targets" {
    var b = try bakeSource(screen(
        \\  .clips = .{ .a = .{ .length = 1, .tracks = .{
        \\    .{ "Box", .w, .{.{ .dur = 1, .to = 60 }} },
        \\    .{ "Box", .scale, .{.{ .to = 2 }} },
        \\    .{ "Box", .alpha, .{.{ .to = 10 }} },
        \\    .{ "Sky", .tile_offset, .{.{ .dur = 1, .to = .{ 1, 0 } }} },
        \\    .{ "Sky", .rotation, .{.{ .dur = 1, .wobble = .{ .amount = 5, .hz = 2 } }} },
        \\  } } },
    ));
    defer b.deinit();
    for (b.errors()) |message| std.debug.print("{s}\n", .{message});
    try std.testing.expectEqual(@as(usize, 5), b.model.?.tracks.len);
}

const rules_screen =
    \\.{ .name = "Hud", .kind = .screen,
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "R1", .children = .{.{ .name = "Label" }} },
    \\    .{ .name = "R2", .children = .{.{ .name = "Label" }} },
    \\    .{ .name = "R3", .children = .{.{ .name = "Label" }} },
    \\  } },
    \\  .clips = .{
    \\    .pop = .{ .length = 0.5, .tracks = .{.{ "Label", .alpha, .{.{ .dur = 0.5, .from = 0, .to = 255 }} }} },
    \\    .rows = .{ .length = 1, .uses = .{.{ .clip = "pop", .on = .{ "R1", "R2", "R3" }, .stagger = 0.25 }} },
    \\    .fade = .{ .length = 0.5, .tracks = .{.{ "", .alpha, .{.{ .dur = 0.5, .to = 0 }} }} },
    \\    .again = .{ .length = 0.5, .uses = .{.{ .clip = "fade", .on = "R2" }} },
    \\  },
    \\
;

test "a used clip names children of each node it is used on, and plays alone only when its paths resolve from the root" {
    var b = try bakeSource(rules_screen ++ "}");
    defer b.deinit();
    for (b.errors()) |message| std.debug.print("{s}\n", .{message});
    const model = b.model.?;
    const doc = model.documents[0];
    // `pop` names Label, which the root has not, so it is not a clip of its own; `fade` resolves from the root, so it is.
    try std.testing.expectEqual(@as(usize, 3), doc.clip_names.len);
    try std.testing.expectEqualStrings("rows", doc.clip_names[0]);
    try std.testing.expectEqualStrings("fade", doc.clip_names[1]);
    try std.testing.expectEqualStrings("again", doc.clip_names[2]);
    // Root 0, R1 1, its Label 2, R2 3, Label 4, R3 5, Label 6.
    const rows = doc.clips(model)[0].tracks.of(uib.Track, model.tracks);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for (rows, [_]u32{ 2, 4, 6 }, [_]f32{ 0, 0.25, 0.5 }) |track, node, start| {
        try std.testing.expectEqual(node, track.node);
        try std.testing.expectEqual(start, model.blocks[track.blocks.start].start);
    }
    const again = doc.clips(model)[2].tracks.of(uib.Track, model.tracks);
    try std.testing.expectEqual(@as(u32, 3), again[0].node);

    const gpa = std.testing.allocator;
    const bytes = try uib.write(gpa, model);
    defer gpa.free(bytes);
    try std.testing.expectEqualDeep(model, try uib.read(gpa, b.arena.allocator(), bytes));
}

test "then and reduced name only clips that play on their own" {
    var bad = try bakeSource(
        \\.{ .name = "Hud", .kind = .screen,
        \\  .root = .{ .name = "Root", .children = .{.{ .name = "R1", .children = .{.{ .name = "Label" }} }} },
        \\  .clips = .{
        \\    .pop = .{ .length = 0.5, .tracks = .{.{ "Label", .alpha, .{.{ .to = 0 }} }} },
        \\    .rows = .{ .length = 1, .then = "pop", .uses = .{.{ .clip = "pop", .on = "R1" }} },
        \\  },
        \\}
    );
    defer bad.deinit();
    try std.testing.expect(bad.model == null);
    try std.testing.expect(std.mem.indexOf(u8, bad.errors()[0], "'pop' does not play on its own") != null);
}

/// The model of the first test, plus a second document with one clip.
fn forgeBase() !Baked {
    return bakeAll(&.{
        screen(
            \\  .events = .{ "land" },
            \\  .clips = .{
            \\    .pop = .{
            \\      .length = 1,
            \\      .pivots = .{ .Bar = .{ 0.5, 1 }, .@"" = .{ 0.5, 0.5 } },
            \\      .tracks = .{
            \\        .{ "", .rotation, .{.{ .dur = 0.5, .shake = .{ .amount = 3, .hz = 20 } }} },
            \\        .{ "Bar", .scale, .{ .{ .dur = 0.25, .to = 1.5 }, .{ .at = 0.5, .dur = 0.25, .to = 1 } } },
            \\        .{ "Bar", .tint, .{.{ .dur = 0.5, .from = "gold", .to = "#00000080" }} },
            \\        .{ "Bar", .fill_amount, .{.{ .at = 0.5, .to = 0.5 }} },
            \\        .{ "Box", .visible, .{.{ .to = false }} },
            \\      },
            \\      .keys = .{ .{ .at = 0.1, .event = "land", .burst = "Sparks" }, .{ .at = 0.5, .event = "land" } },
            \\    },
            \\    .calm = .{ .length = 1 },
            \\  },
        ),
        \\.{ .name = "Zed", .kind = .component, .root = .{ .name = "Z" }, .clips = .{ .z = .{ .length = 1 } } }
    });
}

test "the reader rejects forged clip records" {
    const gpa = std.testing.allocator;
    var base = try forgeBase();
    defer base.deinit();
    for (base.errors()) |message| std.debug.print("{s}\n", .{message});
    const good = base.model.?;
    const a = base.arena.allocator();
    {
        const bytes = try uib.write(gpa, good);
        defer gpa.free(bytes);
        _ = try uib.read(gpa, a, bytes);
    }
    // pop's tracks: 0 Root rotation (shake), 1 Bar scale (tweens at 0 and 0.5), 2 Bar tint, 3 Bar fill_amount, 4 Box
    // visible. Blocks: 0 shake, 1 and 2 scale, 3 tint, 4 fill, 5 visible.
    const Forge = struct {
        clips: []uib.Clip,
        tracks: []uib.Track,
        blocks: []uib.Block,
        keys: []uib.ClipKey,
        pivots: []uib.Pivot,
    };
    const cases = [_]*const fn (Forge) void{
        struct { // unsorted tracks
            fn f(m: Forge) void {
                std.mem.swap(uib.Track, &m.tracks[0], &m.tracks[1]);
            }
        }.f,
        struct { // a duplicate track
            fn f(m: Forge) void {
                m.tracks[2].target = .scale;
            }
        }.f,
        struct { // two tracks of one node write one value
            fn f(m: Forge) void {
                m.tracks[2].target = .scale_y;
            }
        }.f,
        struct { // node outside the instance
            fn f(m: Forge) void {
                m.tracks[4].node = 1000;
            }
        }.f,
        struct { // then into another document
            fn f(m: Forge) void {
                m.clips[0].then = 2;
            }
        }.f,
        struct { // reduced names its own clip
            fn f(m: Forge) void {
                m.clips[0].reduced = 0;
            }
        }.f,
        struct { // overlapping tweens
            fn f(m: Forge) void {
                m.blocks[2].start = 0.1;
            }
        }.f,
        struct { // param set
            fn f(m: Forge) void {
                m.tracks[0].param = 1;
            }
        }.f,
        struct { // capture on a later tween
            fn f(m: Forge) void {
                m.blocks[2].capture = true;
            }
        }.f,
        struct { // an oscillation with an ease
            fn f(m: Forge) void {
                m.blocks[0].ease = .linear;
            }
        }.f,
        struct { // unsorted keys
            fn f(m: Forge) void {
                m.keys[0].time = 0.9;
            }
        }.f,
        struct { // unsorted pivots
            fn f(m: Forge) void {
                std.mem.swap(uib.Pivot, &m.pivots[0], &m.pivots[1]);
            }
        }.f,
        struct { // a gap between ranges
            fn f(m: Forge) void {
                m.tracks[1].blocks.start += 1;
                m.tracks[1].blocks.len -= 1;
            }
        }.f,
        struct { // tint channel above 1
            fn f(m: Forge) void {
                m.blocks[3].to[0] = 2;
            }
        }.f,
        struct { // visible neither 0 nor 1
            fn f(m: Forge) void {
                m.blocks[5].to[0] = 0.5;
                m.blocks[5].from[0] = 0.5;
            }
        }.f,
        struct { // parent_axes neither 0 nor 1
            fn f(m: Forge) void {
                m.tracks[4].target = .parent_axes;
                m.blocks[5].to[0] = 0.5;
                m.blocks[5].from[0] = 0.5;
            }
        }.f,
        struct { // parent_axes as a tween with a duration
            fn f(m: Forge) void {
                m.tracks[4].target = .parent_axes;
                m.blocks[5].duration = 0.5;
            }
        }.f,
        struct { // squash of zero
            fn f(m: Forge) void {
                m.tracks[1].target = .squash;
                m.blocks[1].to[0] = 0;
            }
        }.f,
        struct { // non-finite hz
            fn f(m: Forge) void {
                m.blocks[0].hz = std.math.inf(f32);
            }
        }.f,
        struct { // non-finite pivot
            fn f(m: Forge) void {
                m.pivots[0].pivot[0] = std.math.nan(f32);
            }
        }.f,
        struct { // fill_amount on a node without a fill
            fn f(m: Forge) void {
                m.tracks[3].node = 5;
            }
        }.f,
        struct { // burst on a node without particles
            fn f(m: Forge) void {
                m.keys[0].burst = 4;
            }
        }.f,
        struct { // infinite length
            fn f(m: Forge) void {
                m.clips[0].length = std.math.inf(f32);
            }
        }.f,
    };
    for (cases, 0..) |forge, i| {
        var model = good;
        const m: Forge = .{
            .clips = try a.dupe(uib.Clip, good.clips),
            .tracks = try a.dupe(uib.Track, good.tracks),
            .blocks = try a.dupe(uib.Block, good.blocks),
            .keys = try a.dupe(uib.ClipKey, good.clip_keys),
            .pivots = try a.dupe(uib.Pivot, good.pivots),
        };
        forge(m);
        model.clips = m.clips;
        model.tracks = m.tracks;
        model.blocks = m.blocks;
        model.clip_keys = m.keys;
        model.pivots = m.pivots;
        // The compact block records follow the tracks, so a model whose tracks do not tile the blocks in order, or whose
        // blocks have values past their track's lanes, cannot be written at all.
        const bytes = uib.write(gpa, model) catch |err| {
            try std.testing.expectEqual(error.InvalidModel, err);
            continue;
        };
        defer gpa.free(bytes);
        _ = uib.read(gpa, a, bytes) catch |err| {
            try std.testing.expectEqual(error.BadUiBinary, err);
            continue;
        };
        std.debug.print("forged case {d} was accepted\n", .{i});
        return error.TestUnexpectedResult;
    }
}
