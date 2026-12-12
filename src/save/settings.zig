//! Device settings: a typed, versioned file for what belongs to the device and not to a run (volumes, vsync, haptics,
//! language). It is the save envelope with one module, in its own directory, so it never travels with a cloud save and a
//! lost or corrupt file costs the defaults only. Format: docs/formats/save.md "Device settings".

const std = @import("std");
const io = @import("gk_io");
const Store = @import("store.zig");
const Doc = @import("doc.zig");

/// The directory under the runtime root that holds the settings file, next to `saves/`.
pub const dir = "device";

/// What `load` found.
pub const Outcome = enum {
    /// No file yet: a fresh install. The value is the defaults.
    fresh,
    /// The file was read, migrated if it was older.
    loaded,
    /// The file is from a newer build of the game (a downgrade) or older than `min_version`. The value is the defaults; the
    /// next `save` sets the file aside as `.newer-<n>` (`.older-<n>` for a too old one), so it is not destroyed.
    unsupported,
    /// The file is damaged or does not fit the struct. It was set aside as `.corrupt-<n>` (or is replaced by the next save,
    /// which keeps it as `.bak`). The value is the defaults.
    unreadable,
};

/// Settings of one game: `M` is `save.Module(T, .{ .id = "settings", .version = ... })`. `T` is plain data with a default
/// for every field (no slices or pointers), so `.{}` is the defaults. A `pub fn sanitize(*T) void` on `T` runs after every
/// load, to clamp what a hand-edited file may hold. The module id names the file: `device/<id>.json`.
pub fn Settings(comptime M: type) type {
    comptime checkPlain(M.Data);
    return struct {
        /// The settings struct, `T` of the module.
        pub const Data = M.Data;

        /// The result of `load`: the value to use and how it was found.
        pub const Loaded = struct { value: Data, outcome: Outcome };

        /// Reads the settings. A missing, newer or damaged file is an `Outcome` with the defaults, never an error, so the
        /// game always starts; only the file system failing (and memory) is.
        pub fn load(rt: *io.Runtime) Store.Error!Loaded {
            var st = Store.init(rt, dir);
            defer st.deinit();
            var found = st.loadDoc(M.id) catch |err| return switch (err) {
                error.NotFound => .{ .value = .{}, .outcome = .fresh },
                error.CorruptData => .{ .value = .{}, .outcome = .unreadable },
                error.VersionMismatch => .{ .value = .{}, .outcome = .unsupported },
                else => err,
            };
            defer found.doc.deinit();
            const parsed = (found.doc.get(M, rt.gpa) catch |err| switch (err) {
                error.CorruptData => return .{ .value = .{}, .outcome = .unreadable },
                error.VersionMismatch => return .{ .value = .{}, .outcome = .unsupported },
                error.OutOfMemory => return error.OutOfMemory,
            }) orelse return .{ .value = .{}, .outcome = .unreadable };
            defer parsed.deinit();
            var value = parsed.value;
            if (@hasDecl(Data, "sanitize")) value.sanitize();
            return .{ .value = value, .outcome = .loaded };
        }

        /// Writes the settings atomically (temporary file, fsync, rename); the previous file stays as `.bak`. A file whose
        /// module version this build cannot read is set aside first as `.newer-<n>` (or `.older-<n>`), never overwritten; the
        /// file is kept for recovery by hand, and so is a `.bak` that holds such a version.
        pub fn save(rt: *io.Runtime, value: Data) Store.Error!void {
            var st = Store.init(rt, dir);
            defer st.deinit();
            if (st.loadDoc(M.id)) |found| {
                var doc = found.doc;
                defer doc.deinit();
                if (doc.find(M.id)) |e| {
                    if (e.version > M.version) try st.setAside(M.id, found.source, .newer);
                    if (e.version < M.min_version) try st.setAside(M.id, found.source, .older);
                }
            } else |_| {}
            var doc = Doc.init(rt.gpa);
            defer doc.deinit();
            doc.put(M, value) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.CorruptData => unreachable,
            };
            try st.saveDoc(M.id, &doc);
        }
    };
}

fn checkPlain(comptime T: type) void {
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void => {},
        .array => |a| checkPlain(a.child),
        .optional => |o| checkPlain(o.child),
        .@"struct" => |st| for (st.field_types) |F| checkPlain(F),
        .@"union" => |u| for (u.field_types) |F| checkPlain(F),
        else => @compileError("device settings must be plain data: `" ++ @typeName(T) ++ "` is not (use an enum or a fixed array, no slices, pointers or errors)"),
    }
}

// ---- tests -----------------------------------------------------------------------------------------------------

const Module = @import("module.zig").Module;
const migrate = @import("migrate.zig");

const Language = enum { en, fr, ja };
const V1 = struct { volume: f32 = 1, vsync: bool = true };
const V2 = struct {
    master: f32 = 1,
    music: f32 = 0.7,
    vsync: bool = true,
    haptics: bool = true,
    language: Language = .en,

    pub fn sanitize(s: *V2) void {
        s.master = std.math.clamp(s.master, 0, 1);
        s.music = std.math.clamp(s.music, 0, 1);
    }
};
const Prefs1 = Settings(Module(V1, .{ .id = "settings", .version = 1 }));
const Prefs2 = Settings(Module(V2, .{
    .id = "settings",
    .version = 2,
    .steps = &.{.{ .from = 1, .ops = &.{.{ .rename = .{ .path = "volume", .to = "master" } }} }},
}));

fn testRt(tmp: *std.testing.TmpDir) !*io.Runtime {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    return io.Runtime.create(std.testing.allocator, buf[0..n], .{});
}

test "a missing file is a fresh install, and settings round-trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();

    const first = try Prefs2.load(rt);
    try std.testing.expectEqual(Outcome.fresh, first.outcome);
    try std.testing.expectEqual(V2{}, first.value);

    const written: V2 = .{ .master = 0.25, .music = 0, .vsync = false, .haptics = false, .language = .ja };
    try Prefs2.save(rt, written);
    const again = try Prefs2.load(rt);
    try std.testing.expectEqual(Outcome.loaded, again.outcome);
    try std.testing.expectEqual(written, again.value);
    // The file lives under device/, not saves/.
    _ = try tmp.dir.statFile(std.testing.io, "device/settings.json", .{});
}

test "an older version migrates, and a newer one falls back to the defaults" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();

    try Prefs1.save(rt, .{ .volume = 0.5, .vsync = false });
    const moved = try Prefs2.load(rt);
    try std.testing.expectEqual(Outcome.loaded, moved.outcome);
    try std.testing.expectEqual(@as(f32, 0.5), moved.value.master);
    try std.testing.expect(!moved.value.vsync);

    try Prefs2.save(rt, .{ .master = 0.1 });
    const old_build = try Prefs1.load(rt);
    try std.testing.expectEqual(Outcome.unsupported, old_build.outcome);
    try std.testing.expectEqual(V1{}, old_build.value);

    // The old build saves its own settings: the newer file is set aside, not destroyed.
    try Prefs1.save(rt, .{ .volume = 0.9 });
    _ = try tmp.dir.statFile(std.testing.io, "device/settings.json.newer-1", .{});
    try std.testing.expectEqual(@as(f32, 0.9), (try Prefs1.load(rt)).value.volume);
    // The newer build finds its own file again after restoring it.
    try tmp.dir.rename("device/settings.json.newer-1", tmp.dir, "device/settings.json", std.testing.io);
    const back = try Prefs2.load(rt);
    try std.testing.expectEqual(Outcome.loaded, back.outcome);
    try std.testing.expectEqual(@as(f32, 0.1), back.value.master);
}

test "a newer version that is only in the backup is set aside too" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();

    try Prefs2.save(rt, .{ .master = 0.2 });
    try Prefs2.save(rt, .{ .master = 0.3 });
    try tmp.dir.deleteFile(std.testing.io, "device/settings.json");
    // Only settings.json.bak is left, and it is newer than this build.
    try std.testing.expectEqual(Outcome.unsupported, (try Prefs1.load(rt)).outcome);
    try Prefs1.save(rt, .{ .volume = 0.5 });
    _ = try tmp.dir.statFile(std.testing.io, "device/settings.json.bak.newer-1", .{});
    try Prefs1.save(rt, .{ .volume = 0.6 });
    try std.testing.expectEqual(@as(f32, 0.6), (try Prefs1.load(rt)).value.volume);
    // Saving twice more never fails and never touches the kept file.
    try Prefs1.save(rt, .{ .volume = 0.7 });
    _ = try tmp.dir.statFile(std.testing.io, "device/settings.json.bak.newer-1", .{});
}

test "damaged files give the defaults, and unknown or missing fields are tolerated" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRt(&tmp);
    defer rt.destroy();
    const cwd = tmp.dir;

    try cwd.createDirPath(std.testing.io, "device");
    try cwd.writeFile(std.testing.io, .{ .sub_path = "device/settings.json", .data = "{not json" });
    const bad = try Prefs2.load(rt);
    try std.testing.expectEqual(Outcome.unreadable, bad.outcome);
    try std.testing.expectEqual(V2{}, bad.value);
    _ = try cwd.statFile(std.testing.io, "device/settings.json.corrupt-1", .{});

    // A field a newer build added is ignored, a field this build added later keeps its default, and sanitize clamps.
    try cwd.writeFile(std.testing.io, .{ .sub_path = "device/settings.json", .data =
        \\{"schemaVersion":1,"modules":{"settings":{"version":2,"data":{"master":7,"future":true,"language":"fr"}}}}
    });
    const ok = try Prefs2.load(rt);
    try std.testing.expectEqual(Outcome.loaded, ok.outcome);
    try std.testing.expectEqual(@as(f32, 1), ok.value.master);
    try std.testing.expectEqual(@as(f32, 0.7), ok.value.music);
    try std.testing.expectEqual(Language.fr, ok.value.language);

    // A wrong type does not fit the struct.
    try cwd.writeFile(std.testing.io, .{ .sub_path = "device/settings.json", .data =
        \\{"schemaVersion":1,"modules":{"settings":{"version":2,"data":{"master":"loud"}}}}
    });
    try std.testing.expectEqual(Outcome.unreadable, (try Prefs2.load(rt)).outcome);
}
