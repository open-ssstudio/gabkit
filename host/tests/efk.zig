const std = @import("std");
const efk = @import("../root.zig").efk;

// Effekseer's own samples (MIT, see third_party/effekseer/LICENSE): a plain square, and a mesh effect that names
// Model/Cube.efkmodel. Neither needs a texture.
const square = @embedFile("data/efk/square_r.efkefc");
const mesh = @embedFile("data/efk/GpuParticles_mesh_simple.efkefc");
const cube = @embedFile("data/efk/Model/Cube.efkmodel");

// Half a second is exactly 30 Effekseer frames, so these steps are exact.
const step_seconds = 0.5;

const Requests = struct {
    count: u32 = 0,
    path: [64]u8 = undefined,
    path_len: usize = 0,
    serve: bool = true,

    fn read(context: ?*anyopaque, path: [:0]const u8) ?[]const u8 {
        const self: *Requests = @ptrCast(@alignCast(context.?));
        self.count += 1;
        self.path_len = @min(path.len, self.path.len);
        @memcpy(self.path[0..self.path_len], path[0..self.path_len]);
        return if (self.serve) cube else null;
    }

    fn lastPath(self: *const Requests) []const u8 {
        return self.path[0..self.path_len];
    }
};

/// Plays `bytes` until it ends and returns how many steps it took; fills `counts` with the per-step totals.
fn playToEnd(m: efk.Manager, bytes: []const u8, counts: []u32) !usize {
    const effect = try m.loadEffect(bytes, .{});
    defer effect.release();
    const handle = m.play(effect, 0, 0, 0);
    try std.testing.expect(handle != .invalid);
    try std.testing.expect(m.exists(handle));
    for (counts, 0..) |*count, step| {
        m.update(step_seconds);
        count.* = m.instanceCount(handle);
        try std.testing.expectEqual(count.*, m.totalInstanceCount());
        if (!m.exists(handle)) return step + 1;
    }
    return error.DidNotEnd;
}

test "an effect plays, counts its instances deterministically and ends" {
    // The leak-checking allocator covers what Effekseer routes through its hooks (custom-allocator containers and
    // instance globals); the rest of Effekseer allocates with global new/malloc.
    var first: [16]u32 = undefined;
    var second: [16]u32 = undefined;
    for ([_]*[16]u32{ &first, &second }) |counts| {
        const m = try efk.Manager.init(.{ .max_instances = 100, .allocator = std.testing.allocator });
        defer m.deinit();
        const steps = try playToEnd(m, square, counts);
        try std.testing.expectEqualSlices(u32, &.{ 2, 2, 2, 2, 1, 0 }, counts[0..steps]);
    }
    try std.testing.expectEqualSlices(u32, &first, &second);
}

test "warm frames with live effects playing and updating make no allocator call (GKIT-55)" {
    // Effekseer frees and re-inserts its draw-set map nodes on every update and allocates an instance global on every
    // play; the hook pool recycles them. Eight effects with staggered lives, replayed as they end, so plays, updates and
    // ends happen every few frames.
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const m = try efk.Manager.init(.{ .max_instances = 400, .allocator = counting.allocator() });
    defer m.deinit();
    const effect = try m.loadEffect(square, .{});
    defer effect.release();
    var handles: [8]efk.Handle = @splat(.invalid);
    var plays: usize = 0;
    var warm_plays: usize = 0;
    var calls_after_warmup: usize = 0;
    for (0..600) |frame| {
        if (frame == 120) calls_after_warmup = counting.allocations + counting.deallocations;
        for (&handles, 0..) |*h, i| {
            if (frame % 8 != i or m.exists(h.*)) continue;
            h.* = m.play(effect, @floatFromInt(i), 0, 0);
            plays += 1;
            if (frame >= 120) warm_plays += 1;
        }
        m.update(1.0 / 60.0);
    }
    try std.testing.expect(plays > 40);
    try std.testing.expect(warm_plays >= 1);
    try std.testing.expect(m.totalInstanceCount() > 0);
    try std.testing.expectEqual(calls_after_warmup, counting.allocations + counting.deallocations);
}

test "the hook pool recycles blocks per size class and passes large ones through" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counting.allocator();
    var pool: efk.Pool = .{};
    defer pool.deinit(a);
    const first = pool.alloc(a, 384, 16).?;
    try std.testing.expectEqual(@as(usize, 1), counting.allocations);
    try std.testing.expect(@intFromPtr(first) % efk.Pool.granule == 0);
    pool.free(a, first, 384, 16);
    // The same class (321 to 384 bytes) hands the block back without a call.
    try std.testing.expectEqual(first, pool.alloc(a, 330, 32).?);
    const other = pool.alloc(a, 752, 16).?;
    try std.testing.expectEqual(@as(usize, 2), counting.allocations);
    pool.free(a, other, 752, 16);
    pool.free(a, first, 330, 32);
    const large = pool.alloc(a, efk.Pool.max_block + 1, 16).?;
    try std.testing.expectEqual(@as(usize, 3), counting.allocations);
    pool.free(a, large, efk.Pool.max_block + 1, 16);
    try std.testing.expectEqual(@as(usize, 1), counting.deallocations);
}

test "a create that fails after Effekseer allocated releases the pool to its own allocator" {
    // The hook pool grows from the first manager's allocator; a failed first create must hand its chunks back to that
    // allocator, not to the next first manager's.
    efk.testing_fail_create = true;
    try std.testing.expectError(error.ManagerUnavailable, efk.Manager.init(.{ .max_instances = 100, .allocator = std.testing.allocator }));
    var other: std.heap.DebugAllocator(.{}) = .init;
    {
        const m = try efk.Manager.init(.{ .max_instances = 100, .allocator = other.allocator() });
        defer m.deinit();
        var counts: [16]u32 = undefined;
        _ = try playToEnd(m, square, &counts);
    }
    try std.testing.expectEqual(.ok, other.deinit());
}

test "transforms, pause and stop on a playing effect" {
    const m = try efk.Manager.init(.{ .max_instances = 100, .allocator = std.testing.allocator });
    defer m.deinit();
    const effect = try m.loadEffect(square, .{ .magnification = 2 });
    defer effect.release();

    const h = m.play(effect, 1, 2, 3);
    m.setLocation(h, 4, 5, 6);
    m.setRotation(h, 0, 0.5, 0);
    m.setScale(h, 2, 2, 2);
    m.setSpeed(h, 1);
    m.setLayer(h, 3);
    m.setPaused(h, true);
    for (0..20) |_| m.update(step_seconds);
    try std.testing.expect(m.exists(h));
    try std.testing.expectEqual(2, m.instanceCount(h));
    m.setPaused(h, false);
    for (0..20) |_| m.update(step_seconds);
    try std.testing.expect(!m.exists(h));

    const a = m.play(effect, 0, 0, 0);
    const b = m.play(effect, 0, 0, 0);
    try std.testing.expect(a != b);
    m.stop(a);
    m.update(step_seconds);
    try std.testing.expect(!m.exists(a) and m.exists(b));
    m.stopAll();
    m.update(step_seconds);
    try std.testing.expect(!m.exists(b));
    try std.testing.expectEqual(0, m.totalInstanceCount());

    // A stale handle is harmless.
    m.setLocation(a, 0, 0, 0);
    m.stop(a);
    try std.testing.expectEqual(0, m.instanceCount(.invalid));
}

test "dependent files are requested through the loader" {
    const m = try efk.Manager.init(.{ .max_instances = 100, .allocator = std.testing.allocator });
    defer m.deinit();
    var requests: Requests = .{};
    const loader: efk.FileLoader = .{ .context = &requests, .read = Requests.read };

    const effect = try m.loadEffect(mesh, .{ .base_path = "fx/", .loader = loader });
    try std.testing.expectEqual(1, requests.count);
    try std.testing.expectEqualStrings("fx/Model/Cube.efkmodel", requests.lastPath());
    effect.release();

    // A missing file leaves the model empty; the effect still loads and plays.
    requests.serve = false;
    const missing = try m.loadEffect(mesh, .{ .loader = loader });
    defer missing.release();
    try std.testing.expectEqualStrings("Model/Cube.efkmodel", requests.lastPath());
    try std.testing.expect(m.exists(m.play(missing, 0, 0, 0)));

    const without_loader = try m.loadEffect(mesh, .{});
    defer without_loader.release();
    try std.testing.expectEqual(2, requests.count);
}

test "an effect may outlive its manager" {
    const m = try efk.Manager.init(.{ .max_instances = 100, .allocator = std.testing.allocator });
    const effect = try m.loadEffect(square, .{});
    _ = m.play(effect, 0, 0, 0);
    m.deinit();
    // The effect still holds the allocator in force: a different one is refused until it is released.
    try std.testing.expectError(error.ManagerUnavailable, efk.Manager.init(.{ .allocator = std.heap.page_allocator }));
    effect.release();
    const other = try efk.Manager.init(.{ .max_instances = 10, .allocator = std.heap.page_allocator });
    other.deinit();
}

test "bad input and the allocator contract" {
    const m = try efk.Manager.init(.{ .max_instances = 10, .allocator = std.testing.allocator });
    defer m.deinit();
    try std.testing.expectError(error.BadEffect, m.loadEffect("not an effect at all", .{}));
    try std.testing.expectError(error.BadEffect, m.loadEffect(square[0 .. square.len / 2], .{}));
    try std.testing.expectError(error.InvalidArgument, m.loadEffect("", .{}));
    try std.testing.expectError(error.InvalidArgument, efk.Manager.init(.{ .max_instances = 0 }));
    // Effekseer's allocator is process-wide: a second manager must use the same one.
    try std.testing.expectError(error.ManagerUnavailable, efk.Manager.init(.{}));
    try std.testing.expectError(error.ManagerUnavailable, efk.Manager.init(.{ .allocator = std.heap.page_allocator }));
    const twin = try efk.Manager.init(.{ .max_instances = 10, .allocator = std.testing.allocator });
    twin.deinit();
}

test "a manager without a drawer cannot draw and the camera helpers follow Effekseer's layout" {
    const m = try efk.Manager.init(.{ .max_instances = 10 });
    defer m.deinit();
    try std.testing.expectError(error.NoRenderer, m.compute(@ptrFromInt(16)));
    try std.testing.expect(!m.gpuParticlesSupported());
    try std.testing.expectError(error.NoRenderer, m.prepare(@ptrFromInt(16), 1));
    try std.testing.expectError(error.NoRenderer, m.draw(@ptrFromInt(16), @ptrFromInt(16), 0));

    const projection = efk.orthographic(4, 2, 0, 10);
    try std.testing.expectEqual(0.5, projection[0]);
    try std.testing.expectEqual(1, projection[5]);
    try std.testing.expectEqual(-0.1, projection[10]);
    const view = efk.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    m.setCamera(&view, &projection);
}

const square_b = @embedFile("data/efk/square_b.efkefc");
const distortion = @embedFile("data/efk/Simple_Distortion.efk");
const laser = @embedFile("data/efk/Laser01.efkefc");

test "loading reports which features an effect uses that are not drawn" {
    const m = try efk.Manager.init(.{ .max_instances = 100, .allocator = std.testing.allocator });
    defer m.deinit();
    const plain = try m.loadEffect(square, .{});
    defer plain.release();
    try std.testing.expect(!plain.unsupported().any());
    const textured = try m.loadEffect(laser, .{});
    defer textured.release();
    try std.testing.expect(!textured.unsupported().any());
    const refracting = try m.loadEffect(distortion, .{});
    defer refracting.release();
    try std.testing.expect(refracting.unsupported().distortion);
    try std.testing.expect(!refracting.unsupported().gpu_particles);
    const particles = try m.loadEffect(mesh, .{});
    defer particles.release();
    try std.testing.expect(particles.unsupported().gpu_particles);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("distortion", try std.fmt.bufPrint(&buffer, "{f}", .{refracting.unsupported()}));
}

test "reloading swaps an effect's data under its playing handles" {
    const m = try efk.Manager.init(.{ .max_instances = 100, .allocator = std.testing.allocator });
    defer m.deinit();
    const effect = try m.loadEffect(square, .{});
    defer effect.release();
    const handle = m.play(effect, 0, 0, 0);
    m.update(step_seconds / 15.0);
    const before = m.instanceCount(handle);
    try std.testing.expect(before > 0);

    // The laser spawns far more instances than the square: the handle now plays the new data.
    try m.reloadEffect(effect, laser, null);
    try std.testing.expect(m.exists(handle));
    for (0..20) |_| m.update(step_seconds / 15.0);
    try std.testing.expect(m.exists(handle));
    try std.testing.expect(m.instanceCount(handle) > before);

    // A broken blob leaves the effect as it is.
    try std.testing.expectError(error.BadEffect, m.reloadEffect(effect, "not an effect", null));
    try std.testing.expect(m.exists(handle));
    try m.reloadEffect(effect, square_b, null);
    try std.testing.expect(m.exists(handle));
    try std.testing.expectError(error.InvalidArgument, m.reloadEffect(effect, "", null));
}

test "the file watch reports a change once and checks at most once per interval" {
    if (@TypeOf(efk.Watch) == type and efk.Watch == void) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.efkefc", .data = square });
    var watch = efk.Watch.initIn(io, tmp.dir, "fx.efkefc");
    const second = std.time.ns_per_s;
    try std.testing.expect(!watch.poll(io, 0));
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.efkefc", .data = square_b ++ "x" });
    try std.testing.expect(!watch.poll(io, second / 2)); // too soon: the file is not even looked at
    try std.testing.expect(watch.poll(io, second + 1));
    try std.testing.expect(!watch.poll(io, 3 * second)); // unchanged
    try tmp.dir.deleteFile(io, "fx.efkefc");
    try std.testing.expect(!watch.poll(io, 5 * second)); // missing: nothing to reload
    try tmp.dir.writeFile(io, .{ .sub_path = "fx.efkefc", .data = square });
    try std.testing.expect(watch.poll(io, 7 * second)); // back: reload
    try std.testing.expect(!watch.poll(io, 9 * second));
}
