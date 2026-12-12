//! Built-in text effects: wave, shake, typewriter, scramble and rainbow. They use only the public text FX hook
//! (`gk_ui.text_fx`) and `gk_rng`, the same surface a game's own effect has. Each has a parameter struct with sane
//! defaults; register one under a catalog name with `Set.bind`, or wrap your own instance with `TextFx.of`.
//!
//! Reduced motion: wave and shake stand still, typewriter and scramble show the whole text at once, rainbow freezes its hue.
const std = @import("std");
const ui = @import("gk_ui");
const Rng = @import("gk_rng").Rng;

const fx = ui.text_fx;
const GlyphXform = fx.GlyphXform;
const RunCtx = fx.RunCtx;

const tau: f32 = 2.0 * std.math.pi;

/// Seconds since the text first drew, never negative.
fn age(ctx: RunCtx) f32 {
    const a = ctx.time - ctx.start_time;
    return if (a > 0 and std.math.isFinite(a)) @floatCast(a) else 0;
}

fn positive(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v) and v > 0) v else fallback;
}

/// A sine travelling along the text: each quad lifts by `amplitude` canvas pixels, `period` characters per cycle.
/// It follows the logical order, so a cluster's quads and an underline move with their character.
pub const Wave = struct {
    amplitude: f32 = 4,
    /// Cycles per second.
    speed: f32 = 0.8,
    /// Characters (codepoints) per cycle along the text.
    period: f32 = 10,

    pub fn apply(w: *Wave, ctx: RunCtx, glyphs: []GlyphXform) bool {
        if (ctx.reduced_motion) return false;
        const period = positive(w.period, 10);
        const phase_t: f32 = @floatCast(@mod(ctx.time * (if (std.math.isFinite(w.speed)) w.speed else 0), 1));
        for (glyphs) |*g| {
            const along = @as(f32, @floatFromInt(g.order)) / period;
            g.offset[1] = -w.amplitude * @sin(tau * (phase_t - along));
        }
        return true;
    }

    pub fn textFx(w: *Wave) fx.TextFx {
        return fx.TextFx.of(Wave, w, "wave");
    }
};

/// Deterministic jitter: every character draws a new offset in [-amplitude, amplitude] on each of `rate` steps per
/// second, from a `gk_rng` seeded by its logical order and the step number. Quads of one character (a cluster, its
/// underline) share the offset.
pub const Shake = struct {
    amplitude: f32 = 1.5,
    /// Jitter steps per second.
    rate: f32 = 30,
    seed: u32 = 0x5eed,

    pub fn apply(s: *Shake, ctx: RunCtx, glyphs: []GlyphXform) bool {
        if (ctx.reduced_motion) return false;
        const rate = positive(s.rate, 30);
        const step: u64 = @intFromFloat(@floor(@min(@max(ctx.time, 0) * rate, 1.0e15)));
        for (glyphs) |*g| {
            var rng = Rng.init((@as(u64, s.seed) << 48) ^ (step << 20) ^ g.order);
            g.offset[0] = (rng.float01() * 2 - 1) * s.amplitude;
            g.offset[1] = (rng.float01() * 2 - 1) * s.amplitude;
        }
        return true;
    }

    pub fn textFx(s: *Shake) fx.TextFx {
        return fx.TextFx.of(Shake, s, "shake");
    }
};

/// Reveals the characters of its span in logical order, `chars_per_second` after `delay`. The span is the run of the
/// `<fx>` tag, so `Reward: <fx=typewriter>100</fx>` starts at once and settles when `100` is out. A `fade` of more
/// than zero characters ramps the alpha of the arriving glyphs; zero is a hard cut. Reads the text's start time, so it
/// begins when the text first draws (or at `Screen.restartTextFx`).
pub const Typewriter = struct {
    chars_per_second: f32 = 30,
    delay: f32 = 0,
    /// Width of the fade-in, in characters.
    fade: f32 = 0,

    /// Characters revealed `seconds` after the text appeared.
    pub fn revealed(t: *const Typewriter, seconds: f32) f32 {
        return @max(seconds - @max(t.delay, 0), 0) * positive(t.chars_per_second, 30);
    }

    pub fn apply(t: *Typewriter, ctx: RunCtx, glyphs: []GlyphXform) bool {
        if (ctx.reduced_motion or glyphs.len == 0) return false;
        // The reveal runs over the whole span of this id (a wrapped right-to-left span arrives as several visual runs),
        // from its first logical character; two spans with one id reveal in sequence, the gap counting as characters.
        const first = ctx.span_first;
        const end = ctx.span_end;
        const shown = t.revealed(age(ctx));
        const fade = if (std.math.isFinite(t.fade) and t.fade > 0) t.fade else 0;
        for (glyphs) |*g| {
            const at: f32 = @floatFromInt(g.order -| first);
            if (fade > 0) {
                g.alpha = std.math.clamp((shown - at) / fade, 0, 1);
                g.visible = g.alpha > 0;
            } else {
                g.visible = shown > at;
            }
        }
        return shown < @as(f32, @floatFromInt(end - first)) + fade;
    }

    pub fn textFx(t: *Typewriter) fx.TextFx {
        return fx.TextFx.of(Typewriter, t, "typewriter");
    }
};

/// Characters of the span flicker into other characters of the same span, then settle on their own, left to right in
/// logical order: the decode look of LitMotion's and DOTween's scramble modes and GSAP's ScrambleText. The text is
/// scrambled from its first frame; after `delay` the first character settles, and `chars_per_second` later each next one.
///
/// The scramble alphabet is the span's own glyphs (`GlyphXform.from` draws another quad's glyph in a slot), so every
/// glyph drawn is one the font already covers, in any script, with no emoji or fallback face. A span of three characters
/// scrambles only among those three: tag the whole word, and use a long span for more variety.
///
/// Scripts where a shuffled glyph is wrong get no scramble: a run with a character of several glyph quads (Indic, Thai,
/// marks) or a logical order that does not rise (right-to-left text) shows its final text at once. So does reduced
/// motion. Seeded by `seed`, the logical order and the quantized time step, like `Shake`, so the same clock gives the
/// same frame at any frame rate.
pub const Scramble = struct {
    /// Characters settled per second, left to right.
    chars_per_second: f32 = 20,
    /// Seconds the text stays fully scrambled before the first character settles.
    delay: f32 = 0,
    /// Each character settles up to this many characters' time late, at random, so the front is ragged.
    jitter: f32 = 2,
    /// How often the scrambled characters change, in steps per second.
    rate: f32 = 24,
    /// Picks which characters show while scrambled and how late each settles. The same seed gives the same frames.
    seed: u16 = 0,

    /// Seconds after the text appeared when the character `rel` characters into the span settles, with the parameters
    /// already sanitized.
    fn settleAt(seed: u16, delay: f32, jitter: f32, cps: f32, rel: u32, order: u32) f32 {
        var rng = Rng.init((@as(u64, seed) << 48) ^ (@as(u64, order) << 8) ^ 0x5c);
        return delay + (@as(f32, @floatFromInt(rel)) + jitter * rng.float01()) / cps;
    }

    /// True when every glyph quad has its own character in reading order (left-to-right text, one quad per character).
    fn shuffleable(glyphs: []const GlyphXform) bool {
        var prev: ?u32 = null;
        for (glyphs) |g| {
            if (g.kind != .glyph) continue;
            if (prev) |p| if (g.order <= p) return false;
            prev = g.order;
        }
        return true;
    }

    /// Draws the run's unsettled characters as other glyphs of the run. Returns true while some character has not
    /// settled yet, false once the text is final (or when it shows the final text at once, as described above).
    pub fn apply(s: *Scramble, ctx: RunCtx, glyphs: []GlyphXform) bool {
        if (ctx.reduced_motion or glyphs.len < 2 or !shuffleable(glyphs)) return false;
        const t = age(ctx);
        const step: u64 = @intFromFloat(@floor(@min(t * positive(s.rate, 24), 1.0e15)));
        const jitter = if (std.math.isFinite(s.jitter) and s.jitter > 0) s.jitter else 0;
        const delay = if (std.math.isFinite(s.delay) and s.delay > 0) s.delay else 0;
        const cps = positive(s.chars_per_second, 20);
        const end = delay + (@as(f32, @floatFromInt(ctx.span_end - ctx.span_first)) + jitter) / cps;
        if (t >= end) return false;
        const n: u32 = @intCast(glyphs.len);
        for (glyphs, 0..) |*g, k| {
            if (g.kind != .glyph or t >= settleAt(s.seed, delay, jitter, cps, g.order -| ctx.span_first, g.order)) continue;
            var rng = Rng.init((@as(u64, s.seed) << 48) ^ (step << 20) ^ g.order);
            // Another quad of the run, never this one. A few tries find a glyph quad among rules and icons.
            for (0..4) |_| {
                var pick = rng.below(n - 1);
                if (pick >= k) pick += 1;
                if (glyphs[pick].kind == .glyph) {
                    g.from = glyphs[pick].index;
                    break;
                }
            }
        }
        return true;
    }

    /// The effect for a registry under the name `scramble`. `s` must outlive the registry.
    pub fn textFx(s: *Scramble) fx.TextFx {
        return fx.TextFx.of(Scramble, s, "scramble");
    }
};

/// Cycles the hue of the colour multiply: `spread` cycles across the text, `speed` cycles per second.
pub const Rainbow = struct {
    speed: f32 = 0.5,
    /// Hue cycles per character.
    spread: f32 = 0.06,
    saturation: f32 = 1,
    value: f32 = 1,

    pub fn apply(r: *Rainbow, ctx: RunCtx, glyphs: []GlyphXform) bool {
        const motion = !ctx.reduced_motion;
        const base: f32 = if (motion and std.math.isFinite(r.speed)) @floatCast(@mod(ctx.time * r.speed, 1)) else 0;
        const sat = std.math.clamp(if (std.math.isFinite(r.saturation)) r.saturation else 1, 0, 1);
        const val = std.math.clamp(if (std.math.isFinite(r.value)) r.value else 1, 0, 1);
        const spread = if (std.math.isFinite(r.spread)) r.spread else 0;
        for (glyphs) |*g| {
            const hue = base + spread * @as(f32, @floatFromInt(g.order));
            g.color = hsv(hue - @floor(hue), sat, val);
        }
        return motion;
    }

    pub fn textFx(r: *Rainbow) fx.TextFx {
        return fx.TextFx.of(Rainbow, r, "rainbow");
    }
};

/// Hue in [0, 1) to RGB.
fn hsv(h: f32, s: f32, v: f32) [3]f32 {
    const k = h * 6;
    const channel = struct {
        fn at(k6: f32, n: f32, sat: f32, val: f32) f32 {
            const x = @mod(n + k6, 6);
            return val * (1 - sat * std.math.clamp(@min(x, 4 - x), 0, 1));
        }
    }.at;
    return .{ channel(k, 5, s, v), channel(k, 3, s, v), channel(k, 1, s, v) };
}

/// All five with their default parameters, and the entries for a catalog. Keep the set alive as long as the registry.
pub const Set = struct {
    wave: Wave = .{},
    shake: Shake = .{},
    typewriter: Typewriter = .{},
    rainbow: Rainbow = .{},
    scramble: Scramble = .{},

    /// The names the five effects register under, in `bind`'s order.
    pub const names = [_][]const u8{ "wave", "shake", "typewriter", "rainbow", "scramble" };

    /// Entries for the built-ins the catalog declares under their own names (`wave`, `shake`, `typewriter`,
    /// `rainbow`, `scramble`); the others are skipped. `out` needs up to five slots.
    pub fn bind(s: *Set, catalog: []const ui.rich.Named(u16), out: []fx.Entry) fx.BindError![]const fx.Entry {
        return fx.bindKnown(catalog, &.{
            .{ .name = "wave", .fx = s.wave.textFx() },
            .{ .name = "shake", .fx = s.shake.textFx() },
            .{ .name = "typewriter", .fx = s.typewriter.textFx() },
            .{ .name = "rainbow", .fx = s.rainbow.textFx() },
            .{ .name = "scramble", .fx = s.scramble.textFx() },
        }, out);
    }
};
