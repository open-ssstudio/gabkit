//! UI hot reload for desktop development builds (docs/ui-stack.md "Hot reload").
//!
//! `HotReload` bakes a directory of `.ui.zon` sources in-process, polls the inputs of that bake (sources, their
//! directories, palette, font map, referenced textures) by mtime and size, and on a change rebakes and swaps every
//! registered `Screen` in place, carrying over what can be matched by node path. A failed bake keeps the running
//! project and reports once. Nothing here is referenced by the runtime: a build that never names `HotReload` does not
//! compile it, and the host gates the helper behind its `ui_hot_reload` option.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bake = @import("bake.zig");
const bindings = @import("bindings.zig");
const fonts = @import("fonts.zig");
const host = @import("host.zig");
const schema = @import("schema.zig");
const tree = @import("tree.zig");
const uib = @import("uib.zig");
const zon = @import("zon.zig");

const log = std.log.scoped(.ui_reload);

/// The constants the generated `--emit-zig` bindings were compiled with.
pub const Bindings = struct { content_hash: u64, structure_hash: u64 };

pub const Options = struct {
    /// Directory of the `.ui.zon` sources, what `ui-bake` takes. Relative to the working directory, like every path here.
    dir: []const u8,
    palette: ?[]const u8 = null,
    /// Only watched: the baked blob does not depend on it, but the text engine's styles do (`Report.fonts_changed`).
    font_map: ?[]const u8 = null,
    rich_names: bake.RichNames = .{},
    /// Set it when the game uses typed bindings; see `Report.bindings_stale`.
    bindings: ?Bindings = null,
    /// Seconds of `update` time between two looks at the files.
    poll_interval: f32 = 1.0,
};

pub const Report = struct {
    /// Counts up from 1 with each swap.
    generation: u32 = 0,
    bake_ns: u64 = 0,
    swap_ns: u64 = 0,
    /// Selections, runtime writes, paint transforms, offsets and text arguments applied to the new tree.
    carried: u32 = 0,
    /// Carry-over records with no taker: the node is gone or no longer accepts the value.
    dropped: u32 = 0,
    /// Runtime items (`addItem`) are not carried: re-add them in the callback.
    items_dropped: u32 = 0,
    /// The generated bindings would differ: node ordinals, setters or state enums changed.
    structure_changed: bool = false,
    /// Typed bindings compiled into the game no longer match: rebuild. Path-based handles keep working.
    bindings_stale: bool = false,
    /// The font map changed: styles the text engine already has are not rebuilt, restart to apply it.
    fonts_changed: bool = false,
    /// A referenced texture file changed: reload it on the GPU. Sizes read by the bake are already new.
    textures_changed: bool = false,
};

/// Called after the screen was swapped and its state carried over. Re-bind node ids, re-apply `reserve*` capacities,
/// runtime items, runtime textures and `setDynamicPaint`, and push dynamic data. The old tree is gone.
pub const Callback = *const fn (userdata: ?*anyopaque, screen: *host.Screen, report: *const Report) anyerror!void;

pub const Outcome = enum {
    /// Nothing to do this call.
    idle,
    /// Inputs were touched but the baked blob is identical.
    unchanged,
    reloaded,
    /// The bake or the swap failed; the old project keeps running. `diagnostic` has the text.
    failed,
};

const Stamp = struct { mtime: i96, size: u64 };
const Kind = enum { source, dir, texture, palette, font_map };
const Watched = struct { path: []u8, kind: Kind, stamp: ?Stamp = null };

const Generation = struct {
    bytes: []align(8) u8,
    project: host.Project,

    fn deinit(g: *Generation, gpa: Allocator) void {
        g.project.deinit();
        gpa.free(g.bytes);
    }
};

const Entry = struct {
    screen: *host.Screen,
    name: []u8,
    options: host.Options,
    callback: ?Callback,
    userdata: ?*anyopaque,
};

const Baked = struct {
    gen: Generation,
    watch: []Watched,
    structure: u64,
    /// `gen` and `watch` moved to the HotReload.
    taken: bool = false,

    fn deinit(b: *Baked, gpa: Allocator) void {
        if (b.taken) return;
        b.gen.deinit(gpa);
        freeWatch(gpa, b.watch);
    }
};

pub const HotReload = struct {
    gpa: Allocator,
    io: Io,
    dir: []u8,
    palette: ?[]u8,
    font_map: ?[]u8,
    rich_names: bake.RichNames,
    compiled: ?Bindings,
    poll_interval: f32,
    gen: Generation,
    ready: bool = false,
    /// What the generated bindings of the current project hash to; 0 without `Options.bindings`.
    structure: u64 = 0,
    bindings_stale: bool = false,
    watch: []Watched,
    entries: std.ArrayList(Entry) = .empty,
    since_poll: f32 = 0,
    /// Report of the last swap.
    report: Report = .{},
    last_error: ?[]u8 = null,

    /// Bakes the sources now, so the running project matches the disk. A failure prints its diagnostics to `diagnostics`.
    pub fn init(gpa: Allocator, io: Io, options: Options, diagnostics: *Io.Writer) !HotReload {
        var h: HotReload = .{
            .gpa = gpa,
            .io = io,
            .dir = try gpa.dupe(u8, options.dir),
            .palette = null,
            .font_map = null,
            .rich_names = options.rich_names,
            .compiled = options.bindings,
            .poll_interval = options.poll_interval,
            .gen = undefined,
            .watch = &.{},
        };
        errdefer gpa.free(h.dir);
        if (options.palette) |p| h.palette = try gpa.dupe(u8, p);
        errdefer if (h.palette) |p| gpa.free(p);
        if (options.font_map) |p| h.font_map = try gpa.dupe(u8, p);
        errdefer if (h.font_map) |p| gpa.free(p);
        var msg: Io.Writer.Allocating = .init(gpa);
        defer msg.deinit();
        var baked = h.bakeSource(&msg.writer) catch |err| {
            if (err != error.Failed) msg.writer.print("{s}\n", .{@errorName(err)}) catch {};
            diagnostics.writeAll(msg.written()) catch {};
            return if (err == error.Failed) error.BakeFailed else err;
        };
        errdefer baked.deinit(gpa);
        h.adopt(&baked);
        h.setBindingState(h.structure);
        return h;
    }

    pub fn deinit(h: *HotReload) void {
        h.gen.deinit(h.gpa);
        freeWatch(h.gpa, h.watch);
        for (h.entries.items) |e| h.gpa.free(e.name);
        h.entries.deinit(h.gpa);
        if (h.last_error) |m| h.gpa.free(m);
        if (h.palette) |p| h.gpa.free(p);
        if (h.font_map) |p| h.gpa.free(p);
        h.gpa.free(h.dir);
        h.* = undefined;
    }

    /// The current project. Create screens from it; do not keep its model past the next swap.
    pub fn project(h: *const HotReload) *const host.Project {
        return &h.gen.project;
    }

    /// Text of the last failed attempt, or null when the running project is the latest successful bake. Shown once in the
    /// log; keep showing it as an overlay until it clears.
    pub fn diagnostic(h: *const HotReload) ?[]const u8 {
        return h.last_error;
    }

    /// Registers a screen created from `project()` as document `name` with `options`. The address must stay stable.
    /// Register right after creating it: state selections made before are not remembered.
    /// A swap replaces `screen.*` in place, so pointers held elsewhere (the agent's screen list) stay valid.
    pub fn add(h: *HotReload, screen: *host.Screen, name: []const u8, options: host.Options, callback: ?Callback, userdata: ?*anyopaque) Allocator.Error!void {
        const owned = try h.gpa.dupe(u8, name);
        errdefer h.gpa.free(owned);
        try h.entries.append(h.gpa, .{ .screen = screen, .name = owned, .options = options, .callback = callback, .userdata = userdata });
        screen.runtime.remember = true;
    }

    pub fn remove(h: *HotReload, screen: *host.Screen) void {
        for (h.entries.items, 0..) |e, i| if (e.screen == screen) {
            h.gpa.free(e.name);
            _ = h.entries.orderedRemove(i);
            return;
        };
    }

    /// Call once per frame with the frame time. Looks at the files at most once per `poll_interval`; allocation-free
    /// while nothing changed.
    pub fn update(h: *HotReload, dt: f32) Outcome {
        h.since_poll += dt;
        if (h.since_poll < h.poll_interval) return .idle;
        h.since_poll = 0;
        return h.check();
    }

    /// Looks at the files now.
    pub fn check(h: *HotReload) Outcome {
        var touched: [std.enums.values(Kind).len]bool = @splat(false);
        var any = false;
        for (h.watch) |*w| {
            const now = stat(h.io, w.path);
            if (std.meta.eql(now, w.stamp)) continue;
            w.stamp = now;
            touched[@intFromEnum(w.kind)] = true;
            any = true;
        }
        if (!any) return .idle;
        return h.rebuild(touched[@intFromEnum(Kind.font_map)], touched[@intFromEnum(Kind.texture)]);
    }

    fn rebuild(h: *HotReload, fonts_changed: bool, textures_changed: bool) Outcome {
        var msg: Io.Writer.Allocating = .init(h.gpa);
        defer msg.deinit();
        return h.tryRebuild(fonts_changed, textures_changed, &msg.writer) catch |err| {
            if (err != error.Failed) msg.writer.print("{s}\n", .{@errorName(err)}) catch {};
            const text = h.gpa.dupe(u8, msg.written()) catch {
                log.warn("{s}: reload failed: {s}", .{ h.dir, @errorName(err) });
                return .failed;
            };
            if (h.last_error) |old| h.gpa.free(old);
            h.last_error = text;
            log.warn("{s}: reload failed, the previous UI keeps running:\n{s}", .{ h.dir, text });
            return .failed;
        };
    }

    fn tryRebuild(h: *HotReload, fonts_changed: bool, textures_changed: bool, msg: *Io.Writer) !Outcome {
        const clock = Io.Clock.awake;
        const start = Io.Timestamp.now(h.io, clock);
        var baked = try h.bakeSource(msg);
        defer baked.deinit(h.gpa);
        try h.checkStyles(baked.gen.project.model, msg);
        const baked_at = Io.Timestamp.now(h.io, clock);
        if (std.mem.eql(u8, baked.gen.bytes, h.gen.bytes)) {
            h.replaceWatch(&baked);
            h.clearError();
            return .unchanged;
        }
        const structure_changed = h.compiled != null and baked.structure != h.structure;
        var report: Report = .{
            .generation = h.report.generation +% 1,
            .bake_ns = @intCast(start.durationTo(baked_at).toNanoseconds()),
            .structure_changed = structure_changed,
            .fonts_changed = fonts_changed,
            .textures_changed = textures_changed,
        };
        report.bindings_stale = if (h.compiled) |c| baked.structure != c.structure_hash else false;
        try h.swap(&baked, &report, msg);
        report.swap_ns = @intCast(baked_at.durationTo(Io.Timestamp.now(h.io, clock)).toNanoseconds());
        h.adopt(&baked);
        h.clearError();
        h.report = report;
        h.bindings_stale = report.bindings_stale;
        if (report.bindings_stale) log.warn("{s}: structure changed: rebuild needed for typed bindings", .{h.dir});
        if (fonts_changed) log.warn("{s}: font map changed: restart to apply it to the text engine", .{h.dir});
        for (h.entries.items) |e| if (e.callback) |callback| callback(e.userdata, e.screen, &h.report) catch |err| {
            log.warn("{s}: reload callback for '{s}' failed: {s}", .{ h.dir, e.name, @errorName(err) });
        };
        return .reloaded;
    }

    fn clearError(h: *HotReload) void {
        if (h.last_error) |m| h.gpa.free(m);
        h.last_error = null;
    }

    fn setBindingState(h: *HotReload, structure: u64) void {
        const c = h.compiled orelse return;
        h.bindings_stale = structure != c.structure_hash;
        if (h.bindings_stale) log.warn("{s}: sources no longer match the compiled typed bindings: rebuild", .{h.dir});
    }

    /// Takes the generation, the structure and the watch list out of `b`. The old generation must have no trees left.
    fn adopt(h: *HotReload, b: *Baked) void {
        if (h.ready) h.gen.deinit(h.gpa);
        h.ready = true;
        h.gen = b.gen;
        h.structure = b.structure;
        h.replaceWatch(b);
        b.taken = true;
    }

    /// Stamps of paths watched before carry over (`check` already refreshed them); new paths are stamped now.
    fn replaceWatch(h: *HotReload, b: *Baked) void {
        for (b.watch) |*w| {
            const known = for (h.watch) |old| {
                if (std.mem.eql(u8, old.path, w.path)) break old.stamp;
            } else null;
            w.stamp = if (known) |stamp| stamp else stat(h.io, w.path);
        }
        freeWatch(h.gpa, h.watch);
        h.watch = b.watch;
        b.watch = &.{};
    }

    /// The bake `ui-bake` runs, then the checks a swap needs. Diagnostics go to `msg` and the error is `Failed`.
    fn bakeSource(h: *HotReload, msg: *Io.Writer) !Baked {
        const gpa = h.gpa;
        const cwd = Io.Dir.cwd();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
        var palette: bake.Palette = .{};
        if (h.palette) |path| {
            if (cwd.readFileAlloc(h.io, path, gpa, .limited(16 << 20))) |source| {
                defer gpa.free(source);
                palette = try bake.readPalette(&diag, path, source);
            } else |err| {
                if (err == error.OutOfMemory) return err;
                try diag.add("{s}: {s}", .{ path, @errorName(err) });
            }
        }
        var dir = cwd.openDir(h.io, h.dir, .{ .iterate = true }) catch |err| {
            try msg.print("{s}: {s}\n", .{ h.dir, @errorName(err) });
            return error.Failed;
        };
        defer dir.close(h.io);
        const inputs = bake.readDir(gpa, &diag, h.io, dir, false) catch |err| {
            if (err == error.OutOfMemory) return err;
            try msg.print("{s}: {s}\n", .{ h.dir, @errorName(err) });
            return error.Failed;
        };
        const model = bake.buildWithRichNames(gpa, &diag, h.io, dir, inputs, palette, h.rich_names) catch |err| {
            if (err == error.OutOfMemory) return err;
            for (diag.messages.items) |m| try msg.print("{s}\n", .{m});
            try msg.print("bake failed: {d} problem(s)\n", .{diag.messages.items.len});
            return error.Failed;
        };
        const bytes = uib.write(gpa, model) catch |err| {
            if (err == error.OutOfMemory) return err;
            try msg.print("{s}: cannot encode the baked model: {s}\n", .{ h.dir, @errorName(err) });
            return error.Failed;
        };
        errdefer gpa.free(bytes);
        var loaded = host.Project.load(gpa, bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            try msg.print("{s}: baked model failed binary validation: {s}\n", .{ h.dir, @errorName(err) });
            return error.Failed;
        };
        errdefer loaded.deinit();
        const structure: u64 = if (h.compiled != null) try bindings.structureHash(gpa, model) else 0;
        if (h.compiled) |c| if (structure == c.structure_hash) {
            loaded.content_hash = c.content_hash;
        };
        const watch = try h.watchList(inputs, model);
        return .{ .gen = .{ .bytes = bytes, .project = loaded }, .watch = watch, .structure = structure };
    }

    fn watchList(h: *HotReload, inputs: []const bake.Input, model: uib.Model) ![]Watched {
        const gpa = h.gpa;
        var list: std.ArrayList(Watched) = .empty;
        errdefer freeWatchList(gpa, &list);
        try appendWatch(gpa, &list, try gpa.dupe(u8, h.dir), .dir);
        for (inputs) |input| {
            if (std.fs.path.dirname(input.path)) |sub| try appendWatch(gpa, &list, try std.fs.path.join(gpa, &.{ h.dir, sub }), .dir);
            try appendWatch(gpa, &list, try std.fs.path.join(gpa, &.{ h.dir, input.path }), .source);
        }
        for (model.textures) |t| try appendWatch(gpa, &list, try std.fs.path.join(gpa, &.{ h.dir, t.path }), .texture);
        if (h.palette) |p| try appendWatch(gpa, &list, try gpa.dupe(u8, p), .palette);
        if (h.font_map) |p| try appendWatch(gpa, &list, try gpa.dupe(u8, p), .font_map);
        return list.toOwnedSlice(gpa);
    }

    /// An engine that lacks a style the new sources use would fail at the first frame: refuse the reload instead.
    fn checkStyles(h: *HotReload, model: uib.Model, msg: *Io.Writer) !void {
        if (h.entries.items.len == 0) return;
        var names = try fonts.collectStyleNames(h.gpa, model);
        defer names.deinit(h.gpa);
        var missing = false;
        for (h.entries.items, 0..) |e, i| {
            const engine = e.options.engine orelse continue;
            for (h.entries.items[0..i]) |earlier| {
                if (earlier.options.engine) |other| if (other.ptr == engine.ptr) break;
            } else for (names.keys()) |name| {
                _ = engine.style(name) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    try msg.print("text style \"{s}\" is not in the text engine: rebuild the game (and font catalog) to add it\n", .{name});
                    missing = true;
                };
            }
        }
        if (missing) return error.Failed;
    }

    /// Creates every screen from the new project, carries state over, then replaces the old ones. All or nothing.
    fn swap(h: *HotReload, baked: *Baked, report: *Report, msg: *Io.Writer) !void {
        const gpa = h.gpa;
        const news = try gpa.alloc(host.Screen, h.entries.items.len);
        defer gpa.free(news);
        var made: usize = 0;
        errdefer for (news[0..made]) |*s| s.deinit();
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(gpa);
        for (h.entries.items) |e| {
            const old = e.screen;
            var s = baked.gen.project.create(old.runtime.a, e.name, e.options) catch |err| {
                if (err == error.OutOfMemory) return err;
                try msg.print("screen \"{s}\" cannot be created from the new sources: {s}\n", .{ e.name, @errorName(err) });
                return error.Failed;
            };
            errdefer s.deinit();
            s.view = old.view;
            s.runtime.remember = true;
            try carry(&old.runtime, &s.runtime, gpa, &scratch, report);
            news[made] = s;
            made += 1;
        }
        for (h.entries.items, news) |e, s| {
            e.screen.deinit();
            e.screen.* = s;
        }
    }
};

/// Applies what the old tree learned at runtime to a fresh tree of the same document, matching nodes by path:
/// state selections (last write wins), runtime property writes including text, paint transforms, position offsets and
/// text arguments. Transitions started by the replay are finished at once.
fn carry(old: *const tree.Tree, new: *tree.Tree, gpa: Allocator, scratch: *std.ArrayList(u8), report: *Report) tree.Error!void {
    for (old.selections.items) |sel| {
        const id = new.find(try pathOf(old, sel.node, scratch, gpa)) orelse {
            report.dropped += 1;
            continue;
        };
        new.setState(id, sel.category, sel.name) catch |err| {
            if (err == error.OutOfMemory) return err;
            report.dropped += 1;
            continue;
        };
        report.carried += 1;
    }
    for (old.nodes[0..old.static_count], 0..) |*n, index| {
        const paint = !schema.equal(n.paint, tree.PaintTransform{});
        const moved = n.position_offset[0] != 0 or n.position_offset[1] != 0;
        const args = if (n.text_args) |a| for (a.table) |entry| {
            if (entry != null) break true;
        } else false else false;
        if (n.written == 0 and !paint and !moved and !args) continue;
        const id = new.find(try pathOf(old, @intCast(index), scratch, gpa)) orelse {
            report.dropped += @popCount(n.written) + @intFromBool(paint) + @intFromBool(moved) + @intFromBool(args);
            continue;
        };
        for (std.enums.values(schema.Property)) |prop| {
            if (n.written & (@as(u64, 1) << @intFromEnum(prop)) == 0) continue;
            const value = schema.property(n.p, prop) orelse {
                report.dropped += 1;
                continue;
            };
            new.setCarried(id, prop, value) catch |err| {
                if (err == error.OutOfMemory) return err;
                report.dropped += 1;
                continue;
            };
            report.carried += 1;
        }
        if (args) {
            if (new.setTextArgs(id, &n.text_args.?.table)) report.carried += 1 else |err| {
                if (err == error.OutOfMemory) return err;
                report.dropped += 1;
            }
        }
        if (paint) {
            if (new.setPaintTransform(id, n.paint)) report.carried += 1 else |err| {
                if (err == error.OutOfMemory) return err;
                report.dropped += 1;
            }
        }
        if (moved) {
            if (new.setPositionOffset(id, n.position_offset)) report.carried += 1 else |err| {
                if (err == error.OutOfMemory) return err;
                report.dropped += 1;
            }
        }
    }
    for (old.nodes[old.static_count..]) |n| {
        if (n.item_root != null and old.nodes[n.parent.?].item_root == null) report.items_dropped += 1;
    }
    _ = new.finishTransitions(null);
    if (old.language.len != 0 or old.localize != null) new.setLocale(old.language, old.localize);
}

/// Slash-joined names from below the root, the form `Tree.find` takes. Valid until the next call.
fn pathOf(t: *const tree.Tree, index: tree.Index, buf: *std.ArrayList(u8), gpa: Allocator) Allocator.Error![]const u8 {
    var chain: [257]tree.Index = undefined;
    var depth: usize = 0;
    var at = index;
    while (t.nodes[at].parent) |parent| : (at = parent) {
        chain[depth] = at;
        depth += 1;
    }
    buf.clearRetainingCapacity();
    while (depth > 0) {
        depth -= 1;
        if (buf.items.len != 0) try buf.append(gpa, '/');
        try buf.appendSlice(gpa, t.nodes[chain[depth]].p.name);
    }
    return buf.items;
}

fn stat(io: Io, path: []const u8) ?Stamp {
    const s = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .mtime = s.mtime.nanoseconds, .size = s.size };
}

fn appendWatch(gpa: Allocator, list: *std.ArrayList(Watched), owned: []u8, kind: Kind) Allocator.Error!void {
    errdefer gpa.free(owned);
    for (list.items) |w| if (std.mem.eql(u8, w.path, owned)) {
        gpa.free(owned);
        return;
    };
    try list.append(gpa, .{ .path = owned, .kind = kind });
}

fn freeWatchList(gpa: Allocator, list: *std.ArrayList(Watched)) void {
    for (list.items) |w| gpa.free(w.path);
    list.deinit(gpa);
}

fn freeWatch(gpa: Allocator, watch: []Watched) void {
    for (watch) |w| gpa.free(w.path);
    gpa.free(watch);
}

const testing = std.testing;
const text_api = @import("gk_ui_text_api");

const Fixture = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        testing.allocator.free(f.path);
        f.tmp.cleanup();
    }

    fn write(f: *Fixture, name: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn main(f: *Fixture, title: []const u8, w: u32, extra: []const u8) !void {
        const source = try std.fmt.allocPrint(testing.allocator,
            \\.{{
            \\    .kind = .screen,
            \\    .name = "Main",
            \\    .canvas = .{{ 200, 100 }},
            \\    .root = .{{
            \\        .name = "Root",
            \\        .children = .{{
            \\            .{{ .name = "Title", .size = .{{ .w = 100, .h = 20 }}, .text = .{{ .style = "ui", .str = "{s}" }} }},
            \\            .{{ .name = "Panel", .offset = .{{ 0, 30 }}, .size = .{{ .w = {d}, .h = 50 }} }},
            \\            {s}
            \\        }},
            \\    }},
            \\    .states = .{{
            \\        .mode = .{{
            \\            .dim = .{{.{{ "Panel", .alpha, 100 }}}},
            \\            .lit = .{{.{{ "Panel", .alpha, 255 }}}},
            \\        }},
            \\    }},
            \\}}
            \\
        , .{ title, w, extra });
        defer testing.allocator.free(source);
        try f.write("Main.ui.zon", source);
    }

    fn open(f: *Fixture, gpa: Allocator, extra: Options) !HotReload {
        var options = extra;
        options.dir = f.path;
        var sink: Io.Writer.Allocating = .init(testing.allocator);
        defer sink.deinit();
        return HotReload.init(gpa, testing.io, options, &sink.writer) catch |err| {
            std.debug.print("{s}", .{sink.written()});
            return err;
        };
    }
};

fn titleText(s: *host.Screen) []const u8 {
    return s.runtime.readNode(s.runtime.find("Title").?).?.p.text.?.str.literal;
}

fn width(s: *host.Screen, path: []const u8) !f32 {
    return (try s.read(s.runtime.find(path).?)).rect.w;
}

test "polling is allocation-free while nothing changes and reloads a text and size edit" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var h = try f.open(counting.allocator(), .{ .dir = "" });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);
    try testing.expectEqualStrings("Hello", titleText(&screen));
    try testing.expectEqual(@as(f32, 100), try width(&screen, "Panel"));

    const allocated = counting.allocated_bytes;
    const freed = counting.freed_bytes;
    for (0..200) |_| try testing.expectEqual(Outcome.idle, h.update(0.25));
    try testing.expectEqual(allocated, counting.allocated_bytes);
    try testing.expectEqual(freed, counting.freed_bytes);
    // Below the poll interval it does not even look at the disk.
    try f.main("Hello!", 100, "");
    try testing.expectEqual(Outcome.idle, h.update(0.5));

    try f.main("Greetings", 140, "");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expectEqualStrings("Greetings", titleText(&screen));
    try testing.expectEqual(@as(f32, 140), try width(&screen, "Panel"));
    try testing.expectEqual(@as(u32, 1), h.report.generation);
    try testing.expect(h.report.bake_ns > 0);
    try testing.expectEqual(Outcome.idle, h.check());
}

test "touching a file without changing the bake swaps nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var h = try f.open(testing.allocator, .{ .dir = "" });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);
    const identity = screen.runtime.identity;
    // The same model spelled with different bytes.
    try f.main("Hello", 100, " ");
    try testing.expectEqual(Outcome.unchanged, h.check());
    try testing.expectEqual(identity, screen.runtime.identity);
}

test "a bake error keeps the old project, is reported once, and the next good edit recovers" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var h = try f.open(testing.allocator, .{ .dir = "" });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);

    try f.main("Broken", 100, ".{ .name = \"Bad\", .instance = \"NoSuchComponent\" },");
    try testing.expectEqual(Outcome.failed, h.check());
    try testing.expect(std.mem.indexOf(u8, h.diagnostic().?, "NoSuchComponent") != null);
    try testing.expectEqualStrings("Hello", titleText(&screen));
    // The same broken files are not baked again.
    for (0..3) |_| try testing.expectEqual(Outcome.idle, h.check());

    try f.main("Fixed", 120, "");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expect(h.diagnostic() == null);
    try testing.expectEqualStrings("Fixed", titleText(&screen));
}

test "selected states, runtime text and scroll offsets survive when the path still exists" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var h = try f.open(testing.allocator, .{ .dir = "" });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);
    const rt = &screen.runtime;
    try rt.setState(0, "mode", "dim");
    try rt.set(rt.find("Title").?, .text, .{ .literal = "from the game" });
    try rt.set(rt.find("Title").?, .visible, false);
    try rt.setPositionOffset(rt.find("Panel").?, .{ 0, -7 });
    try rt.setPaintTransform(rt.find("Panel").?, .{ .dx = 3 });
    screen.setZoom(1.5);

    try f.main("Edited", 130, "");
    try testing.expectEqual(Outcome.reloaded, h.check());
    const now = &screen.runtime;
    try testing.expectEqualStrings("from the game", titleText(&screen));
    try testing.expectEqual(@as(u8, 100), now.readNode(now.find("Panel").?).?.p.alpha);
    try testing.expect(!now.readNode(now.find("Title").?).?.p.visible);
    try testing.expectEqual([2]f32{ 0, -7 }, now.readNode(now.find("Panel").?).?.position_offset);
    try testing.expectEqual(@as(f32, 3), now.readNode(now.find("Panel").?).?.paint.dx);
    try testing.expectEqual(@as(f32, 1.5), screen.view.zoom);
    // A source edit the game did not override still lands.
    try testing.expectEqual(@as(f32, 130), try width(&screen, "Panel"));
    try testing.expectEqual(@as(u32, 5), h.report.carried);
    try testing.expectEqual(@as(u32, 0), h.report.dropped);
    // The carried selection is remembered for the next reload.
    try f.main("Again", 131, "");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expectEqual(@as(u8, 100), screen.runtime.readNode(screen.runtime.find("Panel").?).?.p.alpha);
}

test "a removed node is dropped from the carry-over and counted" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, ".{ .name = \"Extra\", .size = .{ .w = 5, .h = 5 } },");
    var h = try f.open(testing.allocator, .{ .dir = "" });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);
    try screen.runtime.set(screen.runtime.find("Extra").?, .alpha, 9);
    try screen.runtime.set(screen.runtime.find("Title").?, .alpha, 77);

    try f.main("Hello", 100, "");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expect(screen.runtime.find("Extra") == null);
    try testing.expectEqual(@as(u8, 77), screen.runtime.readNode(screen.runtime.find("Title").?).?.p.alpha);
    try testing.expectEqual(@as(u32, 1), h.report.dropped);
    try testing.expectEqual(@as(u32, 1), h.report.carried);
}

test "a screen whose document disappeared fails the whole swap" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var h = try f.open(testing.allocator, .{ .dir = "" });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);
    try f.tmp.dir.deleteFile(testing.io, "Main.ui.zon");
    try f.write("Other.ui.zon", ".{ .kind = .screen, .name = \"Other\", .root = .{ .name = \"Root\" } }");
    try testing.expectEqual(Outcome.failed, h.check());
    try testing.expect(std.mem.indexOf(u8, h.diagnostic().?, "\"Main\"") != null);
    try testing.expectEqualStrings("Hello", titleText(&screen));
}

test "typed bindings go stale only when the generated structure changes" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var probe = try f.open(testing.allocator, .{ .dir = "" });
    const structure = try bindings.structureHash(testing.allocator, probe.project().model);
    probe.deinit();

    var h = try f.open(testing.allocator, .{ .dir = "", .bindings = .{ .content_hash = 0xabcd, .structure_hash = structure } });
    defer h.deinit();
    try testing.expect(!h.bindings_stale);
    try testing.expectEqual(@as(u64, 0xabcd), h.project().content_hash);
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);

    // Text and size edits keep the compiled bindings valid.
    try f.main("Changed text", 150, "");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expect(!h.report.bindings_stale and !h.report.structure_changed);
    try testing.expectEqual(@as(u64, 0xabcd), screen.content_hash);

    // A new node shifts ordinals: the layout still shows, through paths, and the bindings are flagged.
    try f.main("Changed text", 150, ".{ .name = \"Added\", .size = .{ .w = 5, .h = 5 } },");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expect(h.report.bindings_stale and h.report.structure_changed and h.bindings_stale);
    try testing.expect(screen.content_hash != 0xabcd);
    try testing.expectEqual(@as(f32, 5), try width(&screen, "Added"));
}

test "adding a source file, editing a texture and the font map are all noticed" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, ".{ .name = \"Pic\", .size = .{ .w = 8, .h = 8 }, .sprite = .{ .tex = \"pic.png\" } },");
    try f.write("pic.png", "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x18");
    try f.write("fonts.zon", ".{ .families = .{} }");
    const fonts_path = try std.fs.path.join(testing.allocator, &.{ f.path, "fonts.zon" });
    defer testing.allocator.free(fonts_path);
    var h = try f.open(testing.allocator, .{ .dir = "", .font_map = fonts_path });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);

    try f.write("pic.png", "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x40\x00\x00\x00\x18");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expect(h.report.textures_changed and !h.report.fonts_changed);

    try f.write("fonts.zon", ".{ .families = .{}, .fallbacks = .{} }");
    try testing.expectEqual(Outcome.unchanged, h.check());

    try f.write("Pop.ui.zon", ".{ .kind = .screen, .name = \"Pop\", .root = .{ .name = \"Root\" } }");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expect(h.project().model.documents.len == 2);
}

const FakeEngine = struct {
    known: []const []const u8,

    fn style(ptr: *anyopaque, name: []const u8) text_api.Error!text_api.StyleId {
        const self: *FakeEngine = @ptrCast(@alignCast(ptr));
        for (self.known, 0..) |k, i| if (std.mem.eql(u8, k, name)) return @intCast(i);
        return error.UnknownStyle;
    }
    fn layout(_: *anyopaque, _: *const text_api.Request) text_api.Error!text_api.Layout {
        return .{ .id = @enumFromInt(0), .metrics = .{ .w = 10, .h = 10, .baseline = 8, .lines = 1 } };
    }
    fn glyphs(_: *anyopaque, _: text_api.LayoutId) []const text_api.Glyph {
        return &.{};
    }
    fn release(_: *anyopaque, _: text_api.LayoutId) void {}
    fn atlasInfo(_: *anyopaque, _: u16) text_api.AtlasInfo {
        return .{ .w = 1, .h = 1, .mode = .sdf };
    }
    fn uploads(_: *anyopaque) []const text_api.Upload {
        return &.{};
    }

    fn options(self: *FakeEngine) host.Options {
        return .{ .pixels = .{ 200, 100 }, .engine = self.engine() };
    }

    fn engine(self: *FakeEngine) text_api.Engine {
        return .{ .ptr = self, .vtable = &.{ .style = style, .layout = layout, .glyphs = glyphs, .release = release, .atlasInfo = atlasInfo, .takeUploads = uploads } };
    }
};

test "a text style the engine lacks refuses the reload" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var h = try f.open(testing.allocator, .{ .dir = "" });
    defer h.deinit();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    try h.add(&screen, "Main", opts, null, null);

    try f.main("Hello", 100, ".{ .name = \"Big\", .text = .{ .style = \"huge\", .str = \"x\" } },");
    try testing.expectEqual(Outcome.failed, h.check());
    try testing.expect(std.mem.indexOf(u8, h.diagnostic().?, "\"huge\"") != null);
    fake.known = &.{ "ui", "huge" };
    try f.main("Hello", 100, ".{ .name = \"Big\", .text = .{ .style = \"huge\", .str = \"xy\" } },");
    try testing.expectEqual(Outcome.reloaded, h.check());
}

test "the callback runs after the swap with the report" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.main("Hello", 100, "");
    var h = try f.open(testing.allocator, .{ .dir = "" });
    defer h.deinit();
    var fake: FakeEngine = .{ .known = &.{"ui"} };
    const opts = fake.options();
    var screen = try h.project().create(testing.allocator, "Main", opts);
    defer screen.deinit();
    const Hook = struct {
        fn run(userdata: ?*anyopaque, s: *host.Screen, report: *const Report) anyerror!void {
            const seen: *[]const u8 = @ptrCast(@alignCast(userdata));
            seen.* = titleText(s);
            try testing.expectEqual(@as(u32, 1), report.generation);
        }
    };
    var seen: []const u8 = "";
    try h.add(&screen, "Main", opts, Hook.run, @ptrCast(&seen));
    try f.main("Later", 100, "");
    try testing.expectEqual(Outcome.reloaded, h.check());
    try testing.expectEqualStrings("Later", seen);
}
