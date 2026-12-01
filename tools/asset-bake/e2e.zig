//! End-to-end proof of the incremental bake, through the real `gk-asset-bake` executable.
//!
//!   asset-bake-e2e BAKER FIXTURE WORKDIR [--ui-bake EXE --overlay DIR [--glyph-bake EXE]]
//!
//! Copies FIXTURE into WORKDIR (and DIR over it: the UI bundle, which needs `ui-bake` from the UI package), then: bakes (everything
//! baked), bakes again (nothing to do), changes one file (only it rebakes), deletes a source (its output goes away),
//! bakes from scratch into a second directory (byte-identical), and checks `--check` and the error reports.
//! Exits non-zero with the failing expectation; prints each run's output so a log shows the proof.

const std = @import("std");
const assets = @import("gk_assets");
const gk_mesh = @import("gk_mesh");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Run = struct { code: u8, out: []const u8, err: []const u8 };

const Ctx = struct {
    a: Allocator,
    io: Io,
    baker: []const u8,
    work: []const u8,
    ui_bake: ?[]const u8,
    glyph_bake: ?[]const u8 = null,
    fixture: []const u8 = "",

    fn path(c: Ctx, rel: []const u8) []const u8 {
        return std.fs.path.join(c.a, &.{ c.work, rel }) catch @panic("oom");
    }

    fn bake(c: Ctx, out_rel: []const u8, extra: []const []const u8) !Run {
        return c.bakeFrom("src", out_rel, "cache", extra);
    }

    fn bakeFrom(c: Ctx, src_rel: []const u8, out_rel: []const u8, cache_rel: []const u8, extra: []const []const u8) !Run {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.a, &.{ c.baker, c.path(src_rel), c.path(out_rel), "--cache", c.path(cache_rel) });
        if (c.ui_bake) |ui| try argv.appendSlice(c.a, &.{ "--ui-bake", ui });
        if (c.glyph_bake) |g| try argv.appendSlice(c.a, &.{ "--glyph-bake", g });
        try argv.appendSlice(c.a, extra);
        const r = try std.process.run(c.a, c.io, .{ .argv = argv.items });
        const code: u8 = switch (r.term) {
            .exited => |x| x,
            else => 255,
        };
        std.debug.print("$ gk-asset-bake src {s} {s}\n{s}{s}  -> exit {d}\n\n", .{ out_rel, std.mem.join(c.a, " ", extra) catch "", r.stdout, r.stderr, code });
        return .{ .code = code, .out = r.stdout, .err = r.stderr };
    }

    fn read(c: Ctx, rel: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(c.io, c.path(rel), c.a, .limited(1 << 28));
    }

    fn write(c: Ctx, rel: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = c.path(rel), .data = data });
    }

    fn exists(c: Ctx, rel: []const u8) bool {
        Io.Dir.cwd().access(c.io, c.path(rel), .{}) catch return false;
        return true;
    }

    fn remove(c: Ctx, rel: []const u8) !void {
        try Io.Dir.cwd().deleteFile(c.io, c.path(rel));
    }
};

fn expect(ok: bool, comptime fmt: []const u8, args: anytype) !void {
    if (!ok) {
        std.debug.print("FAILED: " ++ fmt ++ "\n", args);
        return error.ExpectationFailed;
    }
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4) return error.Usage;
    var ui_bake: ?[]const u8 = null;
    var overlay: ?[]const u8 = null;
    var glyph_bake: ?[]const u8 = null;
    var i: usize = 4;
    while (i + 1 < args.len) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--ui-bake")) ui_bake = args[i + 1] else if (std.mem.eql(u8, args[i], "--overlay")) overlay = args[i + 1] else if (std.mem.eql(u8, args[i], "--glyph-bake")) glyph_bake = args[i + 1] else return error.Usage;
    }
    const io = init.io;
    const c: Ctx = .{ .a = a, .io = io, .baker = args[1], .fixture = args[2], .work = args[3], .ui_bake = ui_bake, .glyph_bake = glyph_bake };
    const cwd = Io.Dir.cwd();

    cwd.deleteTree(io, c.work) catch {};
    try cwd.createDirPath(io, c.work);
    try copyTree(a, io, args[2], c.path("src"));
    if (overlay) |dir| try copyTree(a, io, dir, c.path("src"));
    const total: u32 = if (overlay == null) 16 else 17;

    // 1. First run bakes every asset.
    const first = try c.bake("out", &.{"--verbose"});
    try expect(first.code == 0, "first bake exit {d}", .{first.code});
    try expect(has(first.out, try std.fmt.allocPrint(a, "{d} assets, 2 packs: {d} baked, 0 cached", .{ total, total })), "first run should bake all {d}", .{total});
    const main_pack_1 = try c.read("out/main.gkpack");
    const boot_pack_1 = try c.read("out/boot.gkpack");
    const ids_1 = try c.read("out/assets.zig");

    // The packs parse, verify, and hold what the layout says.
    try checkPacks(a, main_pack_1, boot_pack_1, ids_1);

    // 2. Nothing changed: nothing is baked, read or written.
    const second = try c.bake("out", &.{});
    try expect(second.code == 0 and has(second.out, "up to date") and has(second.out, "nothing to do"), "second run should be a no-op", .{});
    try expect(std.mem.eql(u8, main_pack_1, try c.read("out/main.gkpack")), "no-op run rewrote main.gkpack", .{});

    // 3. One file changes: only that asset is baked again.
    try c.write("src/audio/click.ogg", "OggS\x00\x02fixture-click-changed");
    const third = try c.bake("out", &.{"--verbose"});
    try expect(third.code == 0, "third bake exit {d}", .{third.code});
    try expect(has(third.out, "  baked  audio/click.ogg (audio)"), "changed file should rebake", .{});
    try expect(has(third.out, try std.fmt.allocPrint(a, "1 baked, {d} cached", .{total - 1})), "only one asset should rebake", .{});
    try expect(count(third.out, "  baked ") == 1, "exactly one asset line says baked", .{});
    try expect(!std.mem.eql(u8, boot_pack_1, try c.read("out/boot.gkpack")), "boot.gkpack should change", .{});
    try expect(std.mem.eql(u8, main_pack_1, try c.read("out/main.gkpack")), "main.gkpack should not change", .{});

    // A settings-only change rebakes just that asset too.
    try c.write("src/audio/click.ogg.import.zon", ".{ .stream = true }\n");
    const settings_run = try c.bake("out", &.{"--verbose"});
    try expect(settings_run.code == 0 and count(settings_run.out, "  baked ") == 1 and has(settings_run.out, "audio/click.ogg"), "a sidecar edit rebakes only its asset", .{});

    // 3a. A glTF names an external buffer: it is an input of the mesh it feeds, though it is not an asset itself.
    {
        var bin = try c.read("src/models/cube.bin");
        bin[0] ^= 1;
        try c.write("src/models/cube.bin", bin);
        const buf_run = try c.bake("out", &.{"--verbose"});
        try expect(buf_run.code == 0 and count(buf_run.out, "  baked ") == 1 and has(buf_run.out, "  baked  models/cube.gltf (mesh)"), "an edited glTF buffer rebakes only its mesh", .{});
        // Rewriting a file with the same bytes changes nothing.
        const tex = try c.read("src/textures/hero.png");
        try c.write("src/textures/hero.png", tex);
        const settled_mesh = try c.bake("out", &.{});
        try expect(settled_mesh.code == 0 and has(settled_mesh.out, "up to date"), "meshes with recorded buffers settle to a no-op", .{});
    }

    // 3b. A UI bundle depends on files outside its folder (here its palette, through `../`): changing one rebakes it,
    // and a broken one is reported instead of "up to date".
    if (overlay != null) {
        try c.write("src/ui/palette.json", "{\"gold\": \"#FFD701\"}\n");
        const palette_run = try c.bake("out", &.{"--verbose"});
        try expect(palette_run.code == 0 and has(palette_run.out, "  baked  ui/menu.ui (ui)") and count(palette_run.out, "  baked ") == 1, "a palette outside the .ui folder rebakes the bundle", .{});
        try c.write("src/ui/palette.json", "NOT JSON {{{\n");
        const broken = try c.bake("out", &.{});
        try expect(broken.code == 1 and has(broken.err, "palette.json"), "a broken palette is reported, not 'up to date'", .{});
        try c.write("src/ui/palette.json", "{\"gold\": \"#FFD700\"}\n");
        const restored = try c.bake("out", &.{"--verbose"});
        try expect(restored.code == 0 and has(restored.out, "  baked  ui/menu.ui (ui)"), "a repaired palette bakes again", .{});
        const settled = try c.bake("out", &.{});
        try expect(settled.code == 0 and has(settled.out, "up to date"), "UI bundles with recorded dependencies settle to a no-op", .{});
    }

    // 3b'. The build system bakes a new snapshot directory whenever a source changes, all sharing one cache: a dependency
    // edit made in the second snapshot must rebake the bundle, not serve what the first snapshot's files produced.
    if (overlay != null) {
        try copyTree(a, io, c.path("src"), c.path("snap1"));
        try copyTree(a, io, c.path("src"), c.path("snap2"));
        const first_snap = try c.bakeFrom("snap1", "snap-out", "snap-cache", &.{"--verbose"});
        try expect(first_snap.code == 0 and has(first_snap.out, "  baked  ui/menu.ui (ui)"), "the first snapshot bakes the bundle", .{});
        const second_snap = try c.bakeFrom("snap2", "snap-out2", "snap-cache", &.{"--verbose"});
        try expect(second_snap.code == 0 and count(second_snap.out, "  baked ") == 0, "an identical snapshot is served from the cache", .{});
        try c.write("snap2/ui/palette.json", "{\"gold\": \"#FFD702\"}\n");
        const edited_snap = try c.bakeFrom("snap2", "snap-out2", "snap-cache", &.{"--verbose"});
        try expect(edited_snap.code == 0 and has(edited_snap.out, "  baked  ui/menu.ui (ui)"), "a palette edit in another snapshot directory rebakes the bundle", .{});
    }

    // 3c. Bakes that share one cache take turns: four at once, several rounds, no failures and identical outputs.
    try concurrent(c);

    // 3d. Glyph atlases: one virtual asset and pack per locale; a cell edited in one locale rebakes only its atlas.
    if (overlay != null and glyph_bake != null) try glyphCases(c, total);

    // 4. A deleted source removes its outputs.
    try expect(c.exists("out/gen/sprite_set_hero.zig"), "sprite set generated source exists before the delete", .{});
    try cwd.deleteTree(io, c.path("src/sprites"));
    const fourth = try c.bake("out", &.{});
    try expect(fourth.code == 0 and has(fourth.out, "removed 1"), "deleting the sprite set should remove its generated file", .{});
    try expect(!c.exists("out/gen/sprite_set_hero.zig"), "stale generated file survived", .{});
    const main_pack_4 = try c.read("out/main.gkpack");
    const pack4 = try assets.Pack.parse(try alignedCopy(a, main_pack_4));
    try expect(pack4.find(assets.idOfPath("sprites/hero.sprites")) == null, "deleted sprite set is still in the pack", .{});

    // 5. A bake from scratch is byte-identical to the incremental result.
    const fresh = try c.bake("fresh", &.{ "--cache", c.path("cache-fresh") });
    try expect(fresh.code == 0, "fresh bake exit", .{});
    inline for (.{ "main.gkpack", "boot.gkpack", "assets.zig", "asset-bake.outputs" }) |name| {
        try expect(std.mem.eql(u8, try c.read("out/" ++ name), try c.read("fresh/" ++ name)), "{s} differs between incremental and fresh bakes", .{name});
    }

    // 6. --check changes nothing and says whether the outputs are current.
    const check_ok = try c.bake("out", &.{"--check"});
    try expect(check_ok.code == 0 and has(check_ok.out, "up to date"), "--check on current outputs exits 0", .{});
    try c.write("src/data/blob.bin", "changed blob\n");
    const check_old = try c.bake("out", &.{"--check"});
    try expect(check_old.code == 2 and has(check_old.out, "out of date"), "--check on stale outputs exits 2", .{});
    try expect(!std.mem.eql(u8, "changed blob\n", ""), "unreachable", .{});
    const check_again = try c.bake("out", &.{"--check"});
    try expect(check_again.code == 2, "--check wrote nothing, so it is still out of date", .{});

    // 7. Errors name the file and the reason, and nothing is written.
    const before = try c.read("out/main.gkpack");
    try c.write("src/textures/stray.xyz", "?");
    const unknown = try c.bake("out", &.{});
    try expect(unknown.code == 1 and has(unknown.err, "textures/stray.xyz: error: unknown asset kind"), "unknown extension error", .{});
    try c.remove("src/textures/stray.xyz");
    try c.write("src/textures/bad.png.import.zon", ".{ .bogus = 1 }\n");
    try c.write("src/textures/bad.png", try c.read("src/textures/hero.png"));
    const unknown_key = try c.bake("out", &.{});
    try expect(unknown_key.code == 1 and has(unknown_key.err, "bad.png.import.zon"), "unknown settings key names the sidecar", .{});
    try c.remove("src/textures/bad.png.import.zon");
    try c.write("src/textures/hero.jpg", try c.read("src/textures/photo.jpg"));
    try c.write("src/textures/hero.jpg.import.zon", ".{ .astc = .none }\n");
    const clash = try c.bake("out", &.{});
    try expect(clash.code == 1 and has(clash.err, "generated name 'hero'"), "name collision is an error", .{});
    try expect(std.mem.eql(u8, before, try c.read("out/main.gkpack")), "a failed bake changed an output", .{});
    try c.remove("src/textures/hero.jpg");
    try c.remove("src/textures/hero.jpg.import.zon");
    // A mesh whose texture is not in the root, and one with a required extension the baker lacks, are reported by name.
    const cube_text = try c.read("src/models/cube.gltf");
    try c.write("src/models/missing.gltf", try std.mem.replaceOwned(u8, a, cube_text, "../textures/hero.png", "../textures/absent.png"));
    const missing_tex = try c.bake("out", &.{});
    try expect(missing_tex.code == 1 and has(missing_tex.err, "models/missing.gltf: error:") and has(missing_tex.err, "absent.png"), "a missing texture names the glTF and the image", .{});
    try c.write("src/models/missing.gltf", try std.mem.replaceOwned(u8, a, cube_text, "\"asset\": {", "\"extensionsRequired\": [\"KHR_draco_mesh_compression\"], \"extensionsUsed\": [\"KHR_draco_mesh_compression\"], \"asset\": {"));
    const bad_ext = try c.bake("out", &.{});
    try expect(bad_ext.code == 1 and has(bad_ext.err, "KHR_draco_mesh_compression"), "an unsupported required extension is an error", .{});
    try c.remove("src/models/missing.gltf");
    try meshCases(c);
    try c.write("src/textures/orphan.png.import.zon", ".{}\n");
    const orphan = try c.bake("out", &.{});
    try expect(orphan.code == 1 and has(orphan.err, "orphan.png.import.zon: error: settings for 'orphan.png', which does not exist"), "orphan sidecar error", .{});
    std.debug.print("asset-bake e2e: all checks passed\n", .{});
}

fn concurrent(c: Ctx) !void {
    const cwd = Io.Dir.cwd();
    const procs = 4;
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        var children: [procs]std.process.Child = undefined;
        var outs: [procs][]const u8 = undefined;
        for (&children, 0..) |*child, n| {
            outs[n] = try std.fmt.allocPrint(c.a, "shared-out-{d}", .{n});
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(c.a, &.{ c.baker, c.path("src"), c.path(outs[n]), "--cache", c.path("shared-cache") });
            if (c.ui_bake) |ui| try argv.appendSlice(c.a, &.{ "--ui-bake", ui });
            if (c.glyph_bake) |g| try argv.appendSlice(c.a, &.{ "--glyph-bake", g });
            child.* = try std.process.spawn(c.io, .{ .argv = argv.items, .stdout = .ignore, .stderr = .inherit });
        }
        for (&children, 0..) |*child, n| {
            const term = try child.wait(c.io);
            try expect(term == .exited and term.exited == 0, "concurrent bake {d} in round {d} failed", .{ n, round });
        }
        // Start the next round from a different state: drop the first output so it is rebuilt from the cache.
        if (round == 1) try cwd.deleteTree(c.io, c.path(outs[0]));
    }
    const reference = try c.read("shared-out-0/main.gkpack");
    for (1..procs) |n| {
        const name = try std.fmt.allocPrint(c.a, "shared-out-{d}/main.gkpack", .{n});
        try expect(std.mem.eql(u8, reference, try c.read(name)), "concurrent bakes produced different packs", .{});
    }
    std.debug.print("4 concurrent bakes x 4 rounds sharing one cache: all succeeded, identical packs\n\n", .{});
}

fn glyphCases(c: Ctx, total: u32) !void {
    const locales = [_][]const u8{ "en", "ja", "pseudo", "vi-VN" };
    try c.write("src/ui/menu.ui.import.zon", ".{ .verify = false, .palette = \"../palette.json\", .glyphs = .{ .loc = \"loc/ui.loc\", .page_size = 512 } }\n");
    const first = try c.bake("out", &.{"--verbose"});
    try expect(first.code == 0, "glyph bake exit {d}", .{first.code});
    try expect(has(first.out, try std.fmt.allocPrint(c.a, "{d} assets, {d} packs", .{ total + locales.len, 2 + locales.len })), "one glyph atlas asset and pack per locale", .{});
    // The bundle's settings changed too, so it rebakes with its four atlases.
    try expect(count(first.out, "  baked ") == 1 + locales.len and has(first.out, "  baked  ui/menu.ui (ui)"), "the bundle and its atlases bake", .{});
    const ui_id = assets.idOfPath("ui/menu.ui");
    for (locales) |code| {
        try expect(has(first.out, try std.fmt.allocPrint(c.a, "  baked  ui/menu.ui#glyphs/{s} (glyph_atlas)", .{code})), "atlas {s} bakes", .{code});
        const bytes = try alignedCopy(c.a, try c.read(try std.fmt.allocPrint(c.a, "out/glyphs-{s}.gkpack", .{code})));
        const pack = try assets.Pack.parse(bytes);
        try pack.verify();
        const entry = pack.findKind(assets.glyphAtlasId(ui_id, code), .glyph_atlas) orelse return expect(false, "glyphs-{s}.gkpack lacks its atlas", .{code});
        try expect(std.mem.startsWith(u8, entry.payload, "GKGA"), "the {s} atlas is a GKGA blob", .{code});
        // The locale code is a u16 length and the bytes at the header's offset 56.
        const at = std.mem.readInt(u32, entry.payload[56..60], .little);
        const len = std.mem.readInt(u16, entry.payload[at..][0..2], .little);
        try expect(std.mem.eql(u8, entry.payload[at + 2 ..][0..len], code), "the {s} atlas names its locale", .{code});
    }
    const settled = try c.bake("out", &.{});
    try expect(settled.code == 0 and has(settled.out, "up to date"), "glyph atlases settle to a no-op", .{});

    // One Japanese cell changes: the catalog and the ja atlas rebake, every other atlas stays cached and byte-identical.
    const en_before = try c.read("out/glyphs-en.gkpack");
    const ja_before = try c.read("out/glyphs-ja.gkpack");
    const csv = try c.read("src/loc/ui.loc/UI.csv");
    try c.write("src/loc/ui.loc/UI.csv", try std.mem.replaceOwned(u8, c.a, csv, "Chơi,プレイ", "Chơi,遊ぶ"));
    const edit = try c.bake("out", &.{"--verbose"});
    try expect(edit.code == 0 and count(edit.out, "  baked ") == 2 and has(edit.out, "  baked  loc/ui.loc (loc)") and
        has(edit.out, "  baked  ui/menu.ui#glyphs/ja (glyph_atlas)"), "a ja cell rebakes only the catalog and the ja atlas", .{});
    try expect(std.mem.eql(u8, en_before, try c.read("out/glyphs-en.gkpack")), "glyphs-en.gkpack changed", .{});
    try expect(!std.mem.eql(u8, ja_before, try c.read("out/glyphs-ja.gkpack")), "glyphs-ja.gkpack should change", .{});
    const check = try c.bake("out", &.{"--check"});
    try expect(check.code == 0 and has(check.out, "up to date"), "--check is clean after the glyph bake", .{});

    // A fresh bake reproduces every atlas pack byte for byte.
    const fresh = try c.bake("glyph-fresh", &.{ "--cache", c.path("glyph-fresh-cache") });
    try expect(fresh.code == 0, "fresh glyph bake exit {d}", .{fresh.code});
    for (locales) |code| {
        const name = try std.fmt.allocPrint(c.a, "glyphs-{s}.gkpack", .{code});
        const a_bytes = try c.read(try std.fmt.allocPrint(c.a, "out/{s}", .{name}));
        const b_bytes = try c.read(try std.fmt.allocPrint(c.a, "glyph-fresh/{s}", .{name}));
        try expect(std.mem.eql(u8, a_bytes, b_bytes), "{s} differs between incremental and fresh bakes", .{name});
    }

    // The bundle's fonts.zon names a font absent beside it, so the bake used GabKit's bundled copy and recorded the path
    // it probed: the font appearing there rebakes every atlas (same bytes, same packs), then settles again.
    try expect(has(first.err, "warning: not found; using GabKit's bundled 'NotoSans.ttf.zst'"), "the fallback warns", .{});
    const bundled = try std.fs.path.join(c.a, &.{ c.fixture, "../../../ui/src/text/bundled/NotoSans.ttf.zst" });
    const font = try Io.Dir.cwd().readFileAlloc(c.io, bundled, c.a, .limited(64 << 20));
    const en_settled = try c.read("out/glyphs-en.gkpack");
    try c.write("src/ui/menu.ui/NotoSans.ttf.zst", font);
    const appeared = try c.bake("out", &.{"--verbose"});
    try expect(appeared.code == 0 and !has(appeared.err, "using GabKit's bundled"), "the probed font is used once it exists", .{});
    for (locales) |code| try expect(has(appeared.out, try std.fmt.allocPrint(c.a, "  baked  ui/menu.ui#glyphs/{s} (glyph_atlas)", .{code})), "atlas {s} rebakes when its probed font appears", .{code});
    try expect(std.mem.eql(u8, en_settled, try c.read("out/glyphs-en.gkpack")), "the same font bytes bake the same en pack", .{});
    const resettled = try c.bake("out", &.{});
    try expect(resettled.code == 0 and has(resettled.out, "up to date"), "glyph atlases settle again once the font exists", .{});

    // `.strict` / `.strict_locales`: the fixture's ja strings need characters the font lacks, so ja warns by default (above) and an
    // atlas made strict fails the bake with the same text as an error. The setting is part of the atlas key.
    const sidecar_head = ".{ .verify = false, .palette = \"../palette.json\", .glyphs = .{ .loc = \"loc/ui.loc\", .page_size = 512, ";
    try c.write("src/ui/menu.ui.import.zon", sidecar_head ++ ".strict_locales = .{ \"en\", \"vi-VN\" } } }\n");
    const lenient_ja = try c.bake("out", &.{"--verbose"});
    try expect(lenient_ja.code == 0, "strict en and vi-VN with a lenient ja bake exit {d}", .{lenient_ja.code});
    try expect(has(lenient_ja.out, "  baked  ui/menu.ui#glyphs/en (glyph_atlas)") and has(lenient_ja.out, "  baked  ui/menu.ui#glyphs/vi-VN (glyph_atlas)"), "making an atlas strict rebakes it", .{});
    try expect(!has(lenient_ja.out, "  baked  ui/menu.ui#glyphs/ja (glyph_atlas)"), "the lenient ja atlas stays cached", .{});
    try c.write("src/ui/menu.ui.import.zon", sidecar_head ++ ".strict_locales = .{ \"ja\" } } }\n");
    const strict_ja = try c.bake("out-strict", &.{"--verbose"});
    try expect(strict_ja.code != 0, "a strict ja atlas fails the bake", .{});
    try expect(has(strict_ja.err, "ui/menu.ui#glyphs/ja: error: ") and has(strict_ja.err, "characters no font of style"), "the strict failure is the uncovered-character diagnostic as an error", .{});
    try expect(!has(strict_ja.err, "glyphs/en: error") and !has(strict_ja.err, "glyphs/vi-VN: error"), "only the strict locale fails", .{});
    try c.write("src/ui/menu.ui.import.zon", sidecar_head ++ ".strict = true } }\n");
    const strict_all = try c.bake("out-strict", &.{});
    try expect(strict_all.code != 0 and has(strict_all.err, "ui/menu.ui#glyphs/ja: error: "), "`.strict = true` fails on ja too", .{});
    try c.write("src/ui/menu.ui.import.zon", sidecar_head ++ ".strict_locales = .{ \"xx\" } } }\n");
    const typo = try c.bake("out-strict", &.{});
    try expect(typo.code != 0 and has(typo.err, "`.glyphs.strict_locales` names 'xx'"), "a strict locale the bundle does not bake is an error", .{});
    try c.write("src/ui/menu.ui.import.zon", ".{ .verify = false, .palette = \"../palette.json\", .glyphs = .{ .loc = \"loc/ui.loc\", .page_size = 512 } }\n");
    const lenient = try c.bake("out", &.{});
    try expect(lenient.code == 0, "the lenient sidecar bakes again, exit {d}", .{lenient.code});
    std.debug.print("glyph atlases: strict locales fail on an uncovered character and rebake when made strict\n\n", .{});
    std.debug.print("glyph atlases: one pack per locale, a ja edit rebakes only ja, fresh bake identical, a probed font rebakes\n\n", .{});
}

fn alignedCopy(a: Allocator, bytes: []const u8) ![]align(assets.alignment) u8 {
    const out = try a.alignedAlloc(u8, .@"16", bytes.len);
    @memcpy(out, bytes);
    return out;
}

fn count(text: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (std.mem.find(u8, text[at..], needle)) |i| {
        n += 1;
        at += i + needle.len;
    }
    return n;
}

fn checkPacks(a: Allocator, main_bytes: []const u8, boot_bytes: []const u8, ids: []const u8) !void {
    const main_pack = try assets.Pack.parse(try alignedCopy(a, main_bytes));
    const boot_pack = try assets.Pack.parse(try alignedCopy(a, boot_bytes));
    try main_pack.verify();
    try boot_pack.verify();
    const expect_main = [_]struct { []const u8, assets.Kind }{
        .{ "textures/hero.png", .texture },
        .{ "textures/icon.png", .texture },
        .{ "textures/photo.jpg", .texture },
        .{ "fonts/test.ttf", .font },
        .{ "fx/hit_spark.fx.zon", .particles },
        .{ "config/factions.table.json", .config_table },
        .{ "config/units.table.json", .config_table },
        .{ "config/balance.constants.json", .config_constants },
        .{ "sprites/hero.sprites", .sprite_set },
        .{ "loc/ui.loc", .loc },
    };
    for (expect_main) |e| {
        const found = main_pack.findKind(assets.idOfPath(e[0]), e[1]);
        try expect(found != null, "main.gkpack lacks {s}", .{e[0]});
    }
    const expect_boot = [_]struct { []const u8, assets.Kind }{
        .{ "audio/click.ogg", .audio },
        .{ "audio/music.ogg", .audio },
        .{ "data/blob.bin", .raw },
    };
    for (expect_boot) |e| try expect(boot_pack.findKind(assets.idOfPath(e[0]), e[1]) != null, "boot.gkpack lacks {s}", .{e[0]});
    // Settings reached the payloads.
    const music = boot_pack.find(assets.idOfPath("audio/music.ogg")).?;
    try expect(music.flags & assets.flag_stream != 0, "music.ogg should carry the stream flag", .{});
    const click = boot_pack.find(assets.idOfPath("audio/click.ogg")).?;
    try expect(click.flags & assets.flag_stream == 0, "click.ogg should not stream", .{});
    const icon = try assets.texture.parse(main_pack.find(assets.idOfPath("textures/icon.png")).?.payload);
    try expect(icon.header.format == .astc and icon.header.width == 16 and icon.header.height == 16, "icon.png: astc, downscaled to 16", .{});
    const hero = try assets.texture.parse(main_pack.find(assets.idOfPath("textures/hero.png")).?.payload);
    try expect(hero.header.format == .png and hero.header.nearest and hero.header.mips and hero.header.premultiplied, "hero.png header", .{});
    const photo = try assets.texture.parse(main_pack.find(assets.idOfPath("textures/photo.jpg")).?.payload);
    try expect(photo.header.format == .jpeg, "photo.jpg is jpeg", .{});
    // Meshes: hierarchy kept, one material per primitive, generated tangents flagged, bounds present.
    const mesh = gk_mesh;
    const cube = try mesh.Mesh.parse(main_pack.find(assets.idOfPath("models/cube.gltf")).?.payload);
    try expect(cube.version == 1, "a static mesh is still GKMS version 1", .{});
    try expect(cube.node_count == 2 and cube.node(1).parent.? == 0 and cube.node(1).mesh.? == 0, "cube.gltf keeps its node hierarchy", .{});
    try expect(cube.image_count == 1 and std.mem.eql(u8, cube.image(0).uri, "textures/hero.png") and cube.material(0).texture(.base_color).srgb and !cube.material(0).texture(.normal).srgb, "cube.gltf's image is root-relative; its base-colour slot is sRGB, the normal slot is not", .{});
    const cp = cube.primitive(0);
    try expect(cp.vertex_count == 24 and cp.index_count == 36 and !cp.index32(), "cube: 24 vertices, 36 u16 indices", .{});
    try expect(cp.flags & mesh.format.prim_generated_tangents != 0 and cp.flags & mesh.format.prim_generated_normals == 0, "cube: tangents generated, normals authored", .{});
    const two = try mesh.Mesh.parse(main_pack.find(assets.idOfPath("models/two_materials.gltf")).?.payload);
    try expect(two.primitive_count == 2 and two.material_count == 2 and two.primitive(0).material.? != two.primitive(1).material.?, "two_materials: two primitives, two materials", .{});
    try expect(two.material(1).alpha_mode == .blend, "two_materials: the second material blends", .{});
    const bare = try mesh.Mesh.parse(main_pack.find(assets.idOfPath("models/bare.glb")).?.payload);
    try expect(bare.primitive(0).flags & mesh.format.prim_generated_normals != 0 and bare.primitive(0).material == null, "bare.glb: normals generated, no material", .{});
    try expect(has(ids, "pub const Mesh = enum(u64)"), "assets.zig has the Mesh enum", .{});
    try expect(has(ids, "pub const Texture = enum(u64)"), "assets.zig has the Texture enum", .{});
    try expect(has(ids, "hero = 0x"), "assets.zig names hero", .{});
}

fn copyTree(a: Allocator, io: Io, from: []const u8, to: []const u8) !void {
    const cwd = Io.Dir.cwd();
    var src = try cwd.openDir(io, from, .{ .iterate = true });
    defer src.close(io);
    try cwd.createDirPath(io, to);
    var dst = try cwd.openDir(io, to, .{});
    defer dst.close(io);
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        switch (e.kind) {
            .directory => try dst.createDirPath(io, e.path),
            .file => {
                if (std.fs.path.dirname(e.path)) |d| try dst.createDirPath(io, d);
                const data = try src.readFileAlloc(io, e.path, a, .limited(1 << 28));
                try dst.writeFile(io, .{ .sub_path = e.path, .data = data });
            },
            else => {},
        }
    }
}

/// Copies `mesh-cases/<name>.gltf` into `models/`, bakes, and expects the error `needle` against that file.
fn meshFails(c: Ctx, name: []const u8, needle: []const u8) !void {
    const a = c.a;
    const rel = try std.fmt.allocPrint(a, "src/models/{s}.gltf", .{name});
    try c.write(rel, try c.read(try std.fmt.allocPrint(a, "src/mesh-cases/{s}.gltf", .{name})));
    defer c.remove(rel) catch {};
    const r = try c.bake("out", &.{});
    const head = try std.fmt.allocPrint(a, "models/{s}.gltf: error:", .{name});
    try expect(r.code == 1 and has(r.err, head) and has(r.err, needle), "{s}: expected exit 1 with '{s}'", .{ name, needle });
}

/// Regression cases for the glTF baker: hostile files are errors that name the asset, never crashes or silent output.
fn meshCases(c: Ctx) !void {
    const a = c.a;
    const io = c.io;
    const cwd = Io.Dir.cwd();
    // The project is clean here: the earlier errors were removed.
    const clean = try c.bake("out", &.{});
    try expect(clean.code == 0, "the project bakes before the mesh cases", .{});

    try meshFails(c, "misalign_f32", "not a multiple of the component size");
    try meshFails(c, "misalign_idx", "not a multiple of the component size");
    try meshFails(c, "no_view_position", "POSITION has no bufferView");
    try meshFails(c, "no_view_indices", "indices have no bufferView");
    try meshFails(c, "shear", "shear");
    try meshFails(c, "projective", "projective");
    try meshFails(c, "nan_uv", "non-finite texture coordinate");
    try meshFails(c, "nan_color", "non-finite vertex colour");

    // Generated tangents follow glTF's convention: B = cross(N, T) * w points along -V (green is the image's top). The
    // quad's V falls as Y rises, so T is +X, B is +Y and w is +1.
    try c.write("src/models/uv_quad.gltf", try c.read("src/mesh-cases/uv_quad.gltf"));
    const quad_bake = try c.bake("out", &.{});
    try expect(quad_bake.code == 0, "uv_quad bakes", .{});
    {
        const pk = try assets.Pack.parse(try alignedCopy(a, try c.read("out/main.gkpack")));
        const m = try gk_mesh.Mesh.parse(pk.find(assets.idOfPath("models/uv_quad.gltf")).?.payload);
        const prim = m.primitive(0);
        try expect(prim.flags & gk_mesh.format.prim_generated_tangents != 0 and prim.vertex_count == 4, "uv_quad: four vertices, tangents generated", .{});
        const verts = m.vertexBytes(0);
        for (0..prim.vertex_count) |k| {
            const at = k * gk_mesh.format.vertex_stride + gk_mesh.format.vertex_tangent_offset;
            var t: [4]f32 = undefined;
            for (&t, 0..) |*x, q| x.* = @as(f32, @floatFromInt(std.mem.readInt(i16, verts[at + q * 2 ..][0..2], .little))) / 32767.0;
            // N = +Z, so cross(N, T) = (-T.y, T.x, 0).
            const b = [2]f32{ -t[1] * t[3], t[0] * t[3] };
            try expect(@abs(t[0] - 1) < 0.01 and @abs(t[1]) < 0.01 and @abs(t[2]) < 0.01 and @abs(b[0]) < 0.01 and @abs(b[1] - 1) < 0.01, "uv_quad vertex {d}: T = +X and B = cross(N, T) * w = +Y (w = {d})", .{ k, t[3] });
        }
    }
    try c.remove("src/models/uv_quad.gltf");

    // Warnings for what is dropped; the bake still succeeds.
    try c.write("src/models/warns.gltf", try c.read("src/mesh-cases/warns.gltf"));
    const warned = try c.bake("out", &.{});
    const text = try std.mem.concat(a, u8, &.{ warned.out, warned.err });
    try expect(warned.code == 0 and has(text, "animations are ignored") and has(text, "KHR_texture_transform is ignored") and has(text, "colour sets after COLOR_0"), "dropped features are warned about", .{});
    // Cached, the warnings are not repeated as errors and the run settles.
    try c.remove("src/models/warns.gltf");

    // GLB files whose BIN chunk starts at any address modulo 4 (28 + the JSON chunk length): they bake, with the vertex
    // data intact, because the baker aligns every buffer itself.
    inline for (.{ "glb_ok", "glb_odd1", "glb_odd2", "glb_odd" }) |name| {
        const rel = "src/models/" ++ name ++ ".glb";
        try c.write(rel, try c.read("src/mesh-cases/" ++ name ++ ".glb"));
        const r = try c.bake("out", &.{});
        try expect(r.code == 0, "{s} bakes", .{name});
        const pk = try assets.Pack.parse(try alignedCopy(a, try c.read("out/main.gkpack")));
        const m = try gk_mesh.Mesh.parse(pk.find(assets.idOfPath("models/" ++ name ++ ".glb")).?.payload);
        try expect(m.primitive_count == 1 and m.primitive(0).vertex_count == 3 and m.primitive(0).index_count == 3, "{s}: one triangle", .{name});
        try c.remove(rel);
    }

    // One image used as sRGB base colour and as linear metallic-roughness: the flag is per slot.
    try c.write("src/models/shared_image.gltf", try c.read("src/mesh-cases/shared_image.gltf"));
    const shared = try c.bake("out", &.{});
    try expect(shared.code == 0, "shared_image bakes", .{});
    {
        const pk = try assets.Pack.parse(try alignedCopy(a, try c.read("out/main.gkpack")));
        const m = try gk_mesh.Mesh.parse(pk.find(assets.idOfPath("models/shared_image.gltf")).?.payload);
        const mat = m.material(0);
        try expect(m.image_count == 1 and mat.texture(.base_color).srgb and !mat.texture(.metallic_roughness).srgb and mat.texture(.base_color).image.? == mat.texture(.metallic_roughness).image.?, "one image, sRGB in one slot and linear in the other", .{});
        try expect(mat.normal_scale == 1 and mat.occlusion_strength == 1, "a material without normal and occlusion textures keeps scale and strength 1", .{});
    }
    try c.remove("src/models/shared_image.gltf");

    // A texture that is gone, or that is not a standalone texture asset, is an error even when the mesh
    // itself is unchanged and served from the cache.
    const settled = try c.bake("out", &.{});
    try expect(settled.code == 0, "settled before the texture cases", .{});
    const hero = try c.read("src/textures/hero.png");
    const hero_side = try c.read("src/textures/hero.png.import.zon");
    try c.write("src/textures/hero.png.import.zon", ".{ .pack = \"boot\" }\n");
    const other_pack = try c.bake("out", &.{});
    try expect(other_pack.code == 0, "a texture may live in another pack than its mesh", .{});
    try c.write("src/textures/hero.png.import.zon", ".{ .kind = .raw }\n");
    const as_raw = try c.bake("out", &.{});
    try expect(as_raw.code == 1 and has(as_raw.err, "models/cube.gltf: error:") and has(as_raw.err, "not a texture"), "a texture forced to raw is an error on a cached mesh", .{});
    try c.write("src/textures/hero.png.import.zon", hero_side);
    try c.remove("src/textures/hero.png");
    try c.remove("src/textures/hero.png.import.zon");
    const gone = try c.bake("out", &.{});
    try expect(gone.code == 1 and has(gone.err, "models/cube.gltf: error:") and has(gone.err, "textures/hero.png"), "deleting a texture is an error on the next incremental bake", .{});
    try c.write("src/textures/hero.png", hero);
    try c.write("src/textures/hero.png.import.zon", hero_side);
    const back = try c.bake("out", &.{});
    try expect(back.code == 0, "restoring the texture bakes again", .{});

    // Links that leave the asset root are refused.
    const outside = try std.fmt.allocPrint(a, "{s}/outside.bin", .{c.work});
    try c.write("outside.bin", try c.read("src/models/cube.bin"));
    try cwd.symLink(io, outside, c.path("src/models/link.bin"), .{});
    try meshFails(c, "link_buffer", "outside the asset root");
    try c.remove("src/models/link.bin");
    try c.write("outside.png", hero);
    try cwd.symLink(io, c.path("outside.png"), c.path("src/models/link.png"), .{});
    try meshFails(c, "link_image", "outside the asset root");
    try c.remove("src/models/link.png");
    const end = try c.bake("out", &.{});
    try expect(end.code == 0, "the project is clean after the mesh cases", .{});
}
