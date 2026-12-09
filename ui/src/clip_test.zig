const std = @import("std");
const zon = @import("zon.zig");
const bake = @import("bake.zig");
const uib = @import("uib.zig");

const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x18";

/// A screen whose nodes the clip sources below animate: Root (0), Row (1) with A (2) and B (3), Bar (4) with a fill,
/// Sparks (5) with particles that wait for a burst, Box (6) with a pixel width.
fn screen(comptime clips: []const u8) [:0]const u8 {
    return
    \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "Row", .children = .{ .{ .name = "A" }, .{ .name = "B" } } },
    \\    .{ .name = "Bar", .sprite = .{ .tex = "sheet.png" }, .fill = .{ .kind = .from_start } },
    \\    .{ .name = "Sparks", .particles = .{ .effect = "sparks", .play = false } },
    \\    .{ .name = "Box", .size = .{ .w = 40, .h = .{ .percent = 50 } } },
    \\  } },
    \\
    ++ clips ++ "\n}";
}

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
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out: Baked = .{ .arena = .init(gpa), .diag = undefined, .model = null };
    errdefer out.arena.deinit();
    out.diag = .{ .arena = out.arena.allocator() };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = png });
    const palette = try bake.readPalette(&out.diag, "palette.json", "{\"gold\":\"ffcc00\"}");
    const doc = zon.parse(gpa, "Hud.ui.zon", source, &out.diag) catch |err| switch (err) {
        error.ParseZon => return out,
        else => return err,
    };
    out.model = bake.build(gpa, &out.diag, io, tmp.dir, &.{.{ .path = "Hud.ui.zon", .document = doc }}, palette) catch |err| switch (err) {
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
        .{ ".clips = .{ .a = .{ .length = 1, .then = \"b\" } }", "then names no clip 'b'" },
        .{ ".clips = .{ .a = .{ .length = 1, .loop = true, .then = \"b\" }, .b = .{ .length = 1 } }", "loops, so it has no then" },
        .{ ".clips = .{ .a = .{ .length = 1, .reduced = \"b\" }, .b = .{ .length = 1, .reduced = \"a\" } }", "has a reduced variant of its own" },
        .{ ".clips = .{ .a = .{ .length = 1, .marks = .{ .x = \"y\", .y = \"x\" } } }", "mark 'x' is defined through itself" },
        .{ ".clips = .{ .a = .{ .length = 1, .marks = .{ .x = \"z\" } } }", "no mark 'z'" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"Nope\", .alpha, .{.{ .to = 1 }} }} } }", "no node 'Nope'" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{.{ .at = 0.5, .dur = 1, .to = 1 }} }} } }", "clip 'a', track '' .alpha, block 0: runs from 0.5 to 1.5 s" },
        .{ ".clips = .{ .a = .{ .length = 1, .tracks = .{.{ \"\", .alpha, .{ .{ .dur = 0.5, .to = 1 }, .{ .at = 0.25, .to = 2 } } }} } }", "block 1: overlaps the tween of clip 'a', track '' .alpha, block 0" },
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
        .{ ".clips = .{ .a = .{ .length = 1 }, .b = .{ .length = 1, .uses = .{.{ .clip = \"a\", .on = .{ \"Row/A\", \"Row/B\" }, .stagger = 0.5 }} } }", "runs from 0 to 1.5 s" },
        .{ ".clips = .{ .a = .{ .length = 1 }, .b = .{ .length = 1, .uses = .{.{ .clip = \"a\", .on = \"Row/A\", .stagger = 0.5 }} } }", "stagger needs a list of nodes" },
        .{ ".clips = .{ .a = .{ .length = 1, .keys = .{.{ .event = \"boom\" }} } }", "no event 'boom'" },
        .{ ".events = .{ \"boom\" }, .clips = .{ .a = .{ .length = 1, .keys = .{.{ .event = \"boom\", .burst = \"Row\" }} } }", "needs .particles with .play = false" },
        .{ ".events = .{ \"boom\", \"boom\" }", "duplicate event 'boom'" },
        .{ ".curves = .{ .c = .{ .{ .time = 1, .value = 0 }, .{ .time = 0, .value = 1 } } }", "strictly increasing times" },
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
        // Every case is on line 8 of the screen source, and points inside it, never at the file's start.
        for (b.errors()) |message| if (!std.mem.startsWith(u8, message, "Hud.ui.zon:8:")) {
            std.debug.print("not on line 8: {s}\n", .{message});
            return error.TestUnexpectedResult;
        };
    }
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
