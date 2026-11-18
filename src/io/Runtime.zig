//! The I/O runtime: one `std.Io`, a root directory, and a fixed-capacity table of tickets for async jobs.
//!
//! Threading: the Runtime API is single-threaded (the host's thread). Jobs run on `Io` worker threads and touch
//! only their own slot plus the thread-safe allocator, so the allocator passed to `create` must be thread-safe.
//! Completion is delivered by polling an atomic flag, never by a callback.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Status = @import("gk_foundation").Status;
const files = @import("files.zig");

pub const Error = files.Error;

/// What a job sees. `gpa` is the runtime allocator; job results must be allocated from it.
pub const Env = struct {
    io: Io,
    root: Dir,
    gpa: Allocator,
    /// Largest file a read may return (`Options.limit`).
    read_limit: Io.Limit,
};

/// `{gen: u32, index: u32}` packed into a u64 so a stale ticket is detected rather than dereferenced.
pub const Ticket = enum(u64) {
    none = 0,
    _,

    fn make(idx: u32, generation: u32) Ticket {
        return @fromBackingInt(@intCast((@as(u64, generation) << 32) | idx));
    }
    fn index(t: Ticket) u32 {
        return @truncate(@backingInt(t));
    }
    fn gen(t: Ticket) u32 {
        return @truncate(@backingInt(t) >> 32);
    }
};

pub const Poll = union(enum) {
    pending,
    done,
    failed: Status,
};

pub const Options = struct {
    /// Maximum tickets in flight or awaiting `take`/`release`.
    capacity: u32 = 64,
    limit: Io.Limit = files.default_read_limit,
};

const State = enum { free, running, finished };

const Slot = struct {
    gen: u32 = 1,
    state: State = .free,
    done: std.atomic.Value(bool) = .init(false),
    future: Io.Future(void) = undefined,
    rt: *Runtime = undefined,
    ctx: *anyopaque = undefined,
    run_fn: *const fn (*anyopaque, Env) anyerror![]u8 = undefined,
    free_fn: *const fn (*anyopaque, Allocator) void = undefined,
    // Written by the job before `done` is released.
    result: []u8 = &.{},
    status: Status = .ok,
};

fn jobMain(slot: *Slot) void {
    const rt = slot.rt;
    if (slot.run_fn(slot.ctx, rt.ioEnv())) |bytes| {
        slot.result = bytes;
        slot.status = .ok;
    } else |err| {
        slot.result = &.{};
        slot.status = @import("gk_foundation").fromError(files.translate(err));
    }
    slot.free_fn(slot.ctx, rt.gpa);
    slot.done.store(true, .release);
}

pub const Runtime = @This();

gpa: Allocator,
io: Io,
threaded: Io.Threaded,
owns_io: bool,
root: Dir,
slots: []Slot,
read_limit: Io.Limit,

/// Builds a runtime with its own `std.Io.Threaded`, rooted at `root_path` (created if missing; relative paths
/// resolve against the process cwd). For hosts without a Zig `main`.
pub fn create(gpa: Allocator, root_path: []const u8, options: Options) Error!*Runtime {
    return build(gpa, null, root_path, options);
}

/// Wraps an `Io` the Zig host already owns. `io` must outlive the runtime.
pub fn createWithIo(gpa: Allocator, io: Io, root_path: []const u8, options: Options) Error!*Runtime {
    return build(gpa, io, root_path, options);
}

fn build(gpa: Allocator, external: ?Io, root_path: []const u8, options: Options) Error!*Runtime {
    if (options.capacity == 0) return error.InvalidArgument;
    const rt = gpa.create(Runtime) catch return error.OutOfMemory;
    errdefer gpa.destroy(rt);
    const slots = gpa.alloc(Slot, options.capacity) catch return error.OutOfMemory;
    errdefer gpa.free(slots);
    rt.* = .{
        .gpa = gpa,
        .io = undefined,
        .threaded = undefined,
        .owns_io = external == null,
        .root = undefined,
        .slots = slots,
        .read_limit = options.limit,
    };
    if (external) |io| {
        rt.io = io;
    } else {
        rt.threaded = Io.Threaded.init(gpa, .{});
        rt.io = rt.threaded.io();
    }
    errdefer if (rt.owns_io) rt.threaded.deinit();
    for (slots) |*s| s.* = .{ .rt = rt };

    const cwd = Dir.cwd();
    cwd.createDirPath(rt.io, root_path) catch |e| return files.translate(e);
    rt.root = cwd.openDir(rt.io, root_path, .{ .iterate = true }) catch |e| return files.translate(e);
    return rt;
}

/// Cancels running jobs, drops unclaimed results and frees everything.
pub fn destroy(rt: *Runtime) void {
    for (rt.slots) |*s| {
        if (s.state == .free) continue;
        if (s.state == .running) _ = s.future.cancel(rt.io);
        rt.gpa.free(s.result);
    }
    rt.root.close(rt.io);
    if (rt.owns_io) rt.threaded.deinit();
    const gpa = rt.gpa;
    gpa.free(rt.slots);
    gpa.destroy(rt);
}

pub fn ioEnv(rt: *Runtime) Env {
    return .{ .io = rt.io, .root = rt.root, .gpa = rt.gpa, .read_limit = rt.read_limit };
}

// ---- tickets ---------------------------------------------------------------------------------------------

/// Starts `job` on the runtime's `Io`. `Job` declares
/// `pub fn run(job: *Job, env: Env) anyerror![]u8` (result allocated from `env.gpa`; return `&.{}` for none) and
/// optionally `pub fn deinit(job: *Job, gpa: Allocator) void` for memory the job owns, called once after `run`.
/// `job` is moved into the runtime on success, so callers may then free their own copies of buffers. On error the
/// job was not started, `deinit` has NOT run, and the caller still owns everything in it.
pub fn begin(rt: *Runtime, comptime Job: type, job: Job) Error!Ticket {
    const Thunk = struct {
        fn run(ctx: *anyopaque, env: Env) anyerror![]u8 {
            const j: *Job = @ptrCast(@alignCast(ctx));
            return j.run(env);
        }
        fn free(ctx: *anyopaque, gpa: Allocator) void {
            const j: *Job = @ptrCast(@alignCast(ctx));
            if (@hasDecl(Job, "deinit")) j.deinit(gpa);
            gpa.destroy(j);
        }
    };
    const boxed = rt.gpa.create(Job) catch return error.OutOfMemory;
    boxed.* = job;
    errdefer rt.gpa.destroy(boxed);

    const idx = rt.freeSlot() orelse return error.CapacityExceeded;
    const slot = &rt.slots[idx];
    slot.ctx = boxed;
    slot.run_fn = Thunk.run;
    slot.free_fn = Thunk.free;
    slot.result = &.{};
    slot.status = .ok;
    slot.done.store(false, .monotonic);
    slot.future = if (rt.io.concurrent(jobMain, .{slot})) |f| f else |_| rt.io.async(jobMain, .{slot});
    slot.state = .running;
    return .make(idx, slot.gen);
}

fn freeSlot(rt: *Runtime) ?u32 {
    for (rt.slots, 0..) |s, i| if (s.state == .free) return @intCast(i);
    return null;
}

fn lookup(rt: *Runtime, t: Ticket) ?*Slot {
    if (t == .none or t.index() >= rt.slots.len) return null;
    const s = &rt.slots[t.index()];
    if (s.state == .free or s.gen != t.gen()) return null;
    return s;
}

fn settle(rt: *Runtime, s: *Slot) void {
    if (s.state == .running and s.done.load(.acquire)) {
        _ = s.future.await(rt.io); // the job has already returned, so this does not block
        s.state = .finished;
    }
}

/// Non-blocking. A stale or released ticket reports `failed(.stale_handle)`.
pub fn poll(rt: *Runtime, t: Ticket) Poll {
    const s = rt.lookup(t) orelse return .{ .failed = .stale_handle };
    rt.settle(s);
    if (s.state == .running) return .pending;
    return if (s.status == .ok) .done else .{ .failed = s.status };
}

/// Requests cancellation and waits for the job to stop (blocking). Afterwards the ticket polls
/// `failed(.canceled)`. A job that already finished is also reported canceled and its result dropped. Does not
/// release the ticket.
pub fn cancel(rt: *Runtime, t: Ticket) void {
    const s = rt.lookup(t) orelse return;
    if (s.state == .running) {
        _ = s.future.cancel(rt.io);
        s.state = .finished;
    }
    rt.gpa.free(s.result);
    s.result = &.{};
    s.status = .canceled;
}

/// Transfers the finished job's result bytes to the caller (free with the runtime allocator; may be empty) and
/// releases the ticket. `error.Pending` if still running; a failed job returns its status as the matching error.
pub fn take(rt: *Runtime, t: Ticket) ![]u8 {
    const s = rt.lookup(t) orelse return error.StaleHandle;
    rt.settle(s);
    if (s.state == .running) return error.Pending;
    const status = s.status;
    const bytes = s.result;
    s.result = &.{};
    rt.freeUp(s);
    return switch (status) {
        .ok => bytes,
        .not_found => error.NotFound,
        .already_exists => error.AlreadyExists,
        .invalid_argument => error.InvalidArgument,
        .capacity_exceeded => error.CapacityExceeded,
        .out_of_memory => error.OutOfMemory,
        .canceled => error.Canceled,
        .corrupt_data => error.CorruptData,
        .version_mismatch => error.VersionMismatch,
        .schema_mismatch => error.SchemaMismatch,
        else => error.IoError,
    };
}

/// Releases a ticket in any state. A running job is canceled first (blocking); its result is dropped.
pub fn release(rt: *Runtime, t: Ticket) void {
    const s = rt.lookup(t) orelse return;
    if (s.state == .running) _ = s.future.cancel(rt.io);
    rt.gpa.free(s.result);
    s.result = &.{};
    rt.freeUp(s);
}

fn freeUp(_: *Runtime, s: *Slot) void {
    s.state = .free;
    s.gen +%= 1;
    if (s.gen == 0) s.gen = 1; // 0 is the invalid ticket's generation
}

// ---- built-in jobs and synchronous file helpers ------------------------------------------------------------

const ReadJob = struct {
    path: []u8,
    pub fn run(j: *ReadJob, env: Env) anyerror![]u8 {
        return files.readFile(env.root, env.io, env.gpa, j.path, env.read_limit);
    }
    pub fn deinit(j: *ReadJob, gpa: Allocator) void {
        gpa.free(j.path);
    }
};

const WriteJob = struct {
    path: []u8,
    data: []u8,
    pub fn run(j: *WriteJob, env: Env) anyerror![]u8 {
        try files.writeAtomic(env.root, env.io, env.gpa, j.path, j.data);
        return &.{};
    }
    pub fn deinit(j: *WriteJob, gpa: Allocator) void {
        gpa.free(j.path);
        gpa.free(j.data);
    }
};

const RenameJob = struct {
    from: []u8,
    to: []u8,
    pub fn run(j: *RenameJob, env: Env) anyerror![]u8 {
        try files.rename(env.root, env.io, j.from, j.to);
        return &.{};
    }
    pub fn deinit(j: *RenameJob, gpa: Allocator) void {
        gpa.free(j.from);
        gpa.free(j.to);
    }
};

const DeleteJob = struct {
    path: []u8,
    pub fn run(j: *DeleteJob, env: Env) anyerror![]u8 {
        try files.delete(env.root, env.io, j.path);
        return &.{};
    }
    pub fn deinit(j: *DeleteJob, gpa: Allocator) void {
        gpa.free(j.path);
    }
};

fn dupe(rt: *Runtime, bytes: []const u8) Error![]u8 {
    return rt.gpa.dupe(u8, bytes) catch error.OutOfMemory;
}

/// Ticket result: the file's bytes.
pub fn beginRead(rt: *Runtime, path: []const u8) Error!Ticket {
    const p = try rt.dupe(path);
    errdefer rt.gpa.free(p);
    return rt.begin(ReadJob, .{ .path = p });
}

/// Atomic write; copies `data`. Ticket result: empty.
pub fn beginWrite(rt: *Runtime, path: []const u8, data: []const u8) Error!Ticket {
    const p = try rt.dupe(path);
    errdefer rt.gpa.free(p);
    const d = try rt.dupe(data);
    errdefer rt.gpa.free(d);
    return rt.begin(WriteJob, .{ .path = p, .data = d });
}

pub fn beginRename(rt: *Runtime, from: []const u8, to: []const u8) Error!Ticket {
    const f = try rt.dupe(from);
    errdefer rt.gpa.free(f);
    const t = try rt.dupe(to);
    errdefer rt.gpa.free(t);
    return rt.begin(RenameJob, .{ .from = f, .to = t });
}

pub fn beginDelete(rt: *Runtime, path: []const u8) Error!Ticket {
    const p = try rt.dupe(path);
    errdefer rt.gpa.free(p);
    return rt.begin(DeleteJob, .{ .path = p });
}

/// Caller frees the result with the runtime allocator.
pub fn readFile(rt: *Runtime, path: []const u8) Error![]u8 {
    return files.readFile(rt.root, rt.io, rt.gpa, path, rt.read_limit);
}

pub fn writeFileAtomic(rt: *Runtime, path: []const u8, data: []const u8) Error!void {
    return files.writeAtomic(rt.root, rt.io, rt.gpa, path, data);
}

pub fn renameFile(rt: *Runtime, from: []const u8, to: []const u8) Error!void {
    return files.rename(rt.root, rt.io, from, to);
}

pub fn deleteFile(rt: *Runtime, path: []const u8) Error!void {
    return files.delete(rt.root, rt.io, path);
}

pub fn fileExists(rt: *Runtime, path: []const u8) bool {
    return files.exists(rt.root, rt.io, path);
}

pub fn listDir(rt: *Runtime, path: []const u8) Error!files.Listing {
    return files.list(rt.root, rt.io, rt.gpa, path);
}

// ---- tests -------------------------------------------------------------------------------------------------

fn testRoot(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(std.testing.io, buf);
    return buf[0..n];
}

fn waitDone(rt: *Runtime, t: Ticket) !Poll {
    var spins: usize = 0;
    while (spins < 50_000) : (spins += 1) {
        const p = rt.poll(t);
        if (p != .pending) return p;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

test "sync atomic write, read, rename, delete, list" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const rt = try create(std.testing.allocator, try testRoot(&tmp, &buf), .{});
    defer rt.destroy();

    try rt.writeFileAtomic("a/b.txt", "hello");
    try std.testing.expect(!rt.fileExists("a/b.txt.tmp"));
    const got = try rt.readFile("a/b.txt");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("hello", got);

    try rt.writeFileAtomic("a/b.txt", "second"); // overwrite
    const got2 = try rt.readFile("a/b.txt");
    defer std.testing.allocator.free(got2);
    try std.testing.expectEqualStrings("second", got2);

    try rt.renameFile("a/b.txt", "a/c.txt");
    try std.testing.expectError(error.NotFound, rt.readFile("a/b.txt"));
    try rt.writeFileAtomic("a/z.txt", "z");
    var l = try rt.listDir("a");
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 2), l.entries.len);
    try std.testing.expectEqualStrings("c.txt", l.entries[0].name);
    try std.testing.expectEqualStrings("z.txt", l.entries[1].name);

    try rt.deleteFile("a/c.txt");
    try std.testing.expectError(error.NotFound, rt.deleteFile("a/c.txt"));
    try std.testing.expectError(error.InvalidArgument, rt.readFile("../x"));
    try std.testing.expectError(error.InvalidArgument, rt.readFile("/etc/passwd"));
}

test "tickets: write then read, stale detection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const rt = try create(std.testing.allocator, try testRoot(&tmp, &buf), .{ .capacity = 2 });
    defer rt.destroy();

    const w = try rt.beginWrite("s.json", "{\"x\":1}");
    try std.testing.expectEqual(Poll.done, try waitDone(rt, w));
    const empty = try rt.take(w);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectEqual(Poll{ .failed = .stale_handle }, rt.poll(w)); // released
    try std.testing.expectError(error.StaleHandle, rt.take(w));

    const r = try rt.beginRead("s.json");
    try std.testing.expectEqual(Poll.done, try waitDone(rt, r));
    const bytes = try rt.take(r);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"x\":1}", bytes);

    try std.testing.expectEqual(Poll{ .failed = .stale_handle }, rt.poll(.none));
}

test "tickets: failure status, capacity, cancel, release" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const rt = try create(std.testing.allocator, try testRoot(&tmp, &buf), .{ .capacity = 2 });
    defer rt.destroy();

    const missing = try rt.beginRead("nope");
    try std.testing.expectEqual(Poll{ .failed = .not_found }, try waitDone(rt, missing));
    try std.testing.expectError(error.NotFound, rt.take(missing));

    const a = try rt.beginDelete("nope");
    const b = try rt.beginDelete("nope2");
    try std.testing.expectError(error.CapacityExceeded, rt.beginDelete("nope3"));
    _ = try waitDone(rt, a);
    rt.cancel(a);
    try std.testing.expectEqual(Poll{ .failed = .canceled }, rt.poll(a));
    rt.release(a);
    rt.release(b);
    try std.testing.expectEqual(Poll{ .failed = .stale_handle }, rt.poll(a));

    // A slot is reusable and gets a fresh generation.
    const c = try rt.beginDelete("nope");
    try std.testing.expect(c != a);
    rt.release(c);
}

test "custom job" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const rt = try create(std.testing.allocator, try testRoot(&tmp, &buf), .{});
    defer rt.destroy();

    const Job = struct {
        n: u8,
        pub fn run(j: *@This(), env: Env) anyerror![]u8 {
            return env.gpa.dupe(u8, &[_]u8{ j.n, j.n });
        }
    };
    const t = try rt.begin(Job, .{ .n = 7 });
    _ = try waitDone(rt, t);
    const bytes = try rt.take(t);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 7, 7 }, bytes);
}

test "reads honour the runtime read limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const rt = try create(std.testing.allocator, try testRoot(&tmp, &buf), .{ .limit = .limited(4) });
    defer rt.destroy();

    try rt.writeFileAtomic("big", "0123456789");
    try std.testing.expectError(error.CapacityExceeded, rt.readFile("big"));
    const t = try rt.beginRead("big");
    try std.testing.expectEqual(Poll{ .failed = .capacity_exceeded }, try waitDone(rt, t));
    rt.release(t);

    try rt.writeFileAtomic("small", "ab");
    const t2 = try rt.beginRead("small");
    try std.testing.expectEqual(Poll.done, try waitDone(rt, t2));
    const bytes = try rt.take(t2);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("ab", bytes);
}

test "path checks, unique tmp names, orphan tmp files are hidden" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const rt = try create(std.testing.allocator, try testRoot(&tmp, &buf), .{});
    defer rt.destroy();

    try std.testing.expectError(error.InvalidArgument, rt.writeFileAtomic("a\\b", "x"));
    try std.testing.expectError(error.InvalidArgument, rt.writeFileAtomic("C:x", "x"));
    try std.testing.expectError(error.InvalidArgument, rt.readFile("f.txt:stream"));

    try rt.writeFileAtomic("d/f", "1");
    try rt.writeFileAtomic("d/f", "2");
    try rt.writeFileAtomic("d/f.0123abcd.tmp", "orphan"); // as a crash would leave
    var l = try rt.listDir("d");
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 1), l.entries.len);
    try std.testing.expectEqualStrings("f", l.entries[0].name);
    const got = try rt.readFile("d/f");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("2", got);
}
