//! The animation editor: manifest model, in-process bake, hot reload, the real GabKit drawer for the
//! preview and the Dear ImGui panels. `anim-edit.zig` owns the window and the frame loop.
const std = @import("std");
const host = @import("gk_host");
const anim = @import("gk_anim");
const import = @import("gk_sprite_bake").import;
const gpu = host.gpu;
const sdl = host.sdl;
const draw = host.ui.draw;
const im = @import("imgui.zig");
const model = @import("model.zig");
const project = @import("project.zig");
const c = im.c;
const Allocator = std.mem.Allocator;
const Io = std.Io;

// The last error-level log line the baker wrote. It names the file or pattern a bare error code would not.
var log_buf: [384]u8 = undefined;
var log_len: usize = 0;

pub fn captureLog(comptime level: std.log.Level, comptime format: []const u8, args: anytype) void {
    if (level != .err) return;
    const s = std.fmt.bufPrint(&log_buf, format, args) catch log_buf[0..];
    log_len = s.len;
}

const speeds = [_]f32{ 0.25, 0.5, 1, 2, 4 };
const speed_labels = [_][:0]const u8{ "0.25x", "0.5x", "1x", "2x", "4x" };
const zoom_values = [_]i32{ 0, 1, 2, 3, 4, 6, 8, 12, 16 };
const zoom_labels = [_][:0]const u8{ "Fit", "1x", "2x", "3x", "4x", "6x", "8x", "12x", "16x" };
const loop_labels = [_][:0]const u8{ "(default: loop)", "loop", "once", "ping_pong" };
const override_labels = [_][:0]const u8{ "none", "loop", "once", "ping_pong" };
const bg_labels = [_][:0]const u8{ "Checkerboard", "Dark", "Light" };
const Background = enum { checker, dark, light };
const max_patterns = 256;
const max_world = 4096;
const checker_tile: f32 = 16;

const FileInfo = struct { name: []u8, size: u64 };
const Stat = struct { size: u64, mtime: i96 };
const Flash = struct { text: [64]u8 = undefined, len: usize = 0, ttl_ms: f32 = 0 };

const thumb_cell: u32 = 96;
const thumb_cell_min: u32 = 24;
const thumb_atlas_max: u32 = 4096;
/// Every baked region, rendered once per bake into a grid of square cells (region i is cell i, row-major).
const Thumbs = struct {
    atlas: gpu.Offscreen,
    cell: u32,
    cols: u32,
    count: usize,
    /// `Editor.bakes` when drawn: a Save that rebakes mid-UI must not pair new region indices with old cells.
    bake: u64,
};
const ThumbCell = struct { ref: c.ImTextureRef_c, uv0: im.Vec2, uv1: im.Vec2 };

pub const Options = struct {
    /// The set's folder; in project mode the project root.
    dir_path: []const u8,
    manifest: []const u8 = project.default_manifest,
    /// `dir_path` is a project root: discover its sets and open `set` (a set label), else the first set
    /// that parses, else the root's own (new) default manifest.
    project: bool = false,
    set: ?[]const u8 = null,
    /// Shown in the status bar once the set is open (carried over a set switch).
    notice: ?[]const u8 = null,
};

pub const Editor = struct {
    gpa: Allocator,
    io: Io,
    device: gpu.Device,
    drawer: *gpu.Drawer,
    dir: Io.Dir,
    dir_path: []u8,
    manifest_name: []u8,
    /// Project mode: the root, the discovered sets, this set's folder under the root and its index in the list.
    project_root: ?[]u8 = null,
    project: ?project.Project = null,
    set_dir: []u8,
    open_set: ?usize = null,
    /// A set switch: `switch_prompt` waits for the unsaved-edits modal, `switch_to` is confirmed and is
    /// applied by `applySwitch` between frames. `switch_notice` is the status line for the next set.
    switch_prompt: ?usize = null,
    switch_to: ?usize = null,
    switch_notice: [320]u8 = undefined,
    switch_notice_len: usize = 0,
    bake_failed: bool = false,
    model: model.Model,
    baked: ?model.Baked = null,
    sheet: ?gpu.SpriteSheet = null,
    bake_revision: u32 = 0,
    needs_bake: bool = true,
    bake_ms: f64 = 0,
    bakes: u64 = 0,
    thumbs: ?Thumbs = null,
    /// The replaced atlas: this frame's ImGui draw data may still sample it, so `beginFrame` releases it.
    thumbs_old: ?gpu.Offscreen = null,
    /// Set by a successful bake; `renderThumbs` redraws the atlas and clears it.
    thumbs_dirty: bool = false,
    thumb_renders: u64 = 0,

    status: [768]u8 = undefined,
    status_len: usize = 0,
    status_error: bool = false,

    files: std.ArrayList(FileInfo) = .empty,
    png_sig: u64 = 0,
    manifest_seen: ?Stat = null,
    conflict: bool = false,
    poll_ms: f64 = 0,

    clip: usize = 0,
    player: anim.Player = .{},
    playing: bool = true,
    speed_index: usize = 2,
    acc_ms: f64 = 0,
    loop_override: ?anim.Loop = null,
    flashes: [6]Flash = @splat(.{}),
    /// Timeline edge drag: frame index, frozen px-per-ms, duration and mouse x at drag start.
    tl_drag: ?usize = null,
    tl_drag_scale: f32 = 1,
    tl_drag_ms: u32 = 0,
    tl_drag_x: f32 = 0,
    zoom_index: usize = 0,
    background: Background = .checker,

    preview: ?gpu.Offscreen = null,
    want_w: u32 = 640,
    want_h: u32 = 480,
    world: []gpu.World,

    rename_buf: [64:0]u8 = @splat(0),
    patterns_buf: [8192:0]u8 = @splat(0),
    /// False when the clip's patterns did not fit `patterns_buf`: Apply frames would drop some.
    patterns_fit: bool = true,
    event_buf: [64:0]u8 = @splat(0),
    new_name: [64:0]u8 = @splat(0),
    new_patterns: [4096:0]u8 = @splat(0),

    quit_requested: bool = false,
    quit_now: bool = false,
    title: [384:0]u8 = @splat(0),

    pub fn init(gpa: Allocator, io: Io, device: gpu.Device, drawer: *gpu.Drawer, options: Options) !Editor {
        // The errdefers live in this block: once `e` owns the pieces, only `e.deinit` releases them.
        var e: Editor = blk: {
            var proj: ?project.Project = null;
            errdefer if (proj) |*p| p.deinit();
            var root: ?[]u8 = null;
            errdefer if (root) |r| gpa.free(r);
            var set_dir: []const u8 = "";
            var manifest = options.manifest;
            if (options.project) {
                const found = try discoverAt(gpa, io, options.dir_path);
                proj = found;
                root = try gpa.dupe(u8, options.dir_path);
                const pick: ?usize = if (options.set) |label| found.findLabel(label) orelse {
                    std.debug.print("anim-edit: no set '{s}' under {s}\n", .{ label, options.dir_path });
                    return error.UnknownSet;
                } else for (found.sets, 0..) |s, i| {
                    if (s.clips != null) break i;
                } else if (found.sets.len != 0) 0 else null;
                if (pick) |i| {
                    set_dir = found.sets[i].dir;
                    manifest = found.sets[i].manifest;
                }
            }
            const rel_dir = try gpa.dupe(u8, set_dir);
            errdefer gpa.free(rel_dir);
            const dir_path = if (root != null and set_dir.len != 0)
                try std.fs.path.join(gpa, &.{ root.?, set_dir })
            else
                try gpa.dupe(u8, options.dir_path);
            errdefer gpa.free(dir_path);
            // Set labels use `/`; show one separator style in the title and menu bar.
            if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, dir_path, '/', std.fs.path.sep);
            var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
            errdefer dir.close(io);
            const manifest_name = try gpa.dupe(u8, manifest);
            errdefer gpa.free(manifest_name);
            const world = try gpa.alloc(gpu.World, max_world);
            errdefer gpa.free(world);
            break :blk .{
                .gpa = gpa,
                .io = io,
                .device = device,
                .drawer = drawer,
                .dir = dir,
                .dir_path = dir_path,
                .manifest_name = manifest_name,
                .project_root = root,
                .project = proj,
                .set_dir = rel_dir,
                .model = try .init(gpa, .{}),
                .world = world,
            };
        };
        errdefer e.deinit();
        _ = try e.loadManifest(true);
        e.manifest_seen = e.manifestStat();
        _ = try e.scan();
        e.refreshBuffers();
        e.bake();
        e.playClip(true);
        e.refreshOpenSet();
        if (options.notice) |notice| if (!e.status_error) e.setStatus(false, "{s}", .{notice});
        return e;
    }

    pub fn deinit(e: *Editor) void {
        if (e.sheet != null or e.preview != null or e.thumbs != null or e.thumbs_old != null) _ = sdl.SDL_WaitForGPUIdle(e.device.handle);
        if (e.preview) |p| p.deinit();
        if (e.thumbs) |t| t.atlas.deinit();
        if (e.thumbs_old) |old| old.deinit();
        if (e.sheet) |s| e.drawer.releaseSpriteSheet(s);
        if (e.baked) |*b| b.deinit();
        for (e.files.items) |f| e.gpa.free(f.name);
        e.files.deinit(e.gpa);
        e.model.deinit();
        e.dir.close(e.io);
        e.gpa.free(e.world);
        e.gpa.free(e.manifest_name);
        e.gpa.free(e.dir_path);
        e.gpa.free(e.set_dir);
        if (e.project_root) |r| e.gpa.free(r);
        if (e.project) |*p| p.deinit();
    }

    // Status

    fn setStatus(e: *Editor, is_error: bool, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&e.status, fmt, args) catch e.status[0..];
        e.status_len = s.len;
        e.status_error = is_error;
    }

    /// `what` plus the baker's own message when it logged one.
    fn setFailure(e: *Editor, what: []const u8, err: anyerror) void {
        if (log_len != 0) {
            e.setStatus(true, "{s}: {s} ({s})", .{ what, log_buf[0..log_len], @errorName(err) });
        } else {
            e.setStatus(true, "{s}: {s}", .{ what, @errorName(err) });
        }
    }

    // Manifest and folder

    /// False when the file does not parse (status set, the model kept); startup parse errors are returned.
    fn loadManifest(e: *Editor, startup: bool) !bool {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        log_len = 0;
        const parsed = import.readManifestFile(arena.allocator(), e.io, e.dir, e.manifest_name) catch |err| switch (err) {
            // No manifest yet: start a new set and let Save create it.
            error.FileNotFound => model.Manifest{},
            else => {
                e.setFailure("manifest", err);
                if (startup) return err;
                return false;
            },
        };
        const next: model.Model = try .init(e.gpa, parsed);
        e.model.deinit();
        e.model = next;
        e.needs_bake = true;
        e.clip = @min(e.clip, e.model.manifest.clips.len -| 1);
        return true;
    }

    fn manifestStat(e: *Editor) ?Stat {
        const st = e.dir.statFile(e.io, e.manifest_name, .{}) catch return null;
        return .{ .size = st.size, .mtime = st.mtime.nanoseconds };
    }

    /// Lists the PNGs and returns whether any was added, removed or changed since the last scan.
    fn scan(e: *Editor) !bool {
        var next: std.ArrayList(FileInfo) = .empty;
        errdefer {
            for (next.items) |f| e.gpa.free(f.name);
            next.deinit(e.gpa);
        }
        var hash: std.hash.Wyhash = .init(0);
        var it = e.dir.iterate();
        while (try it.next(e.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".png")) continue;
            const st = e.dir.statFile(e.io, entry.name, .{}) catch continue;
            const name = try e.gpa.dupe(u8, entry.name);
            errdefer e.gpa.free(name);
            try next.append(e.gpa, .{ .name = name, .size = st.size });
        }
        std.mem.sortUnstable(FileInfo, next.items, {}, struct {
            fn less(_: void, a: FileInfo, b: FileInfo) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        for (next.items) |f| {
            hash.update(f.name);
            hash.update(std.mem.asBytes(&f.size));
            const st = e.dir.statFile(e.io, f.name, .{}) catch continue;
            hash.update(std.mem.asBytes(&st.mtime.nanoseconds));
        }
        const sig = hash.final();
        for (e.files.items) |f| e.gpa.free(f.name);
        e.files.deinit(e.gpa);
        e.files = next;
        const changed = sig != e.png_sig;
        e.png_sig = sig;
        return changed;
    }

    pub fn poll(e: *Editor) void {
        const png_changed = e.scan() catch |err| {
            e.setFailure("folder scan", err);
            return;
        };
        if (png_changed) {
            e.needs_bake = true;
            e.setStatus(false, "PNG files changed, rebaking", .{});
        }
        const now = e.manifestStat();
        if (std.meta.eql(now, e.manifest_seen)) return;
        e.manifest_seen = now;
        if (e.model.dirty()) {
            e.conflict = true;
            e.setStatus(true, "{s} changed on disk while you have unsaved edits", .{e.manifest_name});
        } else {
            e.reload("manifest changed on disk, reloaded");
        }
    }

    fn reload(e: *Editor, comptime message: []const u8) void {
        const loaded = e.loadManifest(false) catch |err| return e.setFailure("reload", err);
        if (!loaded) return;
        e.conflict = false;
        e.refreshBuffers();
        e.needs_bake = true;
        e.setStatus(false, message, .{});
    }

    // Bake

    pub fn bake(e: *Editor) void {
        e.needs_bake = false;
        e.bake_revision = e.model.revision;
        _ = e.bakeManifest(e.model.manifest);
    }

    /// Bakes `manifest`; a failure leaves the last good set on screen and the reason in the status bar.
    fn bakeManifest(e: *Editor, manifest: model.Manifest) bool {
        e.bake_failed = true;
        if (e.model.validate()) |message| {
            e.setStatus(true, "{s}", .{message});
            return false;
        }
        log_len = 0;
        const start = sdl.SDL_GetTicksNS();
        const override: ?model.LoopOverride = if (e.loop_override) |l| .{ .clip = e.clip, .loop = l } else null;
        var next = model.bakeManifest(e.gpa, e.io, e.dir, manifest, override) catch |err| {
            e.setFailure("bake failed", err);
            return false;
        };
        const sheet = e.drawer.loadSpriteSheet(next.set, next.files.pages, .{}) catch |err| {
            next.deinit();
            e.setFailure("upload failed", err);
            return false;
        };
        // The previous sheet may still be in flight.
        _ = sdl.SDL_WaitForGPUIdle(e.device.handle);
        if (e.sheet) |old| e.drawer.releaseSpriteSheet(old);
        if (e.baked) |*old| old.deinit();
        e.baked = next;
        e.sheet = sheet;
        e.bakes += 1;
        e.thumbs_dirty = true;
        e.bake_failed = false;
        e.bake_ms = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS() - start)) / 1e6;
        e.setStatus(false, "baked {d} frames in {d} clips ({d:.1} ms)", .{ next.set.regions.len, next.set.clips.len, e.bake_ms });
        const clips = next.set.clips.len;
        if (e.clip >= clips) e.clip = clips - 1;
        if (e.player.clip_id != e.clip or e.player.frame_index >= next.set.clips[e.clip].frame_count) e.playClip(true);
        return true;
    }

    // Selection and playback

    fn clipCount(e: *const Editor) usize {
        return e.model.manifest.clips.len;
    }

    pub fn selectClip(e: *Editor, index: usize) void {
        e.clip = index;
        if (e.loop_override != null) {
            e.loop_override = null;
            e.needs_bake = true;
        }
        e.refreshBuffers();
        e.playClip(true);
    }

    pub fn playClip(e: *Editor, restart: bool) void {
        if (e.baked == null) return;
        e.player.play(@intCast(e.clip), .{ .restart = restart, .speed = speeds[e.speed_index] }) catch {};
        e.acc_ms = 0;
    }

    /// The preview shows the baked clip, which lags the model by at most the frame in which a bake fails.
    fn bakedClip(e: *const Editor) ?anim.Clip {
        const b = e.baked orelse return null;
        if (e.clip >= b.set.clips.len) return null;
        return b.set.clips[e.clip];
    }

    pub fn setFrame(e: *Editor, index: u16) void {
        const b = e.baked orelse return;
        const clip = e.bakedClip() orelse return;
        e.player.flags = .{ .active = true };
        e.player.clip_id = @intCast(e.clip);
        e.player.frame_index = @min(index, clip.frame_count - 1);
        e.player.elapsed_ms = 0;
        e.player.fraction = 0;
        const frame = b.set.frames[clip.first_frame + e.player.frame_index];
        e.flash(b.set, b.set.events[frame.first_event..][0..frame.event_count]);
    }

    fn flash(e: *Editor, set: anim.SpriteSet, events: []const anim.Event) void {
        for (events) |event| {
            const name = set.nameText(set.event_names[event.id]);
            var slot: *Flash = &e.flashes[0];
            for (&e.flashes) |*f| if (f.ttl_ms < slot.ttl_ms) {
                slot = f;
            };
            slot.len = @min(name.len, slot.text.len);
            @memcpy(slot.text[0..slot.len], name[0..slot.len]);
            slot.ttl_ms = 1200;
        }
    }

    fn refreshBuffers(e: *Editor) void {
        const clips = e.model.manifest.clips;
        e.patterns_fit = true;
        if (e.clip >= clips.len) {
            im.setCstr(&e.rename_buf, "");
            im.setCstr(&e.patterns_buf, "");
            return;
        }
        im.setCstr(&e.rename_buf, clips[e.clip].name);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(e.gpa);
        for (clips[e.clip].frames orelse &.{}) |p| {
            out.appendSlice(e.gpa, p) catch {
                e.patterns_fit = false;
                break;
            };
            out.append(e.gpa, '\n') catch {
                e.patterns_fit = false;
                break;
            };
        }
        if (out.items.len >= e.patterns_buf.len) e.patterns_fit = false;
        im.setCstr(&e.patterns_buf, out.items);
        if (!e.patterns_fit) e.setStatus(true, "this clip's frame list is too long for the editor box; Apply frames is disabled", .{});
    }

    // Frame flow

    /// Before the UI: resize the preview target, poll the folder, advance the player.
    pub fn beginFrame(e: *Editor, dt_ms: f64) void {
        e.releaseOldThumbs();
        if (e.preview == null or e.preview.?.width != e.want_w or e.preview.?.height != e.want_h) {
            _ = sdl.SDL_WaitForGPUIdle(e.device.handle);
            if (e.preview) |old| old.deinit();
            e.preview = gpu.Offscreen.init(e.device, e.want_w, e.want_h) catch |err| blk: {
                e.setFailure("preview target", err);
                break :blk null;
            };
        }
        e.poll_ms += dt_ms;
        if (e.poll_ms >= 500) {
            e.poll_ms = 0;
            e.poll();
        }
        if (e.baked) |b| {
            if (e.playing) {
                e.acc_ms += dt_ms;
                const whole = @floor(e.acc_ms);
                e.acc_ms -= whole;
                var buffer: [32]anim.Event = undefined;
                var sink: anim.EventSink = .{ .buffer = &buffer };
                e.player.step(b.set, @intFromFloat(@min(whole, 1000)), &sink);
                e.flash(b.set, sink.items());
            }
        }
        for (&e.flashes) |*f| f.ttl_ms = @max(0, f.ttl_ms - @as(f32, @floatCast(dt_ms)));
    }

    /// After the UI: bake pending edits so the preview shows them this frame, and refresh the window title.
    pub fn endFrame(e: *Editor) void {
        if (e.needs_bake or e.model.revision != e.bake_revision) e.bake();
        _ = std.mem.printSentinel(&e.title, "GabKit anim-edit - {s}" ++ std.fs.path.sep_str ++ "{s}{s}", .{ shownPath(e.dir_path), e.manifest_name, if (e.model.dirty()) " *" else "" }, 0) catch {};
    }

    /// `path` without a leading `./`: a project opened as `.` reads `units/knight`, not `./units/knight`.
    fn shownPath(path: []const u8) []const u8 {
        if (path.len > 2 and path[0] == '.' and std.fs.path.isSep(path[1])) return path[2..];
        return path;
    }

    pub fn windowTitle(e: *const Editor) [*:0]const u8 {
        return &e.title;
    }

    // Preview

    const Geometry = struct { zoom: f32, anchor: [2]f32 };

    /// Screen pixels per baked pixel and the anchor (the pivot's screen position). The anchor depends only
    /// on the clip's largest frame and the default pivot, so a pivot edit visibly moves the sprite.
    fn geometry(e: *const Editor) Geometry {
        const w: f32 = @floatFromInt(e.want_w);
        const h: f32 = @floatFromInt(e.want_h);
        var max_w: f32 = 1;
        var max_h: f32 = 1;
        if (e.baked) |b| if (e.bakedClip()) |clip| {
            for (0..clip.frame_count) |i| {
                const r = b.set.regions[b.regionOf(e.clip, i)];
                max_w = @max(max_w, @as(f32, @floatFromInt(r.source_w)));
                max_h = @max(max_h, @as(f32, @floatFromInt(r.source_h)));
            }
        };
        const fixed = zoom_values[e.zoom_index];
        var zoom: f32 = @floatFromInt(fixed);
        if (fixed == 0) {
            zoom = @max(0.05, @min(w * 0.85 / max_w, h * 0.85 / max_h));
            if (zoom >= 1) zoom = @floor(zoom);
        }
        const d = e.model.manifest.default_pivot orelse model.default_pivot;
        return .{ .zoom = zoom, .anchor = .{ w / 2 + (d[0] - 0.5) * max_w * zoom, h / 2 + (d[1] - 0.5) * max_h * zoom } };
    }

    /// Draws the current frame with the real drawer into the preview target.
    pub fn renderPreview(e: *Editor) !void {
        const target = e.preview orelse return;
        const geo = e.geometry();
        const clear: draw.Color, const square: draw.Color = switch (e.background) {
            .checker => .{ .{ .r = 52, .g = 54, .b = 60, .a = 255 }, .{ .r = 70, .g = 72, .b = 80, .a = 255 } },
            .dark => .{ .{ .r = 24, .g = 25, .b = 28, .a = 255 }, .{ .r = 24, .g = 25, .b = 28, .a = 255 } },
            .light => .{ .{ .r = 214, .g = 216, .b = 222, .a = 255 }, .{ .r = 214, .g = 216, .b = 222, .a = 255 } },
        };
        var n: usize = 0;
        if (e.background == .checker) {
            const w: f32 = @floatFromInt(target.width);
            const h: f32 = @floatFromInt(target.height);
            // Larger squares on a huge panel keep the quad count inside the world buffer.
            var tile = checker_tile;
            while ((w / tile + 1) * (h / tile + 1) / 2 > @as(f32, @floatFromInt(e.world.len))) tile *= 2;
            var y: f32 = 0;
            var row: usize = 0;
            while (y < h) : ({
                y += tile;
                row += 1;
            }) {
                var x: f32 = if (row % 2 == 0) tile else 0;
                while (x < w and n < e.world.len) : (x += tile * 2) {
                    e.world[n] = .{ .solid = .{
                        .dst = .{ .x = x, .y = y, .w = @min(tile, w - x), .h = @min(tile, h - y) },
                        .tint = square,
                        .blend = .straight_alpha,
                    } };
                    n += 1;
                }
            }
        }
        var instance: [1]gpu.SpriteInstance = undefined;
        var layers: [2]gpu.Layer = undefined;
        layers[0] = .{ .world = e.world[0..n] };
        var count: usize = 1;
        if (e.baked) |b| if (e.sheet) |sheet| if (anim.Player.frame(e.player, b.set)) |region| {
            instance[0] = .{ .x = 0, .y = 0, .scale = 1, .region = region };
            layers[1] = .{ .sprites = .{
                .sheet = sheet,
                .instances = &instance,
                .origin = geo.anchor,
                .scale = geo.zoom,
                .filter = if (geo.zoom >= 1) .point else .linear,
                .snap = geo.zoom >= 1,
            } };
            count = 2;
        };
        _ = try e.drawer.render(target, .{ .layers = layers[0..count], .clear = clear });
    }

    fn releaseOldThumbs(e: *Editor) void {
        const old = e.thumbs_old orelse return;
        _ = sdl.SDL_WaitForGPUIdle(e.device.handle);
        old.deinit();
        e.thumbs_old = null;
    }

    /// After a bake, draws every region once into a fresh thumbnail atlas, like `renderPreview` draws a frame:
    /// one instanced sprite layer per filter (point at integer zoom from 2x, linear exact fit below), each region fitted into its cell
    /// with its untrimmed source rectangle centred. Too many regions for 24 px cells in 4096 x 4096: no atlas.
    pub fn renderThumbs(e: *Editor) void {
        // Thumbnails are optional: a failure (say, no memory for the atlas) is a status message, not a crash.
        e.drawThumbs() catch |err| e.setFailure("thumbnails", err);
    }

    fn drawThumbs(e: *Editor) !void {
        if (!e.thumbs_dirty) return;
        e.thumbs_dirty = false;
        e.releaseOldThumbs();
        if (e.thumbs) |old| e.thumbs_old = old.atlas;
        e.thumbs = null;
        const b = e.baked orelse return;
        const sheet = e.sheet orelse return;
        const regions = b.set.regions;
        var cell: u32 = thumb_cell;
        while (cell >= thumb_cell_min and (thumb_atlas_max / cell) * (thumb_atlas_max / cell) < regions.len) cell -= 1;
        if (cell < thumb_cell_min or regions.len == 0) return;
        const cols: u32 = @intCast(@min(regions.len, thumb_atlas_max / cell));
        const rows: u32 = @intCast((regions.len + cols - 1) / cols);
        const atlas = try gpu.Offscreen.init(e.device, cols * cell, rows * cell);
        errdefer atlas.deinit();
        // Point instances fill the buffer from the front, linear ones from the back.
        const instances = try e.gpa.alloc(gpu.SpriteInstance, regions.len);
        defer e.gpa.free(instances);
        var front: usize = 0;
        var back: usize = 0;
        const cell_f: f32 = @floatFromInt(cell);
        for (regions, 0..) |r, i| {
            const sw: f32 = @floatFromInt(r.source_w);
            const sh: f32 = @floatFromInt(r.source_h);
            const fit = cell_f / @max(@max(sw, sh), 1);
            // Integer zoom (point) only from 2x; below that the sprite is fitted exactly (linear) so it fills the cell.
            const integer = @floor(fit) >= 2;
            const zoom = if (integer) @floor(fit) else fit;
            const col: f32 = @floatFromInt(i % cols);
            const row: f32 = @floatFromInt(i / cols);
            // The anchor is the pivot's pixel; the source rectangle sits pivot * zoom to its upper left.
            const instance: gpu.SpriteInstance = .{
                .x = col * cell_f + (cell_f - sw * zoom) / 2 + r.pivot_x * zoom,
                .y = row * cell_f + (cell_f - sh * zoom) / 2 + r.pivot_y * zoom,
                .scale = zoom,
                .region = @intCast(i),
            };
            if (integer) {
                instances[front] = instance;
                front += 1;
            } else {
                back += 1;
                instances[regions.len - back] = instance;
            }
        }
        var layers: [2]gpu.Layer = undefined;
        var n: usize = 0;
        if (front > 0) {
            layers[n] = .{ .sprites = .{ .sheet = sheet, .instances = instances[0..front], .filter = .point, .snap = true } };
            n += 1;
        }
        if (back > 0) {
            layers[n] = .{ .sprites = .{ .sheet = sheet, .instances = instances[regions.len - back ..], .filter = .linear } };
            n += 1;
        }
        _ = try e.drawer.render(atlas, .{ .layers = layers[0..n], .clear = .{ .r = 0, .g = 0, .b = 0, .a = 0 } });
        e.thumbs = .{ .atlas = atlas, .cell = cell, .cols = cols, .count = regions.len, .bake = e.bakes };
        e.thumb_renders += 1;
    }

    fn thumbCell(e: *const Editor, region: usize) ?ThumbCell {
        const t = e.thumbs orelse return null;
        if (region >= t.count or t.bake != e.bakes) return null;
        const rows = (t.count + t.cols - 1) / t.cols;
        const w: f32 = @floatFromInt(t.cols);
        const h: f32 = @floatFromInt(rows);
        const col: f32 = @floatFromInt(region % t.cols);
        const row: f32 = @floatFromInt(region / t.cols);
        return .{
            .ref = im.textureRef(t.atlas.texture),
            .uv0 = im.v2(col / w, row / h),
            .uv1 = im.v2((col + 1) / w, (row + 1) / h),
        };
    }

    /// A `px` square item with the region's thumbnail, or an empty one for a missing region so names stay
    /// aligned. Returns false (nothing drawn) without an atlas; the caller then skips its `SameLine`.
    fn thumbItem(e: *const Editor, region: ?usize, px: f32) bool {
        if (e.thumbs == null) return false;
        if (region) |r| if (e.thumbCell(r)) |t| {
            c.igImage(t.ref, im.v2(px, px), t.uv0, t.uv1);
            return true;
        };
        c.igDummy(im.v2(px, px));
        return true;
    }

    /// The baked region of PNG `name`; regions and sources share the index. Sources are sorted by name
    /// (`import.loadPngs`, the same order as `scan`), so this is a binary search, run per file per frame.
    fn regionOfFile(b: model.Baked, name: []const u8) ?usize {
        const sources = b.result.sources[0..@min(b.result.sources.len, b.set.regions.len)];
        return std.sort.binarySearch(std.meta.Elem(@TypeOf(sources)), sources, name, struct {
            fn order(target: []const u8, source: std.meta.Elem(@TypeOf(sources))) std.math.Order {
                return std.mem.order(u8, target, source.name);
            }
        }.order);
    }

    // Save

    pub fn save(e: *Editor) void {
        if (e.conflict) return e.setStatus(true, "resolve the on-disk conflict before saving", .{});
        // A change made since the last poll is a conflict too.
        if (!std.meta.eql(e.manifestStat(), e.manifest_seen)) {
            e.conflict = true;
            return e.setStatus(true, "not saved: {s} changed on disk; choose Reload from disk or Keep mine", .{e.manifest_name});
        }
        if (e.model.validate()) |message| return e.setStatus(true, "not saved: {s}", .{message});
        // Validate by baking exactly what will be written.
        if (!e.bakeManifest(e.model.manifest)) {
            var kept: [768]u8 = undefined;
            const n = e.status_len;
            @memcpy(kept[0..n], e.status[0..n]);
            return e.setStatus(true, "not saved: {s}", .{kept[0..n]});
        }
        var out: Io.Writer.Allocating = .init(e.gpa);
        defer out.deinit();
        e.model.write(e.gpa, &out.writer) catch |err| return e.setFailure("save", err);
        e.writeAtomic(e.manifest_name, out.written()) catch |err| return e.setFailure("save", err);
        e.model.markSaved();
        e.manifest_seen = e.manifestStat();
        // Rebake from the file the baker will read, so the preview is what the game gets.
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        log_len = 0;
        const written = import.readManifestFile(arena.allocator(), e.io, e.dir, e.manifest_name) catch |err|
            return e.setFailure("the written manifest does not parse", err);
        if (e.bakeManifest(written)) e.setStatus(false, "saved {s} ({d:.1} ms bake)", .{ e.manifest_name, e.bake_ms });
    }

    fn writeAtomic(e: *Editor, name: []const u8, data: []const u8) !void {
        try model.writeAtomic(e.io, e.dir, name, data, true);
    }

    /// Best effort after a fatal error: unsaved edits go to `<manifest>.recovered` beside the manifest.
    pub fn recover(e: *Editor) void {
        if (!e.model.dirty()) return;
        var out: Io.Writer.Allocating = .init(e.gpa);
        defer out.deinit();
        e.model.write(e.gpa, &out.writer) catch return;
        var buf: [256]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{s}.recovered", .{e.manifest_name}) catch return;
        e.writeAtomic(name, out.written()) catch return;
        std.debug.print("anim-edit: unsaved edits written to {s}/{s}\n", .{ e.dir_path, name });
    }

    fn revert(e: *Editor) void {
        e.manifest_seen = e.manifestStat();
        e.reload("reverted to the saved manifest");
    }

    /// Conflict resolution: take the file on disk and drop the unsaved edits.
    pub fn reloadFromDisk(e: *Editor) void {
        e.manifest_seen = e.manifestStat();
        e.reload("reloaded from disk, your edits were discarded");
    }

    /// Conflict resolution: keep the edits; the next Save overwrites what is on disk.
    pub fn keepMine(e: *Editor) void {
        e.manifest_seen = e.manifestStat();
        e.conflict = false;
        e.setStatus(false, "keeping your edits; Save overwrites the file on disk", .{});
    }

    // Project mode

    fn discoverAt(gpa: Allocator, io: Io, root_path: []const u8) !project.Project {
        var root = try Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
        defer root.close(io);
        return project.discover(gpa, io, root);
    }

    fn refreshOpenSet(e: *Editor) void {
        e.open_set = if (e.project) |p| p.find(e.set_dir, e.manifest_name) else null;
    }

    /// Walks the project root again (Rescan, after Create set). Indices into the old list are dead afterwards.
    pub fn rediscover(e: *Editor) void {
        const root = e.project_root orelse return;
        const next = discoverAt(e.gpa, e.io, root) catch |err| return e.setFailure("project scan", err);
        e.project.?.deinit();
        e.project = next;
        e.switch_prompt = null;
        e.refreshOpenSet();
        // Unparsable manifests log; the status bar is for the open set's own baker messages.
        log_len = 0;
    }

    /// Asks to open set `index`. With unsaved edits the modal decides; otherwise `applySwitch` does it.
    pub fn requestSwitch(e: *Editor, index: usize, notice: []const u8) void {
        e.switch_notice_len = @min(notice.len, e.switch_notice.len);
        @memcpy(e.switch_notice[0..e.switch_notice_len], notice[0..e.switch_notice_len]);
        if (e.model.dirty()) e.switch_prompt = index else e.switch_to = index;
    }

    /// The unsaved-edits modal's answer: save first or throw the edits away, then switch.
    pub fn confirmSwitch(e: *Editor, save_first: bool) void {
        const index = e.switch_prompt orelse return;
        e.switch_prompt = null;
        if (save_first) e.save();
        if (!save_first or !e.model.dirty()) e.switch_to = index;
    }

    pub fn cancelSwitch(e: *Editor) void {
        e.switch_prompt = null;
    }

    /// Replaces `e` with an editor on the confirmed set (the device, drawer and ImGui context carry over).
    /// A set that cannot be opened leaves this editor as it was, with the reason in the status bar.
    pub fn applySwitch(e: *Editor) void {
        const index = e.switch_to orelse return;
        e.switch_to = null;
        log_len = 0; // a failure here must not quote a parse error discovery logged for another set
        const next = init(e.gpa, e.io, e.device, e.drawer, .{
            .dir_path = e.project_root.?,
            .project = true,
            .set = e.project.?.sets[index].label,
            .notice = if (e.switch_notice_len != 0) e.switch_notice[0..e.switch_notice_len] else null,
        }) catch |err| return e.setFailure("cannot open set", err);
        e.deinit();
        e.* = next;
    }

    /// Writes a starter `sprites.anim.zon` into PNG folder `index`, then switches to it.
    pub fn createSet(e: *Editor, index: usize) void {
        const root = e.project_root orelse return;
        // Rescanning frees the folder list, so keep a copy of this folder's name.
        const folder_dir = e.gpa.dupe(u8, e.project.?.folders[index].dir) catch |err| return e.setFailure("create set", err);
        defer e.gpa.free(folder_dir);
        const label: []const u8 = if (folder_dir.len == 0) "." else folder_dir;
        const path = (if (folder_dir.len == 0) e.gpa.dupe(u8, root) else std.fs.path.join(e.gpa, &.{ root, folder_dir })) catch |err|
            return e.setFailure("create set", err);
        defer e.gpa.free(path);
        var dir = Io.Dir.cwd().openDir(e.io, path, .{ .iterate = true }) catch |err| return e.setFailure("create set", err);
        defer dir.close(e.io);
        const made = project.createStarter(e.gpa, e.io, dir) catch |err| switch (err) {
            error.NoNumberedFrames => return e.setStatus(true, "{s}: no <name>_<digits>.png files to build clips from", .{label}),
            error.PathAlreadyExists => {
                e.rediscover();
                return e.setStatus(true, "{s} already has a manifest", .{label});
            },
            else => return e.setFailure("create set", err),
        };
        e.rediscover();
        var buf: [320]u8 = undefined;
        const note = if (made.skipped == 0)
            std.fmt.bufPrint(&buf, "created {s}/{s}: {d} clip(s)", .{ label, project.default_manifest, made.clips })
        else
            std.fmt.bufPrint(&buf, "created {s}/{s}: {d} clip(s); {d} PNG(s) without a _<digits> suffix left out", .{ label, project.default_manifest, made.clips, made.skipped });
        const text = note catch buf[0..];
        e.setStatus(false, "{s}", .{text});
        const set = e.project.?.find(folder_dir, project.default_manifest) orelse return;
        e.requestSwitch(set, text);
    }

    // UI

    pub fn ui(e: *Editor) void {
        const io = c.igGetIO_Nil();
        if (io.*.KeyCtrl and c.igIsKeyPressed_Bool(c.ImGuiKey_S, false)) e.save();
        if (!io.*.WantTextInput) {
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_Space, false)) e.togglePlay();
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_LeftArrow, true)) e.stepPaused(-1);
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_RightArrow, true)) e.stepPaused(1);
        }
        e.menuBar();
        const display = io.*.DisplaySize;
        const top = c.igGetFrameHeight();
        const status_h: f32 = 28;
        const body_h = display.y - top - status_h;
        const left_w: f32 = 270;
        const right_w: f32 = 380;
        const center_w = display.x - left_w - right_w;
        const timeline_h: f32 = 112;
        const sets_h = e.setsHeight(body_h);
        if (sets_h > 0) e.setsWindow(top, left_w, sets_h);
        e.clipsWindow(top + sets_h, left_w, body_h - sets_h);
        e.previewWindow(left_w, top, center_w, body_h - timeline_h);
        e.timelineWindow(left_w, top + body_h - timeline_h, center_w, timeline_h);
        e.inspectorWindow(display.x - right_w, top, right_w, body_h);
        e.statusBar(display.y - status_h, display.x, status_h);
        e.quitDialog();
        e.switchDialog();
    }

    const panel_flags = c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoResize | c.ImGuiWindowFlags_NoCollapse |
        c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoBringToFrontOnFocus;

    fn panel(name: [:0]const u8, x: f32, y: f32, w: f32, h: f32, extra: c_int) bool {
        c.igSetNextWindowPos(im.v2(x, y), c.ImGuiCond_Always, im.zero);
        c.igSetNextWindowSize(im.v2(w, h), c.ImGuiCond_Always);
        return c.igBegin(name.ptr, null, @intCast(panel_flags | extra));
    }

    fn menuBar(e: *Editor) void {
        if (!c.igBeginMainMenuBar()) return;
        defer c.igEndMainMenuBar();
        c.igBeginDisabled(e.conflict);
        if (im.button("Save")) e.save();
        c.igEndDisabled();
        c.igSetItemTooltip("Ctrl+S: validate, write %.*s, rebake", @as(c_int, @intCast(e.manifest_name.len)), e.manifest_name.ptr);
        if (im.button("Revert")) e.revert();
        c.igSetItemTooltip("Discard edits and reload the saved manifest");
        if (im.button("Rescan")) {
            e.poll_ms = 500;
            e.needs_bake = true;
            e.rediscover();
        }
        c.igSetItemTooltip("Re-read the folder (and the project's sets) and rebake");
        c.igSeparator();
        im.text("{s}" ++ std.fs.path.sep_str ++ "{s}{s}", .{ shownPath(e.dir_path), e.manifest_name, if (e.model.dirty()) " *" else "" });
    }

    fn statusBar(e: *Editor, y: f32, w: f32, h: f32) void {
        if (panel("##status", 0, y, w, h, c.ImGuiWindowFlags_NoTitleBar | c.ImGuiWindowFlags_NoScrollbar)) {
            const color = if (e.status_error) im.v4(1, 0.45, 0.4, 1) else im.v4(0.7, 0.85, 0.7, 1);
            im.textColored(color, "{s}", .{e.status[0..e.status_len]});
        }
        c.igEnd();
    }

    fn quitDialog(e: *Editor) void {
        if (e.quit_requested and !c.igIsPopupOpen_Str("Unsaved edits", 0)) _ = c.igOpenPopup_Str("Unsaved edits", 0);
        if (!c.igBeginPopupModal("Unsaved edits", null, c.ImGuiWindowFlags_AlwaysAutoResize)) return;
        defer c.igEndPopup();
        im.text("The manifest has unsaved edits.", .{});
        if (im.button("Save and quit")) {
            e.save();
            if (!e.model.dirty()) e.quit_now = true;
            e.quit_requested = false;
            c.igCloseCurrentPopup();
        }
        c.igSameLine(0, -1);
        if (im.button("Discard and quit")) e.quit_now = true;
        c.igSameLine(0, -1);
        if (im.button("Cancel")) {
            e.quit_requested = false;
            c.igCloseCurrentPopup();
        }
    }

    fn switchDialog(e: *Editor) void {
        const title = "Unsaved edits (switch set)";
        if (e.switch_prompt != null and !c.igIsPopupOpen_Str(title, 0)) _ = c.igOpenPopup_Str(title, 0);
        if (!c.igBeginPopupModal(title, null, c.ImGuiWindowFlags_AlwaysAutoResize)) return;
        defer c.igEndPopup();
        im.text("{s} has unsaved edits.", .{e.manifest_name});
        if (im.button("Save and switch")) {
            e.confirmSwitch(true);
            c.igCloseCurrentPopup();
        }
        c.igSameLine(0, -1);
        if (im.button("Discard and switch")) {
            e.confirmSwitch(false);
            c.igCloseCurrentPopup();
        }
        c.igSameLine(0, -1);
        if (im.button("Cancel")) {
            e.cancelSwitch();
            c.igCloseCurrentPopup();
        }
    }

    fn combo(label: [:0]const u8, items: []const [:0]const u8, current: usize, width: f32) ?usize {
        var picked: ?usize = null;
        c.igSetNextItemWidth(width);
        if (c.igBeginCombo(label.ptr, items[current].ptr, 0)) {
            defer c.igEndCombo();
            for (items, 0..) |item, i| {
                if (c.igSelectable_Bool(item.ptr, i == current, 0, im.zero)) picked = i;
            }
        }
        return picked;
    }

    fn oom(e: *Editor, err: anyerror) void {
        e.setFailure("edit", err);
    }

    /// Every pattern in `text`; only the first `out.len` are stored, so a result above `out.len` means the
    /// rest were not (callers that write the list refuse instead of dropping them).
    fn splitPatterns(text: []const u8, out: *[max_patterns][]const u8) usize {
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, text, "\n,");
        while (it.next()) |raw| {
            const p = std.mem.trim(u8, raw, " \t\r");
            if (p.len == 0) continue;
            if (n < out.len) out[n] = p;
            n += 1;
        }
        return n;
    }

    /// Frames the patterns select among the folder's PNGs, or null when some pattern selects none (the bake
    /// will report it; nothing may be dropped on a guess).
    fn expandCount(e: *const Editor, patterns: []const []const u8) ?usize {
        var total: usize = 0;
        for (patterns) |p| {
            var n: usize = 0;
            for (e.files.items) |f| {
                if (import.patternMatches(p, f.name)) n += 1;
            }
            if (n == 0) return null;
            total += n;
        }
        return total;
    }

    /// Height of the Sets panel: its rows, within 40% of the body; none outside project mode.
    fn setsHeight(e: *const Editor, body_h: f32) f32 {
        const p = e.project orelse return 0;
        const rows: f32 = @floatFromInt(p.sets.len + p.folders.len + 3);
        // Not std.math.clamp: a short window makes the upper bound smaller than 90.
        return @floor(@min(@max(rows * (c.igGetFrameHeight() + 4) + 20, 90), @max(body_h * 0.4, 0)));
    }

    fn setsWindow(e: *Editor, top: f32, w: f32, h: f32) void {
        defer c.igEnd();
        if (!panel("Sets", 0, top, w, h, 0)) return;
        const p = e.project orelse return;
        for (p.sets, 0..) |s, i| {
            const open = e.open_set == i;
            var buf: [320:0]u8 = undefined;
            var marks_buf: [64]u8 = undefined;
            const marks = std.fmt.bufPrint(&marks_buf, "{s}{s}", .{
                if (open and e.model.dirty()) " *" else "",
                if (open and e.bake_failed) " [bake failed]" else "",
            }) catch "";
            var counts: [32]u8 = undefined;
            // The open set shows its live clip count; the others what discovery parsed.
            const n: ?usize = if (open) e.clipCount() else s.clips;
            const count = if (n) |clips|
                std.fmt.bufPrint(&counts, "{d} clip{s}", .{ clips, if (clips == 1) "" else "s" }) catch ""
            else
                "parse error";
            const label = std.mem.printSentinel(&buf, "{s}  ({s}){s}###set{d}", .{ s.label, count, marks, i }, 0) catch continue;
            if (c.igSelectable_Bool(label.ptr, open, 0, im.zero) and !open) e.requestSwitch(i, "");
        }
        if (p.sets.len == 0) {
            c.igPushTextWrapPos(0);
            im.text("No *.anim.zon under the project root.", .{});
            c.igPopTextWrapPos();
        }
        // A manifest at the root would turn the next launch into single-set mode, so the root gets no Create set.
        var creatable: usize = 0;
        for (p.folders) |f| creatable += @intFromBool(f.dir.len != 0);
        if (creatable == 0) return;
        c.igSeparatorText("PNG folders without a set");
        for (p.folders, 0..) |f, i| {
            if (f.dir.len == 0) continue;
            c.igPushID_Int(@intCast(i));
            defer c.igPopID();
            if (im.button("Create set")) {
                e.createSet(i);
                return;
            }
            c.igSetItemTooltip("Write a starter sprites.anim.zon (one clip per name_<digits>.png prefix) and open it");
            c.igSameLine(0, -1);
            im.text("{s}", .{f.dir});
        }
    }

    fn clipsWindow(e: *Editor, top: f32, w: f32, h: f32) void {
        defer c.igEnd();
        if (!panel("Clips", 0, top, w, h, 0)) return;
        if (e.conflict) {
            im.textColored(im.v4(1, 0.7, 0.3, 1), "{s} changed on disk and you have unsaved edits.", .{e.manifest_name});
            if (im.button("Reload from disk")) e.reloadFromDisk();
            c.igSameLine(0, -1);
            if (im.button("Keep mine")) e.keepMine();
            c.igSeparator();
        }
        const b = e.baked;
        for (e.model.manifest.clips, 0..) |clip, i| {
            var buf: [160:0]u8 = undefined;
            const label = if (b != null and i < b.?.set.clips.len)
                std.mem.printSentinel(&buf, "{s}  ({d} frames, {d} ms)###clip{d}", .{ clip.name, b.?.set.clips[i].frame_count, b.?.set.clips[i].total_ms, i }, 0) catch continue
            else
                std.mem.printSentinel(&buf, "{s}###clip{d}", .{ clip.name, i }, 0) catch continue;
            const first: ?usize = if (b != null and i < b.?.set.clips.len and b.?.set.clips[i].frame_count > 0) b.?.regionOf(i, 0) else null;
            if (e.thumbItem(first, 18)) c.igSameLine(0, 4);
            if (c.igSelectable_Bool(label.ptr, i == e.clip, 0, im.v2(0, 18)) and i != e.clip) e.selectClip(i);
        }
        if (e.clipCount() == 0) im.text("No clips yet. Use New clip in the inspector.", .{});
        c.igSeparatorText("PNG files");
        c.igPushTextWrapPos(0);
        im.text("{d} in the folder. Green: matched by this clip's patterns; blue: by the new clip's.", .{e.files.items.len});
        c.igPopTextWrapPos();
        var patterns: [max_patterns][]const u8 = undefined;
        const np = @min(splitPatterns(im.cstr(&e.patterns_buf), &patterns), max_patterns);
        var fresh: [max_patterns][]const u8 = undefined;
        const nf = @min(splitPatterns(im.cstr(&e.new_patterns), &fresh), max_patterns);
        if (c.igBeginChild_Str("files", im.zero, c.ImGuiChildFlags_Borders, 0)) {
            for (e.files.items) |f| {
                var by: ?[]const u8 = null;
                for (patterns[0..np]) |p| if (import.patternMatches(p, f.name)) {
                    by = p;
                    break;
                };
                var by_new: ?[]const u8 = null;
                for (fresh[0..nf]) |p| if (import.patternMatches(p, f.name)) {
                    by_new = p;
                    break;
                };
                const region = if (b) |baked| regionOfFile(baked, f.name) else null;
                c.igBeginGroup();
                if (e.thumbItem(region, 18)) c.igSameLine(0, 4);
                c.igAlignTextToFramePadding();
                if (by) |p| {
                    im.textColored(im.v4(0.55, 0.9, 0.55, 1), "{s}  <- {s}", .{ f.name, p });
                } else if (by_new) |p| {
                    im.textColored(im.v4(0.5, 0.8, 1, 1), "{s}  <- {s} (new clip)", .{ f.name, p });
                } else {
                    im.text("{s}", .{f.name});
                }
                c.igEndGroup();
                if (region) |r| if (c.igIsItemHovered(0) and e.thumbCell(r) != null and c.igBeginTooltip()) {
                    _ = e.thumbItem(r, @floatFromInt(e.thumbs.?.cell));
                    im.text("{d} x {d}", .{ b.?.result.sources[r].source_w, b.?.result.sources[r].source_h });
                    c.igEndTooltip();
                };
            }
        }
        c.igEndChild();
    }

    fn previewWindow(e: *Editor, x: f32, y: f32, w: f32, h: f32) void {
        defer c.igEnd();
        if (!panel("Preview", x, y, w, h, c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoScrollWithMouse)) return;
        const b = e.baked orelse {
            im.textColored(im.v4(1, 0.45, 0.4, 1), "No baked set yet. See the status bar.", .{});
            return;
        };
        if (im.button(if (e.playing) "Pause" else "Play")) e.togglePlay();
        c.igSetItemTooltip("Space");
        c.igSameLine(0, -1);
        if (im.button("<")) e.stepPaused(-1);
        c.igSetItemTooltip("Previous frame (Left)");
        c.igSameLine(0, -1);
        if (im.button(">")) e.stepPaused(1);
        c.igSetItemTooltip("Next frame (Right)");
        c.igSameLine(0, -1);
        if (combo("##speed", &speed_labels, e.speed_index, 70)) |i| {
            e.speed_index = i;
            e.playClip(false);
        }
        c.igSameLine(0, -1);
        const override_index: usize = if (e.loop_override) |l| 1 + @as(usize, @intCast(@backingInt(l))) else 0;
        im.text("loop:", .{});
        c.igSameLine(0, -1);
        if (combo("##override", &override_labels, override_index, 100)) |i| {
            e.loop_override = if (i == 0) null else @fromBackingInt(@intCast(i - 1));
            e.needs_bake = true;
        }
        c.igSetItemTooltip("Preview-only loop mode; the manifest is not touched");
        c.igSameLine(0, -1);
        if (combo("##zoom", &zoom_labels, e.zoom_index, 70)) |i| e.zoom_index = i;
        c.igSameLine(0, -1);
        if (combo("##bg", &bg_labels, @intFromEnum(e.background), 120)) |i| e.background = @enumFromInt(i);

        const avail = c.igGetContentRegionAvail();
        e.want_w = @intFromFloat(@max(16, @floor(avail.x)));
        e.want_h = @intFromFloat(@max(16, @floor(avail.y)));
        const target = e.preview orelse return;
        const origin = c.igGetCursorScreenPos();
        const size = im.v2(@floatFromInt(target.width), @floatFromInt(target.height));
        c.igImage(im.textureRef(target.texture), size, im.zero, im.v2(1, 1));
        c.igSetCursorScreenPos(origin);
        _ = c.igInvisibleButton("##preview", size, 0);
        const clicked = c.igIsItemClicked(0);
        const list = c.igGetWindowDrawList();
        const geo = e.geometry();
        const anchor = im.v2(origin.x + geo.anchor[0], origin.y + geo.anchor[1]);

        if (anim.Player.frame(e.player, b.set)) |region_index| {
            const region = b.set.regions[region_index];
            const src = b.result.sources[region_index];
            const left = anchor.x - region.pivot_x * geo.zoom;
            const top = anchor.y - region.pivot_y * geo.zoom;
            c.ImDrawList_AddRect(list, im.v2(left, top), im.v2(left + @as(f32, @floatFromInt(region.source_w)) * geo.zoom, top + @as(f32, @floatFromInt(region.source_h)) * geo.zoom), im.col32(90, 160, 255, 180), 0, 1, 0);
            if (clicked) {
                const mouse = c.igGetMousePos();
                const next = model.pivotFromClick(
                    .{ mouse.x - origin.x, mouse.y - origin.y },
                    geo.anchor,
                    geo.zoom,
                    .{ region.pivot_x, region.pivot_y },
                    .{ src.source_w, src.source_h },
                    b.result.scale,
                );
                e.model.setFramePivot(src.name, next) catch |err| e.oom(err);
            }
        }
        const yellow = im.col32(255, 220, 60, 255);
        c.ImDrawList_AddLine(list, im.v2(anchor.x - 12, anchor.y), im.v2(anchor.x + 12, anchor.y), yellow, 1);
        c.ImDrawList_AddLine(list, im.v2(anchor.x, anchor.y - 12), im.v2(anchor.x, anchor.y + 12), yellow, 1);
        c.ImDrawList_AddCircle(list, anchor, 4, yellow, 12, 1);
        var line: f32 = 0;
        for (e.flashes) |f| {
            if (f.ttl_ms <= 0) continue;
            const alpha: u8 = @intFromFloat(255 * @min(1, f.ttl_ms / 400));
            const begin: [*]const u8 = &f.text;
            c.ImDrawList_AddText_Vec2(list, im.v2(origin.x + 10, origin.y + 8 + line), im.col32(255, 140, 60, alpha), begin, begin + f.len);
            line += c.igGetTextLineHeightWithSpacing();
        }
    }

    fn togglePlay(e: *Editor) void {
        e.playing = !e.playing;
        if (e.playing and e.player.finished()) e.playClip(true);
    }

    fn stepPaused(e: *Editor, delta: i32) void {
        e.playing = false;
        e.stepFrame(delta);
    }

    fn stepFrame(e: *Editor, delta: i32) void {
        const clip = e.bakedClip() orelse return;
        const count: i32 = clip.frame_count;
        const next = @mod(@as(i32, e.player.frame_index) + delta, count);
        e.setFrame(@intCast(next));
    }

    fn timelineWindow(e: *Editor, x: f32, y: f32, w: f32, h: f32) void {
        defer c.igEnd();
        // The clip summary rides in the title bar, so the panel is only the ruler and one row of frames.
        var title_buf: [160:0]u8 = undefined;
        const clip_info = e.bakedClip();
        const title: [:0]const u8 = if (clip_info != null and e.clip < e.clipCount())
            std.mem.printSentinel(&title_buf, "Timeline  -  {s}: {d} frames, {d} ms per cycle###Timeline", .{ e.model.manifest.clips[e.clip].name, clip_info.?.frame_count, clip_info.?.total_ms }, 0) catch "Timeline###Timeline"
        else
            "Timeline###Timeline";
        if (!panel(title, x, y, w, h, 0)) return;
        const b = e.baked orelse return;
        const clip = clip_info orelse return;
        if (e.clip >= e.clipCount()) return;
        const frames = b.durations(e.clip);
        if (!c.igBeginChild_Str("track", im.zero, 0, c.ImGuiWindowFlags_HorizontalScrollbar)) return c.igEndChild();
        defer c.igEndChild();

        // Width is proportional to time. The scale fits the clip to the panel, keeps every frame at least
        // min_px wide, and freezes while an edge is dragged so the edge stays under the cursor.
        const avail = c.igGetContentRegionAvail();
        const min_px: f32 = 28;
        var shortest: u32 = std.math.maxInt(u32);
        for (frames) |f| shortest = @min(shortest, @max(f.duration_ms, 1));
        const total: f32 = @floatFromInt(@max(clip.total_ms, 1));
        const fit = @max((avail.x - 12) / total, min_px / @as(f32, @floatFromInt(shortest)));
        const scale = if (e.tl_drag != null) e.tl_drag_scale else fit;

        const list = c.igGetWindowDrawList();
        const origin = c.igGetCursorScreenPos();
        const ruler_h: f32 = 18;
        const track_h: f32 = 38;
        const width = total * scale;
        const top = origin.y + ruler_h;
        const muted = im.col32(150, 155, 170, 255);
        const yellow = im.col32(255, 220, 60, 255);

        // Ruler: the smallest step that leaves room for a label, with half-step minor ticks.
        const steps = [_]u32{ 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000 };
        var step: u32 = steps[steps.len - 1];
        for (steps) |s| if (@as(f32, @floatFromInt(s)) * scale >= 64) {
            step = s;
            break;
        };
        c.ImDrawList_AddRectFilled(list, origin, im.v2(origin.x + width, top), im.col32(30, 32, 37, 255), 0, 0);
        var t: u32 = 0;
        while (@as(f32, @floatFromInt(t)) <= total) : (t += step / 2) {
            const tx = origin.x + @as(f32, @floatFromInt(t)) * scale;
            const major = t % step == 0;
            c.ImDrawList_AddLine(list, im.v2(tx, top - (if (major) @as(f32, 9) else 5)), im.v2(tx, top), muted, 1);
            if (major) {
                var buf: [24:0]u8 = undefined;
                const label = std.mem.printSentinel(&buf, "{d}", .{t}, 0) catch "";
                c.ImDrawList_AddText_Vec2(list, im.v2(tx + 3, origin.y + 1), muted, label.ptr, null);
            }
        }
        c.igSetCursorScreenPos(origin);
        _ = c.igInvisibleButton("##ruler", im.v2(@max(width, 1), ruler_h), 0);
        c.igSetItemTooltip("Click or drag to scrub. Drag a frame's right edge to retime (Shift: 1 ms steps).");
        if (c.igIsItemActive()) {
            const ms = (c.igGetMousePos().x - origin.x) / scale;
            var at: f32 = 0;
            var index: usize = frames.len - 1;
            for (frames, 0..) |f, i| {
                at += @floatFromInt(f.duration_ms);
                if (ms < at) {
                    index = i;
                    break;
                }
            }
            e.playing = false;
            if (index != e.player.frame_index or e.player.elapsed_ms != 0) e.setFrame(@intCast(index));
        }

        // Frames.
        var start: f32 = 0;
        var playhead: f32 = 0;
        for (frames, 0..) |f, i| {
            c.igPushID_Int(@intCast(i));
            defer c.igPopID();
            const dur: f32 = @floatFromInt(f.duration_ms);
            const x0 = origin.x + start * scale;
            const x1 = x0 + dur * scale;
            const current = i == e.player.frame_index;
            if (current) playhead = start + @min(@as(f32, @floatFromInt(e.player.elapsed_ms)), dur);
            c.ImDrawList_AddRectFilled(list, im.v2(x0 + 1, top + 2), im.v2(x1 - 1, top + track_h), if (current) im.col32(60, 90, 140, 255) else im.col32(44, 47, 54, 255), 3, 0);
            c.ImDrawList_AddRect(list, im.v2(x0 + 1, top + 2), im.v2(x1 - 1, top + track_h), if (current) im.col32(120, 160, 230, 255) else im.col32(80, 84, 94, 255), 3, 1, 0);
            c.ImDrawList_PushClipRect(list, im.v2(x0 + 1, top), im.v2(x1 - 5, top + track_h), true);
            // The thumbnail takes the left of a block that is wide enough to keep some text beside it.
            var text_x = x0 + 6;
            if (x1 - x0 >= 80) if (e.thumbCell(b.regionOf(e.clip, i))) |th| {
                const p0 = im.v2(x0 + 4, top + 3);
                c.ImDrawList_AddImage(list, th.ref, p0, im.v2(p0.x + 34, p0.y + 34), th.uv0, th.uv1, im.col32(255, 255, 255, 255));
                text_x = x0 + 42;
            };
            var buf: [48:0]u8 = undefined;
            const head = std.mem.printSentinel(&buf, "{d}  {d} ms", .{ i, f.duration_ms }, 0) catch "";
            c.ImDrawList_AddText_Vec2(list, im.v2(text_x, top + 4), im.col32(235, 235, 240, 255), head.ptr, null);
            const name = b.frameName(e.clip, i);
            c.ImDrawList_AddText_Vec2(list, im.v2(text_x, top + 19), muted, name.ptr, name.ptr + name.len);
            // Events follow the duration on the first row; the clip rect cuts them at the frame's edge.
            var ev_x: f32 = text_x + 6 + c.igCalcTextSize(head.ptr, null, false, -1).x;
            for (b.set.events[f.first_event..][0..f.event_count]) |event| {
                const ev_name = b.set.nameText(b.set.event_names[event.id]);
                const orange = im.col32(255, 140, 60, 255);
                c.ImDrawList_AddTriangleFilled(list, im.v2(ev_x, top + 8), im.v2(ev_x + 8, top + 8), im.v2(ev_x + 4, top + 15), orange);
                c.ImDrawList_AddText_Vec2(list, im.v2(ev_x + 11, top + 4), orange, ev_name.ptr, ev_name.ptr + ev_name.len);
                ev_x += 22 + c.igCalcTextSize(ev_name.ptr, ev_name.ptr + ev_name.len, false, -1).x;
            }
            c.ImDrawList_PopClipRect(list);

            // The body selects; a thin handle on the right edge retimes.
            c.igSetCursorScreenPos(im.v2(x0 + 4, top));
            if (c.igInvisibleButton("##body", im.v2(@max(x1 - x0 - 8, 1), track_h), 0)) e.setFrame(@intCast(i));
            c.igSetCursorScreenPos(im.v2(x1 - 4, top));
            _ = c.igInvisibleButton("##edge", im.v2(8, track_h), 0);
            if (c.igIsItemHovered(0) or c.igIsItemActive()) {
                c.igSetMouseCursor(c.ImGuiMouseCursor_ResizeEW);
                c.ImDrawList_AddLine(list, im.v2(x1 - 1, top + 2), im.v2(x1 - 1, top + track_h), yellow, 2);
            }
            if (c.igIsItemActivated()) {
                e.tl_drag = i;
                e.tl_drag_scale = scale;
                e.tl_drag_ms = f.duration_ms;
                e.tl_drag_x = c.igGetMousePos().x;
            }
            if (c.igIsItemActive() and e.tl_drag == i) {
                const io = c.igGetIO_Nil();
                const raw = @as(f32, @floatFromInt(e.tl_drag_ms)) + (c.igGetMousePos().x - e.tl_drag_x) / e.tl_drag_scale;
                const snap: f32 = if (io.*.KeyShift) 1 else 10;
                const ms: u32 = @intFromFloat(@max(1, @round(raw / snap) * snap));
                if (ms != f.duration_ms) e.setDuration(i, ms);
                c.igSetTooltip("frame %d: %d ms", @as(c_int, @intCast(i)), @as(c_int, @intCast(ms)));
            }
            if (c.igIsItemDeactivated() and e.tl_drag == i) e.tl_drag = null;
            start += dur;
        }

        // Playhead over the ruler and the track.
        const px = origin.x + playhead * scale;
        c.ImDrawList_AddLine(list, im.v2(px, origin.y), im.v2(px, top + track_h), yellow, 2);
        c.ImDrawList_AddTriangleFilled(list, im.v2(px - 6, origin.y), im.v2(px + 6, origin.y), im.v2(px, origin.y + 8), yellow);

        // Reserve the full extent so the child scrolls horizontally when the frames don't fit.
        c.igSetCursorScreenPos(origin);
        c.igDummy(im.v2(width + 12, ruler_h + track_h + 2));
    }

    /// Sets one frame's duration, materializing `.durations_ms` from the baked timings when needed.
    fn setDuration(e: *Editor, index: usize, ms: u32) void {
        const b = e.baked orelse return;
        const durations = b.durations(e.clip);
        if (index >= durations.len) return;
        var effective: [4096]u32 = undefined;
        if (durations.len > effective.len) return;
        for (durations, effective[0..durations.len]) |f, *d| d.* = f.duration_ms;
        e.model.setFrameDuration(e.clip, index, @max(ms, 1), effective[0..durations.len]) catch |err| e.oom(err);
    }

    fn inspectorWindow(e: *Editor, x: f32, y: f32, w: f32, h: f32) void {
        defer c.igEnd();
        if (!panel("Inspector", x, y, w, h, 0)) return;
        // Each section re-checks the selection: Delete clip empties the list mid-frame.
        e.clipSection();
        e.frameSection();
        e.pivotSection();
        e.eventSection();
        e.orphanSection();
        e.newClipSection();
    }

    fn clipSection(e: *Editor) void {
        if (e.clip >= e.clipCount()) return;
        if (!c.igCollapsingHeader_TreeNodeFlags("Clip", c.ImGuiTreeNodeFlags_DefaultOpen)) return;
        const m = &e.model;
        const clip = m.manifest.clips[e.clip];
        c.igSetNextItemWidth(220);
        if (im.inputText("Name##clip", &e.rename_buf, c.ImGuiInputTextFlags_EnterReturnsTrue)) {
            m.renameClip(e.clip, im.cstr(&e.rename_buf)) catch |err| e.oom(err);
        }
        c.igSetItemTooltip("Enter to rename");
        const loop_index: usize = if (clip.loop) |l| 1 + @as(usize, @intCast(@backingInt(l))) else 0;
        if (combo("Loop", &loop_labels, loop_index, 140)) |i| {
            m.setClipLoop(e.clip, if (i == 0) null else @fromBackingInt(@intCast(i - 1)));
        }
        var uniform = clip.ms != null;
        if (c.igCheckbox("Same ms for every frame", &uniform)) {
            const first: u32 = if (e.baked != null and e.bakedClip() != null) e.baked.?.durations(e.clip)[0].duration_ms else 100;
            m.setClipMs(e.clip, if (uniform) first else null);
        }
        if (clip.ms) |ms| {
            var v: c_int = @intCast(ms);
            c.igSetNextItemWidth(140);
            if (c.igDragInt("ms##clip", &v, 1, 1, 100000, "%d ms", 0)) m.setClipMs(e.clip, @intCast(@max(v, 1)));
        }
        var default_ms: c_int = @intCast(m.manifest.default_ms orelse 0);
        c.igSetNextItemWidth(140);
        if (c.igDragInt("default_ms", &default_ms, 1, 0, 100000, "%d ms", 0)) m.setDefaultMs(if (default_ms > 0) @intCast(default_ms) else null);
        c.igSetItemTooltip("Fallback duration for frames with no other source; 0 removes it");
        c.igText("Frames (one pattern per line: walk_* or walk_2.png)");
        _ = c.igInputTextMultiline("##patterns", &e.patterns_buf, e.patterns_buf.len, im.v2(-1, 70), 0, null, null);
        c.igBeginDisabled(!e.patterns_fit);
        if (im.button("Apply frames")) {
            var patterns: [max_patterns][]const u8 = undefined;
            const total = splitPatterns(im.cstr(&e.patterns_buf), &patterns);
            if (total > max_patterns) {
                e.setStatus(true, "not applied: {d} patterns, at most {d} fit", .{ total, max_patterns });
            } else if (m.setClipFrames(e.clip, patterns[0..total], e.expandCount(patterns[0..total]))) |dropped| {
                if (dropped != 0) e.setStatus(true, "frames applied; dropped {d} event(s) past the new last frame", .{dropped});
            } else |err| e.oom(err);
        }
        c.igEndDisabled();
        c.igSetItemTooltip("Replaces the frame list. Per-frame durations are dropped: their count would not match.");
        c.igSameLine(0, -1);
        if (im.button("Delete clip")) {
            m.deleteClip(e.clip) catch |err| e.oom(err);
            e.selectClip(@min(e.clip, m.manifest.clips.len -| 1));
        }
    }

    fn frameSection(e: *Editor) void {
        if (e.clip >= e.clipCount()) return;
        if (!c.igCollapsingHeader_TreeNodeFlags("Frame", c.ImGuiTreeNodeFlags_DefaultOpen)) return;
        const b = e.baked orelse return;
        const clip = e.bakedClip() orelse return;
        const index: usize = e.player.frame_index;
        if (index >= clip.frame_count) return;
        const region = b.set.regions[b.regionOf(e.clip, index)];
        im.text("{d}/{d}  {s}", .{ index, clip.frame_count, b.frameName(e.clip, index) });
        im.text("source {d}x{d}, packed {d}x{d} at trim {d},{d}", .{ region.source_w, region.source_h, region.w, region.h, region.trim_x, region.trim_y });
        const durations = b.durations(e.clip);
        var v: c_int = @intCast(durations[index].duration_ms);
        c.igSetNextItemWidth(140);
        if (c.igDragInt("Duration##frame", &v, 1, 1, 100000, "%d ms", 0)) e.setDuration(index, @intCast(@max(v, 1)));
    }

    fn pivotSection(e: *Editor) void {
        if (e.clip >= e.clipCount()) return;
        if (!c.igCollapsingHeader_TreeNodeFlags("Pivot", c.ImGuiTreeNodeFlags_DefaultOpen)) return;
        const b = e.baked orelse return;
        const region_index = anim.Player.frame(e.player, b.set) orelse return;
        const name = b.result.sources[region_index].name;
        const override = e.model.framePivot(name);
        var p: model.Point = override orelse e.model.manifest.default_pivot orelse model.default_pivot;
        im.text("{s}", .{if (override != null) "this frame has an override" else "this frame uses the default pivot"});
        c.igSetNextItemWidth(220);
        if (c.igDragFloat2("##framepivot", &p, 0.005, -2, 3, "%.4f", 0)) e.model.setFramePivot(name, p) catch |err| e.oom(err);
        c.igSameLine(0, -1);
        c.igBeginDisabled(override == null);
        if (im.button("Clear")) e.model.setFramePivot(name, null) catch |err| e.oom(err);
        c.igEndDisabled();
        im.text("Normalized in the untrimmed source, top-left origin. Click in the preview to set it.", .{});
        var d: model.Point = e.model.manifest.default_pivot orelse model.default_pivot;
        c.igSetNextItemWidth(220);
        if (c.igDragFloat2("default_pivot", &d, 0.005, -2, 3, "%.4f", 0)) e.model.setDefaultPivot(d);
        c.igSameLine(0, -1);
        c.igBeginDisabled(e.model.manifest.default_pivot == null);
        if (im.button("Reset##default")) e.model.setDefaultPivot(null);
        c.igEndDisabled();
    }

    fn eventSection(e: *Editor) void {
        if (e.clip >= e.clipCount()) return;
        if (!c.igCollapsingHeader_TreeNodeFlags("Events on this frame", c.ImGuiTreeNodeFlags_DefaultOpen)) return;
        const frame: u16 = e.player.frame_index;
        const events = e.model.manifest.clips[e.clip].events;
        var shown: usize = 0;
        for (events, 0..) |event, i| {
            if (event.frame != frame) continue;
            shown += 1;
            c.igPushID_Int(@intCast(i));
            defer c.igPopID();
            var buf: [64:0]u8 = undefined;
            im.setCstr(&buf, event.name);
            c.igSetNextItemWidth(220);
            if (im.inputText("##event", &buf, 0)) e.model.renameEvent(e.clip, i, im.cstr(&buf)) catch |err| e.oom(err);
            c.igSameLine(0, -1);
            if (im.button("Delete")) {
                e.model.deleteEvent(e.clip, i) catch |err| e.oom(err);
                return;
            }
        }
        if (shown == 0) im.text("none", .{});
        c.igSetNextItemWidth(220);
        _ = im.inputText("##newevent", &e.event_buf, 0);
        c.igSameLine(0, -1);
        if (im.button("Add event") and im.cstr(&e.event_buf).len != 0) {
            e.model.addEvent(e.clip, frame, im.cstr(&e.event_buf)) catch |err| e.oom(err);
            im.setCstr(&e.event_buf, "");
        }
    }

    /// `.pivots` entries naming a PNG that is gone fail every bake (UnknownFrame); list them to remove.
    fn orphanSection(e: *Editor) void {
        var count: usize = 0;
        for (e.model.manifest.pivots) |p| {
            if (!e.hasFile(p.frame)) count += 1;
        }
        if (count == 0) return;
        if (!c.igCollapsingHeader_TreeNodeFlags("Orphan pivot overrides", c.ImGuiTreeNodeFlags_DefaultOpen)) return;
        im.textColored(im.v4(1, 0.7, 0.3, 1), "These name PNG files that are not in the folder, which blocks every bake.", .{});
        for (e.model.manifest.pivots, 0..) |p, i| {
            if (e.hasFile(p.frame)) continue;
            c.igPushID_Int(@intCast(i));
            defer c.igPopID();
            im.text("{s}", .{p.frame});
            c.igSameLine(0, -1);
            if (im.button("Remove")) {
                e.model.setFramePivot(p.frame, null) catch |err| e.oom(err);
                return;
            }
        }
    }

    fn hasFile(e: *const Editor, name: []const u8) bool {
        for (e.files.items) |f| if (std.mem.eql(u8, f.name, name)) return true;
        return false;
    }

    fn newClipSection(e: *Editor) void {
        if (!c.igCollapsingHeader_TreeNodeFlags("New clip", if (e.clipCount() == 0) c.ImGuiTreeNodeFlags_DefaultOpen else 0)) return;
        c.igSetNextItemWidth(220);
        _ = im.inputText("Name##new", &e.new_name, 0);
        c.igText("Frames (walk_* or explicit files, one per line)");
        _ = c.igInputTextMultiline("##newpatterns", &e.new_patterns, e.new_patterns.len, im.v2(-1, 70), 0, null, null);
        var patterns: [max_patterns][]const u8 = undefined;
        const total = splitPatterns(im.cstr(&e.new_patterns), &patterns);
        const np = @min(total, max_patterns);
        var matched: usize = 0;
        for (e.files.items) |f| {
            for (patterns[0..np]) |p| if (import.patternMatches(p, f.name)) {
                matched += 1;
                break;
            };
        }
        im.text("{d} of {d} PNG files match", .{ matched, e.files.items.len });
        if (im.button("Create clip")) {
            const name = im.cstr(&e.new_name);
            var dup = false;
            for (e.model.manifest.clips) |clip| dup = dup or std.mem.eql(u8, clip.name, name);
            if (total > max_patterns) {
                e.setStatus(true, "new clip has {d} patterns, at most {d} fit", .{ total, max_patterns });
            } else if (name.len == 0 or dup or matched == 0) {
                e.setStatus(true, "new clip needs a unique name and at least one matching PNG", .{});
            } else if (e.model.addClip(name, patterns[0..np])) |index| {
                im.setCstr(&e.new_name, "");
                im.setCstr(&e.new_patterns, "");
                e.selectClip(index);
            } else |err| e.oom(err);
        }
    }
};
