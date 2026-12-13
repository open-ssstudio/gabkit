//! Bakes the clips of each document (docs/ui-stack.md, "Clips"): checks every rule of the format, resolves marks, expands
//! `uses` and `stagger`, turns node paths into instance indices and appends the flat records to the model.
const std = @import("std");
const schema = @import("schema.zig");
const zon = @import("zon.zig");
const uib = @import("uib.zig");
const bake = @import("bake.zig");
const motion = @import("gk_motion");
const Hash = @import("gk_hash").XxHash3;
const Tree = @import("tree.zig").Tree;
const material_bake = @import("material_bake.zig");
const material_layout = @import("material_layout.zig");
const Allocator = std.mem.Allocator;

/// How deep `uses` may nest below a clip.
const max_use_depth = 4;

/// Documents GabKit ships. Their clips can be used by any document as `"Name/clip"`. A project document with the same
/// name wins, so a game can fork one. They are references only and never become documents of the model.
const builtin_libraries = [_]struct { name: []const u8, file: []const u8, source: [:0]const u8 }{
    .{ .name = "GkMotion", .file = "GkMotion.ui.zon (built in)", .source = @embedFile("lib/GkMotion.ui.zon") },
};

/// The source of the clip library GabKit ships under `name` (`"GkMotion"`), or null: the document a `uses` entry such as
/// `"GkMotion/pop_in"` reads when the project has no document of that name.
pub fn builtinLibrary(name: []const u8) ?[:0]const u8 {
    for (builtin_libraries) |lib| if (eql(lib.name, name)) return lib.source;
    return null;
}

/// The clips, marks and curves a `uses` entry reads: the document's own, or those of a library document.
const Origin = struct {
    source: schema.Document,
    marks: []const ?Marks,
    curve_base: u32,
};

/// A library document some clip uses, checked once per bake. `ok` is false after a problem, which was reported then.
const Lib = struct { origin: Origin, ok: bool };

const Libs = std.StringHashMapUnmanaged(*Lib);

/// A used clip and where its marks and curves come from.
const Target = struct { origin: Origin, index: usize, library: bool };

const eql = schema.eql;

/// The baked clip arrays, filled document by document.
const Output = struct {
    clips: std.ArrayList(uib.Clip) = .empty,
    tracks: std.ArrayList(uib.Track) = .empty,
    blocks: std.ArrayList(uib.Block) = .empty,
    keys: std.ArrayList(uib.ClipKey) = .empty,
    pivots: std.ArrayList(uib.Pivot) = .empty,
    curves: std.ArrayList(uib.Curve) = .empty,
    curve_keys: std.ArrayList(motion.Key) = .empty,
};

/// Checks and bakes the clips, events and curves of `inputs` (sorted like `docs`) into `model`. Problems go to `diag`; the
/// records of a document with a problem are left out, so the caller fails the bake.
/// `layouts` are the game shaders' layouts, which `.material` tracks are checked against.
pub fn run(gpa: Allocator, diag: *zon.Diagnostics, inputs: []const bake.Input, docs: []uib.Document, model: *uib.Model, palette: bake.Palette, layouts: []const material_layout.Layout) !void {
    var out: Output = .{};
    const a = diag.arena;
    var libs: Libs = .empty;
    defer libs.deinit(gpa);
    var instances: usize = 0;
    for (inputs, docs, 0..) |input, *doc, i| {
        doc.first_clip = @intCast(out.clips.items.len);
        const source = input.document;
        if (source.clips.len == 0 and source.events.len == 0 and source.curves.len == 0) continue;
        var d: Doc = .{
            .gpa = gpa,
            .a = a,
            .diag = diag,
            .file = input.path,
            .source = source,
            .palette = palette,
            .o = .{ .source = source, .marks = &.{}, .curve_base = @intCast(out.curves.items.len) },
            .out = &out,
            .inputs = inputs,
            .libs = &libs,
            .layouts = layouts,
        };
        const before = diag.messages.items.len;
        try d.checkAll();
        if (diag.messages.items.len != before) continue;
        if (source.clips.len != 0) {
            instances += uib.countInstances(gpa, model.*, @intCast(i), null) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try d.problem(".clips", "cannot instantiate the document to resolve clip node paths: {s}", .{@errorName(err)});
                continue;
            };
            if (instances > uib.clipInstanceBudget(model.*)) {
                try d.problem(".clips", "the documents with clips instantiate {d} nodes in all, more than the {d} a loader accepts", .{ instances, uib.clipInstanceBudget(model.*) });
                continue;
            }
        }
        var t = Tree.initDocument(gpa, model.*, @intCast(i), null, null) catch |err| {
            if (err == error.OutOfMemory) return err;
            try d.problem(".clips", "cannot instantiate the document to resolve clip node paths: {s}", .{@errorName(err)});
            continue;
        };
        defer t.deinit();
        d.tree = &t;
        // A clip that other clips use may name nodes below its `on` node. It is also a clip of its own, playable from
        // the root, only when every path resolves from there; otherwise it is left out without an error.
        const ids = try a.alloc(?u32, source.clips.len);
        var names: std.ArrayList([]const u8) = .empty;
        for (source.clips, ids, 0..) |clip, *id, ci| {
            if (d.isUsed(ci)) {
                var scratch: Expansion = .{};
                d.quiet = true;
                d.unresolved = false;
                try d.expand(&scratch, clip, ci, "", 0, null);
                d.quiet = false;
                if (d.unresolved) {
                    id.* = null;
                    continue;
                }
            }
            id.* = @intCast(names.items.len);
            try names.append(a, clip.name);
        }
        d.ids = ids;
        for (source.clips, ids) |clip, id| if (id != null) try d.bakeClip(clip, doc.first_clip, &out);
        if (diag.messages.items.len != before) continue;
        doc.clip_names = names.items;
        doc.events = source.events;
    }
    model.clips = out.clips.items;
    model.tracks = out.tracks.items;
    model.blocks = out.blocks.items;
    model.clip_keys = out.keys.items;
    model.pivots = out.pivots.items;
    model.curves = out.curves.items;
    model.curve_keys = out.curve_keys.items;
}

const Marks = std.StringHashMapUnmanaged(f32);

/// One expanded block, before tracks are grouped.
const Item = struct {
    node: u32,
    target: schema.ClipTarget,
    /// `Track.param`: a `.material` track's offset and lanes, zero otherwise.
    param: u32 = 0,
    block: uib.Block,
    /// The source tween's `from` was left out.
    open_from: bool,
    /// Expansion order, which breaks ties when sorting.
    order: u32,
    /// Where to report a problem, and what to call the block.
    field: []const u8,
    label: []const u8,
};

const KeyItem = struct { key: uib.ClipKey, order: u32 };

/// The expansion of one top-level clip.
const Expansion = struct {
    items: std.ArrayList(Item) = .empty,
    keys: std.ArrayList(KeyItem) = .empty,
    pivots: std.ArrayList(PivotItem) = .empty,

    const PivotItem = struct { pivot: uib.Pivot, field: []const u8 };
};

const Doc = struct {
    gpa: Allocator,
    a: Allocator,
    diag: *zon.Diagnostics,
    file: []const u8,
    source: schema.Document,
    palette: bake.Palette,
    /// What `uses` read from: this document, or a library document while one of its clips is checked or expanded.
    o: Origin,
    out: *Output,
    inputs: []const bake.Input,
    libs: *Libs,
    /// Checking or expanding a clip of a library document: it cannot use clips of other documents.
    in_library: bool = false,
    layouts: []const material_layout.Layout,
    tree: *const Tree = undefined,
    /// Each source clip's id among the document's playable clips, or null for a clip only other clips use.
    ids: []const ?u32 = &.{},
    /// Expanding to test whether a clip resolves from the root: problems are not reported.
    quiet: bool = false,
    /// Set when a node path did not resolve or a node did not fit its target.
    unresolved: bool = false,

    fn problem(d: *Doc, field: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        if (d.quiet) return;
        // A list item may not be marked; the list itself is.
        const at = d.diag.locate(d.file, field, field[0 .. std.mem.indexOfScalar(u8, field, '[') orelse field.len]);
        try d.diag.add("{s}:{d}:{d}: {s}: " ++ fmt, .{ d.file, at.line, at.column, field } ++ args);
    }

    fn clipField(d: *Doc, clip: schema.Clip, comptime rest: []const u8, args: anytype) Allocator.Error![]const u8 {
        const base = try zon.mapField(d.a, ".clips", clip.name);
        return std.fmt.allocPrint(d.a, "{s}" ++ rest, .{base} ++ args);
    }

    /// Every rule of the document's clips on their own, and the curves baked.
    fn checkAll(d: *Doc) Allocator.Error!void {
        const source = d.o.source;
        try d.checkNames();
        try d.bakeCurves(d.out);
        const marks = try d.a.alloc(?Marks, source.clips.len);
        for (source.clips, marks) |clip, *m| m.* = try d.resolveMarks(clip);
        d.o.marks = marks;
        for (source.clips) |clip| try d.checkClip(clip);
        try d.checkUses();
    }

    /// The library document `name`: a project document, else one GabKit ships. Checked on first use, then shared.
    fn loadLib(d: *Doc, name: []const u8) Allocator.Error!?*Lib {
        if (d.libs.get(name)) |lib| return lib;
        var file: []const u8 = undefined;
        var source: ?schema.Document = null;
        var builtin = false;
        for (d.inputs) |input| if (eql(input.document.name, name)) {
            file = input.path;
            source = input.document;
            break;
        };
        if (source == null) for (builtin_libraries) |shipped| if (eql(shipped.name, name)) {
            file = shipped.file;
            builtin = true;
            source = zon.parse(d.gpa, file, shipped.source, d.diag) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseZon => null,
            };
            if (source == null) return null;
            break;
        };
        const document = source orelse return null;
        const lib = try d.a.create(Lib);
        var ld: Doc = .{
            .gpa = d.gpa,
            .a = d.a,
            .diag = d.diag,
            .file = file,
            .source = document,
            .palette = d.palette,
            .o = .{ .source = document, .marks = &.{}, .curve_base = @intCast(d.out.curves.items.len) },
            .out = d.out,
            .inputs = d.inputs,
            .libs = d.libs,
            .layouts = d.layouts,
            .in_library = true,
        };
        const before = d.diag.messages.items.len;
        try ld.checkAll();
        const ok = d.diag.messages.items.len == before;
        // A project document reports its own problems when the loop reaches it.
        if (!builtin) d.diag.messages.shrinkRetainingCapacity(before);
        lib.* = .{ .origin = ld.o, .ok = ok };
        try d.libs.put(d.gpa, name, lib);
        return lib;
    }

    /// The clip a use names: one of this document, or `"Doc/clip"` of a library document. Null after reporting why not.
    fn useTarget(d: *Doc, name: []const u8, field: []const u8, label: []const u8) Allocator.Error!?Target {
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse {
            const index = d.clipIndex(name) orelse {
                try d.problem(field, "{s}: no clip '{s}' in this document", .{ label, name });
                return null;
            };
            return .{ .origin = d.o, .index = index, .library = d.in_library };
        };
        if (d.in_library) {
            try d.problem(field, "{s}: a library clip cannot use '{s}' of another document", .{ label, name });
            return null;
        }
        const lib = try d.loadLib(name[0..slash]) orelse {
            try d.problem(field, "{s}: no document '{s}' for '{s}' (a project document or a GabKit library)", .{ label, name[0..slash], name });
            return null;
        };
        if (!lib.ok) {
            try d.problem(field, "{s}: document '{s}' has problems of its own, reported for it", .{ label, name[0..slash] });
            return null;
        }
        for (lib.origin.source.clips, 0..) |clip, index| {
            if (eql(clip.name, name[slash + 1 ..])) return .{ .origin = lib.origin, .index = index, .library = true };
        }
        try d.problem(field, "{s}: document '{s}' has no clip '{s}'", .{ label, name[0..slash], name[slash + 1 ..] });
        return null;
    }

    fn isUsed(d: *const Doc, ci: usize) bool {
        for (d.source.clips) |clip| for (clip.uses) |use| if (eql(use.clip, d.source.clips[ci].name)) return true;
        return false;
    }

    fn clipIndex(d: *const Doc, name: []const u8) ?usize {
        for (d.o.source.clips, 0..) |clip, i| if (eql(clip.name, name)) return i;
        return null;
    }

    fn curveIndex(d: *const Doc, name: []const u8) ?usize {
        for (d.o.source.curves, 0..) |curve, i| if (eql(curve.name, name)) return i;
        return null;
    }

    fn eventIndex(d: *const Doc, name: []const u8) ?usize {
        for (d.o.source.events, 0..) |event, i| if (eql(event, name)) return i;
        return null;
    }

    /// Event, curve and clip names, and the clip references `then` and `reduced`.
    fn checkNames(d: *Doc) !void {
        for (d.source.events, 0..) |event, i| {
            const field = try std.fmt.allocPrint(d.a, ".events[{d}]", .{i});
            if (!schema.validString(event, false)) try d.problem(field, "invalid event name '{s}'", .{event});
            for (d.source.events[0..i]) |prev| if (eql(prev, event)) try d.problem(field, "duplicate event '{s}'", .{event});
        }
        for (d.source.curves) |curve| {
            if (!schema.validString(curve.name, false)) try d.problem(".curves", "invalid curve name '{s}'", .{curve.name});
        }
        for (d.source.clips) |clip| {
            const field = try zon.mapField(d.a, ".clips", clip.name);
            if (!schema.validString(clip.name, false) or std.mem.indexOfScalar(u8, clip.name, '/') != null)
                try d.problem(field, "invalid clip name '{s}' (a '/' is how a use names a clip of another document)", .{clip.name});
            if (!(std.math.isFinite(clip.length) and clip.length > 0))
                try d.problem(try d.clipField(clip, ".length", .{}), "clip '{s}': the length must be a positive number of seconds", .{clip.name});
            if (clip.then) |then| {
                const then_field = try d.clipField(clip, ".then", .{});
                if (clip.loop) try d.problem(then_field, "clip '{s}' loops, so it has no then", .{clip.name});
                if (d.clipIndex(then) == null) try d.problem(then_field, "clip '{s}': then names no clip '{s}' of this document", .{ clip.name, then });
                if (eql(then, clip.name)) try d.problem(then_field, "clip '{s}' cannot be its own then; use .loop = true", .{clip.name});
            }
            if (clip.reduced) |reduced| {
                const reduced_field = try d.clipField(clip, ".reduced", .{});
                if (d.clipIndex(reduced)) |r| {
                    if (r == d.clipIndex(clip.name).?) try d.problem(reduced_field, "clip '{s}' cannot be its own reduced variant", .{clip.name});
                    if (d.source.clips[r].reduced != null)
                        try d.problem(reduced_field, "clip '{s}': its reduced variant '{s}' has a reduced variant of its own", .{ clip.name, reduced });
                } else try d.problem(reduced_field, "clip '{s}': reduced names no clip '{s}' of this document", .{ clip.name, reduced });
            }
        }
    }

    fn bakeCurves(d: *Doc, out: *Output) !void {
        for (d.o.source.curves) |curve| {
            const field = try zon.mapField(d.a, ".curves", curve.name);
            (motion.Curve{ .keys = curve.keys }).validate() catch
                try d.problem(field, "curve '{s}' needs at least one key, finite numbers and strictly increasing times", .{curve.name});
            try out.curves.append(d.a, .{ .keys = .{ .start = @intCast(out.curve_keys.items.len), .len = @intCast(curve.keys.len) } });
            try out.curve_keys.appendSlice(d.a, curve.keys);
        }
    }

    /// The clip's marks in seconds, or null after reporting an unknown mark or a cycle.
    fn resolveMarks(d: *Doc, clip: schema.Clip) !?Marks {
        const marks_field = try d.clipField(clip, ".marks", .{});
        var marks: Marks = .empty;
        for (clip.marks) |mark| {
            const field = try zon.mapField(d.a, marks_field, mark.name);
            if (!schema.validString(mark.name, false)) try d.problem(field, "clip '{s}': invalid mark name", .{clip.name});
            // Follow the chain of marks down to a plain number; a chain longer than the list loops.
            var at = mark.at;
            var total: f32 = 0;
            var steps: usize = 0;
            while (at.mark.len != 0) : (steps += 1) {
                if (steps == clip.marks.len) {
                    try d.problem(field, "clip '{s}': mark '{s}' is defined through itself", .{ clip.name, mark.name });
                    return null;
                }
                total += at.offset;
                at = for (clip.marks) |m| {
                    if (eql(m.name, at.mark)) break m.at;
                } else {
                    try d.problem(field, "clip '{s}': no mark '{s}'", .{ clip.name, at.mark });
                    return null;
                };
            }
            total += at.offset;
            if (!std.math.isFinite(total)) {
                try d.problem(field, "clip '{s}': mark '{s}' is not a finite number of seconds", .{ clip.name, mark.name });
                return null;
            }
            try marks.put(d.a, mark.name, total);
        }
        return marks;
    }

    /// Seconds from the start of `clip`, or null after reporting an unknown mark.
    fn time(d: *Doc, clip_index: usize, at: schema.ClipTime, field: []const u8, label: []const u8) !?f32 {
        const marks = d.o.marks[clip_index] orelse return null;
        if (!std.math.isFinite(at.offset)) {
            try d.problem(field, "{s}: the time must be a finite number of seconds", .{label});
            return null;
        }
        if (at.mark.len == 0) return at.offset;
        const base = marks.get(at.mark) orelse {
            try d.problem(field, "{s}: no mark '{s}' in clip '{s}'", .{ label, at.mark, d.o.source.clips[clip_index].name });
            return null;
        };
        if (!std.math.isFinite(base + at.offset)) {
            try d.problem(field, "{s}: the time must be a finite number of seconds", .{label});
            return null;
        }
        return base + at.offset;
    }

    /// The rules a clip follows on its own: times inside its length, blocks that fit their target, tweens that do not
    /// overlap, known curves, events and clips.
    fn checkClip(d: *Doc, clip: schema.Clip) !void {
        const ci = d.clipIndex(clip.name).?;
        for (clip.pivots) |pivot| {
            const field = try zon.mapField(d.a, try d.clipField(clip, ".pivots", .{}), pivot.node);
            if (!schema.nodePath(pivot.node)) try d.problem(field, "clip '{s}': invalid node path '{s}'", .{ clip.name, pivot.node });
            if (!std.math.isFinite(pivot.pivot[0]) or !std.math.isFinite(pivot.pivot[1]))
                try d.problem(field, "clip '{s}': the pivot of '{s}' must be finite", .{ clip.name, pivot.node });
        }
        for (clip.tracks, 0..) |track, ti| {
            const track_field = try d.clipField(clip, ".tracks[{d}]", .{ti});
            const track_label = try std.fmt.allocPrint(d.a, "clip '{s}', track '{s}' .{s}", .{ clip.name, track.node, try targetName(d.a, track) });
            if (!schema.nodePath(track.node)) try d.problem(track_field, "{s}: invalid node path", .{track_label});
            if (track.blocks.len == 0) try d.problem(track_field, "{s}: a track needs at least one block", .{track_label});
            for (clip.tracks[0..ti]) |prev| if (eql(prev.node, track.node) and prev.target == track.target and eql(prev.param, track.param))
                try d.problem(track_field, "{s}: the clip already has this track; put the blocks in one track", .{track_label});
            for (track.blocks, 0..) |block, bi| {
                const field = try std.fmt.allocPrint(d.a, "{s}.blocks[{d}]", .{ track_field, bi });
                const label = try std.fmt.allocPrint(d.a, "{s}, block {d}", .{ track_label, bi });
                try d.checkBlock(ci, clip, track.target, block, field, label);
            }
        }
        for (clip.uses, 0..) |use, ui| {
            const field = try d.clipField(clip, ".uses[{d}].clip", .{ui});
            const label = try std.fmt.allocPrint(d.a, "clip '{s}', use {d} of '{s}'", .{ clip.name, ui, use.clip });
            const start = try d.time(ci, use.at, field, label) orelse continue;
            for (use.on) |path| if (!schema.nodePath(path)) try d.problem(field, "{s}: invalid node path '{s}'", .{ label, path });
            if (!(std.math.isFinite(use.stagger) and use.stagger >= 0)) {
                try d.problem(field, "{s}: stagger must be a non-negative number of seconds", .{label});
                continue;
            }
            if (use.stagger != 0 and use.on.len < 2) try d.problem(field, "{s}: stagger needs a list of nodes", .{label});
            // A library clip that uses another document's clip is refused where a use reaches it (`expand`), not here.
            if (d.in_library and std.mem.indexOfScalar(u8, use.clip, '/') != null) continue;
            const target = try d.useTarget(use.clip, field, label) orelse continue;
            const used = target.origin.source.clips[target.index];
            if (used.loop) try d.problem(field, "{s}: a looping clip cannot be used by another clip", .{label});
            if (used.then) |then| try d.problem(field, "{s}: a use drops then, so '{s}' (then '{s}') cannot be used; use both clips, or chain them in the clip that uses them", .{ label, use.clip, then });
            const last = start + @as(f32, @floatFromInt(use.on.len - 1)) * use.stagger;
            if (start < 0 or last + used.length > clip.length + tolerance)
                try d.problem(field, "{s}: runs from {d} to {d} s, outside the clip's 0 to {d} s", .{ label, start, last + used.length, clip.length });
        }
        for (clip.keys, 0..) |key, ki| {
            const field = try d.clipField(clip, ".keys[{d}].event", .{ki});
            const label = try std.fmt.allocPrint(d.a, "clip '{s}', key {d}", .{ clip.name, ki });
            if (d.eventIndex(key.event) == null) try d.problem(field, "{s}: no event '{s}' in .events", .{ label, key.event });
            if (key.burst) |burst| if (!schema.nodePath(burst)) try d.problem(field, "{s}: invalid burst node path '{s}'", .{ label, burst });
            const at = try d.time(ci, key.at, field, label) orelse continue;
            if (at < 0 or at > clip.length) try d.problem(field, "{s}: at {d} s, outside the clip's 0 to {d} s", .{ label, at, clip.length });
        }
    }

    /// Checks one block against its clip and target.
    fn checkBlock(d: *Doc, ci: usize, clip: schema.Clip, target: schema.ClipTarget, block: schema.ClipBlock, field: []const u8, label: []const u8) !void {
        const start = try d.time(ci, block.at, field, label) orelse return;
        const dur = block.dur orelse 0;
        if (block.dur) |given| if (!(std.math.isFinite(given) and given > 0)) {
            return d.problem(field, "{s}: dur must be a positive number of seconds; leave it out for a step", .{label});
        };
        if (start < 0 or start + dur > clip.length)
            try d.problem(field, "{s}: runs from {d} to {d} s, outside the clip's 0 to {d} s", .{ label, start, start + dur, clip.length });
        const kind = target.valueKind();
        switch (block.shape) {
            .tween => |tween| {
                if (block.dur == null and (tween.from != null or tween.ease != .linear or tween.curve.len != 0))
                    try d.problem(field, "{s}: a step (no dur) takes no from, ease or curve", .{label});
                if (kind == .boolean and block.dur != null) try d.problem(field, "{s}: .{s} takes step blocks only (leave out dur)", .{ label, @tagName(target) });
                if (tween.ease == .unset or tween.ease == .custom_curve or std.enums.tagName(motion.Ease, tween.ease) == null)
                    try d.problem(field, "{s}: expected a named ease other than unset and custom_curve", .{label});
                if (tween.curve.len != 0) {
                    if (tween.ease != .linear) try d.problem(field, "{s}: a block takes an ease or a curve, not both", .{label});
                    if (d.curveIndex(tween.curve) == null) try d.problem(field, "{s}: no curve '{s}' in .curves", .{ label, tween.curve });
                }
                if (tween.from) |from| try d.checkValue(target, from, field, label, "from");
                try d.checkValue(target, tween.to, field, label, "to");
            },
            inline .ring, .shake, .wobble => |osc, tag| {
                // A material parameter's value is checked against its type once the node is known (`expand`).
                if (target == .material) {
                    if (block.dur == null) try d.problem(field, "{s}: a .{s} block needs dur", .{ label, @tagName(tag) });
                    if (!finite(osc.amount)) try d.problem(field, "{s}: the amount must be finite", .{label});
                    if (!(std.math.isFinite(osc.hz) and osc.hz > 0)) try d.problem(field, "{s}: hz must be above 0", .{label});
                    if (tag == .ring and !(std.math.isFinite(osc.decay) and osc.decay > 0)) try d.problem(field, "{s}: decay must be above 0", .{label});
                    return;
                }
                if (kind == .color) return d.problem(field, "{s}: .{s} takes tween blocks only", .{ label, @tagName(target) });
                if (kind == .boolean) return d.problem(field, "{s}: .{s} takes step blocks only", .{ label, @tagName(target) });
                if (block.dur == null) try d.problem(field, "{s}: a .{s} block needs dur", .{ label, @tagName(tag) });
                if (osc.amount != kind) {
                    try d.problem(field, "{s}: the amount must be a {s} for .{s}", .{ label, @tagName(kind), @tagName(target) });
                } else if (!finite(osc.amount)) try d.problem(field, "{s}: the amount must be finite", .{label});
                if (!(std.math.isFinite(osc.hz) and osc.hz > 0)) try d.problem(field, "{s}: hz must be above 0", .{label});
                if (tag == .ring and !(std.math.isFinite(osc.decay) and osc.decay > 0)) try d.problem(field, "{s}: decay must be above 0", .{label});
            },
        }
    }

    fn checkValue(d: *Doc, target: schema.ClipTarget, v: schema.ClipValue, field: []const u8, label: []const u8, comptime which: []const u8) !void {
        const kind = target.valueKind();
        if (target == .material) return if (!finite(v)) d.problem(field, "{s}: " ++ which ++ " must be finite", .{label});
        if (v != kind) return d.problem(field, "{s}: " ++ which ++ " must be a {s} for .{s}", .{ label, @tagName(kind), @tagName(target) });
        if (!finite(v)) return d.problem(field, "{s}: " ++ which ++ " must be finite", .{label});
        switch (v) {
            .color => |c| if (d.color(c) == null) try d.problem(field, "{s}: " ++ which ++ " '{s}' is not #RRGGBB, #RRGGBBAA or a palette token", .{ label, c }),
            .number => |n| switch (target) {
                .alpha => if (n < 0 or n > 255) try d.problem(field, "{s}: " ++ which ++ " alpha must be 0 to 255", .{label}),
                .squash => if (!(n > 0)) try d.problem(field, "{s}: " ++ which ++ " squash must be above 0", .{label}),
                .w, .h => if (n < 0) try d.problem(field, "{s}: " ++ which ++ " size must not be negative", .{label}),
                else => {},
            },
            else => {},
        }
    }

    /// `uses` form no cycle and nest at most `max_use_depth` deep.
    fn checkUses(d: *Doc) !void {
        var chain: std.ArrayList(usize) = .empty;
        defer chain.deinit(d.gpa);
        for (d.source.clips, 0..) |_, ci| {
            if (!try d.walkUses(ci, &chain)) return;
        }
    }

    fn walkUses(d: *Doc, ci: usize, chain: *std.ArrayList(usize)) !bool {
        try chain.append(d.gpa, ci);
        defer _ = chain.pop();
        const clip = d.source.clips[ci];
        for (clip.uses, 0..) |use, ui| {
            const used = d.clipIndex(use.clip) orelse continue;
            const field = try d.clipField(clip, ".uses[{d}].clip", .{ui});
            if (std.mem.indexOfScalar(usize, chain.items, used) != null) {
                try d.problem(field, "clip '{s}' uses '{s}', which uses it again", .{ clip.name, use.clip });
                return false;
            }
            if (chain.items.len > max_use_depth) {
                try d.problem(field, "clip '{s}': uses nest deeper than {d} (through '{s}')", .{ d.source.clips[chain.items[0]].name, max_use_depth, use.clip });
                return false;
            }
            if (!try d.walkUses(used, chain)) return false;
        }
        return true;
    }

    fn color(d: *Doc, s: []const u8) ?[4]f32 {
        return material_bake.color(d.palette, s);
    }

    /// The lanes of a checked value; a material parameter's (`member`) as its type takes them, or null when it does not fit.
    fn lanes(d: *Doc, v: schema.ClipValue, member: ?material_layout.Member) ?[4]f32 {
        if (member) |m| return material_bake.floats(m.kind.lanes(), v, d.palette);
        return switch (v) {
            .number => |n| .{ n, 0, 0, 0 },
            .pair => |p| .{ p[0], p[1], 0, 0 },
            .color => |c| d.color(c).?,
            .boolean => |b| .{ @floatFromInt(@intFromBool(b)), 0, 0, 0 },
            .numbers => unreachable,
        };
    }

    /// Expands `clip` with its uses, resolves its node paths and appends its records.
    fn bakeClip(d: *Doc, clip: schema.Clip, first_clip: u32, out: *Output) !void {
        var x: Expansion = .{};
        const ci = d.clipIndex(clip.name).?;
        try d.expand(&x, clip, ci, "", 0, null);
        const Less = struct {
            fn item(_: void, l: Item, r: Item) bool {
                if (l.node != r.node) return l.node < r.node;
                if (l.target != r.target) return @intFromEnum(l.target) < @intFromEnum(r.target);
                if (l.param != r.param) return @as(u16, @truncate(l.param)) < @as(u16, @truncate(r.param));
                if (l.block.start != r.block.start) return l.block.start < r.block.start;
                return l.order < r.order;
            }
            fn key(_: void, l: KeyItem, r: KeyItem) bool {
                return if (l.key.time != r.key.time) l.key.time < r.key.time else l.order < r.order;
            }
            fn pivot(_: void, l: Expansion.PivotItem, r: Expansion.PivotItem) bool {
                return l.pivot.node < r.pivot.node;
            }
        };
        std.mem.sort(Item, x.items.items, {}, Less.item);
        std.mem.sort(KeyItem, x.keys.items, {}, Less.key);
        std.mem.sort(Expansion.PivotItem, x.pivots.items, {}, Less.pivot);

        var record: uib.Clip = .{
            .length = clip.length,
            .loop = clip.loop,
            .then = try d.reference(clip, clip.then, first_clip, ".then"),
            .reduced = try d.reference(clip, clip.reduced, first_clip, ".reduced"),
            .tracks = .{ .start = @intCast(out.tracks.items.len) },
            .keys = .{ .start = @intCast(out.keys.items.len), .len = @intCast(x.keys.items.len) },
            .pivots = .{ .start = @intCast(out.pivots.items.len) },
        };
        var i: usize = 0;
        const items = x.items.items;
        while (i < items.len) {
            var j = i + 1;
            while (j < items.len and items[j].node == items[i].node and items[j].target == items[i].target and items[j].param == items[i].param) j += 1;
            try d.checkChannels(items, i, clip);
            const group = items[i..j];
            var previous: ?*const Item = null;
            for (group) |*item| {
                if (item.block.kind != .tween) continue;
                if (previous) |prev| {
                    const end = prev.block.start + prev.block.duration;
                    if (item.block.start == prev.block.start) {
                        try d.problem(item.field, "{s}: starts at {d}s like the tween of {s}; a track plays one tween at a time: " ++
                            "drop a step at that time and give the tween its value as `from`, or start one of them later", .{ item.label, item.block.start, prev.label });
                    } else if (item.block.start < end)
                        try d.problem(item.field, "{s}: starts at {d}s, before the tween of {s} ends at {d}s; a track plays one tween " ++
                            "at a time: start it at {d} or later, or shorten the other", .{ item.label, item.block.start, prev.label, end, end });
                    if (item.open_from) item.block.from = prev.block.to;
                } else if (item.open_from) item.block.capture = true;
                previous = item;
            }
            try out.tracks.append(d.a, .{
                .node = items[i].node,
                .target = items[i].target,
                .param = items[i].param,
                .blocks = .{ .start = @intCast(out.blocks.items.len), .len = @intCast(group.len) },
            });
            for (group) |item| try out.blocks.append(d.a, item.block);
            record.tracks.len += 1;
            i = j;
        }
        for (x.keys.items) |k| try out.keys.append(d.a, k.key);
        for (x.pivots.items, 0..) |p, k| {
            if (k != 0 and x.pivots.items[k - 1].pivot.node == p.pivot.node) {
                if (!std.meta.eql(x.pivots.items[k - 1].pivot.pivot, p.pivot.pivot))
                    try d.problem(p.field, "clip '{s}': two different pivots for the same node", .{clip.name});
                continue;
            }
            try out.pivots.append(d.a, p.pivot);
            record.pivots.len += 1;
        }
        try out.clips.append(d.a, record);
    }

    /// The model index of the clip `name` names, which must be playable on its own.
    fn reference(d: *Doc, clip: schema.Clip, name: ?[]const u8, first_clip: u32, comptime field: []const u8) !u32 {
        const id = d.ids[d.clipIndex(name orelse return uib.no_index).?] orelse {
            try d.problem(try d.clipField(clip, field, .{}), "clip '{s}': '{s}' does not play on its own (a node path of it resolves only below the nodes it is used on)", .{ clip.name, name.? });
            return uib.no_index;
        };
        return first_clip + id;
    }

    /// Reports a node whose tracks write one value twice, such as `.scale` and `.scale_x`. `items[from]` starts a track,
    /// and earlier tracks of the same node come before it.
    fn checkChannels(d: *Doc, items: []const Item, from: usize, clip: schema.Clip) !void {
        const here = items[from];
        var k = from;
        while (k > 0 and items[k - 1].node == here.node) {
            k -= 1;
            const other = items[k];
            if (other.target == here.target and other.param == here.param) continue;
            const clash = if (other.target == .material and here.target == .material) blk: {
                const a = uib.MaterialParam.of(other.param).?;
                const b = uib.MaterialParam.of(here.param).?;
                break :blk a.offset < b.offset + 4 * @as(u32, b.lanes) and b.offset < a.offset + 4 * @as(u32, a.lanes);
            } else other.target.channels() & here.target.channels() != 0;
            if (clash) {
                try d.problem(here.field, "clip '{s}': {s} and {s} write the same value of one node", .{ clip.name, here.label, other.label });
                return;
            }
        }
    }

    /// Appends the blocks, keys and pivots of `clip` played on the node at `prefix`, `shift` seconds into the top clip.
    /// `via` is the top-level use being expanded, which is where a problem inside the used clip is reported.
    fn expand(d: *Doc, x: *Expansion, clip: schema.Clip, ci: usize, prefix: []const u8, shift: f32, via: ?Via) !void {
        const top = d.source.clips[if (via) |v| v.clip else ci];
        for (clip.pivots) |pivot| {
            const path = try join(d.a, prefix, pivot.node);
            const field = if (via) |v| v.field else try zon.mapField(d.a, try d.clipField(clip, ".pivots", .{}), pivot.node);
            const node = try d.resolve(path, field, top.name) orelse continue;
            try x.pivots.append(d.a, .{ .pivot = .{ .node = node, .pivot = pivot.pivot }, .field = field });
        }
        for (clip.tracks, 0..) |track, ti| {
            const path = try join(d.a, prefix, track.node);
            const track_field = try d.clipField(clip, ".tracks[{d}]", .{ti});
            const field = if (via) |v| v.field else track_field;
            const label = if (via != null)
                try std.fmt.allocPrint(d.a, "clip '{s}', use of '{s}' on '{s}', track '{s}' .{s}", .{ top.name, clip.name, prefix, track.node, try targetName(d.a, track) })
            else
                try std.fmt.allocPrint(d.a, "clip '{s}', track '{s}' .{s}", .{ clip.name, track.node, try targetName(d.a, track) });
            const node = try d.resolve(path, field, top.name) orelse continue;
            if (!try d.fits(node, track.target, field, label)) continue;
            var member: ?material_layout.Member = null;
            var param: u32 = 0;
            if (track.target == .material) {
                member = try d.materialParam(node, track.param, field, label) orelse continue;
                param = uib.materialParam(member.?.offset, member.?.kind.lanes());
            }
            for (track.blocks, 0..) |block, bi| {
                const block_label = try std.fmt.allocPrint(d.a, "{s}, block {d}", .{ label, bi });
                const block_field = if (via) |v| v.field else try std.fmt.allocPrint(d.a, "{s}.blocks[{d}]", .{ track_field, bi });
                const local = (try d.time(ci, block.at, block_field, block_label)).?;
                var baked: uib.Block = .{
                    .kind = undefined,
                    .start = shift + local,
                    .duration = block.dur orelse 0,
                    .from = @splat(0),
                    .to = @splat(0),
                    .ease = .unset,
                    .curve = uib.no_index,
                    .capture = false,
                    .hz = 0,
                    .decay = 0,
                    .seed = 0,
                    .fade = .none,
                };
                var open_from = false;
                const values: []const ?schema.ClipValue = switch (block.shape) {
                    .tween => |tween| &.{ tween.to, tween.from },
                    inline else => |osc| &.{osc.amount},
                };
                const misfit = if (member) |m| for (values) |maybe| {
                    const v = maybe orelse continue;
                    if (d.lanes(v, m) == null) break m;
                } else null else null;
                if (misfit) |m| {
                    try d.problem(block_field, "{s}: expected a {s}", .{ block_label, material_bake.kindText(m.kind) });
                    continue;
                }
                switch (block.shape) {
                    .tween => |tween| {
                        baked.kind = .tween;
                        baked.to = d.lanes(tween.to, member).?;
                        if (tween.from) |from| baked.from = d.lanes(from, member).? else if (block.dur != null) {
                            open_from = true;
                        } else baked.from = baked.to;
                        if (tween.curve.len != 0) {
                            baked.ease = .custom_curve;
                            baked.curve = d.o.curve_base + @as(u32, @intCast(d.curveIndex(tween.curve).?));
                        } else baked.ease = tween.ease;
                    },
                    .ring => |ring| {
                        baked.kind = .ring;
                        baked.to = d.lanes(ring.amount, member).?;
                        baked.hz = ring.hz;
                        baked.decay = ring.decay;
                    },
                    .shake => |shake| {
                        baked.kind = .shake;
                        baked.to = d.lanes(shake.amount, member).?;
                        baked.hz = shake.hz;
                        baked.seed = shake.seed orelse seed(top.name, clip.name, path, track.target, bi);
                    },
                    .wobble => |wobble| {
                        baked.kind = .wobble;
                        baked.to = d.lanes(wobble.amount, member).?;
                        baked.hz = wobble.hz;
                        baked.fade = wobble.fade;
                    },
                }
                // A use is checked with `tolerance`, so its shifted blocks may round a little past the top clip's end.
                if (baked.start > top.length and baked.start <= top.length + tolerance) baked.start = top.length;
                if (baked.start + baked.duration > top.length) baked.duration = @max(0, @min(baked.duration, top.length - baked.start));
                while (baked.start + baked.duration > top.length and baked.duration > 0)
                    baked.duration = std.math.nextAfter(f32, baked.duration, 0);
                if (block.dur != null and baked.duration == 0)
                    try d.problem(block_field, "{s}: starts at the clip's end, so it has no time to run", .{block_label});
                if (!(baked.start >= 0 and baked.start + baked.duration <= top.length))
                    try d.problem(block_field, "{s}: ends after the clip's {d} s", .{ block_label, top.length });
                try x.items.append(d.a, .{
                    .node = node,
                    .target = track.target,
                    .param = param,
                    .block = baked,
                    .open_from = open_from,
                    .order = @intCast(x.items.items.len),
                    .field = block_field,
                    .label = block_label,
                });
            }
        }
        if (d.in_library and clip.keys.len != 0)
            try d.problem(via.?.field, "clip '{s}': library clip '{s}' has keys, which a use of another document cannot carry", .{ top.name, clip.name });
        for (if (d.in_library) clip.keys[0..0] else clip.keys) |key| {
            const field = if (via) |v| v.field else try d.clipField(clip, ".keys[{d}].event", .{x.keys.items.len});
            const at = @min(shift + (try d.time(ci, key.at, field, "key")).?, top.length);
            const burst = if (key.burst) |path| blk: {
                const node = try d.resolve(try join(d.a, prefix, path), field, top.name) orelse continue;
                const particles = d.tree.nodes[node].p.particles;
                if (particles == null or particles.?.play) {
                    d.unresolved = true;
                    try d.problem(field, "clip '{s}': burst node '{s}' needs .particles with .play = false", .{ top.name, path });
                    continue;
                }
                break :blk node;
            } else uib.no_index;
            try x.keys.append(d.a, .{ .key = .{ .time = at, .event = @intCast(d.eventIndex(key.event).?), .burst = burst, .sound = key.sound, .haptic = key.haptic }, .order = @intCast(x.keys.items.len) });
        }
        for (clip.uses, 0..) |use, ui| {
            const field = if (via) |v| v.field else try d.clipField(clip, ".uses[{d}].clip", .{ui});
            const start = shift + (try d.time(ci, use.at, field, "use")).?;
            const target = try d.useTarget(use.clip, field, "use") orelse {
                d.unresolved = true;
                continue;
            };
            const outer: Origin = d.o;
            const was_library = d.in_library;
            d.o = target.origin;
            d.in_library = target.library;
            defer {
                d.o = outer;
                d.in_library = was_library;
            }
            for (use.on, 0..) |on, row| {
                const next_via: Via = via orelse .{ .clip = ci, .field = field };
                try d.expand(x, target.origin.source.clips[target.index], target.index, try join(d.a, prefix, on), start + @as(f32, @floatFromInt(row)) * use.stagger, next_via);
            }
        }
    }

    const Via = struct { clip: usize, field: []const u8 };

    fn resolve(d: *Doc, path: []const u8, field: []const u8, clip: []const u8) !?u32 {
        const id = d.tree.find(path) orelse {
            d.unresolved = true;
            try d.problem(field, "clip '{s}': no node '{s}' in this document", .{ clip, path });
            return null;
        };
        return d.tree.slot(id).?;
    }

    /// The member a `.material` track on `node` animates, or null after reporting why there is none.
    fn materialParam(d: *Doc, node: u32, name: []const u8, field: []const u8, label: []const u8) !?material_layout.Member {
        const material = d.tree.nodes[node].material;
        if (material == 0) {
            d.unresolved = true;
            try d.problem(field, "{s}: the node has no .material", .{label});
            return null;
        }
        const preset = d.tree.model.materials[material - 1];
        const shader = material_bake.find(d.layouts, preset.shader) orelse return null;
        if (material_bake.unsettable(shader.layout, name, true)) |why| {
            d.unresolved = true;
            try d.problem(field, "{s}: shader '{s}', parameter '{s}': {s}", .{ label, preset.shader, name, why });
            return null;
        }
        return shader.layout.member(name).?;
    }

    /// Whether the node has what the target writes.
    fn fits(d: *Doc, node: u32, target: schema.ClipTarget, field: []const u8, label: []const u8) !bool {
        const message = target.missing(d.tree.nodes[node].p) orelse return true;
        d.unresolved = true;
        try d.problem(field, "{s}: {s}", .{ label, message });
        return false;
    }
};

/// Shake seeds left out of the source: the same clip, used clip, node path, target and block always shake the same way.
fn seed(clip: []const u8, used: []const u8, path: []const u8, target: schema.ClipTarget, block: usize) u32 {
    var h: u64 = Hash.hash(0, clip);
    h = Hash.hash(h, used);
    h = Hash.hash(h, path);
    h = Hash.hash(h, @tagName(target));
    h = Hash.hash(h, std.mem.asBytes(&@as(u32, @intCast(block))));
    const out: u32 = @truncate(h ^ (h >> 32));
    return if (out == 0) 1 else out;
}

fn finite(v: schema.ClipValue) bool {
    return switch (v) {
        .number => |n| std.math.isFinite(n),
        .pair => |p| std.math.isFinite(p[0]) and std.math.isFinite(p[1]),
        .numbers => |list| for (list) |n| {
            if (!std.math.isFinite(n)) break false;
        } else true,
        .color, .boolean => true,
    };
}

/// A track's target as the source writes it: `offset`, or `material.NAME`.
fn targetName(a: Allocator, track: schema.ClipTrack) Allocator.Error![]const u8 {
    if (track.target == .material) return std.fmt.allocPrint(a, "material.{s}", .{track.param});
    return @tagName(track.target);
}

fn join(a: Allocator, prefix: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0) return path;
    if (path.len == 0) return prefix;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, path });
}

/// Room for rounding in the times of a use, whose blocks are clamped to the clip once shifted.
const tolerance: f32 = 1e-4;
