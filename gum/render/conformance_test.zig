//! Conformance against Gum's own renderer: bakes the resss02 project (`-Dgum-project=PATH/Resss02.gumx`; removed from resss02 in U4b, take it from its history), lays out and
//! renders each screen through the raylib backend, and diffs it with the gumcli (MonoGame) screenshot checked in under
//! `tests/ref/`. Skips without the option. On a mismatch the render and a diff image (red = differing pixel) are left in
//! `artifacts/gum-conformance/`. Regenerate the references with `render/ref-shots.sh` (see tests/README.md).

const std = @import("std");
const Io = std.Io;
const gk = @import("gk_gum");
const rg = @import("gk_gum_raylib");
const opts = @import("gk_gum_options");

const Case = struct {
    /// Element name in the project; the reference is `tests/ref/<basename>.png`.
    element: []const u8,
    height: u32,
    /// A pixel differs when a channel differs by more than `tolerance`; allowed fraction of differing pixels.
    tolerance: u8 = 0,
    max_ratio: f64 = 0,
};

/// Heights match `render/ref-shots.sh`. Every screen is currently bit-exact, so every threshold is zero: any change is
/// a regression to explain, not noise. A different GL driver may round differently; loosen a row only with a measured
/// value and a comment saying why.
const cases = [_]Case{
    .{ .element = "Forge", .height = 2160 },
    .{ .element = "Shop", .height = 2160 },
    .{ .element = "Gallery/Panel", .height = 320 },
    .{ .element = "Gallery/KitButton", .height = 344 },
    .{ .element = "Gallery/IconButton", .height = 192 },
    .{ .element = "Gallery/Ribbon", .height = 188 },
    .{ .element = "Gallery/ItemCell", .height = 392 },
    .{ .element = "Gallery/Chip", .height = 124 },
    .{ .element = "Gallery/ProgressBar", .height = 224 },
    .{ .element = "Gallery/StepTrack", .height = 112 },
    .{ .element = "Gallery/Badge", .height = 128 },
    .{ .element = "Gallery/SectionHeader", .height = 136 },
    .{ .element = "Gallery/CurrencyPill", .height = 164 },
    .{ .element = "Gallery/OfferCard", .height = 600 },
    .{ .element = "Gallery/TabBar", .height = 172 },
};

const ref_dir = "tests/ref";
const out_dir = "artifacts/gum-conformance";
const background: gk.draw.Color = .{ .r = 0x1C, .g = 0x15, .b = 0x20, .a = 255 };

test "raylib renders every resss02 screen like Gum" {
    const gumx = opts.gum_project orelse return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_path = std.fs.path.dirname(gumx) orelse ".";
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    var ds: gk.bake.DirSource = .{ .dir = dir, .io = io };
    var diag: gk.project.Diag = .{ .arena = arena };
    const roots = [_][]const u8{ "Kit/", "Gallery/", "Forge", "Shop" };
    const bytes = gk.bake.bakeToBytes(gpa, arena, ds.source(), &diag, std.fs.path.basename(gumx), &roots) catch |e| {
        for (diag.msgs.items) |m| std.debug.print("{s}\n", .{m});
        return e;
    };
    defer gpa.free(bytes);
    const d = try gk.data.read(arena, bytes);

    try Io.Dir.cwd().createDirPath(io, out_dir);
    rg.Window.open();
    defer rg.Window.close();
    try std.testing.expect(rg.Window.isReady());
    var r = try rg.Renderer.init(gpa, dir_path, .{});
    defer r.deinit();

    var failures: usize = 0;
    for (cases) |c| {
        const base = std.fs.path.basename(c.element);
        const t = try gk.tree.Tree.init(gpa, &d, c.element);
        defer t.deinit();
        try gk.layout.layout(t, d.canvas_w, d.canvas_h);
        var frame = std.heap.ArenaAllocator.init(gpa);
        defer frame.deinit();
        const list = try gk.emit.emit(t, frame.allocator());

        const shot = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.png", .{ out_dir, base }, 0);
        const ref = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.png", .{ ref_dir, base }, 0);
        const diff_png = try std.fmt.allocPrintSentinel(arena, "{s}/{s}-diff.png", .{ out_dir, base }, 0);
        try rg.renderer.renderToPng(gpa, &r, list, @intFromFloat(d.canvas_w), c.height, background, shot);

        const o: rg.diff.Options = .{ .tolerance = c.tolerance, .max_ratio = c.max_ratio };
        const res = try rg.diff.compareFiles(gpa, shot, ref, null, o);
        if (!res.pass) {
            failures += 1;
            _ = try rg.diff.compareFiles(gpa, shot, ref, diff_png, o);
            std.debug.print("{s}: {d}/{d} pixels differ ({d:.4}%), max delta {d}, tolerance {d}, allowed {d:.4}%; see {s}\n", .{
                c.element, res.differing, res.total, res.ratio() * 100, res.max_delta, c.tolerance, c.max_ratio * 100, diff_png,
            });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}
