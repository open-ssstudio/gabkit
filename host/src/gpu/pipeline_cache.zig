//! Persistent Vulkan pipeline cache (GKIT-85, docs/host.md "Pipeline cache"). SDL's Vulkan backend creates every pipeline
//! uncached, so a driver such as Mali's recompiles them all on each launch. The SDL Vulkan patch
//! (`third_party/sdl-vulkan`) makes one `VkPipelineCache` for all of them; this module owns the file side: the blob is read
//! before the device exists and handed in as the seed, and written back atomically on background and quit. A missing,
//! foreign (another GPU or driver), corrupt or oversized blob is ignored with one log line and never fails startup.
const std = @import("std");
const sdl = @import("../../root.zig").sdl;

const io = std.Io.Threaded.global_single_threaded.io();

/// One SDL log line (it reaches logcat on Android and the crash report's recent lines), tagged so it is easy to find.
const log = struct {
    fn info(comptime fmt: []const u8, args: anytype) void {
        var buf: [320]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "gk pipeline cache: " ++ fmt, args) catch buf[0..];
        sdl.SDL_Log("%.*s", @as(c_int, @intCast(text.len)), text.ptr);
    }
};

/// Largest blob read or written. Real caches are a few hundred KB to a few MB; this bounds a corrupt or hostile file.
pub const max_bytes: usize = 32 << 20;
pub const file_name = "pipeline-cache.bin";

/// `VkPipelineCacheHeaderVersionOne`: u32 length, u32 version (1), u32 vendorID, u32 deviceID, u8 pipelineCacheUUID[16].
pub const header_bytes: usize = 32;

pub const Verdict = enum { ok, too_small, too_large, bad_header };

/// The cheap structural check of a blob, before SDL compares vendor, device and UUID against the GPU (`GK_GetVulkanPipelineCacheLoadedBytes`
/// then says whether the patch accepted it).
pub fn check(blob: []const u8) Verdict {
    if (blob.len < header_bytes) return .too_small;
    if (blob.len > max_bytes) return .too_large;
    const length = std.mem.readInt(u32, blob[0..4], .little);
    const version = std.mem.readInt(u32, blob[4..8], .little);
    if (length < header_bytes or length > blob.len or version != 1) return .bad_header;
    return .ok;
}

/// The cache file inside the app's writable directory (`SDL_GetPrefPath`: the platform data dir on desktop, the app's
/// internal files dir on Android, where crash reports and saves also live).
pub fn pathIn(buf: []u8, dir: []const u8) ?[]const u8 {
    if (dir.len == 0) return null;
    const sep: []const u8 = if (dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\') "" else "/";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ dir, sep, file_name }) catch null;
}

/// Reads and checks a blob; null when there is none or it is unusable (logged unless the file is simply missing).
pub fn read(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    const blob = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes)) catch |err| {
        switch (err) {
            error.FileNotFound => {},
            error.StreamTooLong => log.info("ignored {s}: larger than {d} bytes", .{ path, max_bytes }),
            else => log.info("ignored {s}: {s}", .{ path, @errorName(err) }),
        }
        return null;
    };
    const verdict = check(blob);
    if (verdict != .ok) {
        log.info("ignored {s}: {s}", .{ path, @tagName(verdict) });
        gpa.free(blob);
        return null;
    }
    return blob;
}

/// Temporary file, then rename: a reader (or a crash) sees the old blob or the whole new one.
pub fn writeAtomic(path: []const u8, bytes: []const u8) !void {
    var tmp_buf: [std.fs.max_path_bytes + 4]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch {};
    errdefer cwd.deleteFile(io, tmp) catch {};
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = bytes });
    try cwd.rename(tmp, cwd, path, io);
}

extern fn GK_SetVulkanPipelineCacheSeed(data: ?*const anyopaque, size: usize) void;
extern fn GK_GetVulkanPipelineCacheLoadedBytes(device: *sdl.SDL_GPUDevice) usize;
extern fn GK_GetVulkanPipelineCacheData(device: *sdl.SDL_GPUDevice, out: ?*anyopaque, size: *usize) bool;

/// What `gk-ctl get gpu` reports.
pub const Stats = struct {
    enabled: bool = false,
    /// Seed bytes the driver cache was created with: 0 when there was no file or it did not match this GPU and driver.
    loaded_bytes: u64 = 0,
    /// Bytes of the last blob written, and how many writes happened this run.
    saved_bytes: u64 = 0,
    saves: u32 = 0,
};

var stats: Stats = .{};
var path_buf: [std.fs.max_path_bytes]u8 = undefined;
var path_len: usize = 0;
/// Size of the cache at the last load or save: an unchanged size means no new pipeline, so background and quit skip the write.
var known_bytes: usize = 0;
var seed: ?[]u8 = null;

pub fn status() Stats {
    return stats;
}

/// Reads the previous run's blob and gives it to the SDL Vulkan patch; call right before `SDL_CreateGPUDevice`, and
/// `attach` (or `abandon`) right after. `dir` is the app's writable directory.
pub fn prepare(dir: []const u8) void {
    stats = .{};
    known_bytes = 0;
    const path = pathIn(&path_buf, dir) orelse return log.info("disabled: no cache path", .{});
    path_len = path.len;
    stats.enabled = true;
    if (read(std.heap.c_allocator, path)) |blob| {
        seed = blob;
        GK_SetVulkanPipelineCacheSeed(blob.ptr, blob.len);
    }
}

/// After device creation: forgets the seed and logs what the driver cache started with.
pub fn attach(device: *sdl.SDL_GPUDevice) void {
    if (!stats.enabled) return;
    stats.loaded_bytes = GK_GetVulkanPipelineCacheLoadedBytes(device);
    known_bytes = @intCast(stats.loaded_bytes);
    if (seed) |blob| {
        if (stats.loaded_bytes == 0) log.info("ignored {s}: written for another GPU or driver", .{path_buf[0..path_len]}) else log.info("loaded {d} bytes", .{blob.len});
    } else log.info("no cache file yet", .{});
    abandon();
}

/// Drops the seed (device creation failed, or `attach` is done with it).
pub fn abandon() void {
    GK_SetVulkanPipelineCacheSeed(null, 0);
    if (seed) |blob| std.heap.c_allocator.free(blob);
    seed = null;
}

/// Writes the driver cache when it has grown since the last load or save. Main thread, at background and quit: a
/// failure is logged and ignored.
pub fn save(device: *sdl.SDL_GPUDevice) void {
    if (!stats.enabled) return;
    var size: usize = 0;
    // A header alone has no pipelines in it (some drivers, lavapipe for one, keep nothing in the object): nothing to persist.
    if (!GK_GetVulkanPipelineCacheData(device, null, &size) or size <= header_bytes or size == known_bytes) return;
    if (size > max_bytes) return log.info("not saved: {d} bytes exceeds the {d} byte cap", .{ size, max_bytes });
    const gpa = std.heap.c_allocator;
    const buf = gpa.alloc(u8, size) catch return;
    defer gpa.free(buf);
    var got = size;
    if (!GK_GetVulkanPipelineCacheData(device, buf.ptr, &got)) return log.info("not saved: the driver returned no cache data", .{});
    const blob = buf[0..got];
    const verdict = check(blob);
    if (verdict != .ok) return log.info("not saved: the driver's cache data is {s} (asked {d}, got {d} bytes)", .{ @tagName(verdict), size, got });
    writeAtomic(path_buf[0..path_len], blob) catch |err| return log.info("not saved: {s}", .{@errorName(err)});
    known_bytes = got;
    stats.saved_bytes = got;
    stats.saves += 1;
    log.info("saved {d} bytes", .{got});
}

/// Writes `status()` for `gk-ctl get gpu`.
pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
    const s = stats;
    try w.print("{{\"pipeline_cache\":{{\"enabled\":{},\"loaded_bytes\":{d},\"saved_bytes\":{d},\"saves\":{d}}}}}", .{ s.enabled, s.loaded_bytes, s.saved_bytes, s.saves });
}

test "check accepts a version one header and rejects the rest" {
    var blob: [64]u8 = @splat(0);
    std.mem.writeInt(u32, blob[0..4], 32, .little);
    std.mem.writeInt(u32, blob[4..8], 1, .little);
    try std.testing.expectEqual(Verdict.ok, check(&blob));
    try std.testing.expectEqual(Verdict.too_small, check(blob[0..31]));
    try std.testing.expectEqual(Verdict.too_small, check(""));
    std.mem.writeInt(u32, blob[4..8], 2, .little);
    try std.testing.expectEqual(Verdict.bad_header, check(&blob));
    std.mem.writeInt(u32, blob[4..8], 1, .little);
    std.mem.writeInt(u32, blob[0..4], 16, .little);
    try std.testing.expectEqual(Verdict.bad_header, check(&blob));
    std.mem.writeInt(u32, blob[0..4], 65, .little);
    try std.testing.expectEqual(Verdict.bad_header, check(&blob));
    const huge = try std.testing.allocator.alloc(u8, max_bytes + 1);
    defer std.testing.allocator.free(huge);
    try std.testing.expectEqual(Verdict.too_large, check(huge));
}

test "pathIn joins the directory once" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/a/b/pipeline-cache.bin", pathIn(&buf, "/a/b/").?);
    try std.testing.expectEqualStrings("/a/b/pipeline-cache.bin", pathIn(&buf, "/a/b").?);
    try std.testing.expect(pathIn(&buf, "") == null);
    var tiny: [8]u8 = undefined;
    try std.testing.expect(pathIn(&tiny, "/a/b/") == null);
}

test "writeAtomic replaces the file whole and read applies the cap and header checks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPathFile(io, ".", &dir_buf);
    var path_storage: [std.fs.max_path_bytes]u8 = undefined;
    const path = pathIn(&path_storage, dir_buf[0..dir_len]).?;

    try std.testing.expect(read(std.testing.allocator, path) == null);

    var blob: [48]u8 = @splat(7);
    std.mem.writeInt(u32, blob[0..4], 32, .little);
    std.mem.writeInt(u32, blob[4..8], 1, .little);
    try writeAtomic(path, &blob);
    const back = read(std.testing.allocator, path).?;
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualSlices(u8, &blob, back);

    // A second write replaces it and leaves no temporary file.
    blob[40] = 9;
    try writeAtomic(path, &blob);
    const again = read(std.testing.allocator, path).?;
    defer std.testing.allocator.free(again);
    try std.testing.expectEqual(@as(u8, 9), again[40]);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, file_name ++ ".tmp", .{}));

    // Garbage and a foreign-looking short file are ignored, not fatal.
    try writeAtomic(path, "not a pipeline cache at all, not a pipeline cache at all");
    try std.testing.expect(read(std.testing.allocator, path) == null);
    try writeAtomic(path, "tiny");
    try std.testing.expect(read(std.testing.allocator, path) == null);
}
