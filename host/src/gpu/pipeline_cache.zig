//! Persistent Vulkan pipeline cache (GKIT-85, docs/host.md "Pipeline cache", format: docs/formats/pipeline-cache.md). SDL's
//! Vulkan backend creates every pipeline uncached, so a driver such as Mali's recompiles them all on each launch. The SDL
//! Vulkan patch (`third_party/sdl-vulkan`) makes one `VkPipelineCache` for all of them; this module owns the file side: the
//! blob is read before the device exists and handed in as the seed, and written back atomically on background, on quit and
//! once the cache is warm (`Warmth`: no new pipeline for `warm_frames` frames), by a worker thread, so an app killed in the
//! foreground keeps what it compiled.
//! The driver's bytes travel inside a GabKit envelope (magic, version, length, driver version, digest, build identity) that
//! is verified before the driver sees a byte, because Vulkan requires `initialDataSize` to be exactly what the driver once
//! returned and a truncated file would break that. A missing, torn, foreign (another GPU, driver or build) or oversized
//! file is ignored with one log line and never fails startup.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("../../root.zig").sdl;
const hash = @import("gk_hash");
const gk_io = @import("gk_io");

const std_io = std.Io.Threaded.global_single_threaded.io();
const hostlog = @import("../log.zig");

/// One SDL log line (it reaches logcat on Android and the crash report's recent lines), tagged so it is easy to find.
const log = struct {
    inline fn info(comptime fmt: []const u8, args: anytype) void {
        emit(.info, fmt, args);
    }
    /// A cache that is ignored or not saved: the game still runs, but every shader is compiled again.
    inline fn warn(comptime fmt: []const u8, args: anytype) void {
        emit(.warn, fmt, args);
    }
    /// `inline` all the way down: a hardened build must not format the text first, because the format would stay in the binary.
    inline fn emit(comptime level: hostlog.Level, comptime fmt: []const u8, args: anytype) void {
        if (comptime hostlog.harden) {
            if (comptime level == .warn) hostlog.scoped(.gk_pipeline_cache).warn(fmt, args);
            return;
        }
        var buf: [320]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "gk pipeline cache: " ++ fmt, args) catch buf[0..];
        hostlog.line(level, "%.*s", .{ @as(c_int, @intCast(text.len)), text.ptr });
    }
};

/// Metal keeps its own caches and iOS links stock SDL, which has none of the patch's exports: every path below that
/// touches them is dead there at compile time.
const vulkan_possible = !(builtin.os.tag == .ios or builtin.os.tag == .macos);

/// Largest driver blob (the envelope's payload) read or written, inclusive on both sides. Real caches are a few hundred KB to
/// a few MB; this bounds a corrupt or hostile file.
pub const max_bytes: usize = 32 << 20;
pub const file_name = "pipeline-cache.bin";

/// The driver's own `VkPipelineCacheHeaderVersionOne` size (length, version, vendor id, device id, UUID): a payload this small
/// has no pipelines in it.
pub const driver_header_bytes: usize = 32;

pub const magic = "GKPC";
pub const format_version: u32 = 1;
/// magic 4, version 4, payload length 4, driver version 4, payload digest 8, build id 8.
pub const envelope_bytes: usize = 32;

/// What a file can be rejected for. `OtherBuild` also deletes the file.
pub const Reject = error{ TooSmall, BadMagic, BadVersion, TooLarge, BadLength, BadDigest, OtherBuild };

pub const Payload = struct {
    bytes: []const u8,
    driver_version: u32,
};

/// XXH64 (seed 0) of the payload: a torn-write check, not a security one, at memory speed (FNV byte-at-a-time costs tens of ms at
/// the 32 MiB cap, on every load and save).
fn digest(payload: []const u8) u64 {
    return std.hash.XxHash64.hash(0, payload);
}

/// The identity a file is bound to: FNV-1a 64 of the build string, which the host makes from the executable's GNU build id and the
/// app's version string, so a new build (even one that keeps the default version) never reuses an old cache and the file never grows
/// across builds. A build with neither keeps its cache for good.
pub fn buildId(build: []const u8) u64 {
    return hash.fnv64(build);
}

/// Writes the envelope of the payload into `out[0..envelope_bytes]`; `out[envelope_bytes..]` must already hold the payload.
pub fn writeEnvelope(out: []u8, payload_len: usize, driver_version: u32, build: u64) void {
    @memcpy(out[0..4], magic);
    std.mem.writeInt(u32, out[4..8], format_version, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(payload_len), .little);
    std.mem.writeInt(u32, out[12..16], driver_version, .little);
    std.mem.writeInt(u64, out[16..24], digest(out[envelope_bytes..][0..payload_len]), .little);
    std.mem.writeInt(u64, out[24..32], build, .little);
}

/// Verifies a whole file and returns the driver payload inside it. The payload length must account for every byte of the
/// file, so a truncated file and a file with trailing bytes are both refused.
pub fn decode(file: []const u8, build: u64) Reject!Payload {
    if (file.len < envelope_bytes) return error.TooSmall;
    if (!std.mem.eql(u8, file[0..4], magic)) return error.BadMagic;
    if (std.mem.readInt(u32, file[4..8], .little) != format_version) return error.BadVersion;
    const length = std.mem.readInt(u32, file[8..12], .little);
    if (length > max_bytes) return error.TooLarge;
    if (file.len != envelope_bytes + length) return error.BadLength;
    if (length < driver_header_bytes) return error.TooSmall;
    const payload = file[envelope_bytes..];
    if (std.mem.readInt(u64, file[16..24], .little) != digest(payload)) return error.BadDigest;
    if (std.mem.readInt(u64, file[24..32], .little) != build) return error.OtherBuild;
    return .{ .bytes = payload, .driver_version = std.mem.readInt(u32, file[12..16], .little) };
}

/// A verified file: `file` is the whole allocation (the caller frees it), `payload` points into it.
pub const Loaded = struct { file: []u8, payload: Payload };

/// Reads and verifies the cache file in `dir_path` (an absolute directory). Null when there is none or it is unusable
/// (logged unless it is simply missing).
pub fn read(gpa: std.mem.Allocator, dir_path: []const u8, build: u64) ?Loaded {
    var dir = std.Io.Dir.cwd().openDir(std_io, dir_path, .{}) catch return null;
    defer dir.close(std_io);
    // `.limited(n)` refuses a file of exactly n bytes, so ask for one more than the largest valid file.
    const file = gk_io.files.readFile(dir, std_io, gpa, file_name, .limited(envelope_bytes + max_bytes + 1)) catch |err| {
        if (err != error.NotFound) log.warn("ignored {s}: {s}", .{ file_name, hostlog.errorText(err) });
        return null;
    };
    const payload = decode(file, build) catch |err| {
        log.warn("ignored {s}: {s}", .{ file_name, hostlog.errorText(err) });
        if (err == error.OtherBuild) gk_io.files.delete(dir, std_io, file_name) catch {};
        gpa.free(file);
        return null;
    };
    return .{ .file = file, .payload = payload };
}

/// Deletes `pipeline-cache.bin.<random>.tmp` files an interrupted save left behind (up to a cap's worth each).
pub fn removeStaleTemps(dir_path: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(std_io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(std_io);
    var it = dir.iterate();
    while (it.next(std_io) catch return) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, file_name ++ ".") or !std.mem.endsWith(u8, entry.name, ".tmp")) continue;
        dir.deleteFile(std_io, entry.name) catch {};
    }
}

/// Replaces the file whole (temporary file, fsync, rename, directory sync: `gk_io.files.writeAtomic`).
pub fn writeAtomic(gpa: std.mem.Allocator, dir_path: []const u8, bytes: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(std_io, dir_path, .{});
    defer dir.close(std_io);
    try gk_io.files.writeAtomic(dir, std_io, gpa, file_name, bytes);
}

extern fn GK_SetVulkanPipelineCacheSeed(data: ?*const anyopaque, size: usize, driver_version: u32) void;
extern fn GK_GetVulkanPipelineCacheLoadedBytes(device: *sdl.SDL_GPUDevice) usize;
extern fn GK_GetVulkanPipelineCacheData(device: *sdl.SDL_GPUDevice, out: ?*anyopaque, size: *usize, driver_version: *u32) bool;
extern fn GK_GetVulkanPipelinesCreated(device: *sdl.SDL_GPUDevice) u32;

/// What `gk-ctl get gpu` reports.
pub const Stats = struct {
    enabled: bool = false,
    /// Driver bytes the cache was created with: 0 when there was no file or it did not match this GPU, driver and build.
    loaded_bytes: u64 = 0,
    /// Driver bytes of the last file written, and how many writes happened this run.
    saved_bytes: u64 = 0,
    saves: u32 = 0,
};

/// Frames with no new pipeline after which the cache counts as warm. 120 is about 2 s at 60 Hz, long enough for a burst of
/// compiles (a scene change builds its pipelines over several frames) to finish before the save, short enough that an app
/// killed soon after loading keeps its cache. A save that comes too early costs one more write later, never a wrong file.
pub const warm_frames: u32 = 120;

/// When to save: a pure function of the SDL patch's pipeline counter, frame by frame. Fires once for each warm period that
/// followed new pipelines, and not again until the counter moves and settles again.
pub const Warmth = struct {
    /// The pipeline counter at the last call.
    seen: u32 = 0,
    /// Frames since the counter last moved.
    idle: u32 = 0,
    /// The counter when the last save was asked for.
    requested: u32 = 0,

    /// One call per frame with the current counter. True means "save now": the counter has not moved for `warm_frames` frames
    /// and differs from the value at the last request. While `saving` (a save is still running) it stays false and keeps its
    /// state, so the request comes at the next frame after the save.
    pub fn tick(w: *Warmth, created: u32, saving: bool) bool {
        if (created != w.seen) {
            w.seen = created;
            w.idle = 0;
            return false;
        }
        w.idle +|= 1;
        if (saving or w.idle < warm_frames or created == w.requested) return false;
        w.requested = created;
        return true;
    }
};

var stats: Stats = .{};
var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
var dir_len: usize = 0;
var build_id: u64 = 0;
/// Size of the driver cache at the last load or save. Change detection is by size alone: an unchanged size means no new
/// pipeline, so every save path skips the write. Only touched under `lock`, apart from `attach`.
var known_bytes: usize = 0;
var seed: ?[]u8 = null;

/// Serializes saves (the worker's and the main thread's at background and quit) and guards `known_bytes`.
var lock: ?*sdl.SDL_Mutex = null;
/// The device whose cache this module serves (set by `attach`): the state above is process-wide, so only that device's
/// `shutdown` may stop it.
var attached: ?*sdl.SDL_GPUDevice = null;

var warmth: Warmth = .{};
var worker: ?std.Thread = null;
var wake: ?*sdl.SDL_Semaphore = null;
var worker_device: ?*sdl.SDL_GPUDevice = null;
var stopping = std.atomic.Value(bool).init(false);
/// A warm save has been posted and has not finished.
var pending = std.atomic.Value(bool).init(false);

/// A fresh snapshot: the stats are written by the worker and read by `gk-ctl`, so they are copied with atomic loads.
pub fn status() Stats {
    return .{
        .enabled = stats.enabled,
        .loaded_bytes = stats.loaded_bytes,
        .saved_bytes = @atomicLoad(u64, &stats.saved_bytes, .monotonic),
        .saves = @atomicLoad(u32, &stats.saves, .monotonic),
    };
}

/// Reads the previous run's file and gives its payload to the SDL Vulkan patch; call right before `SDL_CreateGPUDevice`, and
/// `attach` (or `abandon`) right after. `dir` is the app's writable directory, `build` its version string.
pub fn prepare(dir: []const u8, build: []const u8) void {
    if (!vulkan_possible) return;
    stats = .{};
    known_bytes = 0;
    warmth = .{};
    if (dir.len == 0 or dir.len > dir_buf.len) return log.warn("disabled: no cache directory", .{});
    @memcpy(dir_buf[0..dir.len], dir);
    dir_len = dir.len;
    build_id = buildId(build);
    stats.enabled = true;
    removeStaleTemps(dir);
    if (read(std.heap.c_allocator, dir, build_id)) |loaded| {
        seed = loaded.file;
        GK_SetVulkanPipelineCacheSeed(loaded.payload.bytes.ptr, loaded.payload.bytes.len, loaded.payload.driver_version);
    }
}

/// After device creation: forgets the seed and logs what the driver cache started with.
pub fn attach(device: *sdl.SDL_GPUDevice) void {
    if (!vulkan_possible or !stats.enabled) return;
    stats.loaded_bytes = GK_GetVulkanPipelineCacheLoadedBytes(device);
    known_bytes = @intCast(stats.loaded_bytes);
    attached = device;
    if (lock == null) {
        lock = sdl.SDL_CreateMutex();
        if (lock == null) log.warn("warm and background saves disabled: no mutex ({s})", .{sdl.SDL_GetError()});
    }
    if (seed != null) {
        if (stats.loaded_bytes == 0) log.warn("ignored {s}: written for another GPU or driver", .{file_name}) else log.info("loaded {d} bytes", .{stats.loaded_bytes});
    } else log.info("no usable cache file", .{});
    abandon();
}

/// Drops the seed (device creation failed, or `attach` is done with it).
pub fn abandon() void {
    if (!vulkan_possible) return;
    GK_SetVulkanPipelineCacheSeed(null, 0, 0);
    if (seed) |file| std.heap.c_allocator.free(file);
    seed = null;
}

/// The driver's cache bytes, as `saveLocked` reads them. `get` has `GK_GetVulkanPipelineCacheData`'s contract.
const Vulkan = struct {
    device: *sdl.SDL_GPUDevice,

    fn get(v: Vulkan, out: ?*anyopaque, size: *usize, driver_version: *u32) bool {
        return GK_GetVulkanPipelineCacheData(v.device, out, size, driver_version);
    }
};

/// Writes the driver cache when it grew since the last load or save. Caller holds `lock`. A failure is logged and ignored.
fn saveLocked(src: anytype) void {
    var size: usize = 0;
    var driver_version: u32 = 0;
    // A header alone has no pipelines in it (some drivers, lavapipe for one, keep nothing in the object): nothing to persist.
    if (!src.get(null, &size, &driver_version) or size <= driver_header_bytes or size == known_bytes) return;
    if (size > max_bytes) return log.warn("not saved: {d} bytes exceeds the {d} byte cap", .{ size, max_bytes });
    const started = sdl.SDL_GetTicksNS();
    const gpa = std.heap.c_allocator;
    const buf = gpa.alloc(u8, envelope_bytes + size) catch return;
    defer gpa.free(buf);
    var got = size;
    // The driver may grow the cache between the two calls: VK_INCOMPLETE then, and the file is not written this time.
    if (!src.get(buf[envelope_bytes..].ptr, &got, &driver_version)) return log.warn("not saved: the driver returned no complete cache data (asked {d} bytes)", .{size});
    if (got <= driver_header_bytes or got > max_bytes) return log.warn("not saved: the driver returned {d} bytes", .{got});
    writeEnvelope(buf, got, driver_version, build_id);
    writeAtomic(gpa, dir_buf[0..dir_len], buf[0 .. envelope_bytes + got]) catch |err| return log.warn("not saved: {s}", .{hostlog.errorText(err)});
    known_bytes = got;
    @atomicStore(u64, &stats.saved_bytes, got, .monotonic);
    @atomicStore(u32, &stats.saves, stats.saves + 1, .monotonic);
    log.info("saved {d} bytes in {d} ms", .{ got, (sdl.SDL_GetTicksNS() - started) / std.time.ns_per_ms });
}

/// Writes the driver cache when it grew since the last load or save; nothing when the cache is off. Main thread, at background
/// and quit: waits for a warm save that is running, then writes. A failure is logged and ignored.
pub fn save(device: *sdl.SDL_GPUDevice) void {
    if (!vulkan_possible or !stats.enabled) return;
    const l = lock orelse return;
    sdl.SDL_LockMutex(l);
    defer sdl.SDL_UnlockMutex(l);
    saveLocked(Vulkan{ .device = device });
}

/// Once per frame, after present, on the frame thread: one atomic load and a compare. When the cache is warm (`Warmth`) it
/// wakes the worker, which saves off this thread. The first request starts the worker; nothing allocates after that.
pub fn tick(device: *sdl.SDL_GPUDevice) void {
    if (!vulkan_possible or !stats.enabled) return;
    if (!warmth.tick(GK_GetVulkanPipelinesCreated(device), pending.load(.acquire))) return;
    if (worker == null and !startWorker()) return;
    worker_device = device;
    pending.store(true, .release);
    sdl.SDL_SignalSemaphore(wake);
}

fn startWorker() bool {
    stopping.store(false, .release);
    wake = sdl.SDL_CreateSemaphore(0) orelse {
        log.warn("warm saves disabled: no semaphore ({s})", .{sdl.SDL_GetError()});
        return false;
    };
    // Small, but not smaller: glibc carves the static TLS out of the stack and pthread_create fails (EINVAL, which std treats
    // as unreachable) when it does not fit; 256 KiB was too little in a debug host.
    worker = std.Thread.spawn(.{ .stack_size = 1 << 20 }, workerMain, .{}) catch |err| {
        log.warn("warm saves disabled: no worker thread ({s})", .{hostlog.errorText(err)});
        sdl.SDL_DestroySemaphore(wake);
        wake = null;
        return false;
    };
    worker.?.setName(std_io, "gk-pcache") catch {};
    return true;
}

fn workerMain() void {
    while (true) {
        sdl.SDL_WaitSemaphore(wake);
        if (stopping.load(.acquire)) return;
        if (lock) |l| {
            sdl.SDL_LockMutex(l);
            saveLocked(Vulkan{ .device = worker_device.? });
            sdl.SDL_UnlockMutex(l);
        }
        pending.store(false, .release);
    }
}

/// Whether a warm save is posted or running: tests and tools wait on it.
pub fn busy() bool {
    return pending.load(.acquire);
}

/// Joins the worker and turns the cache off. Call it before `device` is destroyed, so no `vkGetPipelineCacheData` races its
/// destruction; a save that is running finishes first. Does nothing for any other device, so a second device without a cache
/// can be destroyed freely.
pub fn shutdown(device: *sdl.SDL_GPUDevice) void {
    if (attached != device) return;
    attached = null;
    if (worker) |t| {
        stopping.store(true, .release);
        sdl.SDL_SignalSemaphore(wake);
        t.join();
        worker = null;
        sdl.SDL_DestroySemaphore(wake);
        wake = null;
    }
    pending.store(false, .release);
    stats.enabled = false;
    if (lock) |l| {
        lock = null;
        sdl.SDL_DestroyMutex(l);
    }
}

/// Writes `"pipeline_cache":{...}` (a member of `gk-ctl get gpu`'s object) from `status()`.
pub fn writeJson(w: *std.Io.Writer) std.Io.Writer.Error!void {
    const s = stats;
    try w.print("\"pipeline_cache\":{{\"enabled\":{},\"loaded_bytes\":{d},\"saved_bytes\":{d},\"saves\":{d}}}", .{ s.enabled, s.loaded_bytes, s.saved_bytes, s.saves });
}

fn testEnvelope(gpa: std.mem.Allocator, payload_len: usize, driver_version: u32, build: u64) ![]u8 {
    const file = try gpa.alloc(u8, envelope_bytes + payload_len);
    for (file[envelope_bytes..], 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
    writeEnvelope(file, payload_len, driver_version, build);
    return file;
}

test "envelope round trips and every damage is refused" {
    const a = std.testing.allocator;
    const build = buildId("1.2.3");
    const file = try testEnvelope(a, 100, 0xabcd, build);
    defer a.free(file);
    const ok = try decode(file, build);
    try std.testing.expectEqual(@as(u32, 0xabcd), ok.driver_version);
    try std.testing.expectEqualSlices(u8, file[envelope_bytes..], ok.bytes);

    // Truncated payload: the length no longer accounts for the file.
    try std.testing.expectError(error.BadLength, decode(file[0 .. file.len - 1], build));
    try std.testing.expectError(error.TooSmall, decode(file[0 .. envelope_bytes - 1], build));
    try std.testing.expectError(error.TooSmall, decode("", build));
    // Trailing bytes.
    const longer = try a.alloc(u8, file.len + 1);
    defer a.free(longer);
    @memcpy(longer[0..file.len], file);
    longer[file.len] = 0;
    try std.testing.expectError(error.BadLength, decode(longer, build));
    // A wrong length field.
    const wrong = try a.dupe(u8, file);
    defer a.free(wrong);
    std.mem.writeInt(u32, wrong[8..12], 99, .little);
    try std.testing.expectError(error.BadLength, decode(wrong, build));
    // A flipped payload byte.
    const torn = try a.dupe(u8, file);
    defer a.free(torn);
    torn[envelope_bytes + 50] ^= 1;
    try std.testing.expectError(error.BadDigest, decode(torn, build));
    // Another build, magic, version.
    try std.testing.expectError(error.OtherBuild, decode(file, buildId("1.2.4")));
    const other = try a.dupe(u8, file);
    defer a.free(other);
    other[0] = 'X';
    try std.testing.expectError(error.BadMagic, decode(other, build));
    other[0] = 'G';
    std.mem.writeInt(u32, other[4..8], 2, .little);
    try std.testing.expectError(error.BadVersion, decode(other, build));
    // A payload smaller than the driver's own header holds no pipelines.
    const tiny = try testEnvelope(a, driver_header_bytes - 1, 1, build);
    defer a.free(tiny);
    try std.testing.expectError(error.TooSmall, decode(tiny, build));
}

test "the cap is inclusive: a payload of max_bytes loads, one more does not" {
    const a = std.testing.allocator;
    const build = buildId("x");
    const at_cap = try testEnvelope(a, max_bytes, 1, build);
    defer a.free(at_cap);
    try std.testing.expectEqual(max_bytes, (try decode(at_cap, build)).bytes.len);

    const over = try a.alloc(u8, envelope_bytes + max_bytes + 1);
    defer a.free(over);
    @memcpy(over[0..envelope_bytes], at_cap[0..envelope_bytes]);
    std.mem.writeInt(u32, over[8..12], max_bytes + 1, .little);
    try std.testing.expectError(error.TooLarge, decode(over, build));

    // The same through the file: a file of exactly the largest valid size reads back.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_storage: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_storage[0..try tmp.dir.realPathFile(std_io, ".", &dir_storage)];
    try writeAtomic(a, dir, at_cap);
    const loaded = read(a, dir, build).?;
    defer a.free(loaded.file);
    try std.testing.expectEqual(max_bytes, loaded.payload.bytes.len);
}

test "removeStaleTemps deletes interrupted saves and nothing else" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_storage: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_storage[0..try tmp.dir.realPathFile(std_io, ".", &dir_storage)];
    const names = [_][]const u8{ file_name, file_name ++ ".1a2b3c4d5e6f7a8b.tmp", file_name ++ ".ffff.tmp", "other.bin.1.tmp", "other.bin" };
    for (names) |name| try tmp.dir.writeFile(std_io, .{ .sub_path = name, .data = "x" });
    removeStaleTemps(dir);
    try tmp.dir.access(std_io, file_name, .{});
    try tmp.dir.access(std_io, "other.bin.1.tmp", .{});
    try tmp.dir.access(std_io, "other.bin", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std_io, names[1], .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std_io, names[2], .{}));
    removeStaleTemps("/nonexistent-gk-dir");
}

test "read ignores each damaged file and removes one from another build" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_storage: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_storage[0..try tmp.dir.realPathFile(std_io, ".", &dir_storage)];
    const build = buildId("1.0");
    try std.testing.expect(read(a, dir, build) == null);

    const file = try testEnvelope(a, 64, 7, build);
    defer a.free(file);
    try writeAtomic(a, dir, file);
    const loaded = read(a, dir, build).?;
    a.free(loaded.file);
    try std.testing.expectEqual(@as(u32, 7), loaded.payload.driver_version);

    try writeAtomic(a, dir, file[0 .. file.len - 5]);
    try std.testing.expect(read(a, dir, build) == null);
    try writeAtomic(a, dir, "garbage garbage garbage garbage garbage garbage garbage");
    try std.testing.expect(read(a, dir, build) == null);
    try std.testing.expect(read(a, "/nonexistent-gk-dir", build) == null);

    // A new app version: the file is dropped, not kept to be rejected on every launch.
    try writeAtomic(a, dir, file);
    try std.testing.expect(read(a, dir, buildId("1.1")) == null);
    try std.testing.expect(read(a, dir, build) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std_io, file_name, .{}));
}

test "Warmth fires once after warm_frames idle frames, only for new pipelines, and waits out a running save" {
    var w: Warmth = .{};
    // Nothing was ever created: never fires.
    for (0..warm_frames * 3) |_| try std.testing.expect(!w.tick(0, false));

    // A burst of pipelines keeps resetting the idle count.
    for (1..50) |created| try std.testing.expect(!w.tick(@intCast(created), false));
    // 49 pipelines, then idle: the idle frames before warm_frames do not fire, the warm_frames-th does.
    for (0..warm_frames - 1) |_| try std.testing.expect(!w.tick(49, false));
    try std.testing.expect(w.tick(49, false));
    // Once per warm period.
    for (0..warm_frames * 2) |_| try std.testing.expect(!w.tick(49, false));

    // A new pipeline and a warm period again: fires again. A running save postpones the request without losing it.
    try std.testing.expect(!w.tick(50, false));
    for (0..warm_frames + 10) |_| try std.testing.expect(!w.tick(50, true));
    try std.testing.expect(w.tick(50, false));
    try std.testing.expect(!w.tick(50, false));

    // The counter wraps: a different value is still new.
    try std.testing.expect(!w.tick(0, false));
    for (0..warm_frames - 1) |_| try std.testing.expect(!w.tick(0, false));
    try std.testing.expect(w.tick(0, false));
}

/// A stand-in for the driver: `bytes` is its whole cache, `incomplete` makes the second read fail like VK_INCOMPLETE.
const FakeDriver = struct {
    bytes: []const u8,
    incomplete: bool = false,

    fn get(f: FakeDriver, out: ?*anyopaque, size: *usize, driver_version: *u32) bool {
        driver_version.* = 9;
        const dst: [*]u8 = @ptrCast(out orelse {
            size.* = f.bytes.len;
            return true;
        });
        if (f.incomplete or size.* < f.bytes.len) return false;
        @memcpy(dst[0..f.bytes.len], f.bytes);
        size.* = f.bytes.len;
        return true;
    }
};

test "saveLocked writes the file whole, skips an unchanged size, rewrites on growth and never leaves a temporary file" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_storage: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_storage[0..try tmp.dir.realPathFile(std_io, ".", &dir_storage)];
    @memcpy(dir_buf[0..dir.len], dir);
    dir_len = dir.len;
    build_id = buildId("t");
    known_bytes = 0;
    stats = .{ .enabled = true };
    defer {
        stats = .{};
        known_bytes = 0;
    }

    var small: [100]u8 = undefined;
    for (&small, 0..) |*b, i| b.* = @truncate(i *% 13 +% 1);
    var big: [300]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 7 +% 3);

    // An incomplete read (the driver grew between the two calls) writes nothing and keeps no file.
    saveLocked(FakeDriver{ .bytes = &small, .incomplete = true });
    try std.testing.expect(read(a, dir, build_id) == null);
    try std.testing.expectEqual(@as(u32, 0), status().saves);

    saveLocked(FakeDriver{ .bytes = &small });
    const first = read(a, dir, build_id).?;
    try std.testing.expectEqualSlices(u8, &small, first.payload.bytes);
    try std.testing.expectEqual(@as(u32, 9), first.payload.driver_version);
    a.free(first.file);
    try std.testing.expectEqual(@as(u32, 1), status().saves);

    // Unchanged size: no second write.
    saveLocked(FakeDriver{ .bytes = &small });
    try std.testing.expectEqual(@as(u32, 1), status().saves);

    // Growth: the file is replaced whole.
    saveLocked(FakeDriver{ .bytes = &big });
    const second = read(a, dir, build_id).?;
    try std.testing.expectEqualSlices(u8, &big, second.payload.bytes);
    a.free(second.file);
    try std.testing.expectEqual(@as(u64, big.len), status().saved_bytes);

    // The atomic write leaves exactly the file: no temporary.
    var it_dir = try tmp.dir.openDir(std_io, ".", .{ .iterate = true });
    defer it_dir.close(std_io);
    var it = it_dir.iterate();
    var count: usize = 0;
    while (try it.next(std_io)) |entry| {
        try std.testing.expectEqualStrings(file_name, entry.name);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "removeStaleTemps clears a save that was killed mid-write and leaves the old file readable" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_storage: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_storage[0..try tmp.dir.realPathFile(std_io, ".", &dir_storage)];
    const build = buildId("1.0");
    const old = try testEnvelope(a, 64, 7, build);
    defer a.free(old);
    try writeAtomic(a, dir, old);
    try tmp.dir.writeFile(std_io, .{ .sub_path = file_name ++ ".0123456789abcdef.tmp", .data = old[0 .. old.len / 2] });
    removeStaleTemps(dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std_io, file_name ++ ".0123456789abcdef.tmp", .{}));
    const loaded = read(a, dir, build).?;
    defer a.free(loaded.file);
    try std.testing.expectEqualSlices(u8, old[envelope_bytes..], loaded.payload.bytes);
}
