//! Text FX hook: the renderer-neutral contract between the display-list emitter and a text effect.
//!
//! A rich-text span `<fx=name>` carries a catalog id on every glyph quad it covers (`RichGlyph.fx`). When a `Registry` is
//! set on a screen (`Options.text_fx`), the emitter calls the registered effect once per contiguous run of quads that
//! share an id, never once per glyph, and applies the `GlyphXform` the effect left on each quad. Unknown or unregistered
//! ids draw plain and are counted in `Stats`. See docs/ui-stack.md, "Text effects".
//!
//! Effects must be pure functions of `RunCtx` and their own parameters: the same clock gives the same output, and
//! nothing allocates. The built-in effects live in `gk_ui_fx` (`text_defaults.zig`) and use only this file.
const std = @import("std");
const text = @import("gk_ui_text_api");

/// The mutable transform of one glyph quad. An effect writes the run's slice; it starts as the identity.
/// Offsets are node-local canvas pixels, so the node's paint transform and rotation scale and turn them with the text.
/// Rotation is in radians (positive turns clockwise on screen) about the quad's centre.
pub const GlyphXform = struct {
    /// Read-only: the quad's index in the text, and its logical (codepoint) order. Quads of one codepoint's cluster,
    /// and the underline or strike rule drawn under it, share an `order` but not an `index`: key an effect that must
    /// treat them alike (a wave, a shake, a reveal) on `order`.
    index: u32 = 0,
    order: u32 = 0,
    /// Read-only: what the quad draws (a glyph, an icon, or an underline or strike rule).
    kind: text.GlyphKind = .glyph,
    /// Draw the glyph image of quad `from` in this quad's place, centred on this quad's ink and sitting on its baseline.
    /// The image's size, face, weight and slant are the source glyph's; the slot keeps its own tint, link, fx id and
    /// transform. Null draws its own glyph. Ignored (the quad draws its own glyph) unless both quads are glyphs (not
    /// icons or rules), `from` is in the text and is not this quad.
    from: ?u32 = null,
    offset: [2]f32 = .{ 0, 0 },
    scale: [2]f32 = .{ 1, 1 },
    rotation: f32 = 0,
    /// Multiplies the quad's RGB, 0 to 1 per channel.
    color: [3]f32 = .{ 1, 1, 1 },
    /// Multiplies the quad's alpha, 0 to 1. The glyph outline follows it.
    alpha: f32 = 1,
    /// False draws nothing. The quad keeps its place in the display list, so a patch keeps its command count.
    visible: bool = true,

    pub fn isIdentity(x: GlyphXform) bool {
        return x.visible and x.from == null and x.rotation == 0 and x.alpha == 1 and x.offset[0] == 0 and x.offset[1] == 0 and
            x.scale[0] == 1 and x.scale[1] == 1 and x.color[0] == 1 and x.color[1] == 1 and x.color[2] == 1;
    }

    pub const max_offset: f32 = 4096;
    pub const max_scale: f32 = 16;

    /// Non-finite fields fall back to the identity and ranges are clamped, so a faulty effect cannot corrupt a frame.
    /// A scale of zero or less hides the quad.
    pub fn sanitized(x: GlyphXform) GlyphXform {
        var r = x;
        for (&r.offset) |*v| v.* = if (std.math.isFinite(v.*)) std.math.clamp(v.*, -max_offset, max_offset) else 0;
        for (&r.scale) |*v| {
            if (!std.math.isFinite(v.*)) v.* = 1 else if (v.* <= 0) r.visible = false;
            v.* = std.math.clamp(v.*, 0.0001, max_scale);
        }
        if (!std.math.isFinite(r.rotation)) r.rotation = 0;
        r.rotation = std.math.clamp(r.rotation, -1000, 1000);
        for (&r.color) |*v| v.* = if (std.math.isFinite(v.*)) std.math.clamp(v.*, 0, 1) else 1;
        r.alpha = if (std.math.isFinite(r.alpha)) std.math.clamp(r.alpha, 0, 1) else 1;
        return r;
    }
};

/// What one `apply` call knows about its run.
pub const RunCtx = struct {
    /// The catalog id the run carries (the baked value of its `<fx=name>`).
    fx: u16,
    /// The UI runtime clock in seconds: the sum of the positive `dt` given to `Screen.step`, or `Screen.setFxClock`.
    time: f64,
    /// The clock when this text first drew (or last restarted); `time - start_time` is the text's age.
    start_time: f64,
    /// Index of the run's first quad in the text, and the quad count of the whole text.
    first: u32,
    glyph_count: u32,
    /// One past the largest logical order in the text (`GlyphXform.order` is below it).
    order_end: u32,
    /// The logical orders the text's quads with this run's id cover, over every run of that id: `span_first` is the
    /// smallest, `span_end` one past the largest. Right-to-left text that wraps splits one `<fx>` span into several
    /// visual runs; this is the whole span. Two separate spans with the same id are one range here, the gap between
    /// them included.
    span_first: u32,
    span_end: u32,
    /// The screen's reduced-motion switch (`Screen.setReducedMotion`). An effect that moves or flashes stands down.
    reduced_motion: bool,
};

pub const VTable = struct {
    /// Write `glyphs`, the run's quads, which start as the identity. Return true while the effect may still change with
    /// time: a screen re-emits a text node with a live effect on every `step`, and a text whose effects all returned
    /// false stays cached until its next change. Must not allocate or call back into the screen.
    apply: *const fn (owner: ?*anyopaque, ctx: RunCtx, glyphs: []GlyphXform) bool,
};

pub const TextFx = struct {
    owner: ?*anyopaque = null,
    /// A name for diagnostics.
    tag: []const u8 = "",
    vtable: *const VTable,

    /// Wrap a type with `fn apply(self: *M, ctx: RunCtx, glyphs: []GlyphXform) bool`. `owner` must outlive the registry.
    pub fn of(comptime M: type, owner: *M, tag: []const u8) TextFx {
        const Thunk = struct {
            fn apply(o: ?*anyopaque, ctx: RunCtx, glyphs: []GlyphXform) bool {
                return M.apply(@ptrCast(@alignCast(o.?)), ctx, glyphs);
            }
            const table: VTable = .{ .apply = apply };
        };
        return .{ .owner = owner, .tag = tag, .vtable = &Thunk.table };
    }
};

pub const Entry = struct { id: u16, fx: TextFx };

/// Owned by the game; the screen borrows it through `Options.text_fx` and the registry must outlive the screen.
pub const Registry = struct {
    entries: []const Entry = &.{},

    pub fn find(r: *const Registry, id: u16) ?*const TextFx {
        for (r.entries) |*e| if (e.id == id) return &e.fx;
        return null;
    }
};

pub const Binding = struct { name: []const u8, fx: TextFx };

pub const BindError = error{ UnknownName, NoSpace };

/// Resolve effect names through the same table the bake got (`rich.Names.fx`), into `out`. Every binding's name must be
/// in `names`; use `bindKnown` to skip the ones a catalog does not declare.
pub fn bind(names: []const text.rich.Named(u16), bindings: []const Binding, out: []Entry) BindError![]const Entry {
    var n: usize = 0;
    for (bindings) |b| {
        const id = idOf(names, b.name) orelse return error.UnknownName;
        if (n == out.len) return error.NoSpace;
        out[n] = .{ .id = id, .fx = b.fx };
        n += 1;
    }
    return out[0..n];
}

/// Like `bind`, but a name the catalog lacks is skipped.
pub fn bindKnown(names: []const text.rich.Named(u16), bindings: []const Binding, out: []Entry) BindError![]const Entry {
    var n: usize = 0;
    for (bindings) |b| {
        const id = idOf(names, b.name) orelse continue;
        if (n == out.len) return error.NoSpace;
        out[n] = .{ .id = id, .fx = b.fx };
        n += 1;
    }
    return out[0..n];
}

fn idOf(names: []const text.rich.Named(u16), name: []const u8) ?u16 {
    for (names) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.value;
    return null;
}

pub const Stats = struct {
    /// Runs handed to an effect, over all emissions.
    applied_runs: u64 = 0,
    /// Runs whose id had no registry entry; they drew plain.
    unknown_runs: u64 = 0,
};

/// How a text's effects stand after an emission: `none` when no run found an effect (plain text), `settled` when every
/// applied effect returned false, `live` when one may still change.
pub const State = enum(u8) { none, settled, live };

pub fn hasFx(rich: []const text.RichGlyph) bool {
    for (rich) |g| if (g.fx != 0) return true;
    return false;
}

pub const Env = struct { time: f64, start_time: f64, reduced_motion: bool };

/// Run every effect run of one text into `xf` (one slot per quad). One call per contiguous run of equal ids.
pub fn applyRuns(reg: *const Registry, rich: []const text.RichGlyph, xf: []GlyphXform, env: Env, stats: *Stats) State {
    std.debug.assert(rich.len == xf.len);
    var order_end: u32 = 0;
    for (rich, xf, 0..) |g, *x, i| {
        x.* = .{ .index = @intCast(i), .order = g.order, .kind = g.kind };
        order_end = @max(order_end, g.order +| 1);
    }
    var state: State = .none;
    var i: usize = 0;
    while (i < rich.len) {
        const id = rich[i].fx;
        var j = i + 1;
        while (j < rich.len and rich[j].fx == id) j += 1;
        defer i = j;
        if (id == 0) continue;
        const fx = reg.find(id) orelse {
            stats.unknown_runs += 1;
            continue;
        };
        stats.applied_runs += 1;
        if (state == .none) state = .settled;
        var span_first: u32 = std.math.maxInt(u32);
        var span_end: u32 = 0;
        for (rich) |g| if (g.fx == id) {
            span_first = @min(span_first, g.order);
            span_end = @max(span_end, g.order +| 1);
        };
        const live = fx.vtable.apply(fx.owner, .{
            .fx = id,
            .time = env.time,
            .start_time = env.start_time,
            .first = @intCast(i),
            .glyph_count = @intCast(rich.len),
            .order_end = order_end,
            .span_first = span_first,
            .span_end = span_end,
            .reduced_motion = env.reduced_motion,
        }, xf[i..j]);
        if (live) state = .live;
    }
    return state;
}
