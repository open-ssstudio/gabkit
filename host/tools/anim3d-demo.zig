//! Skeletal animation demo (G3-2 phase 1), headless: the whole bake-to-pose path with no window and no GPU.
//!
//! It writes the generated three-bone tube glTF (`tools/asset-bake/fixture_gltf.zig`, no third-party art) into a work
//! directory, bakes it by running `gk-asset-bake`, loads the GKMS mesh and the GKAN animation container from the pack, and
//! evaluates the `idle` and `wave` clips and a half-and-half blend through `gk_anim3d`. It prints the joint positions and,
//! with `--shot`, draws the CPU-skinned tube (the same skinning matrices a renderer would upload) at six phases of each
//! pose to a PNG: row 1 idle, row 2 wave, row 3 the 50/50 blend.
//!
//!   zig build anim3d-demo -- [--shot FILE.png] [--work DIR]
//!   zig build anim3d-demo -- --check          asserts the poses (part of `zig build test`)
const std = @import("std");
const fixture = @import("fixture_gltf");
const assets = @import("gk_assets");
const mesh = @import("gk_mesh");
const anim = @import("gabkit_anim3d");

const usage = "usage: anim3d-demo BAKER [--shot FILE.png] [--work DIR] [--check]\n";
const cols = 6;
const rows = 3;
const panel = 200;
const width = cols * panel;
const height = rows * panel;

const Image = struct {
    px: []u8,

    fn put(im: Image, x: i32, y: i32, c: [3]u8) void {
        if (x < 0 or y < 0 or x >= width or y >= height) return;
        im.px[(@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))) * 4 ..][0..4].* = .{ c[0], c[1], c[2], 255 };
    }

    fn line(im: Image, x0: i32, y0: i32, x1: i32, y1: i32, c: [3]u8) void {
        var x = x0;
        var y = y0;
        const dx: i32 = @intCast(@abs(x1 - x0));
        const dy: i32 = -@as(i32, @intCast(@abs(y1 - y0)));
        const sx: i32 = if (x0 < x1) 1 else -1;
        const sy: i32 = if (y0 < y1) 1 else -1;
        var err = dx + dy;
        while (true) {
            im.put(x, y, c);
            if (x == x1 and y == y1) break;
            const e2 = 2 * err;
            if (e2 >= dy) {
                err += dy;
                x += sx;
            }
            if (e2 <= dx) {
                err += dx;
                y += sy;
            }
        }
    }

    fn dot(im: Image, cx: i32, cy: i32, r: i32, c: [3]u8) void {
        var y = -r;
        while (y <= r) : (y += 1) {
            var x = -r;
            while (x <= r) : (x += 1) if (x * x + y * y <= r * r) im.put(cx + x, cy + y, c);
        }
    }
};

fn encodePng(a: std.mem.Allocator, rgba: []const u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    for (0..height) |y| {
        try raw.append(a, 0);
        try raw.appendSlice(a, rgba[y * width * 4 ..][0 .. width * 4]);
    }
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    try z.appendSlice(a, &.{ 0x78, 0x01 });
    var at: usize = 0;
    while (at < raw.items.len) {
        const n = @min(raw.items.len - at, 65535);
        const last: u8 = if (at + n == raw.items.len) 1 else 0;
        try z.appendSlice(a, &.{ last, @truncate(n), @truncate(n >> 8), @truncate(~n), @truncate(~n >> 8) });
        try z.appendSlice(a, raw.items[at..][0..n]);
        at += n;
    }
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, std.hash.Adler32.hash(raw.items), .big);
    try z.appendSlice(a, &sum);
    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(a);
    try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 };
    try chunk(a, &png, "IHDR", &ihdr);
    try chunk(a, &png, "IDAT", z.items);
    try chunk(a, &png, "IEND", "");
    return png.toOwnedSlice(a);
}

fn chunk(a: std.mem.Allocator, png: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try png.appendSlice(a, &len);
    try png.appendSlice(a, kind);
    try png.appendSlice(a, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &len, crc.final(), .big);
    try png.appendSlice(a, &len);
}

/// The baked animation of the demo: the mesh, the rig and one instance with room for two layers.
const Scene = struct {
    pack_bytes: []align(assets.alignment) u8,
    mesh: mesh.Mesh,
    /// On the heap: the instance points at it, so it must not move when the scene is returned.
    rig: *anim.Rig,
    inst: anim.Instance,
    idle: anim.ClipId,
    wave: anim.ClipId,

    fn load(a: std.mem.Allocator, io: std.Io, baker: []const u8, work: []const u8) !Scene {
        const src = try std.fs.path.join(a, &.{ work, "src" });
        const out = try std.fs.path.join(a, &.{ work, "out" });
        const gltf = try fixture.tubeGltf(a, .{});
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, src, .{});
        defer dir.close(io);
        try dir.createDirPath(io, "models");
        try dir.writeFile(io, .{ .sub_path = "models/tube.gltf", .data = gltf });
        const run = try std.process.run(a, io, .{ .argv = &.{ baker, src, out, "--cache", try std.fs.path.join(a, &.{ work, "cache" }) } });
        if (!std.meta.eql(run.term, std.process.Child.Term{ .exited = 0 })) {
            std.debug.print("{s}\n{s}\n", .{ run.stdout, run.stderr });
            return error.BakeFailed;
        }
        const pack_path = try std.fs.path.join(a, &.{ out, "main.gkpack" });
        const file = try std.Io.Dir.cwd().readFileAlloc(io, pack_path, a, .limited(1 << 26));
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(assets.alignment), file.len);
        @memcpy(bytes, file);
        const pack = try assets.Pack.parse(bytes);
        try pack.verify();
        const id = assets.idOfPath("models/tube.gltf");
        const m = try mesh.Mesh.parse((pack.findKind(id, .mesh) orelse return error.NoMesh).payload);
        const anim_asset = pack.findKind(assets.anim3dId(id), .anim3d) orelse return error.NoAnimation;
        const rig = try a.create(anim.Rig);
        rig.* = try anim.Rig.load(a, anim_asset.payload);
        const inst = try anim.Instance.init(a, rig, 0, .{ .max_layers = 2, .mesh = m });
        return .{
            .pack_bytes = bytes,
            .mesh = m,
            .rig = rig,
            .inst = inst,
            .idle = rig.findClip(0, "idle") orelse return error.NoClip,
            .wave = rig.findClip(0, "wave") orelse return error.NoClip,
        };
    }

    /// Row 0 idle, row 1 wave, row 2 half of each, at `phase` (0 to 1) of the clip's own length.
    fn pose(s: *Scene, row: usize, phase: f32) !void {
        const di = s.rig.clips[s.idle].duration;
        const dw = s.rig.clips[s.wave].duration;
        switch (row) {
            0 => try s.inst.evaluate(&.{.{ .clip = s.idle, .time = phase * di }}),
            1 => try s.inst.evaluate(&.{.{ .clip = s.wave, .time = phase * dw }}),
            else => try s.inst.evaluate(&.{
                .{ .clip = s.idle, .time = phase * di, .weight = 0.5 },
                .{ .clip = s.wave, .time = phase * dw, .weight = 0.5 },
            }),
        }
    }
};

fn rd(comptime T: type, b: []const u8, off: usize) T {
    return @bitCast(b[off..][0..@sizeOf(T)].*);
}

/// Draws the tube skinned by the instance's current skin matrices into panel (`col`, `row`).
fn drawPanel(im: Image, s: *const Scene, col: usize, row: usize) void {
    const ox: f32 = @floatFromInt(col * panel + panel / 2);
    const oy: f32 = @floatFromInt(row * panel + panel - 24);
    const scale: f32 = 62;
    const prim = s.mesh.primitive(0);
    const verts = s.mesh.vertexBytes(0);
    const skin_bytes = s.mesh.skinVertexBytes(0);
    const idx = s.mesh.indexBytes(0);
    const row_colors = [rows][3]u8{ .{ 120, 200, 140 }, .{ 120, 170, 240 }, .{ 240, 190, 100 } };
    const stride = s.mesh.skin(prim.skin.?).vertexStride();
    var pts: [64][2]i32 = undefined;
    std.debug.assert(prim.vertex_count <= pts.len);
    for (0..prim.vertex_count) |v| {
        const p: [3]f32 = .{ rd(f32, verts, v * 40), rd(f32, verts, v * 40 + 4), rd(f32, verts, v * 40 + 8) };
        const sk = skin_bytes[v * stride ..][0..stride];
        const joints: [4]u32 = .{ sk[0], sk[1], sk[2], sk[3] };
        var w: [4]f32 = undefined;
        for (&w, sk[4..8]) |*o, b| o.* = @as(f32, @floatFromInt(b)) / 255.0;
        const q = anim.skinPoint(s.inst.skinMatrices(), joints, w, p);
        pts[v] = .{ @intFromFloat(ox + q[0] * scale), @intFromFloat(oy - q[1] * scale) };
    }
    const wide = prim.index32();
    var t: usize = 0;
    while (t < prim.index_count) : (t += 3) {
        var tri: [3]usize = undefined;
        for (&tri, 0..) |*o, k| o.* = if (wide) rd(u32, idx, (t + k) * 4) else rd(u16, idx, (t + k) * 2);
        for (0..3) |k| im.line(pts[tri[k]][0], pts[tri[k]][1], pts[tri[(k + 1) % 3]][0], pts[tri[(k + 1) % 3]][1], .{ 70, 78, 96 });
    }
    // The skeleton on top: bones and joints.
    const jp = [3][2]i32{
        .{ @intFromFloat(ox + s.inst.skinJointPosition(0)[0] * scale), @intFromFloat(oy - s.inst.skinJointPosition(0)[1] * scale) },
        .{ @intFromFloat(ox + s.inst.skinJointPosition(1)[0] * scale), @intFromFloat(oy - s.inst.skinJointPosition(1)[1] * scale) },
        .{ @intFromFloat(ox + s.inst.skinJointPosition(2)[0] * scale), @intFromFloat(oy - s.inst.skinJointPosition(2)[1] * scale) },
    };
    im.line(jp[0][0], jp[0][1], jp[1][0], jp[1][1], row_colors[row]);
    im.line(jp[1][0], jp[1][1], jp[2][0], jp[2][1], row_colors[row]);
    for (jp) |j| im.dot(j[0], j[1], 3, .{ 235, 80, 80 });
    // The ground line and a row marker.
    im.line(@intFromFloat(ox - 70), @intFromFloat(oy), @intFromFloat(ox + 70), @intFromFloat(oy), .{ 110, 110, 110 });
    im.dot(@intCast(col * panel + 10), @intCast(row * panel + 10), 4, row_colors[row]);
}

fn expectNear(want: f32, got: f32, what: []const u8) !void {
    if (@abs(want - got) > 3e-3) {
        std.debug.print("anim3d-demo: {s}: expected {d:.4}, got {d:.4}\n", .{ what, want, got });
        return error.PoseMismatch;
    }
}

fn check(s: *Scene) !void {
    const rad = std.math.degreesToRadians;
    // idle at t = 1 s: the mid joint leans 10 degrees, so the tip joint sits at (-sin 10, 1 + cos 10).
    try s.inst.evaluate(&.{.{ .clip = s.idle, .time = 1 }});
    const t1 = s.inst.skinJointPosition(2);
    try expectNear(-@sin(rad(10.0)), t1[0], "idle tip x");
    try expectNear(1 + @cos(rad(10.0)), t1[1], "idle tip y");
    // wave at 0.5 s: the base bobs 0.1 and the mid joint leans 20 degrees.
    try s.inst.evaluate(&.{.{ .clip = s.wave, .time = 0.5 }});
    const t2 = s.inst.skinJointPosition(2);
    try expectNear(-@sin(rad(20.0)), t2[0], "wave tip x");
    try expectNear(1.1 + @cos(rad(20.0)), t2[1], "wave tip y");
    // Skinning: the first vertex (a base ring vertex) moves with the base, 0.1 up.
    const v0y = rd(f32, s.mesh.vertexBytes(0), 4);
    const skin_bytes = s.mesh.skinVertexBytes(0);
    const joints: [4]u32 = .{ skin_bytes[0], skin_bytes[1], skin_bytes[2], skin_bytes[3] };
    var w: [4]f32 = undefined;
    for (&w, skin_bytes[4..8]) |*o, b| o.* = @as(f32, @floatFromInt(b)) / 255.0;
    const moved = anim.skinPoint(s.inst.skinMatrices(), joints, w, .{ rd(f32, s.mesh.vertexBytes(0), 0), v0y, rd(f32, s.mesh.vertexBytes(0), 8) });
    try expectNear(v0y + 0.1, moved[1], "skinned base vertex y");
    // A blend of idle and wave at equal weight lies between the two (the tip's x is the mean of the two leans for small angles).
    try s.inst.evaluate(&.{ .{ .clip = s.idle, .time = 1, .weight = 1 }, .{ .clip = s.wave, .time = 0.5, .weight = 1 } });
    const tb = s.inst.skinJointPosition(2);
    if (!(tb[0] < t1[0] and tb[0] > t2[0])) return error.BlendOutsideInputs;
    // Nothing is allocated while evaluating.
    const before = anim.allocationCount().total;
    for (0..1000) |k| {
        const t: f32 = @floatFromInt(k);
        try s.inst.evaluate(&.{ .{ .clip = s.idle, .time = t * 0.01, .weight = 0.3 }, .{ .clip = s.wave, .time = t * 0.02, .weight = 0.7 } });
    }
    if (anim.allocationCount().total != before) return error.AllocatedWhileEvaluating;
    std.debug.print("anim3d-demo: ok\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) {
        std.debug.print("{s}", .{usage});
        return error.Usage;
    }
    var shot: ?[]const u8 = null;
    var work: []const u8 = "artifacts/anim3d-demo";
    var do_check = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--check")) {
            do_check = true;
        } else if (std.mem.eql(u8, args[i], "--shot") and i + 1 < args.len) {
            i += 1;
            shot = args[i];
        } else if (std.mem.eql(u8, args[i], "--work") and i + 1 < args.len) {
            i += 1;
            work = args[i];
        } else {
            std.debug.print("{s}", .{usage});
            return error.Usage;
        }
    }
    var s = try Scene.load(a, init.io, args[1], work);
    if (do_check) return check(&s);

    const names = [rows][]const u8{ "idle", "wave", "blend" };
    var out = std.Io.File.stdout();
    var buf: [256]u8 = undefined;
    var w = out.writer(init.io, &buf);
    try w.interface.print("skin {s}: {d} joints, {d} clips\n", .{ s.mesh.skin(0).name, s.mesh.skin(0).joint_count, s.rig.clips.len });
    for (0..rows) |row| {
        for (0..cols) |col| {
            const phase = @as(f32, @floatFromInt(col)) / @as(f32, cols);
            try s.pose(row, phase);
            const p = s.inst.skinJointPosition(2);
            try w.interface.print("{s:<6} phase {d:.2}: tip ({d:.3}, {d:.3}, {d:.3})\n", .{ names[row], phase, p[0], p[1], p[2] });
        }
    }
    try w.interface.flush();
    if (shot) |path| {
        const px = try a.alloc(u8, width * height * 4);
        @memset(px, 24);
        const im: Image = .{ .px = px };
        for (0..rows) |row| for (0..cols) |col| {
            try s.pose(row, @as(f32, @floatFromInt(col)) / @as(f32, cols));
            drawPanel(im, &s, col, row);
        };
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = try encodePng(a, px) });
    }
}
