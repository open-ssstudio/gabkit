//! Save slots over gk_io. A slot is `<dir>/<slot>.json` plus `.bak` (the previous good save) and
//! `.corrupt-<n>` files for quarantined data.
//!
//! Save: validate the new bytes, rotate a valid current file to `.bak`, then write atomically. A corrupt current
//! file is quarantined as `.corrupt-<n>` and a newer-format one as `.newer-<n>`; neither touches `.bak`, so a good
//! backup is never overwritten. Load: take the primary; if it is corrupt, quarantine it and fall back to `.bak`. A
//! file from a newer envelope format is `VersionMismatch` and is left alone by load.
//!
//! With a `signer` the store writes signed envelopes (v2, `sign.zig`) and reports a `Trust` on every load; without one
//! it writes the caller's bytes as they are and the trust is `unchecked`. Trust never blocks or changes a load, and
//! `Loaded.bytes` is plain v1 either way. `adopt` signs the slots saved before a key existed.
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
const sign = @import("sign.zig");

/// How far a loaded save can be trusted (`sign.Trust`).
pub const Trust = sign.Trust;
/// The key a store signs with (`sign.Signer`).
pub const Signer = sign.Signer;

pub const Error = files.Error;

pub const Source = enum(u8) { primary, backup };

pub const Loaded = struct {
    /// Envelope bytes, owned by the runtime allocator. A signed file comes back as the plain v1 envelope it was
    /// signed from, so callers and the C ABI never see the `mac` member.
    bytes: []u8,
    source: Source,
    /// Files quarantined during this load (corrupt primary and/or backup).
    quarantined: u32,
    /// Whether the file read is one this install signed. See `Trust`.
    trust: Trust = .unchecked,

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        gpa.free(l.bytes);
        l.* = undefined;
    }
};

pub const LoadedDoc = struct {
    doc: Doc,
    source: Source,
    quarantined: u32,
    trust: Trust = .unchecked,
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

/// The signed form of the valid envelope `bytes`: the parsed document written out again (so a `mac` member of the
/// input can never be doubled) and signed.
fn signedBytes(gpa: Allocator, signer: *const Signer, slot: []const u8, bytes: []const u8) Error![]u8 {
    var d = Doc.parse(gpa, bytes) catch |e| return docError(e);
    defer d.deinit();
    const plain = try d.write(gpa);
    defer gpa.free(plain);
    return sign.sign(gpa, &signer.key, slot, plain);
}

fn saveImpl(env: Env, dir: []const u8, slot: []const u8, input: []const u8, signer: ?*const Signer) Error!void {
    const primary = try primaryPath(env.gpa, dir, slot);
    defer env.gpa.free(primary);
    Doc.validate(env.gpa, input) catch |e| return docError(e);
    const signed = if (signer) |sg| try signedBytes(env.gpa, sg, slot, input) else null;
    defer if (signed) |b| env.gpa.free(b);
    const bytes = signed orelse input;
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

fn loadImpl(env: Env, dir: []const u8, slot: []const u8, signer: ?*const Signer) Error!Loaded {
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
        if (Doc.parse(env.gpa, bytes)) |parsed| {
            var d = parsed;
            defer d.deinit();
            const trust = sign.trustOf(signer, slot, bytes);
            if (d.source_version == 1) return .{ .bytes = bytes, .source = source, .quarantined = quarantined, .trust = trust };
            defer env.gpa.free(bytes);
            // v2: the v1 bytes it was signed from, or for a v2 file in another shape, the document written out.
            const plain = if (sign.isSigned(bytes)) try sign.unsign(env.gpa, bytes) else try d.write(env.gpa);
            return .{ .bytes = plain, .source = source, .quarantined = quarantined, .trust = trust };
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

/// Jobs hold their own copy of the signer, taken when they begin.
const SaveJob = struct {
    store: *Store,
    dir: []u8,
    slot: []u8,
    bytes: []u8,
    signer: ?Signer,
    pub fn run(j: *SaveJob, env: Env) anyerror![]u8 {
        try saveImpl(env, j.dir, j.slot, j.bytes, if (j.signer) |*sg| sg else null);
        return &.{};
    }
    pub fn deinit(j: *SaveJob, gpa: Allocator) void {
        j.store.release(j.slot);
        gpa.free(j.dir);
        gpa.free(j.slot);
        gpa.free(j.bytes);
    }
};

/// Result layout: `[source: u8 | trust << 4][quarantined: u8 (saturating)]` then the envelope bytes. The trust nibble is
/// 0 without a signer, so a store with none frames its result as it always did (`gk_save_load_result` reads that).
const LoadJob = struct {
    store: *Store,
    dir: []u8,
    slot: []u8,
    signer: ?Signer,
    pub fn run(j: *LoadJob, env: Env) anyerror![]u8 {
        var l = try loadImpl(env, j.dir, j.slot, if (j.signer) |*sg| sg else null);
        defer l.deinit(env.gpa);
        const out = try env.gpa.alloc(u8, 2 + l.bytes.len);
        out[0] = @backingInt(l.source) | @backingInt(l.trust) << 4;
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
/// The key to sign with; null (the default) writes v1 as before and reports `unchecked`. Set it before the first
/// operation. A synchronous call reads it for its whole duration; a ticketed one copies it in `beginSave` or `beginLoad`.
signer: ?*const Signer = null,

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

/// `bytes` is a complete envelope (see `Doc.write`); it is validated before anything on disk changes, and signed
/// first when the store has a signer.
pub fn save(s: *Store, slot: []const u8, bytes: []const u8) Error!void {
    try s.acquire(slot);
    defer s.release(slot);
    return saveImpl(s.rt.ioEnv(), s.dir, slot, bytes, s.signer);
}

/// `NotFound` when the slot has never been saved; `CorruptData` when every file was corrupt (all quarantined).
pub fn load(s: *Store, slot: []const u8) Error!Loaded {
    try s.acquire(slot);
    defer s.release(slot);
    return loadImpl(s.rt.ioEnv(), s.dir, slot, s.signer);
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
    return .{ .doc = doc, .source = l.source, .quarantined = l.quarantined, .trust = l.trust };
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

/// Why `setAside` moved a file.
pub const Aside = enum { newer, older };

/// Sets the slot's file aside without reading it, as `<file>.newer-<n>` or `<file>.older-<n>`, for a file this build cannot read
/// and must not overwrite (a module of a newer version, or older than it can migrate). `source` says which file: the primary
/// `<slot>.json` or its `.bak`, as a load reported it. Nothing happens when that file is not there.
pub fn setAside(s: *Store, slot: []const u8, source: Source, comptime why: Aside) Error!void {
    try s.acquire(slot);
    defer s.release(slot);
    const env = s.rt.ioEnv();
    const primary = try primaryPath(env.gpa, s.dir, slot);
    defer env.gpa.free(primary);
    const path = switch (source) {
        .primary => primary,
        .backup => std.fmt.allocPrint(env.gpa, "{s}.bak", .{primary}) catch return error.OutOfMemory,
    };
    defer if (source == .backup) env.gpa.free(path);
    if (!files.exists(env.root, env.io, path)) return;
    _ = try quarantine(env, path, @tagName(why));
}

/// Removes the slot's primary and backup (quarantined files stay for inspection).
pub fn delete(s: *Store, slot: []const u8) Error!void {
    try s.acquire(slot);
    defer s.release(slot);
    return deleteImpl(s.rt.ioEnv(), s.dir, slot);
}

/// Signs every valid file in the store's directory that this signer's key did not sign: each slot's `.json` and its
/// `.bak`, v1 or signed by another key. Call it once, right after a key was created (`Signer.fresh`), and store the key
/// only when it returns ok. With a key that is not fresh it does nothing, so a host that calls it every launch can never
/// bless a file that was edited since.
///
/// Every file is rewritten from its own parsed document, atomically, so a crash or a failed write at any point leaves each
/// file either as it was or fully signed, and a good `.bak` is never replaced by anything but itself. Run it again and it
/// finishes the rest, skipping what already verifies. Corrupt files, files of a newer format, quarantined files and
/// files over the read limit are left alone. A file that fails does not stop the others: the first error is returned
/// after every file was tried (`Pending` for a slot with an operation in flight). This blocks on the file system: save
/// files are small, but a host may prefer a worker thread. `InvalidArgument` when the store has no signer.
pub fn adopt(s: *Store) Error!void {
    const signer = s.signer orelse return error.InvalidArgument;
    if (!signer.fresh) return;
    const env = s.rt.ioEnv();
    var listing = files.list(env.root, env.io, env.gpa, s.dir) catch |e| switch (e) {
        error.NotFound => return,
        else => return e,
    };
    defer listing.deinit();
    var first: ?Error = null;
    for (listing.entries) |entry| {
        if (entry.kind != .file) continue;
        const stem = if (std.mem.endsWith(u8, entry.name, ".bak")) entry.name[0 .. entry.name.len - ".bak".len] else entry.name;
        if (!std.mem.endsWith(u8, stem, ".json")) continue;
        const slot = stem[0 .. stem.len - ".json".len];
        checkSlot(slot) catch continue;
        s.adoptOne(entry.name, slot, env, signer) catch |e| {
            if (first == null) first = e;
        };
    }
    if (first) |e| return e;
}

fn adoptOne(s: *Store, name: []const u8, slot: []const u8, env: Env, signer: *const Signer) Error!void {
    try s.acquire(slot);
    defer s.release(slot);
    const path = (if (s.dir.len == 0)
        std.fmt.allocPrint(env.gpa, "{s}", .{name})
    else
        std.fmt.allocPrint(env.gpa, "{s}/{s}", .{ s.dir, name })) catch return error.OutOfMemory;
    defer env.gpa.free(path);
    try adoptFile(env, path, slot, signer);
}

fn adoptFile(env: Env, path: []const u8, slot: []const u8, signer: *const Signer) Error!void {
    const bytes = files.readFile(env.root, env.io, env.gpa, path, env.read_limit) catch |e| switch (e) {
        error.NotFound, error.CapacityExceeded => return,
        else => return e,
    };
    defer env.gpa.free(bytes);
    Doc.validate(env.gpa, bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CorruptData, error.VersionMismatch => return,
    };
    if (sign.verify(&signer.key, slot, bytes)) return;
    const signed = try signedBytes(env.gpa, signer, slot, bytes);
    defer env.gpa.free(signed);
    // A file is replaced in place here, so only by bytes that parse.
    Doc.validate(env.gpa, signed) catch |e| return docError(e);
    try files.writeAtomic(env.root, env.io, env.gpa, path, signed);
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
    return s.rt.begin(SaveJob, .{ .store = s, .dir = d, .slot = sl, .bytes = b, .signer = if (s.signer) |sg| sg.* else null });
}

pub fn beginLoad(s: *Store, slot: []const u8) Error!Ticket {
    try s.acquire(slot);
    errdefer s.release(slot);
    const gpa = s.rt.gpa;
    const d = gpa.dupe(u8, s.dir) catch return error.OutOfMemory;
    errdefer gpa.free(d);
    const sl = gpa.dupe(u8, slot) catch return error.OutOfMemory;
    errdefer gpa.free(sl);
    return s.rt.begin(LoadJob, .{ .store = s, .dir = d, .slot = sl, .signer = if (s.signer) |sg| sg.* else null });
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
        .source = @fromBackingInt(@intCast(raw[0] & 0x0f)),
        .quarantined = raw[1],
        .trust = std.enums.fromInt(Trust, raw[0] >> 4) orelse .unchecked,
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

    try rt.writeFileAtomic("saves/s.json", "{\"schemaVersion\":3,\"modules\":{}}");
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

    const newer = "{\"schemaVersion\":3,\"modules\":{\"x\":1}}";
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

// ---- signing tests -----------------------------------------------------------------------------------------------

const key_a: Signer = .{ .key = @splat(0xa1) };
const key_b: Signer = .{ .key = @splat(0xb2) };
const key_fresh: Signer = .{ .key = @splat(0xc3), .fresh = true };

/// The counter in the save file `path`, signed or not.
fn counterAt(rt: *Runtime, path: []const u8) !u32 {
    const raw = try rt.readFile(path);
    defer rt.gpa.free(raw);
    var d = try Doc.parse(rt.gpa, raw);
    defer d.deinit();
    const p = (try d.get(Counter, rt.gpa)).?;
    defer p.deinit();
    return p.value.n;
}

fn trustOfLoad(st: *Store, slot: []const u8, expect_n: u32) !Trust {
    var l = try st.load(slot);
    defer l.deinit(st.rt.gpa);
    try std.testing.expect(!sign.isSigned(l.bytes));
    try std.testing.expectEqual(expect_n, try counterOf(&l));
    return l.trust;
}

test "no signer: the caller's bytes are written as they are, and a signed file still loads, unchecked" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();

    const b = try docBytes(7);
    defer std.testing.allocator.free(b);
    try st.save("s", b);
    const on_disk = try rt.readFile("saves/s.json");
    defer rt.gpa.free(on_disk);
    try std.testing.expectEqualStrings(b, on_disk);
    try std.testing.expectEqual(Trust.unchecked, try trustOfLoad(&st, "s", 7));

    st.signer = &key_a;
    try st.save("s", b);
    st.signer = null;
    try std.testing.expectEqual(Trust.unchecked, try trustOfLoad(&st, "s", 7));
    var ld = try st.loadDoc("s");
    defer ld.doc.deinit();
    try std.testing.expectEqual(Trust.unchecked, ld.trust);
}

test "signed save: v2 on disk, verified load, plain v1 bytes back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    st.signer = &key_a;

    const b = try docBytes(5);
    defer std.testing.allocator.free(b);
    try st.save("s", b);
    const on_disk = try rt.readFile("saves/s.json");
    defer rt.gpa.free(on_disk);
    try std.testing.expect(std.mem.startsWith(u8, on_disk, "{\"schemaVersion\":2,\"mac\":\""));
    try std.testing.expect(sign.verify(&key_a.key, "s", on_disk));

    var l = try st.load("s");
    defer l.deinit(rt.gpa);
    try std.testing.expectEqual(Trust.verified, l.trust);
    try std.testing.expectEqualStrings(b, l.bytes);

    // Hand-formatted JSON is signed too, from its parsed form.
    try st.save("h", "{ \"schemaVersion\": 1, \"modules\": { \"counter\": { \"version\": 1, \"data\": { \"n\": 3 } } } }");
    try std.testing.expectEqual(Trust.verified, try trustOfLoad(&st, "h", 3));

    // A signed primary rotates to a .bak that is still verified.
    const b2 = try docBytes(6);
    defer std.testing.allocator.free(b2);
    try st.save("s", b2);
    try rt.writeFileAtomic("saves/s.json", "garbage");
    var lb = try st.load("s");
    defer lb.deinit(rt.gpa);
    try std.testing.expectEqual(Source.backup, lb.source);
    try std.testing.expectEqual(Trust.verified, lb.trust);
    try std.testing.expectEqual(@as(u32, 5), try counterOf(&lb));
}

test "swapped slot, v1 downgrade, foreign key and edits are suspect and still load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    st.signer = &key_a;
    const b = try docBytes(4);
    defer std.testing.allocator.free(b);
    try st.save("a", b);

    const signed = try rt.readFile("saves/a.json");
    defer rt.gpa.free(signed);
    try rt.writeFileAtomic("saves/b.json", signed);
    try std.testing.expectEqual(Trust.suspect, try trustOfLoad(&st, "b", 4));

    try rt.writeFileAtomic("saves/a.json", b);
    try std.testing.expectEqual(Trust.suspect, try trustOfLoad(&st, "a", 4));

    st.signer = &key_b;
    try rt.writeFileAtomic("saves/a.json", signed);
    try std.testing.expectEqual(Trust.suspect, try trustOfLoad(&st, "a", 4));

    st.signer = &key_a;
    const edited = try rt.gpa.dupe(u8, signed);
    defer rt.gpa.free(edited);
    const at = std.mem.indexOf(u8, edited, "\"n\":4").? + 4;
    edited[at] = '9';
    try rt.writeFileAtomic("saves/a.json", edited);
    try std.testing.expectEqual(Trust.suspect, try trustOfLoad(&st, "a", 9));

    // The key was created this launch: the same files are first_seen.
    st.signer = &key_fresh;
    try std.testing.expectEqual(Trust.first_seen, try trustOfLoad(&st, "a", 9));
    try std.testing.expectEqual(Trust.first_seen, try trustOfLoad(&st, "b", 4));
}

test "async save and load carry the trust; without a signer the load frame is unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    const b = try docBytes(2);
    defer std.testing.allocator.free(b);

    st.signer = &key_a;
    const t = try st.beginSave("s", b);
    try waitDone(rt, t);
    rt.gpa.free(try rt.take(t));
    const lt = try st.beginLoad("s");
    try waitDone(rt, lt);
    var l = try st.takeLoad(lt);
    defer l.deinit(rt.gpa);
    try std.testing.expectEqual(Trust.verified, l.trust);
    try std.testing.expectEqual(Source.primary, l.source);
    try std.testing.expectEqualStrings(b, l.bytes);

    st.signer = null;
    const lt2 = try st.beginLoad("s");
    try waitDone(rt, lt2);
    const raw = try rt.take(lt2);
    defer rt.gpa.free(raw);
    try std.testing.expectEqual(@as(u8, 0), raw[0]);
    try std.testing.expectEqualStrings(b, raw[2..]);
}

const AdoptFixture = struct {
    /// Slot a has a primary and a backup, b only a primary, c a corrupt primary over a good backup, d a newer format.
    fn seed(rt: *Runtime) !void {
        const a1 = try docBytes(11);
        defer std.testing.allocator.free(a1);
        const a2 = try docBytes(12);
        defer std.testing.allocator.free(a2);
        const b1 = try docBytes(21);
        defer std.testing.allocator.free(b1);
        const c1 = try docBytes(31);
        defer std.testing.allocator.free(c1);
        try rt.writeFileAtomic("saves/a.json.bak", a1);
        try rt.writeFileAtomic("saves/a.json", a2);
        try rt.writeFileAtomic("saves/b.json", b1);
        try rt.writeFileAtomic("saves/c.json", "{ truncated"); // corrupt primary, good backup
        try rt.writeFileAtomic("saves/c.json.bak", c1);
        try rt.writeFileAtomic("saves/d.json", "{\"schemaVersion\":3,\"modules\":{}}");
        try rt.writeFileAtomic("saves/a.json.9f9f9f9f9f9f9f9f.tmp", "orphan");
    }
    const paths = [_]struct { []const u8, []const u8, u32 }{
        .{ "saves/a.json", "a", 12 },
        .{ "saves/a.json.bak", "a", 11 },
        .{ "saves/b.json", "b", 21 },
        .{ "saves/c.json.bak", "c", 31 },
    };
    fn check(rt: *Runtime, key: *const Signer, signed: bool) !void {
        for (paths) |p| {
            try std.testing.expectEqual(p[2], try counterAt(rt, p[0]));
            const raw = try rt.readFile(p[0]);
            defer rt.gpa.free(raw);
            try std.testing.expectEqual(signed, sign.verify(&key.key, p[1], raw));
        }
        const bad = try rt.readFile("saves/c.json");
        defer rt.gpa.free(bad);
        try std.testing.expectEqualStrings("{ truncated", bad);
        const newer = try rt.readFile("saves/d.json");
        defer rt.gpa.free(newer);
        try std.testing.expectEqualStrings("{\"schemaVersion\":3,\"modules\":{}}", newer);
    }
};

test "adopt signs every valid slot and backup, leaves the rest, and repeats as a no-op" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    try std.testing.expectError(error.InvalidArgument, st.adopt());
    st.signer = &key_fresh;
    try st.adopt(); // no directory yet
    try AdoptFixture.seed(rt);

    try std.testing.expectEqual(Trust.first_seen, try trustOfLoad(&st, "a", 12));
    try std.testing.expectEqual(Trust.first_seen, try trustOfLoad(&st, "b", 21));
    try st.adopt();
    try AdoptFixture.check(rt, &key_fresh, true);
    try std.testing.expect(rt.fileExists("saves/a.json.9f9f9f9f9f9f9f9f.tmp"));

    const before = try rt.readFile("saves/a.json");
    defer rt.gpa.free(before);
    try st.adopt();
    const after = try rt.readFile("saves/a.json");
    defer rt.gpa.free(after);
    try std.testing.expectEqualStrings(before, after);

    // The next launch loads the same key, no longer fresh.
    const next: Signer = .{ .key = key_fresh.key };
    st.signer = &next;
    try std.testing.expectEqual(Trust.verified, try trustOfLoad(&st, "a", 12));
    try std.testing.expectEqual(Trust.verified, try trustOfLoad(&st, "b", 21));
    var lc = try st.load("c"); // the corrupt primary is quarantined, the signed backup loads
    defer lc.deinit(rt.gpa);
    try std.testing.expectEqual(Trust.verified, lc.trust);
    try std.testing.expectEqual(@as(u32, 31), try counterOf(&lc));
}

test "a crash between any two adopt writes loses nothing, and a repeat finishes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    try AdoptFixture.seed(rt);
    const env = rt.ioEnv();

    // Each file is the crash unit: after any prefix of the writes every file still loads with its own data.
    for (AdoptFixture.paths) |p| {
        try adoptFile(env, p[0], p[1], &key_fresh);
        for (AdoptFixture.paths) |q| try std.testing.expectEqual(q[2], try counterAt(rt, q[0]));
    }
    try AdoptFixture.check(rt, &key_fresh, true);

    // The key never reached the keystore: the next launch makes another and re-signs what the first signed.
    st.signer = &key_b;
    try std.testing.expectEqual(Trust.suspect, try trustOfLoad(&st, "a", 12));
    const second: Signer = .{ .key = key_b.key, .fresh = true };
    st.signer = &second;
    try std.testing.expectEqual(Trust.first_seen, try trustOfLoad(&st, "a", 12));
    try adoptFile(env, "saves/a.json", "a", &second); // and crashes again after one write
    try st.adopt();
    try AdoptFixture.check(rt, &second, true);
}

test "a v1 file that carries a mac member is signed from its parsed form, never doubled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    // A signed save edited from schemaVersion 2 down to 1.
    const edited = "{\"schemaVersion\":1,\"mac\":\"" ++ "0000000000000000000000000000000000000000000000000000000000000000" ++ "\",\"build\":\"b\",\"writtenAt\":1,\"modules\":" ++
        "{\"counter\":{\"version\":1,\"data\":{\"n\":8}}}}";
    try rt.writeFileAtomic("saves/e.json", edited);
    st.signer = &key_fresh;
    try st.adopt();
    try std.testing.expectEqual(@as(u32, 8), try counterAt(rt, "saves/e.json"));
    const raw = try rt.readFile("saves/e.json");
    defer rt.gpa.free(raw);
    try std.testing.expect(sign.verify(&key_fresh.key, "e", raw));

    try st.save("f", edited);
    try std.testing.expectEqual(@as(u32, 8), try counterAt(rt, "saves/f.json"));
}

test "adopt does nothing with a key that is not fresh, and loads are first_seen while it is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    try AdoptFixture.seed(rt);
    st.signer = &key_a;
    try st.adopt();
    try AdoptFixture.check(rt, &key_a, false);

    st.signer = &key_fresh;
    try st.adopt();
    try AdoptFixture.check(rt, &key_fresh, true);
    // Valid MAC, but the key was created this launch.
    try std.testing.expectEqual(Trust.first_seen, try trustOfLoad(&st, "a", 12));
}

test "adopt tries every file, returns the first error, and skips files over the read limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    try AdoptFixture.seed(rt);
    st.signer = &key_fresh;

    try st.acquire("a");
    try std.testing.expectError(error.Pending, st.adopt());
    st.release("a");
    for ([_][]const u8{ "saves/b.json", "saves/c.json.bak" }) |path| {
        const raw = try rt.readFile(path);
        defer rt.gpa.free(raw);
        try std.testing.expect(sign.isSigned(raw));
    }
    try st.adopt();
    try AdoptFixture.check(rt, &key_fresh, true);

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    const small = try Runtime.create(std.testing.allocator, buf[0..n], .{ .limit = .limited(300) });
    defer small.destroy();
    const big = try small.gpa.alloc(u8, 1000);
    defer small.gpa.free(big);
    @memset(big, 'x');
    try small.writeFileAtomic("small/big.json", big);
    const b = try docBytes(3);
    defer std.testing.allocator.free(b);
    try small.writeFileAtomic("small/ok.json", b);
    var st2 = init(small, "small");
    defer st2.deinit();
    st2.signer = &key_fresh;
    try st2.adopt();
    const ok = try small.readFile("small/ok.json");
    defer small.gpa.free(ok);
    try std.testing.expect(sign.verify(&key_fresh.key, "ok", ok));
}

test "a v2 file that is not in the signed shape loads as plain v1 bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    var st = init(rt, default_dir);
    defer st.deinit();
    try rt.writeFileAtomic("saves/s.json", "{ \"schemaVersion\": 2, \"modules\": { \"counter\": { \"version\": 1, \"data\": { \"n\": 6 } } } }");
    st.signer = &key_a;
    var l = try st.load("s");
    defer l.deinit(rt.gpa);
    try std.testing.expectEqual(Trust.suspect, l.trust);
    try std.testing.expect(std.mem.startsWith(u8, l.bytes, "{\"schemaVersion\":1,"));
    try std.testing.expectEqual(@as(u32, 6), try counterOf(&l));
}
