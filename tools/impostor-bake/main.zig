//! impostor-bake MODEL.glb [options]: bakes a model into impostor atlases (docs/impostors.md).
//!
//! The model goes through the asset baker first (mesh, skeleton and a vertex animation texture of the chosen clips, embedded or sibling textures),
//! in a work directory that keeps the asset cache between runs; the result is rasterised on the CPU by `bake.zig`.

const std = @import("std");
const asset_bake = @import("gk_asset_bake");
const bake = @import("bake.zig");
const layout_mod = @import("gk_impostor_layout");
const pipeline = @import("pipeline.zig");
const output = @import("output.zig");
const Io = std.Io;

pub const std_options: std.Options = .{ .logFn = asset_bake.diag.logFn };

const usage =
    \\Usage: impostor-bake MODEL.glb|MODEL.gltf [options]
    \\
    \\Writes NAME-color.png, NAME-normal.png, NAME.zon (the manifest) and NAME.zig (typed clip ids) to --out.
    \\  --out DIR           where to write (default: the current directory)
    \\  --name NAME         names the files and the generated module (default: the model's file name)
    \\  --clip NAME[:FRAMES[:once|loop]]
    \\                      capture this clip, FRAMES frames of it (default --frames); repeatable. Without --clip every clip
    \\                      of the model is captured, and clips named attack, hit, death, die, dead, hurt or spawn play once
    \\  --frames N          frames a clip gets by default (8)
    \\  --directions N      viewing directions around the model (8)
    \\  --pitch DEG         the game camera's angle down from the horizon (35)
    \\  --ppm N             texels per metre (24)
    \\  --scale S           the model's size as the game places it (1)
    \\  --no-normals        colour only: no normal texture (cheaper, one light per sprite)
    \\  --emission          always write NAME-emission.png (black when the model glows nowhere); by default it is written
    \\                      only when a material of the model is emissive
    \\  --no-emission       add the glow to the albedo, which then takes the lighting (the baker before the emission map)
    \\  --alpha-cut C       coverage a texel needs to stay in the card, 0 to 0.5 (0.25); 0.5 is a plain cut that loses thin parts
    \\  --supersample N     samples a texel side (4)
    \\  --atlas-width N     atlas width in texels (1024)
    \\  --vat-fps N         rate the model's animation is sampled at (30, or the model's own .import.zon)
    \\  --sprite-frames DIR also write plain lit frames and a sprites.anim.zon for sprite-bake
    \\  --work DIR          scratch and cache directory (default OUT/.impostor-work)
    \\  --source DIR        MODEL is relative to DIR (the build helper snapshots the model's folder there)
    \\
;

fn fail(io: Io, comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "impostor-bake: " ++ fmt ++ "\n", args) catch "impostor-bake: bad arguments\n";
    Io.File.stderr().writeStreamingAll(io, text) catch {};
    std.process.exit(1);
}

const Args = struct {
    model: []const u8 = "",
    out: []const u8 = ".",
    name: ?[]const u8 = null,
    clips: std.ArrayList(ClipArg) = .empty,
    frames: u32 = 8,
    directions: u32 = 8,
    pitch_deg: f32 = 35,
    ppm: f32 = 24,
    scale: f32 = 1,
    normals: bool = true,
    emission: bake.Emission = .auto,
    alpha_cut: f32 = 0.25,
    supersample: u32 = 4,
    atlas_width: u32 = 1024,
    vat_fps: ?u32 = null,
    sprite_frames: ?[]const u8 = null,
    work: ?[]const u8 = null,
    /// A directory the model path is relative to (the build helper passes a snapshot of the model's folder).
    source: ?[]const u8 = null,
};

const ClipArg = pipeline.ClipArg;

fn parseArgs(a: std.mem.Allocator, io: Io, argv: []const [:0]const u8) !Args {
    var r: Args = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg: []const u8 = argv[i];
        if (std.mem.eql(u8, arg, "--help")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--no-normals")) {
            r.normals = false;
        } else if (std.mem.eql(u8, arg, "--emission")) {
            r.emission = .always;
        } else if (std.mem.eql(u8, arg, "--no-emission")) {
            r.emission = .fold;
        } else if (arg.len > 2 and std.mem.startsWith(u8, arg, "--")) {
            i += 1;
            if (i >= argv.len) fail(io, "{s} needs a value", .{arg});
            const v: []const u8 = argv[i];
            const opt = arg[2..];
            if (std.mem.eql(u8, opt, "out")) r.out = v else if (std.mem.eql(u8, opt, "name")) r.name = v else if (std.mem.eql(u8, opt, "work")) r.work = v else if (std.mem.eql(u8, opt, "source")) r.source = v else if (std.mem.eql(u8, opt, "sprite-frames")) r.sprite_frames = v else if (std.mem.eql(u8, opt, "clip")) {
                var it = std.mem.splitScalar(u8, v, ':');
                const name = it.next().?;
                var c: ClipArg = .{ .name = name, .frames = null, .once = null };
                if (it.next()) |f| if (f.len > 0) {
                    c.frames = std.fmt.parseInt(u32, f, 10) catch fail(io, "--clip {s}: bad frame count", .{v});
                };
                if (it.next()) |mode| {
                    if (std.mem.eql(u8, mode, "once")) c.once = true else if (std.mem.eql(u8, mode, "loop")) c.once = false else fail(io, "--clip {s}: the mode is once or loop", .{v});
                }
                try r.clips.append(a, c);
            } else if (std.mem.eql(u8, opt, "frames")) r.frames = std.fmt.parseInt(u32, v, 10) catch fail(io, "bad --frames", .{}) else if (std.mem.eql(u8, opt, "directions")) r.directions = std.fmt.parseInt(u32, v, 10) catch fail(io, "bad --directions", .{}) else if (std.mem.eql(u8, opt, "pitch")) r.pitch_deg = std.fmt.parseFloat(f32, v) catch fail(io, "bad --pitch", .{}) else if (std.mem.eql(u8, opt, "ppm")) r.ppm = std.fmt.parseFloat(f32, v) catch fail(io, "bad --ppm", .{}) else if (std.mem.eql(u8, opt, "scale")) r.scale = std.fmt.parseFloat(f32, v) catch fail(io, "bad --scale", .{}) else if (std.mem.eql(u8, opt, "alpha-cut")) r.alpha_cut = std.fmt.parseFloat(f32, v) catch fail(io, "bad --alpha-cut", .{}) else if (std.mem.eql(u8, opt, "supersample")) r.supersample = std.fmt.parseInt(u32, v, 10) catch fail(io, "bad --supersample", .{}) else if (std.mem.eql(u8, opt, "atlas-width")) r.atlas_width = std.fmt.parseInt(u32, v, 10) catch fail(io, "bad --atlas-width", .{}) else if (std.mem.eql(u8, opt, "vat-fps")) r.vat_fps = std.fmt.parseInt(u32, v, 10) catch fail(io, "bad --vat-fps", .{}) else fail(io, "unknown option '{s}'", .{arg});
        } else if (r.model.len == 0) {
            r.model = arg;
        } else fail(io, "unexpected argument '{s}'", .{arg});
    }
    if (r.model.len == 0) {
        try Io.File.stderr().writeStreamingAll(io, usage);
        std.process.exit(2);
    }
    return r;
}

fn withoutKind(a: std.mem.Allocator, list: []const layout_mod.Texture, kind: layout_mod.TextureKind) ![]const layout_mod.Texture {
    var out: std.ArrayList(layout_mod.Texture) = .empty;
    for (list) |t| if (t.kind != kind) try out.append(a, t);
    return out.items;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const args = try parseArgs(a, io, try init.minimal.args.toSlice(a));

    const model_path = if (args.source) |dir| try std.fs.path.join(a, &.{ dir, args.model }) else args.model;
    const model_file = std.fs.path.basename(args.model);
    const stem = model_file[0 .. std.mem.lastIndexOfScalar(u8, model_file, '.') orelse model_file.len];
    const name = args.name orelse stem;
    var baked = pipeline.bakeModel(gpa, io, .{
        .model = model_path,
        .name = name,
        .clips = args.clips.items,
        .frames = args.frames,
        .directions = args.directions,
        .pitch_deg = args.pitch_deg,
        .ppm = args.ppm,
        .scale = args.scale,
        .normals = args.normals or args.sprite_frames != null,
        .emission = args.emission,
        .alpha_cut = args.alpha_cut,
        .supersample = args.supersample,
        .atlas_width = args.atlas_width,
        .vat_fps = args.vat_fps,
        .work = args.work orelse try std.fs.path.join(a, &.{ args.out, ".impostor-work" }),
    }) catch |e| switch (e) {
        error.FileNotFound => fail(io, "cannot read the model or a file it names", .{}),
        error.BadModel => fail(io, "{s} is not a glTF model", .{args.model}),
        error.AssetBakeFailed => fail(io, "the asset bake of the model failed", .{}),
        error.NoVat => fail(io, "the model has a skin but the bake produced no vertex animation", .{}),
        error.NoClip => fail(io, "a --clip names a clip the model does not have", .{}),
        error.BadSidecar => fail(io, "the model's .import.zon cannot be read as settings", .{}),
        error.SidecarVatOff => fail(io, "the model's .import.zon sets .vat = false, but a skinned model needs a vertex animation", .{}),
        error.SidecarRateConflict => fail(io, "--vat-fps differs from .vat_fps in the model's .import.zon: drop one of them", .{}),
        error.SidecarClipConflict => fail(io, "a --clip is not in .vat_clips of the model's .import.zon", .{}),
        error.SidecarModeConflict => fail(io, "a --clip once|loop disagrees with .vat_once in the model's .import.zon", .{}),
        error.TooManyClips => fail(io, "the set holds at most 16 clips", .{}),
        error.BadOptions => fail(io, "bad options: directions, supersample and ppm must be positive and --alpha-cut within 0 and 0.5", .{}),
        else => |x| return x,
    };
    defer baked.deinit();
    if (args.sprite_frames) |dir| try output.writeFrames(a, io, dir, baked);
    if (!args.normals) baked.layout.textures = try withoutKind(a, baked.layout.textures, .normal);
    try output.writeSet(a, io, args.out, name, baked);

    var buf: [512]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "impostor-bake: {s}: {d} clips, {d} directions, cell {d} x {d}, atlas {d} x {d} ({d:.2} MiB raw)\n", .{
        name, baked.layout.clips.len, baked.layout.directions, baked.layout.cell[0], baked.layout.cell[1], baked.layout.width, baked.layout.height, @as(f64, @floatFromInt(baked.layout.textures.len * baked.color.len)) / 1048576.0,
    });
    try Io.File.stdout().writeStreamingAll(io, msg);
}
