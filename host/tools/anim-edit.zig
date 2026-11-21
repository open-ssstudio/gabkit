//! Sprite animation editor: opens a PNG-folder sprite set (one PNG per frame plus `sprites.anim.zon`) or a
//! project of many, previews its clips with the real GabKit drawer, edits timing, loops, pivots, events and
//! clips, and saves the manifest. Dev tool, not shipped in games. See docs/anim.md "Editing animations".
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const im = @import("anim-edit/imgui.zig");
const Editor = @import("anim-edit/editor.zig").Editor;
const editor = @import("anim-edit/editor.zig");
const model = @import("anim-edit/model.zig");
const project = @import("anim-edit/project.zig");
const import = @import("gk_sprite_bake").import;
const Loop = @import("gk_anim").Loop;

pub const std_options: std.Options = .{ .logFn = log };

/// Set while `--check` provokes a bake error on purpose, so its log line does not read as a failure.
var expect_errors = false;

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    editor.captureLog(level, format, args);
    if (!expect_errors) std.log.defaultLog(level, scope, format, args);
}

const usage =
    \\usage: zig build anim-edit -- <png-folder | project-root> [--manifest NAME.anim.zon] [--set REL_PATH]
    \\                              [--shot OUT.png [--frames N] [--clip NAME] [--frame N]] [--check] [--no-gpu-ok]
    \\  Edits a folder of PNG frames and its sprites.anim.zon (or the manifest named). Ctrl+S saves.
    \\  A folder with no sprites.anim.zon of its own is a project root: every *.anim.zon below it is a set, listed
    \\  in the Sets panel (--set REL_PATH opens one first; it also forces project mode on a folder that has a manifest).
    \\  --shot renders the UI headless on the offscreen video driver and writes it to OUT.png.
    \\  --check runs a scripted editing session headless on a scratch copy under artifacts/ and asserts the results.
    \\  Aseprite and Caelus sheets are not supported; use `zig build sprite-bake` for those.
    \\
;

const Args = struct {
    folder: []const u8,
    /// Null: the default name, and a folder without that file is a project root.
    manifest: ?[]const u8 = null,
    /// A set's label in project mode (its folder, or folder/NAME.anim.zon for a non-default manifest).
    set: ?[]const u8 = null,
    shot: ?[:0]const u8 = null,
    check: bool = false,
    /// For --shot: select this clip, and park the playhead on `frame` (paused).
    clip: ?[]const u8 = null,
    frame: ?u16 = null,
    frames: u32 = 4,
    no_gpu_ok: bool = false,
};

fn parseArgs(args: []const [:0]const u8) !Args {
    var out: Args = .{ .folder = "" };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--no-gpu-ok")) {
            out.no_gpu_ok = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            out.check = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            i += 1;
            if (i == args.len) return error.Usage;
            const value = args[i];
            if (std.mem.eql(u8, arg, "--manifest")) {
                out.manifest = value;
            } else if (std.mem.eql(u8, arg, "--set")) {
                out.set = value;
            } else if (std.mem.eql(u8, arg, "--shot")) {
                out.shot = value;
            } else if (std.mem.eql(u8, arg, "--clip")) {
                out.clip = value;
            } else if (std.mem.eql(u8, arg, "--frame")) {
                out.frame = try std.fmt.parseInt(u16, value, 10);
            } else if (std.mem.eql(u8, arg, "--frames")) {
                out.frames = try std.fmt.parseInt(u32, value, 10);
            } else if (std.mem.eql(u8, arg, "--format")) {
                if (!std.mem.eql(u8, value, "png")) {
                    std.debug.print("anim-edit edits PNG-folder sets only; '{s}' sheets are not supported. Bake them with `zig build sprite-bake`.\n", .{value});
                    return error.UnsupportedFormat;
                }
            } else return error.Usage;
        } else if (out.folder.len == 0) {
            out.folder = arg;
        } else return error.Usage;
    }
    if (out.folder.len == 0 or (out.set != null and out.manifest != null)) return error.Usage;
    return out;
}

/// The editor's options for `folder`: one set when the folder holds sprites.anim.zon or `--manifest` names a
/// file (as before project mode), otherwise a project rooted there.
fn editorOptions(io: std.Io, args: Args, folder: []const u8) editor.Options {
    var single = args.manifest != null;
    if (args.set == null and !single) {
        single = true;
        if (std.Io.Dir.cwd().openDir(io, folder, .{})) |opened| {
            var dir = opened;
            defer dir.close(io);
            if (dir.statFile(io, project.default_manifest, .{})) |_| {} else |_| single = false;
        } else |_| {}
    }
    return .{ .dir_path = folder, .manifest = args.manifest orelse project.default_manifest, .project = !single, .set = args.set };
}

const window_w = 1500;
const window_h = 900;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const args = parseArgs(argv[1..]) catch |err| {
        if (err == error.Usage) std.debug.print("{s}", .{usage});
        return err;
    };
    if (args.check) return runCheck(init, args);
    if (args.shot) |path| return runShot(init, args, path);
    return runWindow(init, args);
}

fn runWindow(init: std.process.Init, args: Args) !void {
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    const window = sdl.SDL_CreateWindow("GabKit anim-edit", window_w, window_h, sdl.SDL_WINDOW_RESIZABLE) orelse return error.Window;
    defer sdl.SDL_DestroyWindow(window);
    if (!sdl.SDL_ClaimWindowForGPUDevice(device.handle, window)) return error.SwapchainInit;
    defer sdl.SDL_ReleaseWindowFromGPUDevice(device.handle, window);
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    try im.init(window, device.handle, sdl.SDL_GetGPUSwapchainTextureFormat(device.handle, window));
    defer im.deinit(true);
    var ed: Editor = try .init(init.gpa, init.io, device, &drawer, editorOptions(init.io, args, args.folder));
    defer ed.deinit();
    defer _ = sdl.SDL_WaitForGPUIdle(device.handle);

    // A fatal error with unsaved edits leaves them in <manifest>.recovered.
    windowLoop(device, window, &ed) catch |err| {
        ed.recover();
        return err;
    };
}

fn windowLoop(device: gpu.Device, window: *sdl.SDL_Window, ed: *Editor) !void {
    var last = sdl.SDL_GetTicksNS();
    var title_dirty: ?bool = null;
    while (!ed.quit_now) {
        // A confirmed set switch: a fresh editor on the new set, same device, drawer and ImGui context.
        if (ed.switch_to != null) {
            ed.applySwitch();
            title_dirty = null;
        }
        var event: sdl.SDL_Event = undefined;
        while (sdl.SDL_PollEvent(&event)) {
            im.processEvent(&event);
            if (event.type == sdl.SDL_EVENT_QUIT or event.type == sdl.SDL_EVENT_WINDOW_CLOSE_REQUESTED) {
                if (ed.model.dirty()) {
                    // Two modals at popup level 0 replace each other every frame; the quit prompt wins.
                    ed.cancelSwitch();
                    ed.quit_requested = true;
                } else ed.quit_now = true;
            }
        }
        if (sdl.SDL_GetWindowFlags(window) & sdl.SDL_WINDOW_MINIMIZED != 0) {
            sdl.SDL_Delay(50);
            continue;
        }
        const now = sdl.SDL_GetTicksNS();
        const dt_ms = @as(f64, @floatFromInt(now - last)) / 1e6;
        last = now;
        ed.beginFrame(@min(dt_ms, 250));
        im.newFrame(true);
        ed.ui();
        ed.endFrame();
        try ed.renderPreview();
        try ed.renderThumbs();

        const cmd = sdl.SDL_AcquireGPUCommandBuffer(device.handle) orelse return error.GpuCommand;
        var swapchain: ?*sdl.SDL_GPUTexture = null;
        if (!sdl.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, window, &swapchain, null, null)) {
            // Skip the frame (resize, display change): hand the command buffer back and end the ImGui frame.
            _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
            im.c.igRender();
            continue;
        }
        if (swapchain) |texture| {
            im.render(cmd, texture, im.v4(0.07, 0.07, 0.08, 1)) catch |err| {
                _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
                return err;
            };
        } else {
            // Nothing to draw into (occluded); the ImGui frame still has to end.
            im.c.igRender();
        }
        if (!sdl.SDL_SubmitGPUCommandBuffer(cmd)) return error.GpuSubmit;
        if (title_dirty != ed.model.dirty()) {
            title_dirty = ed.model.dirty();
            _ = sdl.SDL_SetWindowTitle(window, ed.windowTitle());
        }
    }
}

/// Headless: the whole UI rendered into an RGBA offscreen target on SDL's offscreen video driver, N frames, one PNG.
/// A window (and so a swapchain) is not needed, because ImGui draws into a texture like any other pass.
fn runShot(init: std.process.Init, args: Args, path: [:0]const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch |err| {
        if (!args.no_gpu_ok) return err;
        std.debug.print("anim-edit shot skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, window_w, window_h);
    defer target.deinit();
    try im.init(null, device.handle, sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM);
    defer im.deinit(false);
    var ed: Editor = try .init(init.gpa, init.io, device, &drawer, editorOptions(init.io, args, args.folder));
    defer ed.deinit();
    defer _ = sdl.SDL_WaitForGPUIdle(device.handle);

    for (ed.model.manifest.clips, 0..) |clip, i| {
        if (args.clip) |name| if (std.mem.eql(u8, clip.name, name)) ed.selectClip(i);
    }
    if (args.frame) |frame| {
        ed.playing = false;
        ed.setFrame(frame);
    }
    const io = im.c.igGetIO_Nil();
    for (0..args.frames) |_| {
        io.*.DisplaySize = im.v2(window_w, window_h);
        io.*.DeltaTime = 1.0 / 60.0;
        ed.beginFrame(1000.0 / 60.0);
        im.newFrame(false);
        ed.ui();
        ed.endFrame();
        try ed.renderPreview();
        try ed.renderThumbs();
        const cmd = sdl.SDL_AcquireGPUCommandBuffer(device.handle) orelse return error.GpuCommand;
        try im.render(cmd, target.texture, im.v4(0.07, 0.07, 0.08, 1));
        if (!sdl.SDL_SubmitGPUCommandBuffer(cmd)) return error.GpuSubmit;
    }
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(init.io, dir);
    }
    try target.writePng(init.gpa, path);
    std.debug.print("anim-edit shot: {s} ({d} frames, {d} PNG files, last bake {d:.1} ms, {s})\n", .{ path, args.frames, ed.files.items.len, ed.bake_ms, device.name() });
}

const check_dir = "artifacts/anim-edit-check";

fn require(ok: bool, comptime what: []const u8) !void {
    if (!ok) {
        std.debug.print("anim-edit check failed: {s}\n", .{what});
        return error.CheckFailed;
    }
}

fn appendLine(init: std.process.Init, name: []const u8, line: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(init.io, check_dir, .{});
    defer dir.close(init.io);
    const text = try dir.readFileAlloc(init.io, name, init.gpa, .limited(8 << 20));
    defer init.gpa.free(text);
    const edited = try std.mem.concat(init.gpa, u8, &.{ text, line });
    defer init.gpa.free(edited);
    try dir.writeFile(init.io, .{ .sub_path = name, .data = edited });
}

/// A scripted editing session on a scratch copy of the folder: play, edit, bake, save, hot reload, conflict.
fn runCheck(init: std.process.Init, args: Args) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const manifest = args.manifest orelse project.default_manifest;
    cwd.deleteTree(io, check_dir) catch {};
    try copyFolder(init, args.folder, check_dir, null);
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch |err| {
        if (!args.no_gpu_ok) return err;
        std.debug.print("anim-edit check skipped: {s}\n", .{sdl.SDL_GetError()});
        return;
    };
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    try im.init(null, device.handle, sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM);
    defer im.deinit(false);
    var ed: Editor = try .init(init.gpa, io, device, &drawer, .{ .dir_path = check_dir, .manifest = manifest });
    defer ed.deinit();
    defer _ = sdl.SDL_WaitForGPUIdle(device.handle);

    try require(ed.baked != null and !ed.status_error, "initial bake");
    const first_bake_ms = ed.bake_ms;
    const regions = ed.baked.?.set.regions.len;
    const bakes = ed.bakes;
    try ed.renderThumbs();
    try require(ed.thumbs != null and ed.thumb_renders == 1 and !ed.thumbs_dirty, "the thumbnail atlas renders after the initial bake");

    // Playback uses the real player: the playhead moves and stays inside the clip.
    var advanced: u32 = 0;
    var last_frame: u16 = ed.player.frame_index;
    for (0..240) |_| {
        ed.beginFrame(1000.0 / 60.0);
        if (ed.player.frame_index != last_frame) advanced += 1;
        last_frame = ed.player.frame_index;
        try require(last_frame < ed.baked.?.set.clips[ed.clip].frame_count, "playhead inside the clip");
    }
    try require(advanced > 0, "the playhead advances");

    // Duration edit: materializes per-frame durations, and the preview bakes it.
    ed.setFrame(0);
    const frames = ed.baked.?.durations(ed.clip);
    var effective: [256]u32 = undefined;
    for (frames, effective[0..frames.len]) |f, *d| d.* = f.duration_ms;
    try ed.model.setFrameDuration(ed.clip, 0, 777, effective[0..frames.len]);
    ed.endFrame();
    try require(ed.bakes == bakes + 1 and ed.baked.?.durations(ed.clip)[0].duration_ms == 777, "duration edit rebakes");
    try require(ed.model.dirty(), "an edit marks the model dirty");

    // Pivot edit lands in the baked region.
    const region_index = ed.baked.?.regionOf(ed.clip, 0);
    try ed.model.setFramePivot(ed.baked.?.result.sources[region_index].name, .{ 0.25, 0.75 });
    ed.endFrame();
    const region = ed.baked.?.set.regions[region_index];
    const source = ed.baked.?.result.sources[region_index];
    const expect = model.bakedPivot(.{ 0.25, 0.75 }, .{ source.source_w, source.source_h }, ed.baked.?.result.scale);
    try require(@abs(region.pivot_x - expect[0]) < 1e-3 and @abs(region.pivot_y - expect[1]) < 1e-3, "pivot edit rebakes");
    // The thumbnails follow every bake, and only a bake.
    const renders = ed.thumb_renders;
    try ed.renderThumbs();
    try ed.renderThumbs();
    try require(ed.thumbs != null and ed.thumb_renders == renders + 1, "a rebake re-renders the thumbnails once");

    // An event edit fires when the player enters its frame.
    try ed.model.addEvent(ed.clip, 0, "checked");
    ed.endFrame();
    ed.setFrame(0);
    var flashed = false;
    for (ed.flashes) |f| flashed = flashed or (f.ttl_ms > 0 and std.mem.eql(u8, f.text[0..f.len], "checked"));
    try require(flashed, "an event flashes when its frame is entered");

    // The preview-only loop override changes the baked clip but not the manifest.
    ed.loop_override = .ping_pong;
    ed.needs_bake = true;
    ed.endFrame();
    try require(ed.baked.?.set.clips[ed.clip].loop_mode == @backingInt(Loop.ping_pong), "loop override reaches the baked clip");
    try require(ed.model.manifest.clips[ed.clip].loop != Loop.ping_pong, "loop override leaves the manifest alone");
    ed.loop_override = null;
    ed.needs_bake = true;
    ed.endFrame();

    // Save writes the manifest, and the baker reads back what was edited.
    ed.save();
    try require(!ed.model.dirty() and !ed.status_error, "save succeeds");
    {
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        var dir = try cwd.openDir(io, check_dir, .{});
        defer dir.close(io);
        const saved = try import.readManifestFile(arena.allocator(), io, dir, manifest);
        try require(saved.clips[ed.clip].durations_ms.?[0] == 777, "saved durations");
        try require(saved.pivots.len >= 1 and saved.clips[ed.clip].events.len >= 1, "saved pivot and event");
    }

    // Hot reload: a new PNG is picked up and rebaked.
    {
        var dir = try cwd.openDir(io, check_dir, .{});
        defer dir.close(io);
        const bytes = try dir.readFileAlloc(io, ed.files.items[0].name, init.gpa, .limited(64 << 20));
        defer init.gpa.free(bytes);
        try dir.writeFile(io, .{ .sub_path = "zz_hot.png", .data = bytes });
    }
    const before = ed.bakes;
    ed.poll_ms = 500;
    ed.beginFrame(0);
    ed.endFrame();
    try require(ed.bakes == before + 1 and ed.baked.?.set.regions.len == regions + 1, "a new PNG rebakes");

    // Conflict: unsaved edits plus a manifest rewritten elsewhere are never resolved silently.
    try ed.model.addEvent(ed.clip, 0, "mine");
    ed.endFrame();
    try appendLine(init, manifest, "// edited elsewhere\n");
    ed.poll_ms = 500;
    ed.beginFrame(0);
    try require(ed.conflict and ed.status_error, "unsaved edits plus a changed manifest raise a conflict");
    ed.save();
    try require(ed.model.dirty() and ed.conflict, "save refuses while the conflict stands");
    ed.reloadFromDisk();
    try require(!ed.conflict and !ed.model.dirty(), "reload resolves the conflict");

    // With no unsaved edits, an external change reloads silently.
    try appendLine(init, manifest, "// again\n");
    ed.poll_ms = 500;
    ed.beginFrame(0);
    try require(!ed.conflict and !ed.model.dirty() and !ed.status_error, "a clean model reloads an external change");

    // A failing bake keeps the last good set on screen and reports the reason.
    const good = ed.bakes;
    try ed.renderThumbs();
    const kept = ed.thumb_renders;
    expect_errors = true;
    _ = try ed.model.setClipFrames(ed.clip, &.{"no_such_frame_*"}, null);
    ed.endFrame();
    expect_errors = false;
    try require(ed.bakes == good and ed.baked != null and ed.status_error, "a failed bake keeps the last good set");
    try ed.renderThumbs();
    try require(ed.thumbs != null and ed.thumb_renders == kept, "a failed bake keeps the old thumbnails");
    // An orphan pivot override blocks the bake until removed.
    ed.reloadFromDisk();
    expect_errors = true;
    try ed.model.setFramePivot("ghost.png", .{ 0.5, 0.5 });
    ed.endFrame();
    expect_errors = false;
    try require(ed.status_error, "an orphan pivot override fails the bake");
    try ed.model.setFramePivot("ghost.png", null);
    ed.endFrame();
    try require(!ed.status_error and ed.baked != null, "removing the orphan pivot bakes again");

    // Shrinking a clip's frames drops the events past the end, so the bake still succeeds.
    try ed.model.addEvent(ed.clip, 1, "tail");
    ed.endFrame();
    try require(!ed.status_error, "an event on frame 1 bakes");
    const dropped = try ed.model.setClipFrames(ed.clip, &.{ed.baked.?.frameName(ed.clip, 0)}, 1);
    ed.endFrame();
    try require(dropped >= 1 and !ed.status_error, "shrinking a clip drops its stranded events");
    ed.reloadFromDisk();

    // Save refuses a manifest that changed since the last poll, and Keep mine lets it through.
    try ed.model.addEvent(ed.clip, 0, "raced");
    try appendLine(init, manifest, "// raced\n");
    ed.save();
    try require(ed.conflict and ed.model.dirty(), "save notices a change made since the last poll");
    ed.keepMine();
    ed.save();
    try require(!ed.model.dirty() and !ed.status_error, "save after Keep mine succeeds");

    // Deleting every clip must not crash a UI frame (the selection points past the end).
    ed.reloadFromDisk();
    while (ed.model.manifest.clips.len > 1) try ed.model.deleteClip(ed.model.manifest.clips.len - 1);
    ed.selectClip(0);
    uiFrame(&ed);
    try ed.model.deleteClip(0);
    uiFrame(&ed);
    try require(ed.status_error and ed.baked != null, "an empty manifest reports an error and keeps the last set");
    std.debug.print("anim-edit check: ok ({d} PNG files, first bake {d:.1} ms, device {s})\n", .{ ed.files.items.len, first_bake_ms, device.name() });
    try runProjectCheck(init, args, device, &drawer);
}

/// Copies the files of `src` (not subfolders) into a new folder `dst`. With `only_png`, it copies only the
/// first `limit` PNGs, named `<prefix>_<n>.png` from 1.
fn copyFolder(init: std.process.Init, src_path: []const u8, dst_path: []const u8, only_png: ?struct { limit: usize, prefix: []const u8 }) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dst_path);
    var src = try cwd.openDir(io, src_path, .{ .iterate = true });
    defer src.close(io);
    var dst = try cwd.openDir(io, dst_path, .{});
    defer dst.close(io);
    var taken: usize = 0;
    var it = src.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        var name_buf: [64]u8 = undefined;
        var name: []const u8 = entry.name;
        if (only_png) |only| {
            if (!std.mem.endsWith(u8, entry.name, ".png") or taken >= only.limit) continue;
            name = try std.fmt.bufPrint(&name_buf, "{s}_{d}.png", .{ only.prefix, taken + 1 });
            taken += 1;
        }
        const bytes = try src.readFileAlloc(io, entry.name, init.gpa, .limited(64 << 20));
        defer init.gpa.free(bytes);
        try dst.writeFile(io, .{ .sub_path = name, .data = bytes });
    }
}

const project_dir = "artifacts/anim-edit-check-project";

fn fileContains(init: std.process.Init, path: []const u8, needle: []const u8) !bool {
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(8 << 20));
    defer init.gpa.free(text);
    return std.mem.find(u8, text, needle) != null;
}

/// Project mode on a scratch tree: two sets (a copy of the folder each), a PNG-only folder, a broken manifest.
/// A dirty switch prompts and loses nothing; Discard and Save switch; Create set bakes; a bad set is not fatal.
fn runProjectCheck(init: std.process.Init, args: Args, device: gpu.Device, drawer: *gpu.Drawer) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(init.io, project_dir) catch {};
    try copyFolder(init, args.folder, project_dir ++ "/units/a", null);
    try copyFolder(init, args.folder, project_dir ++ "/units/b", null);
    try copyFolder(init, args.folder, project_dir ++ "/raw", .{ .limit = 3, .prefix = "blink" });
    {
        const logo = try cwd.readFileAlloc(init.io, project_dir ++ "/raw/blink_1.png", init.gpa, .limited(64 << 20));
        defer init.gpa.free(logo);
        try cwd.writeFile(init.io, .{ .sub_path = project_dir ++ "/raw/logo.png", .data = logo });
    }

    var ed: Editor = try .init(init.gpa, init.io, device, drawer, .{ .dir_path = project_dir, .project = true });
    defer ed.deinit();
    defer _ = sdl.SDL_WaitForGPUIdle(device.handle);
    const sets = ed.project.?.sets;
    try require(sets.len == 2 and ed.project.?.folders.len == 1, "discovery finds two sets and one PNG folder");
    try require(std.mem.eql(u8, sets[0].label, "units/a") and sets[0].clips != null and ed.open_set == 0, "the first set opens");
    try require(ed.baked != null and !ed.status_error and std.mem.endsWith(u8, ed.dir_path, "units/a"), "the first set bakes");
    uiFrame(&ed);

    // A dirty switch only prompts: nothing is applied, nothing lost, and Cancel leaves it all alone.
    try ed.model.addEvent(ed.clip, 0, "projcheck");
    ed.requestSwitch(1, "");
    try require(ed.switch_prompt == 1 and ed.switch_to == null and ed.model.dirty(), "a dirty switch asks first");
    uiFrame(&ed);
    ed.applySwitch();
    try require(ed.open_set == 0 and ed.model.dirty(), "nothing switches before the prompt is answered");
    ed.cancelSwitch();
    try require(ed.switch_prompt == null and ed.switch_to == null and ed.model.dirty(), "Cancel keeps the edits");

    // Discard and switch: the other set loads, the edited one is untouched on disk.
    ed.requestSwitch(1, "");
    ed.confirmSwitch(false);
    try require(ed.switch_to == 1, "Discard confirms the switch");
    ed.applySwitch();
    try require(ed.open_set == 1 and !ed.model.dirty() and ed.baked != null and std.mem.endsWith(u8, ed.dir_path, "units/b"), "the second set opens clean");
    try require(!try fileContains(init, project_dir ++ "/units/a/sprites.anim.zon", "projcheck"), "Discard leaves the first set's file alone");

    // Save and switch: the edit lands in the file of the set being left.
    try ed.model.addEvent(ed.clip, 0, "projsave");
    ed.requestSwitch(0, "");
    ed.confirmSwitch(true);
    try require(ed.switch_to == 0 and !ed.model.dirty(), "Save confirms the switch");
    ed.applySwitch();
    try require(ed.open_set == 0 and try fileContains(init, project_dir ++ "/units/b/sprites.anim.zon", "projsave"), "Save and switch writes the left set");

    // Create set from the PNG-only folder: one clip (blink), logo.png left out, the new set bakes.
    ed.createSet(0);
    try require(ed.switch_to != null and ed.project.?.sets.len == 3 and ed.project.?.folders.len == 0, "Create set writes the manifest and rescans");
    ed.applySwitch();
    try require(std.mem.eql(u8, ed.set_dir, "raw") and ed.baked != null and !ed.status_error, "the created set opens and bakes");
    try require(ed.model.manifest.clips.len == 1 and std.mem.eql(u8, ed.model.manifest.clips[0].name, "blink"), "one clip per prefix");
    try require(std.mem.find(u8, ed.status[0..ed.status_len], "left out") != null, "the status names the PNGs left out");

    // A set whose manifest does not parse stays closed and the current set stays open.
    try cwd.createDirPath(init.io, project_dir ++ "/zz");
    try cwd.writeFile(init.io, .{ .sub_path = project_dir ++ "/zz/sprites.anim.zon", .data = "not zon" });
    expect_errors = true;
    ed.rediscover();
    const bad = ed.project.?.find("zz", project.default_manifest).?;
    try require(ed.project.?.sets[bad].clips == null, "a manifest that does not parse is marked");
    ed.requestSwitch(bad, "");
    ed.applySwitch();
    expect_errors = false;
    try require(ed.status_error and std.mem.eql(u8, ed.set_dir, "raw") and ed.baked != null, "a set that cannot open leaves the editor on the current one");
    std.debug.print("anim-edit project check: ok ({d} sets)\n", .{ed.project.?.sets.len});
}

/// One UI frame without a window: what a click would have run, minus the GPU pass.
fn uiFrame(ed: *Editor) void {
    const io = im.c.igGetIO_Nil();
    io.*.DisplaySize = im.v2(window_w, window_h);
    io.*.DeltaTime = 1.0 / 60.0;
    ed.beginFrame(1000.0 / 60.0);
    im.newFrame(false);
    ed.ui();
    ed.endFrame();
    im.c.igRender();
}
