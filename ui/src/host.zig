const std = @import("std");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const hit = @import("hit.zig");
const draw = @import("draw.zig");
const schema = @import("schema.zig");
const fonts = @import("fonts.zig");
const motion_bind = @import("motion_bind.zig");
const text_fx = @import("text_fx.zig");
/// Clip playback (docs/ui-stack.md, "Playing clips").
pub const clip = @import("clip.zig");
const text = @import("gk_ui_text_api");
const Allocator = std.mem.Allocator;
/// Stable 64-bit node identifier for the lifetime of a live node.
pub const Id = tree.Id;
pub const rich = text.rich;

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    model: uib.Model,
    content_hash: u64,

    /// The byte buffer and project must outlive all trees created from it.
    pub fn load(a: Allocator, bytes: []const u8) uib.ReadError!Project {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const model = try uib.read(a, arena.allocator(), bytes);
        return .{ .arena = arena, .model = model, .content_hash = uib.bindingHash(bytes) };
    }

    /// Load a project together with its font sidecar and validate all baked style names.
    pub fn loadWithCatalog(a: Allocator, bytes: []const u8, catalog: fonts.Catalog) !Project {
        var project = try load(a, bytes);
        errdefer project.deinit();
        try catalog.validate(a, project);
        return project;
    }

    pub fn deinit(p: *Project) void {
        p.arena.deinit();
    }

    pub fn create(p: Project, a: Allocator, name: []const u8, options: Options) tree.Error!Screen {
        var runtime = try tree.Tree.initWithLimit(a, p.model, name, options.engine, options.max_nodes);
        runtime.text_fx = options.text_fx;
        runtime.fx_reduced_motion = options.reduced_motion;
        return .init(runtime, options.pixels, p.content_hash);
    }

    pub fn createBound(p: Project, a: Allocator, hash: u64, doc: u32, options: Options) (tree.Error || error{StaleBindings})!Screen {
        if (hash != p.content_hash) return error.StaleBindings;
        var runtime = try tree.Tree.initDocument(a, p.model, doc, options.engine, options.max_nodes);
        runtime.text_fx = options.text_fx;
        runtime.fx_reduced_motion = options.reduced_motion;
        return .init(runtime, options.pixels, p.content_hash);
    }
};

pub const Options = struct {
    pixels: [2]f32,
    engine: ?text.Engine = null,
    max_nodes: ?u32 = null,
    /// The game's text effects (`text_fx.zig`); borrowed, and it must outlive the screen. Null draws `<fx>` spans plain.
    text_fx: ?*const text_fx.Registry = null,
    /// The reduced-motion switch at creation (`Screen.setReducedMotion`).
    reduced_motion: bool = false,
};

pub const Frame = struct {
    list: draw.CommandList,
    changed: bool,
    patched: ?emit.Cache.Span,
    relayout: bool,
    canvas_scale: f32 = 1,
    uploads: []const text.Upload,
    atlases: AtlasInfos,

    pub const AtlasInfos = struct {
        engine: ?text.Engine,

        /// Use an atlas ID from this frame's glyphs or uploads.
        pub fn get(infos: AtlasInfos, id: u16) text.AtlasInfo {
            return infos.engine.?.atlasInfo(id);
        }
    };
};

pub const Screen = struct {
    runtime: tree.Tree,
    view: tree.Tree.View,
    cache: emit.Cache,
    content_hash: u64,
    /// The `LocBridge` this screen is attached to, or null. Set only by `LocBridge.attach` and cleared by `detach` and
    /// the bridge's `deinit`; `deinit` asserts it is null, so a screen freed while a bridge still holds it is caught in
    /// safe builds. The screen must not move while attached.
    localizer: ?*anyopaque = null,

    fn init(runtime: tree.Tree, pixels: [2]f32, hash: u64) Screen {
        return .{ .runtime = runtime, .view = layout.defaultView(&runtime, pixels), .cache = .init(runtime.a), .content_hash = hash };
    }

    /// Detach the screen from its `LocBridge` first (or deinit the bridge): the bridge keeps a pointer to it. Motions
    /// still bound to its nodes are cancelled here, so every `Motions` bank bound to the screen must still be alive.
    pub fn deinit(s: *Screen) void {
        std.debug.assert(s.localizer == null);
        s.cache.deinit();
        s.runtime.deinit();
    }

    pub fn registerTexture(s: *Screen, name: []const u8, width: u32, height: u32, region: ?[4]u32) tree.TextureRegistryError!draw.TextureId {
        return s.runtime.registerTexture(name, width, height, region);
    }

    pub fn textureNamed(s: *const Screen, name: []const u8) ?draw.TextureId {
        return s.runtime.textureNamed(name);
    }

    pub fn replaceTexture(s: *Screen, id: draw.TextureId, width: u32, height: u32, region: ?[4]u32) tree.TextureRegistryError!void {
        try s.runtime.replaceTexture(id, width, height, region);
    }

    pub fn replaceTextureNamed(s: *Screen, name: []const u8, width: u32, height: u32, region: ?[4]u32) tree.TextureRegistryError!void {
        try s.runtime.replaceTextureNamed(name, width, height, region);
    }

    pub fn unregisterTexture(s: *Screen, id: draw.TextureId) tree.TextureRegistryError!void {
        try s.runtime.unregisterTexture(id);
    }

    pub fn setCanvas(s: *Screen, pixels: [2]f32, reference: ?[2]f32) void {
        s.view.pixels = pixels;
        s.view.reference = reference orelse s.runtime.document.canvas orelse pixels;
    }

    /// Null restores the document scaler.
    pub fn setScaler(s: *Screen, scaler: ?schema.CanvasScaler) void {
        s.view.scaler = scaler;
    }

    pub fn setScreenDpi(s: *Screen, dpi: ?f32) void {
        s.view.screen_dpi = dpi;
    }

    pub fn setZoom(s: *Screen, zoom: f32) void {
        s.view.zoom = zoom;
    }

    pub fn setSafeArea(s: *Screen, insets: [4]f32) void {
        s.view.safe = insets;
    }

    pub fn setLocale(s: *Screen, language: []const u8, rtl: bool, lookup: ?tree.Localize) void {
        const direction: text.Direction = if (rtl) .rtl else .ltr;
        const direction_only = s.view.textDirection() != direction and schema.eql(s.runtime.language, language) and
            std.meta.eql(s.runtime.localize, lookup);
        s.view.rtl = rtl;
        s.view.text_direction = direction;
        if (direction_only) {
            s.runtime.language = language;
        } else {
            s.runtime.setLocale(language, lookup);
        }
    }

    /// When trees share an engine, refresh every other tree's text after setting the scale.
    pub fn setTextScale(s: *Screen, engine: anytype, scale: f32) text.Error!void {
        if (s.runtime.engine == null or s.runtime.engine.?.ptr != engine.apiEngine().ptr) return error.FontLoad;
        try engine.setTextScale(scale);
        s.refreshText();
    }

    /// Switch `engine` (a `gk_ui_text.Engine` this screen draws with) to its font set `name`, or to the registered
    /// fonts for null, and rebuild this screen's text. The nodes keep their style ids, so nothing is recreated and
    /// each text is laid out once, at the next frame. Like `setTextScale`, this refreshes only this screen, and it
    /// refreshes it even when the engine already has `name` current: with several screens on one engine, call it on
    /// each (the first switches, the rest only refresh). Call it in any order with a locale switch in the same
    /// frame. Errors are those of `Engine.useFontSet`: `error.UnknownFontSet`, `error.FontLoad`, `error.OutOfMemory`.
    pub fn useFontSet(s: *Screen, engine: anytype, name: ?[]const u8) !void {
        if (s.runtime.engine == null or s.runtime.engine.?.ptr != engine.apiEngine().ptr) return error.FontLoad;
        _ = try engine.useFontSet(name);
        s.refreshText();
    }

    pub fn refreshText(s: *Screen) void {
        s.runtime.refreshText();
    }

    /// Apply uploads before drawing. Finish drawing before another frame on this text engine.
    pub fn frame(s: *Screen) emit.Error!Frame {
        var result = try s.collect();
        if (result.atlases.engine) |engine| result.uploads = engine.takeUploads();
        return result;
    }

    /// Build commands while leaving uploads pending. Collect all screens sharing an engine,
    /// then take one upload snapshot before drawing any of them.
    pub fn collect(s: *Screen) emit.Error!Frame {
        return s.collectPaint(false);
    }

    /// Enable only for a renderer that consumes CommandList.paint_table and command slots.
    pub fn collectPaint(s: *Screen, enabled: bool) emit.Error!Frame {
        const relayout = try layout.ensure(&s.runtime, s.view);
        const display = try s.cache.getPaint(&s.runtime, enabled);
        const engine = s.runtime.engine;
        return .{
            .list = display.list,
            .changed = display.changed,
            .patched = display.patched,
            .relayout = relayout,
            .canvas_scale = s.runtime.scale,
            .uploads = &.{},
            .atlases = .{ .engine = engine },
        };
    }

    pub const TransitionStep = tree.Tree.TransitionStep;

    /// The text-effect clock in seconds. `step` advances it; set it for a deterministic frame (shots, replays).
    pub fn setFxClock(s: *Screen, seconds: f64) void {
        s.runtime.setFxClock(seconds);
    }

    /// Every text starts its effects at `seconds` (null: at the clock when it first draws). Set it before the first
    /// frame of a shot or replay so the output depends only on the clock; see `Tree.setFxStart`. The override stays
    /// set: every later new text or restart starts at that time too, so pass `null` after the shot or replay.
    pub fn setTextFxStart(s: *Screen, seconds: ?f64) void {
        s.runtime.setFxStart(seconds);
    }

    /// Whether a visible text had an effect that changes with time at its last emission, so the host should keep
    /// calling `step`. It reflects the last emission: call it after `frame`, not between a change and the next frame.
    pub fn textFxLive(s: *const Screen) bool {
        return s.runtime.textFxLive();
    }

    /// The reduced-motion switch for the whole screen (docs/ui-motion-standard.md "Reduced motion"): text effects that
    /// move or flash stand down, a clip plays its `reduced` variant or jumps to its end, state transitions apply at once
    /// and bound motions jump to their end. Games and the engine's ui plugin set it from `host.accessibility`. A clip
    /// played with `clip.Options.ignore_reduced_motion` plays as authored.
    pub fn setReducedMotion(s: *Screen, on: bool) void {
        s.runtime.setReducedMotion(on);
    }

    /// Whether reduced motion is on for this screen (`setReducedMotion`).
    pub fn reducedMotion(s: *const Screen) bool {
        return s.runtime.fx_reduced_motion;
    }

    /// Begin the effects of one text again (a typewriter starts from its first glyph).
    pub fn restartTextFx(s: *Screen, id: Id) tree.Error!void {
        try s.runtime.restartTextFx(id);
    }

    pub fn textFxStats(s: *const Screen) text_fx.Stats {
        return s.runtime.fx_stats;
    }

    /// Advance state-change transitions and clips by `dt` seconds, the unit of the host tick. Allocation-free.
    /// A zero, negative or NaN `dt` does nothing; infinity finishes every transition and skips every clip that ends to
    /// its end. A view's show or hide is complete when `transitioning(root)` is false, checked right after `setState`
    /// (nothing may have started) and after each step. `TransitionStep.clips` says whether a clip still plays.
    pub fn step(s: *Screen, dt: f32) TransitionStep {
        var result = s.runtime.stepTransitions(dt);
        clip.step(&s.runtime, dt);
        result.clips = s.runtime.clips.playing();
        return result;
    }

    // ---- clips (docs/ui-stack.md, "Playing clips") -------------------------------------------------------------

    /// Plays a clip of the screen's document: `which` is the generated bindings' `Clip` (or its id). It returns at once
    /// with the pose of its start written, and `step` advances it. `options.on` plays a component instance's or item's clip
    /// instead. Fails with `error.UnknownClip`, `error.UnknownNode` (`on` is not an instance or item root),
    /// `error.InvalidArgument` (a speed or start time that is not finite) or `error.CapacityExceeded` (`reserveClips`).
    /// See `clip.play` for how it takes values over from other writers and for reduced motion.
    pub fn play(s: *Screen, which: anytype, options: clip.Options) clip.Error!clip.Handle {
        const id: u32 = switch (@typeInfo(@TypeOf(which))) {
            .@"enum" => @intFromEnum(which),
            .int, .comptime_int => @intCast(which),
            else => @compileError("a clip is the bindings' Clip or its id"),
        };
        return clip.play(&s.runtime, id, options);
    }

    /// The document whose clips `play` takes with `on`: the screen's own for null, or the component's for the root node of an
    /// instance or item. Null for another node. For tools that list clips (`gk-ctl ui clip list`).
    pub fn clipDocument(s: *const Screen, on: ?Id) ?u32 {
        const root = on orelse return s.runtime.document_index;
        return clip.rootDocument(&s.runtime, s.runtime.slot(root) orelse return null);
    }

    /// Plays a clip by name, for tools that have no bindings (an editor, a shot tool). Errors are those of `play`.
    pub fn playNamed(s: *Screen, name: []const u8, options: clip.Options) clip.Error!clip.Handle {
        const doc = s.clipDocument(options.on) orelse return error.UnknownNode;
        for (s.runtime.model.documents[doc].clip_names, 0..) |n, i| {
            if (schema.eql(n, name)) return clip.play(&s.runtime, @intCast(i), options);
        }
        return error.UnknownClip;
    }

    /// Whether the document of `on` (null: the screen) has a clip `name` that plays on its own.
    pub fn hasClip(s: *const Screen, name: []const u8, on: ?Id) bool {
        const doc = s.clipDocument(on) orelse return false;
        for (s.runtime.model.documents[doc].clip_names) |n| if (schema.eql(n, name)) return true;
        return false;
    }

    /// The handle of the clip `name` that plays, is paused or is held on `on` (null: the screen), or null when it does not. After
    /// a `then` the handle is the `then` clip's: the clip that was played has none (`clip.handleFor`). A state's clip has none. For
    /// tools that pose a clip the game started.
    pub fn clipHandle(s: *const Screen, name: []const u8, on: ?Id) ?clip.Handle {
        const doc = s.clipDocument(on) orelse return null;
        const d = s.runtime.model.documents[doc];
        for (d.clip_names, 0..) |n, i| {
            if (schema.eql(n, name)) return clip.handleFor(&s.runtime, on orelse 0, d.first_clip + @as(u32, @intCast(i)));
        }
        return null;
    }

    /// Stops advancing the clip, which keeps its pose until `unpause`. A held clip stays held.
    pub fn pause(s: *Screen, h: clip.Handle) clip.Error!void {
        try clip.pause(&s.runtime, h);
    }

    /// Plays a paused clip on from where it stopped (`resume` is a Zig keyword; the name follows `Motions.unpause`).
    pub fn unpause(s: *Screen, h: clip.Handle) clip.Error!void {
        try clip.unpause(&s.runtime, h);
    }

    /// Moves the clip to `seconds` and writes that pose now; keys in between are reported only with `.events = true`.
    pub fn seek(s: *Screen, h: clip.Handle, seconds: f32, options: clip.SeekOptions) clip.Error!void {
        try clip.seek(&s.runtime, h, seconds, options);
    }

    /// Sets how many clip seconds pass per second of `step`. A negative speed plays backwards, and a held clip turned back
    /// toward its other end plays again. `error.InvalidArgument` for a speed that is not finite.
    pub fn setSpeed(s: *Screen, h: clip.Handle, speed: f32) clip.Error!void {
        try clip.setSpeed(&s.runtime, h, speed);
    }

    /// Plays the clip the other way from where it is.
    pub fn reverse(s: *Screen, h: clip.Handle) clip.Error!void {
        try clip.reverse(&s.runtime, h);
    }

    /// Jumps to the end (a tap that skips an intro); the keys in between are reported marked `skipped`.
    pub fn skip(s: *Screen, h: clip.Handle) clip.Error!void {
        try clip.skip(&s.runtime, h);
    }

    /// Stops the clip; with `restore` the values it still writes go back to the authored screen's. False for a stale
    /// handle.
    pub fn stop(s: *Screen, h: clip.Handle, restore: bool) bool {
        return clip.stop(&s.runtime, h, restore);
    }

    /// The clip's time in seconds, or null for a stale handle.
    pub fn clipTime(s: *const Screen, h: clip.Handle) ?f32 {
        return clip.timeOf(&s.runtime, h);
    }

    /// Whether the clip is playing, paused or held at its end, or null for a stale handle (a stopped clip).
    pub fn clipStatus(s: *const Screen, h: clip.Handle) ?clip.Status {
        return clip.statusOf(&s.runtime, h);
    }

    /// The clip's length in seconds: one pass (`.pass`) or until its `then` chain ends (`.chain`, infinity when the
    /// chain loops). It is the clip that plays now under the handle: the `then` clip once a chain moved on, the
    /// `reduced` variant when reduced motion played it. Null for a stale handle.
    pub fn clipLength(s: *const Screen, h: clip.Handle, span: clip.Span) ?f32 {
        return clip.lengthOfHandle(&s.runtime, h, span);
    }

    /// The length in seconds of the clip `name` of `on` (null: the screen) as authored, with no `reduced` variant, or
    /// null when there is no such clip. For a game that poses a clip against its own clock before it plays it.
    pub fn clipLengthNamed(s: *const Screen, name: []const u8, on: ?Id, span: clip.Span) ?f32 {
        const doc = s.clipDocument(on) orelse return null;
        const d = s.runtime.model.documents[doc];
        for (d.clip_names, 0..) |n, i| {
            if (schema.eql(n, name)) return clip.lengthOf(s.runtime.model, d.first_clip + @as(u32, @intCast(i)), span);
        }
        return null;
    }

    /// The clip that selecting a state of `category` on the screen's root played (`.transitions` naming a clip), while it
    /// plays, is paused or holds its end; null when there is none. A tool scrubs a state change with it.
    pub fn stateClip(s: *const Screen, category: []const u8) ?clip.Handle {
        return clip.stateClip(&s.runtime, 0, category);
    }

    /// The next clip event (a key the playhead passed, or a clip that ended), oldest first. Poll after `step`.
    pub fn pollClipEvent(s: *Screen) ?clip.Event {
        return s.runtime.clips.poll();
    }

    /// The sound and haptic cues clip keys raised since the last call, oldest first (`clip.Cue`). Valid until the next
    /// `step`. `host.ui_cues.play` plays them; a screen without clip keys that carry ids returns an empty slice.
    pub fn takeClipCues(s: *Screen) []const clip.Cue {
        return s.runtime.clips.takeCues();
    }

    /// Grows the clip table to `players` clips and `events` waiting events, during setup. Nothing to do for a screen
    /// whose project has no clip.
    pub fn reserveClips(s: *Screen, players: u32, events: u32) tree.Error!void {
        try s.runtime.clips.reserve(s.runtime.a, players, events);
    }

    /// Whether a transition is running on the subtree of `root`, or anywhere when null.
    pub fn transitioning(s: *const Screen, root: ?Id) bool {
        return s.runtime.transitioning(root);
    }

    /// Jump the transitions on the subtree of `root`, or all of them when null, to their targets.
    pub fn finishTransitions(s: *Screen, root: ?Id) void {
        _ = s.runtime.finishTransitions(root);
    }

    /// Editor scrubbing: show every running transition at `seconds` since it started, with its own easing, and keep it
    /// running (`finishTransitions` ends it). Allocation-free.
    pub fn seekTransitions(s: *Screen, seconds: f32) void {
        s.runtime.seekTransitions(seconds);
    }

    /// Grow the transition table to `count` slots during setup. See `Tree.reserveTransitions`.
    pub fn reserveTransitions(s: *Screen, count: usize) tree.Error!void {
        try s.runtime.reserveTransitions(count);
    }

    /// Size the motion binding table during setup (see `Tree.reserveMotionBinds`); until then nothing can be bound.
    pub fn reserveMotionBinds(s: *Screen, count: usize) tree.Error!void {
        try s.runtime.reserveMotionBinds(count);
    }

    /// Releases every motion bound to this screen's nodes (each timeline is cancelled unless another tree holds it); the values stay. It is
    /// part of `deinit`, which is why the `Motions` bank must outlive the screen: deinit the screen first.
    pub fn unbindMotions(s: *Screen) void {
        s.runtime.unbindMotions();
    }

    /// Writes every bound motion's current value to its node. Call it after each `Motions.step`, once per screen
    /// that has bindings. Allocation-free. See `Tree.applyMotions` and docs/motion.md.
    pub fn applyMotions(s: *Screen) motion_bind.Applied {
        return s.runtime.applyMotions();
    }

    pub fn node(s: *Screen, id: Id) NodeHandle {
        return .{ .screen = s, .id = id };
    }

    /// `hitTest` where `blocks` says which real hits keep a padded node's hit padding from taking the tap (see `hit.Blocks`).
    pub fn hitTestWith(s: *Screen, x: f32, y: f32, policy: ?hit.Policy, blocks: ?hit.Blocks) layout.Error!?Id {
        _ = try layout.ensure(&s.runtime, s.view);
        return hit.hitTestWith(&s.runtime, x, y, policy, blocks);
    }

    pub fn hitTest(s: *Screen, x: f32, y: f32, policy: ?hit.Policy) layout.Error!?Id {
        _ = try layout.ensure(&s.runtime, s.view);
        return hit.hitTest(&s.runtime, x, y, policy);
    }

    pub fn linkAt(s: *Screen, x: f32, y: f32) layout.Error!?hit.LinkHit {
        return s.linkAtWithPolicy(x, y, null);
    }

    pub fn linkAtWithPolicy(s: *Screen, x: f32, y: f32, policy: ?hit.Policy) layout.Error!?hit.LinkHit {
        _ = try layout.ensure(&s.runtime, s.view);
        return hit.linkAtWithPolicy(&s.runtime, x, y, policy);
    }

    /// Resolve a hit against the laid-out text. The name borrows the node's current template.
    pub fn linkName(s: *Screen, target: hit.LinkHit) ?[]const u8 {
        return s.runtime.linkName(target.node, target.link);
    }

    /// Where link `link` (one-based, as `LinkHit.link`) of the text in node `id` is, in canvas pixels: the box around
    /// all its advance cells, over the full line height. Null when the node has no laid-out text or no such link.
    /// A link that wraps over several lines gives the box around every line of it.
    pub fn linkRect(s: *Screen, id: Id, link: u16) layout.Error!?draw.Rect {
        _ = try layout.ensure(&s.runtime, s.view);
        const index = s.runtime.slot(id) orelse return null;
        const n = &s.runtime.nodes[index];
        const block = n.text_block orelse return null;
        const engine = s.runtime.engine orelse return null;
        var lines = block.cursor(engine);
        var box: ?struct { l: f32, t: f32, r: f32, b: f32 } = null;
        for (engine.linkCells(block.id), 0..) |cell, i| {
            const x = block.x + lines.offset(i, .link_end);
            if (cell.link != link) continue;
            const l = x + cell.left;
            const t = block.y + cell.top;
            const r = x + cell.right;
            const b = block.y + cell.bottom;
            box = if (box) |u| .{ .l = @min(u.l, l), .t = @min(u.t, t), .r = @max(u.r, r), .b = @max(u.b, b) } else .{ .l = l, .t = t, .r = r, .b = b };
        }
        const u = box orelse return null;
        const local: draw.Rect = .{ .x = u.l, .y = u.t, .w = u.r - u.l, .h = u.b - u.t };
        return emit.paintGeometry(&s.runtime, index).map.canvasRect(local);
    }

    /// The boxes of one link for `linkBoxes`: ask with `link` (and `cap`, at most `max_link_boxes`), read `boxes[0..n]`.
    pub const LinkBoxes = struct {
        link: u16,
        cap: u8 = max_link_boxes,
        n: u8 = 0,
        boxes: [max_link_boxes]draw.Rect = undefined,
        top: f32 = 0,
        end: f32 = 0,
    };
    /// Most boxes `linkBoxes` keeps for one link: one for each line it wraps onto.
    pub const max_link_boxes = 8;

    /// Like `linkRect`, but one box per line: a link that wraps gives a box on each line it covers, in reading order, and
    /// every box lies on text (a link written twice on one line gives two). Fills `out` (at most `max_link_boxes` of it) and
    /// returns how many it wrote; a link with more boxes than that loses the later ones. Zero when the node has no laid-out
    /// text or no such link.
    pub fn linkRects(s: *Screen, id: Id, link: u16, out: []draw.Rect) layout.Error!usize {
        var one = [1]LinkBoxes{.{ .link = link, .cap = @intCast(@min(out.len, max_link_boxes)) }};
        try s.linkBoxes(id, &one);
        @memcpy(out[0..one[0].n], one[0].boxes[0..one[0].n]);
        return one[0].n;
    }

    /// `linkRects` for several links in one pass over the text's link cells.
    pub fn linkBoxes(s: *Screen, id: Id, set: []LinkBoxes) layout.Error!void {
        for (set) |*b| b.n = 0;
        _ = try layout.ensure(&s.runtime, s.view);
        const index = s.runtime.slot(id) orelse return;
        const n = &s.runtime.nodes[index];
        const block = n.text_block orelse return;
        const engine = s.runtime.engine orelse return;
        var lines = block.cursor(engine);
        for (engine.linkCells(block.id), 0..) |cell, i| {
            const x = block.x + lines.offset(i, .link_end);
            if (cell.link == 0) continue;
            const entry = for (set) |*b| {
                if (b.link == cell.link) break b;
            } else continue;
            const l = x + cell.left;
            const t = block.y + cell.top;
            const r = x + cell.right;
            const bottom = block.y + cell.bottom;
            // The same link written twice on a line is two boxes: a gap wider than most of a line's height is other text.
            const joins = t == entry.top and l - entry.end <= (bottom - t) * 0.6;
            if (entry.n > 0 and joins) {
                const box = entry.boxes[entry.n - 1];
                const nl = @min(box.x, l);
                const nt = @min(box.y, t);
                entry.boxes[entry.n - 1] = .{ .x = nl, .y = nt, .w = @max(box.x + box.w, r) - nl, .h = @max(box.y + box.h, bottom) - nt };
                entry.end = @max(entry.end, r);
            } else if (entry.n < entry.cap) {
                entry.top = t;
                entry.end = r;
                entry.boxes[entry.n] = .{ .x = l, .y = t, .w = r - l, .h = bottom - t };
                entry.n += 1;
            }
        }
        const map = emit.paintGeometry(&s.runtime, index).map;
        for (set) |*b| for (b.boxes[0..b.n]) |*r| {
            r.* = map.canvasRect(r.*);
        };
    }

    pub const Info = struct {
        rect: draw.Rect,
        measured: [2]f32,
        visible: bool,
    };

    pub fn read(s: *Screen, id: Id) (layout.Error || error{UnknownNode})!Info {
        const index = s.runtime.slot(id) orelse return error.UnknownNode;
        _ = try layout.ensure(&s.runtime, s.view);
        const n = &s.runtime.nodes[index];
        const geometry = emit.paintGeometry(&s.runtime, index);
        return .{ .rect = geometry.map.canvasRect(n.rect), .measured = n.measured, .visible = geometry.visible };
    }

    /// Subtree range in the last successful frame. Hidden and culled subtrees have empty ranges.
    /// In table mode the commands use their reference pose from the last emission.
    /// Apply the current paint-table slots to resolve the pose. Call frame again after a mutation.
    pub fn commands(s: *const Screen, id: Id) ?emit.Cache.Span {
        if (!s.cache.valid or s.cache.revision != s.runtime.revision or s.cache.epoch != s.runtime.emit_epoch or
            !schema.equal(s.runtime.view, @as(?tree.Tree.View, s.view))) return null;
        const index = s.runtime.slot(id) orelse return null;
        const n = emit.commandNode(&s.runtime, index);
        return .{ .begin = n.cmd_begin, .end = n.cmd_end };
    }

    pub fn reserve(s: *Screen, component: []const u8, count: usize) tree.Error!void {
        try s.runtime.reserve(component, count);
    }

    /// Reserve commands for both full frames and per-node patches, including sprites and clips.
    /// Can invalidate the command slice from a previous frame.
    pub fn reserveCommands(s: *Screen, frame_commands: usize, node_commands: usize) Allocator.Error!void {
        try s.cache.commands.ensureTotalCapacityPrecise(s.cache.a, frame_commands);
        try s.cache.scratch.ensureTotalCapacityPrecise(s.cache.a, node_commands);
    }

    pub fn reserveRichText(s: *Screen, wire_bytes: usize, cap: rich.Capacity) tree.Error!void {
        try s.runtime.reserveRichText(wire_bytes, cap);
    }

    pub fn addItem(s: *Screen, parent: Id, component: []const u8) tree.Error!Id {
        return s.runtime.addItem(parent, component);
    }

    pub fn removeItem(s: *Screen, item: Id) tree.Error!void {
        try s.runtime.removeItem(item);
    }

    pub fn moveItem(s: *Screen, item: Id, before: ?Id) tree.Error!void {
        try s.runtime.moveItem(item, before);
    }

    /// Moves a node among its siblings (draw order; the last is on top). Not the root.
    pub fn moveNode(s: *Screen, id: Id, before: ?Id) tree.Error!void {
        try s.runtime.moveNode(id, before);
    }
};

pub fn PropertyType(comptime prop: schema.Property) type {
    return @FieldType(schema.Value, @tagName(schema.propertyType(prop)));
}

pub const NodeHandle = struct {
    screen: *Screen,
    id: Id,

    pub fn set(n: NodeHandle, comptime prop: schema.Property, value: PropertyType(prop)) tree.Error!void {
        try n.screen.runtime.set(n.id, prop, value);
    }

    pub fn setTexture(n: NodeHandle, id: draw.TextureId) tree.Error!void {
        try n.screen.runtime.setTexture(n.id, id);
    }

    /// Copies the builder output into retained node storage.
    pub fn setRich(n: NodeHandle, value: rich.Attributed) tree.Error!void {
        try n.screen.runtime.setRich(n.id, value);
    }

    /// Reserves storage for a changing label and its optional arguments.
    pub fn reserveText(n: NodeHandle, storage_bytes: usize, argument_bytes: ?usize) tree.Error!void {
        try n.screen.runtime.reserveTextFor(n.id, storage_bytes, argument_bytes);
    }

    /// Selects a text engine class by index, independently of the node's storage budget.
    pub fn reserveTextInClass(n: NodeHandle, storage_bytes: usize, argument_bytes: ?usize, class: usize) tree.Error!void {
        try n.screen.runtime.reserveTextForClass(n.id, storage_bytes, argument_bytes, .{ .class = class });
    }

    /// Copies the argument table and its strings into retained storage for a rich template.
    pub fn setTextArgs(n: NodeHandle, args: ?*const rich.Arguments) tree.Error!void {
        try n.screen.runtime.setTextArgs(n.id, args);
    }

    /// `setTextArgs` for a plural key. `form` is what the generated `text_args` accessor returns (a `loc.Category`):
    /// pass `@intFromEnum(form)`, and the text shows that form's template. The form does not follow a language change.
    /// After `bridge.switchTo`, call the generated `text_args` and this again, since the category came from the old
    /// language's rules.
    pub fn setTextArgsForm(n: NodeHandle, args: ?*const rich.Arguments, form: u8) tree.Error!void {
        try n.screen.runtime.setTextArgsForm(n.id, args, form);
    }

    pub fn setState(n: NodeHandle, category: []const u8, name: []const u8) tree.Error!void {
        try n.screen.runtime.setState(n.id, category, name);
    }

    /// Whether a transition is running on this node or a descendant.
    pub fn transitioning(n: NodeHandle) bool {
        return n.screen.runtime.transitioning(n.id);
    }

    pub fn finishTransitions(n: NodeHandle) void {
        _ = n.screen.runtime.finishTransitions(n.id);
    }

    pub fn setPaintTransform(n: NodeHandle, transform: tree.PaintTransform) tree.Error!void {
        try n.screen.runtime.setPaintTransform(n.id, transform);
    }

    /// Writes only the given channels of the paint transform; see `Tree.setPaintChannels`.
    pub fn setPaintChannels(n: NodeHandle, channels: tree.Tree.PaintChannels, transform: tree.PaintTransform) tree.Error!void {
        try n.screen.runtime.setPaintChannels(n.id, channels, transform);
    }

    /// Puts this node where a `gk_motion.RewardFlight` icon is (docs/motion.md "Rewards flying to a counter"). `rest` is
    /// the node's own layout centre in canvas pixels, the `from` you gave `Flight.icon`. Read it once with `screen.read(id).rect` while the
    /// node is shown (a hidden node has no rect) and keep it.
    /// It writes the paint offset and the paint scale, and the node's `visible` flag: an icon that is not `visible` is
    /// hidden for real (it neither draws nor takes taps) and rests at offset 0 and scale 1. The flag is written only when it
    /// changes, so a flight costs two relayouts per icon and nothing per frame. Call it once a frame for each icon after
    /// reading the flight at the same age. It allocates nothing in steady state. The flight owns those two paint channels
    /// and the `visible` property of the node, and a visible icon takes taps like any node, so give it no button behaviour.
    pub fn placeFlightIcon(n: NodeHandle, icon: motion_bind.motion_module.reward_flight.Icon, rest: [2]f32) tree.Error!void {
        if (n.screen.runtime.nodes[n.id].p.visible != icon.visible) try n.set(.visible, icon.visible);
        try n.setPaintChannels(.{ .scale = true, .offset = true }, if (icon.visible) .{
            .sx = icon.scale,
            .sy = icon.scale,
            .dx = icon.pos[0] - rest[0],
            .dy = icon.pos[1] - rest[1],
        } else .{});
    }

    // ---- motions bound to this node (docs/motion.md "UI binding") ---------------------------------------------------

    pub const MotionError = tree.Error || motion_bind.motion_module.motions.Error;

    /// The node's current value for `target` and the motion kind that drives it.
    pub fn motionSource(n: NodeHandle, target: motion_bind.Target) tree.Error!motion_bind.Source {
        return n.screen.runtime.motionSource(n.id, target);
    }

    /// Binds an existing motion (for example an item of a sequence) to `target`; see `Tree.bindMotion`.
    pub fn bindMotion(n: NodeHandle, bank: *motion_bind.Motions, handle: motion_bind.Handle, target: motion_bind.Target) tree.Error!void {
        try n.screen.runtime.bindMotion(bank, handle, n.id, target);
    }

    pub fn motionBound(n: NodeHandle, target: motion_bind.Target) bool {
        return n.screen.runtime.motionBound(n.id, target);
    }

    /// Cancels the motion bound to `target`. The property keeps its value.
    pub fn cancelMotion(n: NodeHandle, target: motion_bind.Target) bool {
        return n.screen.runtime.cancelMotion(n.id, target);
    }

    /// Animates `target` from its current value to `to` (a number, a tuple or array of two to four numbers, or an
    /// `Rgba`, matching the target's `motionSource` kind) and binds the motion.
    pub fn tweenTo(n: NodeHandle, bank: *motion_bind.Motions, target: motion_bind.Target, to: anytype, opt: motion_bind.Options) MotionError!motion_bind.Handle {
        const source = try n.motionSource(target);
        const lanes = motion_bind.Lanes.from(to).forKind(source.kind, source.lanes) orelse return error.InvalidValue;
        return n.startBound(bank, target, .{ .kind = source.kind, .shape = .tween, .from = source.lanes, .to = lanes, .opt = opt });
    }

    /// Like `tweenTo`, from an explicit start value (written at once unless a delay is set).
    pub fn tween(n: NodeHandle, bank: *motion_bind.Motions, target: motion_bind.Target, from: anytype, to: anytype, opt: motion_bind.Options) MotionError!motion_bind.Handle {
        const source = try n.motionSource(target);
        const a = motion_bind.Lanes.from(from).forKind(source.kind, source.lanes) orelse return error.InvalidValue;
        const b = motion_bind.Lanes.from(to).forKind(source.kind, source.lanes) orelse return error.InvalidValue;
        return n.startBound(bank, target, .{ .kind = source.kind, .shape = .tween, .from = a, .to = b, .opt = opt });
    }

    /// A punch around the current value: `strength` has the shape of the target value (see `Spec.punch`). The property
    /// ends at the value it had when the punch started (see `punchFrom`).
    pub fn punch(n: NodeHandle, bank: *motion_bind.Motions, target: motion_bind.Target, strength: anytype, opt: motion_bind.Options) MotionError!motion_bind.Handle {
        const source = try n.motionSource(target);
        const lanes = motion_bind.Lanes.from(strength).forKind(source.kind, source.lanes) orelse return error.InvalidValue;
        return n.startBound(bank, target, .{ .kind = source.kind, .shape = .punch, .from = source.lanes, .to = lanes, .opt = opt });
    }

    /// A punch around an explicit rest value. Use it when the punch can be retriggered while one runs: `punch` would take
    /// the mid-punch value as the rest value and the property would settle there.
    pub fn punchFrom(n: NodeHandle, bank: *motion_bind.Motions, target: motion_bind.Target, rest: anytype, strength: anytype, opt: motion_bind.Options) MotionError!motion_bind.Handle {
        const source = try n.motionSource(target);
        const base = motion_bind.Lanes.from(rest).forKind(source.kind, source.lanes) orelse return error.InvalidValue;
        const lanes = motion_bind.Lanes.from(strength).forKind(source.kind, source.lanes) orelse return error.InvalidValue;
        return n.startBound(bank, target, .{ .kind = source.kind, .shape = .punch, .from = base, .to = lanes, .opt = opt });
    }

    /// A shake around the current value (see `Spec.shake`).
    pub fn shake(n: NodeHandle, bank: *motion_bind.Motions, target: motion_bind.Target, strength: anytype, opt: motion_bind.Options) MotionError!motion_bind.Handle {
        const source = try n.motionSource(target);
        const lanes = motion_bind.Lanes.from(strength).forKind(source.kind, source.lanes) orelse return error.InvalidValue;
        return n.startBound(bank, target, .{ .kind = source.kind, .shape = .shake, .from = source.lanes, .to = lanes, .opt = opt });
    }

    fn startBound(n: NodeHandle, bank: *motion_bind.Motions, target: motion_bind.Target, spec: motion_bind.motion_module.motions.Spec) MotionError!motion_bind.Handle {
        // The value the motion ends on must be one the property accepts, or its last frame would be dropped silently.
        // A punch or shake ends on its rest value; an incremental tween's end moves with the loop.
        try n.screen.runtime.checkMotionValue(n.id, target, spec.from);
        if (spec.shape == .tween and spec.opt.loop_type != .incremental) try n.screen.runtime.checkMotionValue(n.id, target, spec.to);
        const handle = try bank.start(spec);
        n.bindMotion(bank, handle, target) catch |err| {
            _ = bank.cancel(handle);
            return err;
        };
        return handle;
    }

    pub fn setDynamicPaint(n: NodeHandle, hint: schema.DynamicPaint) tree.Error!void {
        try n.screen.runtime.setDynamicPaint(n.id, hint);
    }

    pub fn setPositionOffset(n: NodeHandle, offset: [2]f32) tree.Error!void {
        try n.screen.runtime.setPositionOffset(n.id, offset);
    }

    /// See `Tree.setRects`.
    pub fn setRects(n: NodeHandle, items: []const draw.RectFill) tree.Error!void {
        try n.screen.runtime.setRects(n.id, items);
    }
};

pub fn TypedNode(comptime properties: []const schema.Property, comptime StateEnums: type) type {
    return struct {
        screen: *Screen,
        id: Id,
        const Self = @This();
        pub const States = StateEnums;

        pub fn set(n: Self, comptime prop: schema.Property, value: PropertyType(prop)) tree.Error!void {
            comptime if (std.mem.indexOfScalar(schema.Property, properties, prop) == null)
                @compileError("node has no '" ++ @tagName(prop) ++ "' setter");
            try n.screen.node(n.id).set(prop, value);
        }

        pub fn setTexture(n: Self, id: draw.TextureId) tree.Error!void {
            comptime if (std.mem.indexOfScalar(schema.Property, properties, .tex) == null)
                @compileError("node has no 'tex' setter");
            try n.screen.node(n.id).setTexture(id);
        }

        /// Copies the builder output into retained node storage.
        pub fn setRich(n: Self, value: rich.Attributed) tree.Error!void {
            try n.screen.node(n.id).setRich(value);
        }

        /// Reserves storage for a changing label and its optional arguments.
        pub fn reserveText(n: Self, storage_bytes: usize, argument_bytes: ?usize) tree.Error!void {
            try n.screen.node(n.id).reserveText(storage_bytes, argument_bytes);
        }

        /// Selects a text engine class by index, independently of the node's storage budget.
        pub fn reserveTextInClass(n: Self, storage_bytes: usize, argument_bytes: ?usize, class: usize) tree.Error!void {
            try n.screen.node(n.id).reserveTextInClass(storage_bytes, argument_bytes, class);
        }

        /// Copies the argument table and its strings into retained storage for a rich template.
        pub fn setTextArgs(n: Self, args: ?*const rich.Arguments) tree.Error!void {
            try n.screen.node(n.id).setTextArgs(args);
        }

        /// `setTextArgs` for a plural key: `form` is the CLDR category index the count selected (see `NodeHandle.setTextArgsForm`).
        pub fn setTextArgsForm(n: Self, args: ?*const rich.Arguments, form: u8) tree.Error!void {
            try n.screen.node(n.id).setTextArgsForm(args, form);
        }

        pub fn setState(n: Self, comptime category: []const u8, state: @field(States, category)) tree.Error!void {
            try n.screen.node(n.id).setState(if (comptime schema.eql(category, "none")) "" else category, @tagName(state));
        }

        pub fn setPaintTransform(n: Self, transform: tree.PaintTransform) tree.Error!void {
            try n.screen.node(n.id).setPaintTransform(transform);
        }

        pub fn setDynamicPaint(n: Self, hint: schema.DynamicPaint) tree.Error!void {
            try n.screen.node(n.id).setDynamicPaint(hint);
        }

        pub fn setPositionOffset(n: Self, offset: [2]f32) tree.Error!void {
            try n.screen.node(n.id).setPositionOffset(offset);
        }
    };
}
