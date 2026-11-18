//! Save slots over gk_io. A slot is `<dir>/<slot>.json` plus `.bak` (the previous good save) and
//! `.corrupt-<n>` files for quarantined data.
//!
//! Save: validate the new bytes, rotate a valid current file to `.bak`, then write atomically. A corrupt current
//! file is quarantined as `.corrupt-<n>` and a newer-format one as `.newer-<n>`; neither touches `.bak`, so a good
//! backup is never overwritten. Load: take the primary; if it is corrupt, quarantine it and fall back to `.bak`. A
//! file from a newer envelope format is `VersionMismatch` and is left alone by load.
//!
//! One operation per slot at a time: a second sync or async operation on a slot that is in flight returns
//! `error.Pending` (maps to `Status.pending`). The `Store` must stay at a fixed address and outlive its tickets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const io = @import("gk_io");
const files = io.files;
const Runtime = io.Runtime;
const Env = io.Env;
const Ticket = io.Ticket;
const Doc = @import("doc.zig");

pub const Error = files.Error;

pub const Source = enum(u8) { primary, backup };

pub const Loaded = struct {
    /// Envelope bytes, owned by the runtime allocator.
    bytes: []u8,
    source: Source,
    /// Files quarantined during this load (corrupt primary and/or backup).
    quarantined: u32,

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        gpa.free(l.bytes);
        l.* = undefined;
    }
};

pub const LoadedDoc = struct {
    doc: Doc,
    source: Source,
    quarantined: u32,
};

pub const default_dir = "saves";

fn checkSlot(slot: []const u8) Error!void {
    if (slot.len == 0 or slot.len > 64) return error.InvalidArgument;
    for (slot) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
        else => return error.InvalidArgument,
    };
}

fn primaryPath(gpa: Allocator, dir: []const u8, slot: []const u8) Error![]u8 {
    try checkSlot(slot);
    const r = if (dir.len == 0)
        std.fmt.allocPrint(gpa, "{s}.json", .{slot})
    else
        std.fmt.allocPrint(gpa, "{s}/{s}.json", .{ dir, slot });
    return r catch error.OutOfMemory;
}

fn docError(e: Doc.Error) Error {
    return switch (e) {
        error.CorruptData => error.CorruptData,
        error.VersionMismatch => error.VersionMismatch,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Renames `path` to the first free `<path>.<kind>-<n>` (kind is "corrupt" or "newer"); returns n. The last
/// number is overwritten if all are taken.
fn quarantine(env: Env, path: []const u8, comptime kind: []const u8) Error!u32 {
    const max_n = 9999;
    var n: u32 = 1;
    while (n < max_n) : (n += 1) {
        const name = std.fmt.allocPrint(env.gpa, "{s}." ++ kind ++ "-{d}", .{ path, n }) catch return error.OutOfMemory;
        defer env.gpa.free(name);
        if (!files.exists(env.root, env.io, name)) {
            try files.rename(env.root, env.io, path, name);
            return n;
        }
    }
    const name = std.fmt.allocPrint(env.gpa, "{s}." ++ kind ++ "-{d}", .{ path, max_n }) catch return error.OutOfMemory;
    defer env.gpa.free(name);
    try files.rename(env.root, env.io, path, name);
    return max_n;
}

fn saveImpl(env: Env, dir: []const u8, slot: []const u8, bytes: []const u8) Error!void {
    const primary = try primaryPath(env.gpa, dir, slot);
    defer env.gpa.free(primary);
    Doc.validate(env.gpa, bytes) catch |e| return docError(e);
    const backup = std.fmt.allocPrint(env.gpa, "{s}.bak", .{primary}) catch return error.OutOfMemory;
    defer env.gpa.free(backup);

    if (files.exists(env.root, env.io, primary)) {
        const current = try files.readFile(env.root, env.io, env.gpa, primary, env.read_limit);
        defer env.gpa.free(current);
        if (Doc.validate(env.gpa, current)) {
            try files.rename(env.root, env.io, primary, backup);
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not ours to read or discard, and it must not displace the good backup either.
            error.VersionMismatch => _ = try quarantine(env, primary, "newer"),
            error.CorruptData => _ = try quarantine(env, primary, "corrupt"),
        }
    }
    try files.writeAtomic(env.root, env.io, env.gpa, primary, bytes);
}

fn loadImpl(env: Env, dir: []const u8, slot: []const u8) Error!Loaded {
    const primary = try primaryPath(env.gpa, dir, slot);
    defer env.gpa.free(primary);
    const backup = std.fmt.allocPrint(env.gpa, "{s}.bak", .{primary}) catch return error.OutOfMemory;
    defer env.gpa.free(backup);

    var quarantined: u32 = 0;
    const candidates = [_]struct { []const u8, Source }{ .{ primary, .primary }, .{ backup, .backup } };
    for (candidates) |c| {
        const path, const source = c;
        const bytes = files.readFile(env.root, env.io, env.gpa, path, env.read_limit) catch |e| switch (e) {
            error.NotFound => continue,
            else => return e,
        };
        if (Doc.validate(env.gpa, bytes)) {
            return .{ .bytes = bytes, .source = source, .quarantined = quarantined };
        } else |e| {
            env.gpa.free(bytes);
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.VersionMismatch => return error.VersionMismatch,
                error.CorruptData => {
                    _ = try quarantine(env, path, "corrupt");
                    quarantined += 1;
                },
            }
        }
    }
    return if (quarantined > 0) error.CorruptData else error.NotFound;
}

const SaveJob = struct {
    store: *Store,
    dir: []u8,
    slot: []u8,
    bytes: []u8,
    pub fn run(j: *SaveJob, env: Env) anyerror![]u8 {
        try saveImpl(env, j.dir, j.slot, j.bytes);
        return &.{};
    }
    pub fn deinit(j: *SaveJob, gpa: Allocator) void {
        j.store.release(j.slot);
        gpa.free(j.dir);
        gpa.free(j.slot);
        gpa.free(j.bytes);
    }
};

/// Result layout: `[source: u8][quarantined: u8 (saturating)]` then the envelope bytes.
const LoadJob = struct {
    store: *Store,
    dir: []u8,
    slot: []u8,
    pub fn run(j: *LoadJob, env: Env) anyerror![]u8 {
        var l = try loadImpl(env, j.dir, j.slot);
        defer l.deinit(env.gpa);
        const out = try env.gpa.alloc(u8, 2 + l.bytes.len);
        out[0] = @backingInt(l.source);
        out[1] = @intCast(@min(l.quarantined, 255));
        @memcpy(out[2..], l.bytes);
        return out;
    }
    pub fn deinit(j: *LoadJob, gpa: Allocator) void {
        j.store.release(j.slot);
        gpa.free(j.dir);
        gpa.free(j.slot);
    }
};

const DeleteJob = struct {
    store: *Store,
    dir: []u8,
    slot: []u8,
    pub fn run(j: *DeleteJob, env: Env) anyerror![]u8 {
        try deleteImpl(env, j.dir, j.slot);
        return &.{};
    }
    pub fn deinit(j: *DeleteJob, gpa: Allocator) void {
        j.store.release(j.slot);
        gpa.free(j.dir);
        gpa.free(j.slot);
    }
};

pub const Store = @This();

rt: *Runtime,
/// Directory (relative to the runtime root) holding the slot files; borrowed, must outlive the store.
dir: []const u8,
/// Slots with an operation in flight. Jobs release their slot from worker threads, hence the lock.
busy: std.ArrayList([]u8) = .empty,
busy_lock: std.atomic.Mutex = .unlocked,

pub fn init(rt: *Runtime, dir: []const u8) Store {
    return .{ .rt = rt, .dir = dir };
}

/// Call after every ticket from this store has completed or been released.
pub fn deinit(s: *Store) void {
    for (s.busy.items) |b| s.rt.gpa.free(b);
    s.busy.deinit(s.rt.gpa);
    s.* = undefined;
}

fn lockBusy(s: *Store) void {
    while (!s.busy_lock.tryLock()) std.atomic.spinLoopHint();
}

/// Marks `slot` busy (`Pending` when it already is); pair with `release`. Every operation here does it for itself;
/// it is public so a caller can hold a slot across its own work, and so tests can hold one.
pub fn acquire(s: *Store, slot: []const u8) Error!void {
    try checkSlot(slot);
    s.lockBusy();
    defer s.busy_lock.unlock();
    for (s.busy.items) |b| if (std.mem.eql(u8, b, slot)) return error.Pending;
    const copy = s.rt.gpa.dupe(u8, slot) catch return error.OutOfMemory;
    s.busy.append(s.rt.gpa, copy) catch {
        s.rt.gpa.free(copy);
        return error.OutOfMemory;
    };
}

pub fn release(s: *Store, slot: []const u8) void {
    s.lockBusy();
    defer s.busy_lock.unlock();
    for (s.busy.items, 0..) |b, i| {
        if (std.mem.eql(u8, b, slot)) {
            s.rt.gpa.free(b);
            _ = s.busy.swapRemove(i);
            return;
        }
    }
}

// ---- synchronous (tests, tools) ------------------------------------------------------------------------------

/// `bytes` is a complete envelope (see `Doc.write`); it is validated before anything on disk changes.
pub fn save(s: *Store, slot: []const u8, bytes: []const u8) Error!void {
    try s.acquire(slot);
    defer s.release(slot);
    return saveImpl(s.rt.ioEnv(), s.dir, slot, bytes);
}

/// `NotFound` when the slot has never been saved; `CorruptData` when every file was corrupt (all quarantined).
pub fn load(s: *Store, slot: []const u8) Error!Loaded {
    try s.acquire(slot);
    defer s.release(slot);
    return loadImpl(s.rt.ioEnv(), s.dir, slot);
}

pub fn saveDoc(s: *Store, slot: []const u8, doc: *Doc) Error!void {
    const bytes = try doc.write(s.rt.gpa);
    defer s.rt.gpa.free(bytes);
    return s.save(slot, bytes);
}

pub fn loadDoc(s: *Store, slot: []const u8) Error!LoadedDoc {
    var l = try s.load(slot);
    defer l.deinit(s.rt.gpa);
    const doc = Doc.parse(s.rt.gpa, l.bytes) catch |e| return docError(e);
    return .{ .doc = doc, .source = l.source, .quarantined = l.quarantined };
}

fn deleteImpl(env: Env, dir: []const u8, slot: []const u8) Error!void {
    const primary = try primaryPath(env.gpa, dir, slot);
    defer env.gpa.free(primary);
    const backup = std.fmt.allocPrint(env.gpa, "{s}.bak", .{primary}) catch return error.OutOfMemory;
    defer env.gpa.free(backup);
    var any = false;
    for ([_][]const u8{ primary, backup }) |p| {
        files.delete(env.root, env.io, p) catch |e| switch (e) {
            error.NotFound => continue,
            else => return e,
        };
        any = true;
    }
    if (!any) return error.NotFound;
}

/// Removes the slot's primary and backup (quarantined files stay for inspection).
pub fn delete(s: *Store, slot: []const u8) Error!void {
    try s.acquire(slot);
    defer s.release(slot);
    return deleteImpl(s.rt.ioEnv(), s.dir, slot);
}

// ---- ticket-based (hosts) -------------------------------------------------------------------------------------

/// Copies `bytes`. Poll with `rt.poll`, then `rt.take` (empty result) or `rt.release`. The slot stays busy until the
/// job ends (completion, failure or release).
pub fn beginSave(s: *Store, slot: []const u8, bytes: []const u8) Error!Ticket {
    try s.acquire(slot);
    errdefer s.release(slot);
    const gpa = s.rt.gpa;
    const d = gpa.dupe(u8, s.dir) catch return error.OutOfMemory;
    errdefer gpa.free(d);
    const sl = gpa.dupe(u8, slot) catch return error.OutOfMemory;
    errdefer gpa.free(sl);
    const b = gpa.dupe(u8, bytes) catch return error.OutOfMemory;
    errdefer gpa.free(b);
    return s.rt.begin(SaveJob, .{ .store = s, .dir = d, .slot = sl, .bytes = b });
}

pub fn beginLoad(s: *Store, slot: []const u8) Error!Ticket {
    try s.acquire(slot);
    errdefer s.release(slot);
    const gpa = s.rt.gpa;
    const d = gpa.dupe(u8, s.dir) catch return error.OutOfMemory;
    errdefer gpa.free(d);
    const sl = gpa.dupe(u8, slot) catch return error.OutOfMemory;
    errdefer gpa.free(sl);
    return s.rt.begin(LoadJob, .{ .store = s, .dir = d, .slot = sl });
}

/// Ticketed `delete`. Acquires the slot here, so a slot with an operation in flight is `Pending` synchronously; the
/// job frees it when it ends. The ticket result is empty; `NotFound` fails the ticket when no file existed.
pub fn beginDelete(s: *Store, slot: []const u8) Error!Ticket {
    try s.acquire(slot);
    errdefer s.release(slot);
    const gpa = s.rt.gpa;
    const d = gpa.dupe(u8, s.dir) catch return error.OutOfMemory;
    errdefer gpa.free(d);
    const sl = gpa.dupe(u8, slot) catch return error.OutOfMemory;
    errdefer gpa.free(sl);
    return s.rt.begin(DeleteJob, .{ .store = s, .dir = d, .slot = sl });
}

/// Finishes a `beginLoad` ticket that polled `.done` (otherwise `Pending`) and releases it.
pub fn takeLoad(s: *Store, t: Ticket) Error!Loaded {
    const raw = s.rt.take(t) catch |e| return files.translate(e);
    if (raw.len < 2) {
        s.rt.gpa.free(raw);
        return error.CorruptData;
    }
    defer s.rt.gpa.free(raw);
    return .{
        .bytes = s.rt.gpa.dupe(u8, raw[2..]) catch return error.OutOfMemory,
        .source = @fromBackingInt(@intCast(raw[0])),
        .quarantined = raw[1],
    };
}

// ---- tests -----------------------------------------------------------------------------------------------------

const Module = @import("module.zig").Module;
const Counter = Module(struct { n: u32 = 0 }, .{ .id = "counter", .version = 1 });

fn testRt(tmp: *std.testing.TmpDir) !*Runtime {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    return Runtime.create(std.testing.allocator, buf[0..n], .{});
}

fn docBytes(n: u32) ![]u8 {
    var d = Doc.init(std.testing.allocator);
    defer d.deinit();
    try d.setMeta("t", n);
    try d.put(Counter, .{ .n = n });
    return d.write(std.testing.allocator);
}

fn counterOf(l: *Loaded) !u32 {
    var d = try Doc.parse(std.testing.allocator, l.bytes);
    defer d.deinit();
    const p = (try d.get(Counter, std.testing.allocator)).?;
    defer p.deinit();
    return p.value.n;
}

test "save keeps previous as .bak, load reads primary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();

    try std.testing.expectError(error.NotFound, st.load("main"));
    for ([_]u32{ 1, 2, 3 }) |n| {
        const b = try docBytes(n);
        defer std.testing.allocator.free(b);
        try st.save("main", b);
    }
    var l = try st.load("main");
    defer l.deinit(rt.gpa);
    try std.testing.expectEqual(Source.primary, l.source);
    try std.testing.expectEqual(@as(u32, 3), try counterOf(&l));
    const bak = try rt.readFile("saves/main.json.bak");
    defer rt.gpa.free(bak);
    try std.testing.expect(std.mem.indexOf(u8, bak, "\"n\":2") != null);
    try std.testing.expect(!rt.fileExists("saves/main.json.tmp"));
}

test "corrupt primary is quarantined, backup used; corrupt save never clobbers the backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();

    for ([_]u32{ 1, 2 }) |n| {
        const b = try docBytes(n);
        defer std.testing.allocator.free(b);
        try st.save("s", b);
    }
    try rt.writeFileAtomic("saves/s.json", "{ truncated");
    var l = try st.load("s");
    defer l.deinit(rt.gpa);
    try std.testing.expectEqual(Source.backup, l.source);
    try std.testing.expectEqual(@as(u32, 1), l.quarantined);
    try std.testing.expectEqual(@as(u32, 1), try counterOf(&l));
    try std.testing.expect(rt.fileExists("saves/s.json.corrupt-1"));
    try std.testing.expect(!rt.fileExists("saves/s.json"));

    // Save after loading from backup: no primary to rotate, backup stays.
    const b3 = try docBytes(3);
    defer std.testing.allocator.free(b3);
    try st.save("s", b3);
    // Corrupt the primary again and save: the corrupt file is quarantined (#2), .bak keeps the last good one.
    try rt.writeFileAtomic("saves/s.json", "garbage");
    const b4 = try docBytes(4);
    defer std.testing.allocator.free(b4);
    try st.save("s", b4);
    try std.testing.expect(rt.fileExists("saves/s.json.corrupt-2"));
    const bak = try rt.readFile("saves/s.json.bak");
    defer rt.gpa.free(bak);
    try std.testing.expect(std.mem.indexOf(u8, bak, "\"n\":1") != null);

    // Everything corrupt: CorruptData, files quarantined, then NotFound.
    try rt.writeFileAtomic("saves/s.json", "x");
    try rt.writeFileAtomic("saves/s.json.bak", "y");
    try std.testing.expectError(error.CorruptData, st.load("s"));
    try std.testing.expectError(error.NotFound, st.load("s"));
}

test "invalid input and newer-format files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();

    try std.testing.expectError(error.CorruptData, st.save("s", "nope"));
    try std.testing.expectError(error.InvalidArgument, st.save("../s", "nope"));
    try std.testing.expectError(error.InvalidArgument, st.load(""));

    try rt.writeFileAtomic("saves/s.json", "{\"schemaVersion\":2,\"modules\":{}}");
    try std.testing.expectError(error.VersionMismatch, st.load("s"));
    try std.testing.expect(rt.fileExists("saves/s.json")); // not quarantined
}

test "typed docs through the store, delete" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, "");
    defer st.deinit();

    var d = Doc.init(rt.gpa);
    defer d.deinit();
    try d.setMeta("b1", 42);
    try d.put(Counter, .{ .n = 9 });
    try st.saveDoc("slot-1", &d);

    var ld = try st.loadDoc("slot-1");
    defer ld.doc.deinit();
    try std.testing.expectEqual(@as(i64, 42), ld.doc.written_at);
    const p = (try ld.doc.get(Counter, rt.gpa)).?;
    defer p.deinit();
    try std.testing.expectEqual(@as(u32, 9), p.value.n);

    try st.delete("slot-1");
    try std.testing.expectError(error.NotFound, st.delete("slot-1"));
}

fn waitDone(rt: *Runtime, t: Ticket) !void {
    var i: usize = 0;
    while (i < 50_000) : (i += 1) {
        if (rt.poll(t) != .pending) return;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

test "async begin/poll" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();

    const lt0 = try st.beginLoad("a");
    try waitDone(rt, lt0);
    try std.testing.expectEqual(io.Poll{ .failed = .not_found }, rt.poll(lt0));
    try std.testing.expectError(error.NotFound, st.takeLoad(lt0));

    const b1 = try docBytes(1);
    defer std.testing.allocator.free(b1);
    const b2 = try docBytes(2);
    defer std.testing.allocator.free(b2);
    const t1 = try st.beginSave("a", b1);
    try waitDone(rt, t1);
    rt.gpa.free(try rt.take(t1));
    const t2 = try st.beginSave("a", b2);
    try waitDone(rt, t2);
    rt.gpa.free(try rt.take(t2));

    try rt.writeFileAtomic("saves/a.json", "broken");
    const lt = try st.beginLoad("a");
    try waitDone(rt, lt);
    var l = try st.takeLoad(lt);
    defer l.deinit(rt.gpa);
    try std.testing.expectEqual(Source.backup, l.source);
    try std.testing.expectEqual(@as(u32, 1), l.quarantined);
    try std.testing.expectEqual(@as(u32, 1), try counterOf(&l));

    const bad = try st.beginSave("a", "junk");
    try waitDone(rt, bad);
    try std.testing.expectError(error.CorruptData, rt.take(bad));
}

test "newer-format primary is quarantined under its own name and never displaces .bak" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();

    const newer = "{\"schemaVersion\":2,\"modules\":{\"x\":1}}";
    const good = try docBytes(1);
    defer std.testing.allocator.free(good);
    try rt.writeFileAtomic("saves/s.json", newer);
    try rt.writeFileAtomic("saves/s.json.bak", good);

    const b2 = try docBytes(2);
    defer std.testing.allocator.free(b2);
    try st.save("s", b2);
    // The newer file is preserved verbatim under its own name; .bak is untouched.
    const kept = try rt.readFile("saves/s.json.newer-1");
    defer rt.gpa.free(kept);
    try std.testing.expectEqualStrings(newer, kept);
    const bak1 = try rt.readFile("saves/s.json.bak");
    defer rt.gpa.free(bak1);
    try std.testing.expectEqualStrings(good, bak1);
    try std.testing.expect(!rt.fileExists("saves/s.json.corrupt-1"));

    // A second save rotates the first save into .bak (normal lineage); the newer file still survives.
    const b3 = try docBytes(3);
    defer std.testing.allocator.free(b3);
    try st.save("s", b3);
    const bak2 = try rt.readFile("saves/s.json.bak");
    defer rt.gpa.free(bak2);
    try std.testing.expectEqualStrings(b2, bak2);
    try std.testing.expect(rt.fileExists("saves/s.json.newer-1"));
    var l = try st.load("s");
    defer l.deinit(rt.gpa);
    try std.testing.expectEqual(@as(u32, 3), try counterOf(&l));
}

test "one operation per slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    const b = try docBytes(1);
    defer std.testing.allocator.free(b);

    // While "a" is in flight every operation on it reports Pending; other slots are unaffected.
    try st.acquire("a");
    try std.testing.expectError(error.Pending, st.save("a", b));
    try std.testing.expectError(error.Pending, st.load("a"));
    try std.testing.expectError(error.Pending, st.delete("a"));
    try std.testing.expectError(error.Pending, st.beginSave("a", b));
    try std.testing.expectError(error.Pending, st.beginLoad("a"));
    try st.save("other", b);
    st.release("a");

    // An async op holds the slot until it completes; completion frees it.
    const t = try st.beginSave("a", b);
    try waitDone(rt, t);
    try st.save("a", b); // would be Pending if the slot were still held
    rt.gpa.free(try rt.take(t));

    // Releasing a ticket frees the slot too.
    const t2 = try st.beginLoad("a");
    rt.release(t2);
    try st.save("a", b);

    // Failure to start does not leak the slot.
    try std.testing.expectError(error.InvalidArgument, st.beginSave("bad/slot", b));
    try st.save("a", b);
}

test "ticketed delete takes the slot at begin and frees it when the job ends" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    const b = try docBytes(1);
    defer std.testing.allocator.free(b);
    try st.save("a", b);

    // A slot held elsewhere makes begin fail synchronously; no job was started.
    try st.acquire("a");
    try std.testing.expectError(error.Pending, st.beginDelete("a"));
    st.release("a");

    const t = try st.beginDelete("a");
    try waitDone(rt, t);
    rt.gpa.free(try rt.take(t));
    // Done means the job ended, so the slot is free again; the files are gone.
    try std.testing.expectError(error.NotFound, st.load("a"));
    const t2 = try st.beginDelete("a");
    try waitDone(rt, t2);
    try std.testing.expectError(error.NotFound, rt.take(t2));
    try st.save("a", b);

    // Failure to start does not leak the slot.
    try std.testing.expectError(error.InvalidArgument, st.beginDelete("bad/slot"));
    try st.save("a", b);
}
