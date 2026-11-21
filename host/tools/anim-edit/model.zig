//! The animation editor's data model: an editable `.anim.zon` manifest, pivot math and the in-process bake.
//! Pure logic with no GPU or UI, so the tests need no device.
const std = @import("std");
const anim = @import("gk_anim");
const sb = @import("gk_sprite_bake");
const import = sb.import;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Scale = sb.Scale;
/// Exactly the type the baker parses, so a saved file always reads back.
pub const Manifest = import.Manifest(Scale);
pub const Clip = import.AuthorClip;
pub const Event = import.AuthorEvent;
pub const FramePivot = import.FramePivot;
pub const Point = [2]f32;
/// The baker's default when the manifest has none (bottom centre).
pub const default_pivot: Point = .{ 0.5, 1 };
pub const header_comment =
    "// Written by the GabKit animation editor (zig build anim-edit). The editor owns this file's\n" ++
    "// formatting: comments and custom layout are not kept when it saves.\n";

/// The manifest being edited. Every mutation bumps `revision`, so `dirty` is a comparison.
pub const Model = struct {
    arena: std.heap.ArenaAllocator,
    manifest: Manifest,
    revision: u32 = 0,
    saved_revision: u32 = 0,

    pub fn init(gpa: Allocator, source: Manifest) Allocator.Error!Model {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const copy = try cloneManifest(arena.allocator(), source);
        return .{ .arena = arena, .manifest = copy };
    }

    pub fn deinit(m: *Model) void {
        m.arena.deinit();
    }

    pub fn dirty(m: Model) bool {
        return m.revision != m.saved_revision;
    }

    pub fn markSaved(m: *Model) void {
        m.saved_revision = m.revision;
    }

    fn a(m: *Model) Allocator {
        return m.arena.allocator();
    }

    // The slices below were allocated by this model's arena (`init` clones the source), so editing in place is sound.
    fn clips(m: *Model) []Clip {
        return @constCast(m.manifest.clips);
    }

    fn clip(m: *Model, index: usize) *Clip {
        return &m.clips()[index];
    }

    pub fn setDefaultPivot(m: *Model, pivot: ?Point) void {
        m.manifest.default_pivot = pivot;
        m.revision += 1;
    }

    pub fn setDefaultMs(m: *Model, ms: ?u32) void {
        m.manifest.default_ms = ms;
        m.revision += 1;
    }

    pub fn framePivot(m: Model, frame: []const u8) ?Point {
        for (m.manifest.pivots) |p| if (std.mem.eql(u8, p.frame, frame)) return p.pivot;
        return null;
    }

    /// Null removes the override.
    pub fn setFramePivot(m: *Model, frame: []const u8, pivot: ?Point) Allocator.Error!void {
        m.revision += 1;
        const old = m.manifest.pivots;
        for (old, 0..) |p, i| {
            if (!std.mem.eql(u8, p.frame, frame)) continue;
            if (pivot) |value| {
                @constCast(old)[i].pivot = value;
            } else {
                const next = try m.a().alloc(FramePivot, old.len - 1);
                @memcpy(next[0..i], old[0..i]);
                @memcpy(next[i..], old[i + 1 ..]);
                m.manifest.pivots = next;
            }
            return;
        }
        const value = pivot orelse return;
        const next = try m.a().alloc(FramePivot, old.len + 1);
        @memcpy(next[0..old.len], old);
        next[old.len] = .{ .frame = try m.a().dupe(u8, frame), .pivot = value };
        m.manifest.pivots = next;
    }

    /// A clip-wide duration replaces per-frame durations (the baker rejects both together).
    pub fn setClipMs(m: *Model, index: usize, ms: ?u32) void {
        const c = m.clip(index);
        c.ms = ms;
        if (ms != null) c.durations_ms = null;
        m.revision += 1;
    }

    /// `effective` is the clip's current per-frame durations (from the bake), used to materialize
    /// `.durations_ms` the first time one frame differs from the rest.
    pub fn setFrameDuration(m: *Model, index: usize, frame: usize, ms: u32, effective: []const u32) Allocator.Error!void {
        const c = m.clip(index);
        std.debug.assert(frame < effective.len);
        if (c.durations_ms == null or c.durations_ms.?.len != effective.len) {
            c.durations_ms = try m.a().dupe(u32, effective);
            c.ms = null;
        }
        @constCast(c.durations_ms.?)[frame] = @max(ms, 1);
        m.revision += 1;
    }

    pub fn setClipLoop(m: *Model, index: usize, loop: ?anim.Loop) void {
        m.clip(index).loop = loop;
        m.revision += 1;
    }

    pub fn addEvent(m: *Model, index: usize, frame: u16, name: []const u8) Allocator.Error!void {
        const c = m.clip(index);
        const next = try m.a().alloc(Event, c.events.len + 1);
        @memcpy(next[0..c.events.len], c.events);
        next[c.events.len] = .{ .frame = frame, .name = try m.a().dupe(u8, name) };
        c.events = next;
        m.revision += 1;
    }

    pub fn renameEvent(m: *Model, index: usize, event: usize, name: []const u8) Allocator.Error!void {
        @constCast(m.clip(index).events)[event].name = try m.a().dupe(u8, name);
        m.revision += 1;
    }

    pub fn deleteEvent(m: *Model, index: usize, event: usize) Allocator.Error!void {
        const c = m.clip(index);
        const next = try m.a().alloc(Event, c.events.len - 1);
        @memcpy(next[0..event], c.events[0..event]);
        @memcpy(next[event..], c.events[event + 1 ..]);
        c.events = next;
        m.revision += 1;
    }

    pub fn addClip(m: *Model, name: []const u8, patterns: []const []const u8) Allocator.Error!usize {
        const old = m.manifest.clips;
        const next = try m.a().alloc(Clip, old.len + 1);
        @memcpy(next[0..old.len], old);
        next[old.len] = .{ .name = try m.a().dupe(u8, name), .frames = try dupeStrings(m.a(), patterns) };
        m.manifest.clips = next;
        m.revision += 1;
        return old.len;
    }

    pub fn deleteClip(m: *Model, index: usize) Allocator.Error!void {
        const old = m.manifest.clips;
        const next = try m.a().alloc(Clip, old.len - 1);
        @memcpy(next[0..index], old[0..index]);
        @memcpy(next[index..], old[index + 1 ..]);
        m.manifest.clips = next;
        m.revision += 1;
    }

    pub fn renameClip(m: *Model, index: usize, name: []const u8) Allocator.Error!void {
        m.clip(index).name = try m.a().dupe(u8, name);
        m.revision += 1;
    }

    /// Replacing the frame list drops per-frame durations, whose count would no longer match, and events on
    /// frames past the new end (the baker rejects them). `frame_count` is the expanded length when known, null
    /// to keep every event. Returns how many events were dropped.
    pub fn setClipFrames(m: *Model, index: usize, patterns: []const []const u8, frame_count: ?usize) Allocator.Error!usize {
        const c = m.clip(index);
        c.frames = try dupeStrings(m.a(), patterns);
        c.durations_ms = null;
        m.revision += 1;
        const limit = frame_count orelse return 0;
        var kept: usize = 0;
        for (c.events) |event| kept += @intFromBool(event.frame < limit);
        const dropped = c.events.len - kept;
        if (dropped == 0) return 0;
        const next = try m.a().alloc(Event, kept);
        var i: usize = 0;
        for (c.events) |event| {
            if (event.frame >= limit) continue;
            next[i] = event;
            i += 1;
        }
        c.events = next;
        return dropped;
    }

    /// Cheap checks that do not need the PNGs; the bake reports the rest.
    pub fn validate(m: Model) ?[]const u8 {
        if (m.manifest.clips.len == 0) return "the manifest needs at least one clip";
        for (m.manifest.clips, 0..) |c, i| {
            if (c.name.len == 0) return "a clip has an empty name";
            for (m.manifest.clips[0..i]) |other| {
                if (std.mem.eql(u8, other.name, c.name)) return "two clips share a name";
            }
            const frames: []const []const u8 = c.frames orelse &.{};
            if (frames.len == 0) return "a clip has no frame patterns";
            for (c.events) |event| if (event.name.len == 0) return "an event has an empty name";
        }
        return null;
    }

    /// Writes the whole manifest. The editor owns its formatting: nothing from an earlier file survives.
    pub fn write(m: Model, gpa: Allocator, writer: *Io.Writer) !void {
        var tmp: std.heap.ArenaAllocator = .init(gpa);
        defer tmp.deinit();
        const t = tmp.allocator();
        const out_clips = try t.alloc(OutClip, m.manifest.clips.len);
        for (out_clips, m.manifest.clips) |*out, c| out.* = .{
            .name = c.name,
            .frames = c.frames,
            .ms = c.ms,
            .durations_ms = c.durations_ms,
            .loop = c.loop,
            .events = if (c.events.len == 0) null else c.events,
        };
        const out: Out = .{
            .scale = if (m.manifest.scale) |s| try std.fmt.allocPrint(t, "{d}/{d}", .{ s.num, s.den }) else null,
            .default_pivot = m.manifest.default_pivot,
            .default_ms = m.manifest.default_ms,
            .pivots = if (m.manifest.pivots.len == 0) null else m.manifest.pivots,
            .clips = if (out_clips.len == 0) null else out_clips,
        };
        try writer.writeAll(header_comment);
        try std.zon.stringify.serialize(out, .{ .emit_default_optional_fields = false }, writer);
        try writer.writeByte('\n');
    }
};

// Serialization mirrors of the baker's manifest types: identical field names, with empty lists and a
// decimal-free scale left out so the file stays short. The baker reads them back (see the tests).
const OutClip = struct {
    name: []const u8,
    frames: ?[]const []const u8 = null,
    ms: ?u32 = null,
    durations_ms: ?[]const u32 = null,
    loop: ?anim.Loop = null,
    events: ?[]const Event = null,
};
const Out = struct {
    scale: ?[]const u8 = null,
    default_pivot: ?Point = null,
    default_ms: ?u32 = null,
    pivots: ?[]const FramePivot = null,
    clips: ?[]const OutClip = null,
};

comptime {
    // A renamed baker field must fail here, not silently drop data on save.
    for (@typeInfo(Out).@"struct".field_names) |name| std.debug.assert(@hasField(Manifest, name));
    for (@typeInfo(OutClip).@"struct".field_names) |name| std.debug.assert(@hasField(Clip, name));
    for (@typeInfo(Manifest).@"struct".field_names) |name| std.debug.assert(@hasField(Out, name));
    for (@typeInfo(Clip).@"struct".field_names) |name| std.debug.assert(@hasField(OutClip, name));
}

fn dupeStrings(gpa: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try gpa.alloc([]const u8, strings.len);
    for (out, strings) |*dst, src| dst.* = try gpa.dupe(u8, src);
    return out;
}

fn cloneManifest(gpa: Allocator, source: Manifest) Allocator.Error!Manifest {
    const pivots = try gpa.alloc(FramePivot, source.pivots.len);
    for (pivots, source.pivots) |*dst, src| dst.* = .{ .frame = try gpa.dupe(u8, src.frame), .pivot = src.pivot };
    const clips = try gpa.alloc(Clip, source.clips.len);
    for (clips, source.clips) |*dst, src| {
        const events = try gpa.alloc(Event, src.events.len);
        for (events, src.events) |*e, s| e.* = .{ .frame = s.frame, .name = try gpa.dupe(u8, s.name) };
        dst.* = .{
            .name = try gpa.dupe(u8, src.name),
            .frames = if (src.frames) |f| try dupeStrings(gpa, f) else null,
            .ms = src.ms,
            .durations_ms = if (src.durations_ms) |d| try gpa.dupe(u32, d) else null,
            .loop = src.loop,
            .events = events,
        };
    }
    return .{
        .scale = source.scale,
        .default_pivot = source.default_pivot,
        .default_ms = source.default_ms,
        .pivots = pivots,
        .clips = clips,
    };
}

// Pivots

/// Manifest pivots are normalized in the untrimmed source (top-left origin, Y down). The baker stores them
/// in baked pixels: `normalized * source_size * scale`. Trim offsets never enter: they place the tight
/// rectangle inside the source, not the pivot.
pub fn bakedPivot(normalized: Point, source: [2]u16, scale: Scale) Point {
    const s = @as(f32, @floatFromInt(scale.num)) / @as(f32, @floatFromInt(scale.den));
    return .{ normalized[0] * @as(f32, @floatFromInt(source[0])) * s, normalized[1] * @as(f32, @floatFromInt(source[1])) * s };
}

pub fn normalizedPivot(baked: Point, source: [2]u16, scale: Scale) Point {
    const s = @as(f32, @floatFromInt(scale.num)) / @as(f32, @floatFromInt(scale.den));
    return .{ baked[0] / (@as(f32, @floatFromInt(source[0])) * s), baked[1] / (@as(f32, @floatFromInt(source[1])) * s) };
}

/// The preview draws a frame with its pivot at `anchor` (screen pixels) and `zoom` screen pixels per baked
/// pixel. The point clicked becomes the new pivot: its offset from the anchor, in baked pixels, moves the
/// current baked pivot. Rounded to 1e-4 of the source so saved files stay readable.
pub fn pivotFromClick(click: Point, anchor: Point, zoom: f32, current_baked: Point, source: [2]u16, scale: Scale) Point {
    const baked: Point = .{ current_baked[0] + (click[0] - anchor[0]) / zoom, current_baked[1] + (click[1] - anchor[1]) / zoom };
    const n = normalizedPivot(baked, source, scale);
    return .{ @round(n[0] * 10000) / 10000, @round(n[1] * 10000) / 10000 };
}

// In-process bake

pub const LoopOverride = struct { clip: usize, loop: anim.Loop };

/// One successful bake. The arena owns the decoded frames, the blob and PNG pages; `set` views the blob.
pub const Baked = struct {
    arena: std.heap.ArenaAllocator,
    result: import.Result,
    files: sb.bake.Files,
    set: anim.SpriteSet,

    pub fn deinit(b: *Baked) void {
        b.arena.deinit();
    }

    pub fn frameName(b: Baked, clip: usize, frame: usize) []const u8 {
        return b.result.sources[b.regionOf(clip, frame)].name;
    }

    pub fn regionOf(b: Baked, clip: usize, frame: usize) u16 {
        return b.set.frames[b.set.clips[clip].first_frame + frame].region;
    }

    pub fn durations(b: Baked, clip: usize) []const anim.Frame {
        const c = b.set.clips[clip];
        return b.set.frames[c.first_frame..][0..c.frame_count];
    }
};

/// Bakes the manifest (saved or not) with the PNGs in `dir`, default packing, no ASTC. `override` replaces
/// one clip's loop mode for preview only.
pub fn bakeManifest(gpa: Allocator, io: Io, dir: Io.Dir, manifest: Manifest, override: ?LoopOverride) !Baked {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const t = arena.allocator();
    var m = manifest;
    if (override) |o| {
        const copy = try t.dupe(Clip, manifest.clips);
        copy[o.clip].loop = o.loop;
        m.clips = copy;
    }
    const result = try import.loadWith(t, io, dir, .{}, m);
    const files = try sb.bake.bake(t, result, .{});
    return .{ .arena = arena, .result = result, .files = files, .set = try anim.SpriteSet.load(files.blob) };
}

/// Temp file in the same directory, renamed over `name`: a crash never leaves a half-written manifest.
/// With `replace` false the final link fails with `error.PathAlreadyExists` instead of overwriting.
pub fn writeAtomic(io: Io, dir: Io.Dir, name: []const u8, data: []const u8, replace: bool) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = replace });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    if (replace) try file.replace(io) else try file.link(io);
}

// Tests

test {
    _ = @import("project.zig");
}

const testing = std.testing;
const fixture = @embedFile("png_fixture");

pub fn putPng(dir: Io.Dir, name: []const u8, w: u16, h: u16, lit: []const [2]u16) !void {
    const pixels = try testing.allocator.alloc(sb.png.Pixel, @as(usize, w) * h);
    defer testing.allocator.free(pixels);
    @memset(pixels, @splat(0));
    for (lit) |p| pixels[@as(usize, p[1]) * w + p[0]] = .{ 255, 0, 0, 255 };
    const bytes = try sb.png.encode(testing.allocator, .{ .width = w, .height = h, .pixels = pixels });
    defer testing.allocator.free(bytes);
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
}

/// The fixture's frames: walk_2 and walk_10 (5x5, one lit texel each), attack_1 (3x2).
fn fixtureDir(tmp: *testing.TmpDir) !void {
    try putPng(tmp.dir, "walk_2.png", 5, 5, &.{.{ 1, 1 }});
    try putPng(tmp.dir, "walk_10.png", 5, 5, &.{.{ 4, 3 }});
    try putPng(tmp.dir, "attack_1.png", 3, 2, &.{ .{ 0, 0 }, .{ 2, 1 } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sprites.anim.zon", .data = fixture });
}

fn bakeFile(a: Allocator, dir: Io.Dir, name: []const u8) !sb.bake.Files {
    const result = try import.load(a, testing.io, dir, .{ .manifest = name });
    return sb.bake.bake(a, result, .{});
}

test "manifest round trip: parse, edit model, stringify, parse again, same bake" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixtureDir(&tmp);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try import.readManifestFile(a, testing.io, tmp.dir, "sprites.anim.zon");
    var model: Model = try .init(testing.allocator, parsed);
    defer model.deinit();
    try testing.expect(!model.dirty());
    try testing.expectEqualDeep(parsed, model.manifest);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try model.write(testing.allocator, &out.writer);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.anim.zon", .data = out.written() });
    try testing.expect(std.mem.startsWith(u8, out.written(), header_comment));

    const reread = try import.readManifestFile(a, testing.io, tmp.dir, "out.anim.zon");
    try testing.expectEqualDeep(parsed, reread);

    // The baker accepts the written file and produces the same set as the hand-written original.
    const original = try bakeFile(a, tmp.dir, "sprites.anim.zon");
    const written = try bakeFile(a, tmp.dir, "out.anim.zon");
    try testing.expectEqualSlices(u8, original.blob, written.blob);
    try testing.expectEqualSlices(u8, original.enums, written.enums);
    for (original.pages, written.pages) |x, y| try testing.expectEqualSlices(u8, x, y);

    // A second save of the re-read manifest is byte-identical: the editor's layout is stable.
    var again_model: Model = try .init(testing.allocator, reread);
    defer again_model.deinit();
    var again: Io.Writer.Allocating = .init(testing.allocator);
    defer again.deinit();
    try again_model.write(testing.allocator, &again.writer);
    try testing.expectEqualStrings(out.written(), again.written());
}

test "scale round trips as a reduced ratio" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixtureDir(&tmp);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var parsed = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "sprites.anim.zon");
    parsed.scale = try Scale.fromDecimal(0.25);
    var model: Model = try .init(testing.allocator, parsed);
    defer model.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try model.write(testing.allocator, &out.writer);
    try testing.expect(std.mem.find(u8, out.written(), ".scale = \"1/4\"") != null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.anim.zon", .data = out.written() });
    const reread = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "out.anim.zon");
    try testing.expectEqual(Scale{ .num = 1, .den = 4 }, reread.scale.?);
}

test "duration and event edits produce the expected manifest" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixtureDir(&tmp);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "sprites.anim.zon");
    var model: Model = try .init(testing.allocator, parsed);
    defer model.deinit();
    var baked = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null);
    defer baked.deinit();

    // clip 1 (attack) already has durations_ms: edit one frame in place.
    var effective: [2]u32 = undefined;
    for (baked.durations(1), &effective) |f, *d| d.* = f.duration_ms;
    try model.setFrameDuration(1, 0, 40, &effective);
    try testing.expectEqualSlices(u32, &.{ 40, 60 }, model.manifest.clips[1].durations_ms.?);
    try testing.expect(model.dirty());

    // clip 0 (walk) takes default_ms: the first edit materializes every frame's current duration.
    var walk: [2]u32 = undefined;
    for (baked.durations(0), &walk) |f, *d| d.* = f.duration_ms;
    try testing.expectEqualSlices(u32, &.{ 80, 80 }, &walk);
    try model.setFrameDuration(0, 1, 120, &walk);
    try testing.expectEqualSlices(u32, &.{ 80, 120 }, model.manifest.clips[0].durations_ms.?);
    try testing.expectEqual(@as(?u32, null), model.manifest.clips[0].ms);

    // A clip-wide ms replaces the per-frame list.
    model.setClipMs(0, 50);
    try testing.expectEqual(@as(?u32, 50), model.manifest.clips[0].ms);
    try testing.expectEqual(@as(?[]const u32, null), model.manifest.clips[0].durations_ms);
    model.setClipLoop(0, .ping_pong);

    try model.addEvent(0, 1, "step");
    try model.renameEvent(0, 0, "footstep");
    try model.addEvent(0, 0, "start");
    try model.deleteEvent(0, 0);
    try testing.expectEqual(@as(usize, 1), model.manifest.clips[0].events.len);
    try testing.expectEqualStrings("start", model.manifest.clips[0].events[0].name);
    try testing.expectEqual(@as(u16, 0), model.manifest.clips[0].events[0].frame);

    // The edited model bakes and the preview data reflects it.
    var after = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null);
    defer after.deinit();
    try testing.expectEqual(@as(u32, 50), after.durations(0)[0].duration_ms);
    try testing.expectEqual(@as(u32, 40), after.durations(1)[0].duration_ms);
    try testing.expectEqual(@as(usize, 2), after.set.events.len);
    try testing.expectEqual(@as(u32, @backingInt(anim.Loop.ping_pong)), after.set.clips[0].loop_mode);

    // Preview-only loop override leaves the manifest alone.
    var forced = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, .{ .clip = 1, .loop = .loop });
    defer forced.deinit();
    try testing.expectEqual(@as(u32, @backingInt(anim.Loop.loop)), forced.set.clips[1].loop_mode);
    try testing.expectEqual(@as(?anim.Loop, .once), model.manifest.clips[1].loop);

    // Written and re-read, the edits survive.
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try model.write(testing.allocator, &out.writer);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "out.anim.zon", .data = out.written() });
    const reread = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "out.anim.zon");
    try testing.expectEqualDeep(model.manifest, reread);
}

test "clip and pivot edits" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixtureDir(&tmp);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "sprites.anim.zon");
    var model: Model = try .init(testing.allocator, parsed);
    defer model.deinit();

    try testing.expectEqual(Point{ 0.25, 0.5 }, model.framePivot("walk_10.png").?);
    try model.setFramePivot("walk_10.png", .{ 0.1, 0.2 });
    try model.setFramePivot("walk_2.png", .{ 0.3, 0.4 });
    try testing.expectEqual(@as(usize, 2), model.manifest.pivots.len);
    try model.setFramePivot("walk_10.png", null);
    try testing.expectEqual(@as(?Point, null), model.framePivot("walk_10.png"));
    try testing.expectEqual(Point{ 0.3, 0.4 }, model.framePivot("walk_2.png").?);

    const added = try model.addClip("hit", &.{"attack_1.png"});
    try testing.expectEqual(@as(usize, 2), added);
    try testing.expect(model.validate() == null);
    try model.renameClip(added, "walk");
    try testing.expect(model.validate() != null);
    try model.deleteClip(added);
    try testing.expectEqual(@as(usize, 2), model.manifest.clips.len);
    try testing.expectEqual(@as(usize, 0), try model.setClipFrames(1, &.{ "attack_1.png", "walk_2.png" }, null));
    try testing.expectEqual(@as(?[]const u32, null), model.manifest.clips[1].durations_ms);
}

test "frame patterns match like the baker's" {
    try testing.expect(import.patternMatches("walk_*", "walk_2.png"));
    try testing.expect(import.patternMatches("walk_*", "walk_10.png"));
    try testing.expect(!import.patternMatches("walk_*", "walk_a.png"));
    try testing.expect(!import.patternMatches("walk_*", "walk_.png"));
    try testing.expect(!import.patternMatches("walk_*", "run_1.png"));
    try testing.expect(import.patternMatches("attack_1.png", "attack_1.png"));
    try testing.expect(!import.patternMatches("attack_1.png", "attack_2.png"));
}

test "pivot clicks convert to normalized manifest pivots" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // 8x4 source, one lit texel at (6,1): trimmed to 1x1 with trim offset (6,1).
    try putPng(tmp.dir, "a.png", 8, 4, &.{.{ 6, 1 }});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sprites.anim.zon", .data = ".{ .default_ms = 10, .clips = .{.{ .name = \"a\", .frames = .{\"a.png\"} }} }" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "sprites.anim.zon");
    var model: Model = try .init(testing.allocator, parsed);
    defer model.deinit();

    for ([_]Scale{ .{}, .{ .num = 1, .den = 2 } }) |scale| {
        model.manifest.scale = scale;
        var baked = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null);
        defer baked.deinit();
        const region = baked.set.regions[0];
        const source: [2]u16 = .{ baked.result.sources[0].source_w, baked.result.sources[0].source_h };
        try testing.expectEqual(@as(u16, 8), source[0]);
        try testing.expect(region.trim_x > 0); // trimmed: the pivot math must not depend on it.
        const zoom: f32 = 4;
        const anchor: Point = .{ 100, 100 };
        const current: Point = .{ region.pivot_x, region.pivot_y };
        // The default pivot is bottom centre, and a click on the anchor changes nothing.
        try testing.expectEqual(default_pivot, normalizedPivot(current, source, scale));
        try testing.expectEqual(default_pivot, pivotFromClick(anchor, anchor, zoom, current, source, scale));
        // A click 2 baked pixels right of and 1 above the anchor moves the pivot by those baked pixels.
        const click: Point = .{ anchor[0] + 2 * zoom, anchor[1] - 1 * zoom };
        const moved = pivotFromClick(click, anchor, zoom, current, source, scale);
        const s: f32 = @as(f32, @floatFromInt(scale.num)) / @as(f32, @floatFromInt(scale.den));
        try testing.expectApproxEqAbs((4 * s + 2) / (8 * s), moved[0], 1e-4);
        try testing.expectApproxEqAbs((4 * s - 1) / (4 * s), moved[1], 1e-4);

        // Saving that pivot and baking again lands the baked pivot where the click was.
        try model.setFramePivot("a.png", moved);
        var again = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null);
        defer again.deinit();
        try testing.expectApproxEqAbs(current[0] + 2, again.set.regions[0].pivot_x, 1e-2);
        try testing.expectApproxEqAbs(current[1] - 1, again.set.regions[0].pivot_y, 1e-2);
        try testing.expectApproxEqAbs(bakedPivot(moved, source, scale)[0], again.set.regions[0].pivot_x, 1e-4);
        try model.setFramePivot("a.png", null);
    }
}

test "shrinking a clip drops events past the new end, which would block the bake" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixtureDir(&tmp);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "sprites.anim.zon");
    var model: Model = try .init(testing.allocator, parsed);
    defer model.deinit();

    // walk has 2 frames; an event on frame 1 is fine until the clip shrinks to one frame.
    try model.addEvent(0, 1, "late");
    try model.addEvent(0, 0, "early");
    var baked = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null);
    baked.deinit();
    try testing.expectEqual(@as(usize, 1), try model.setClipFrames(0, &.{"walk_2.png"}, 1));
    try testing.expectEqual(@as(usize, 1), model.manifest.clips[0].events.len);
    try testing.expectEqualStrings("early", model.manifest.clips[0].events[0].name);
    var shrunk = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null);
    shrunk.deinit();

    // Without the drop the bake fails, which is what the editor avoids.
    try model.addEvent(0, 1, "late");
    sb.diagnostics.expected_test_error = true; // the baker logs the reason; the test runner would count it
    defer sb.diagnostics.expected_test_error = false;
    try testing.expectError(error.InvalidEventFrame, bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null));
    // An unknown frame count keeps every event.
    try testing.expectEqual(@as(usize, 0), try model.setClipFrames(0, &.{"walk_2.png"}, null));
    try testing.expectEqual(@as(usize, 2), model.manifest.clips[0].events.len);
}

test "an orphan pivot override blocks the bake until it is removed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixtureDir(&tmp);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try import.readManifestFile(arena.allocator(), testing.io, tmp.dir, "sprites.anim.zon");
    var model: Model = try .init(testing.allocator, parsed);
    defer model.deinit();

    try model.setFramePivot("ghost.png", .{ 0.5, 0.5 });
    sb.diagnostics.expected_test_error = true;
    defer sb.diagnostics.expected_test_error = false;
    try testing.expectError(error.UnknownFrame, bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null));
    try model.setFramePivot("ghost.png", null);
    var baked = try bakeManifest(testing.allocator, testing.io, tmp.dir, model.manifest, null);
    baked.deinit();
}
