# Motion: code-started tweens, punches, shakes and sequences

`gk_motion` (`src/motion/`) holds the easing table and, since U10, `Motions`: a LitMotion-style bank of struct-based
motions started from code. The UI adapter in `ui/src/motion_bind.zig` drives node properties from it. State
transitions declared in `.ui.zon` ([ui-stack.md](ui-stack.md#transitions)) stay the tool for "enter this state";
motions are for animation a game starts itself: a slide-in, a pulse, a punch on a button, a colour loop, a number
counting up.

Demo: `host/tools/motion-demo.zig` (`zig build motion-demo`, `-- --shot`, `-- --video FILE.mp4 --seconds S`,
`-- --check`). It is also part of `zig build test` in `host/`.

UI motion in every game follows the [UI motion standard](ui-motion-standard.md) (owner 2026-11-26): wave wipes,
opaque entries, impacts in beats, live holds, exits that fold into the next layout. `host/tools/result-demo.zig` is its
reference implementation.

## The bank

```zig
const gk = @import("gabkit");
const Spec = gk.motion.motions.Spec;
var bank = try gk.motion.Motions.init(gpa, .{ .capacity = 256, .event_capacity = 64, .seed = 1 });
defer bank.deinit(gpa);

const h = try bank.start(Spec.tween(f32, 0, 100, .{ .duration = 0.4, .ease = .out_back, .user = 7 }));
// each tick, once:
_ = bank.step(dt_game, dt_real);
const x = bank.get(f32, h) orelse 100; // null once the handle went stale after the finish
while (bank.pollEvent()) |e| switch (e.kind) { .completed, .loop, .cancelled => {} }
```

`Motions.init` is the only allocation (the slot columns, free list, event ring). `capacity` is shared by motions and sequences and
is fixed: `start` returns `error.CapacityExceeded` when every slot is used, never grows. `step` and everything else
allocate nothing. The same calls and dts always produce the same values on every platform: the eases (sine, expo,
elastic, back) and punch use `dmath.sin`, `cos`, `exp2` and `pow` from `gk_numeric`, damping uses `dmath.pow64(e, x)`, never the
platform libm, and shake noise comes from GabKit `Rng`. Only `@sqrt` and plain arithmetic remain, which IEEE fixes. `zig build ease-bench` (not part of `test`, always
ReleaseFast) times every transcendental ease against the old platform formulas: the expo eases are about twice as fast
as before (`dmath.exp2` replaces `pow(2, x)`), the elastic ones about 20 percent faster, the sine eases about 2 ns
slower per call (roughly 5 ns against 2.6 ns on the development machine).

**Cost of `step`.** `zig build motion-bench` (Linux only, not part of `test`, ReleaseFast; wall time under `~/ws/bin/gk-bench-lock`) steps banks of 1,000, 10,000 and 64,000 motions and prints the median time, the
user instructions per step (`perf_event_open`) and the time to read every value too. The bank is a structure of arrays: every field of a slot, and every lane of the vector fields (`from`, `to - from`, the value), has an array of its own, all carved out of one allocation made in `init`. A slot takes 264 bytes (asserted at compile time; 8 more than with one record per slot, the P4 layout). A plain tween that starts from code and has no curve runs in the *fast* mode. While it runs, its elapsed time, loop index and value live in a second, packed set of arrays (`Dense`), whatever its slot, so `step` advances them whole vectors at a time with no gaps; the slot keeps the constants, and gets the values back when the tween finishes, is completed or is cancelled. `step` takes the packed tweens eight at a time (four where the CPU has no 256-bit vectors, as on ARM NEON): the pass maths in f64, the value in f32, linear ease and every named ease for all lanes at once (`motion.evaluateVec` gives, for a whole vector, the bits of `motion.evaluate`, with `dmath.sinV`, `cosV` and `exp2V` for the sine, exponential and elastic eases; a test compares them on a dense sweep of `t`), grouped by ease when a vector mixes several; an ease that has only one or two lanes in a vector (three for the sine, exponential and elastic ones), more than three different eases in one vector, and a value that is not a named ease (`custom_curve` takes the curve path anyway) are evaluated one tween at a time. The result is bit for bit what a slot by slot step gives (no fused multiply-add, same order of operations; a test compares the two on plain and on mixed banks with starts, cancels, completions, holds and a full event ring, and the golden hashes also run in ReleaseFast: `zig build test-motion-golden-fast`). Sequences, their items, punches, shakes and curves take the general path. Four bit sets, one bit per slot, tell `step` where to look: running general roots, finished slots to free, and (during a step) plain tweens that finished or looped. `step` then walks the set bits in index order, so events and frees come out in slot order whatever advanced a slot, and plain, item and free slots cost nothing there. A general root reads and writes only its own tree and a plain tween only itself, so advancing the plain ones first changes no value. On the development machine (i5-13600KF) 64,000 linear f32 tweens cost 1.06 ns each to step (21 instructions) and 2.0 ns with a `get` each; with `out_quad` 1.4 ns to step; vec2 and colour tweens 1.2 ns (2.3 and 3.8 ns with a `get`). The general path costs about 12.2 ns per slot to step and 13.0 ns with a read (`general` case); the mixed case of the bench, about 45 percent plain tweens scattered among the rest (several eases, sine and back among them), 9.1 ns per slot (142 instructions; 156 before the structure of arrays), and the same tweens started in runs of one kind 7.7 ns. A `get` of a running plain tween finds its value through the packed position of its slot, one more load than before. `step` stops at the highest slot that is in use, so a bank
with few live motions at low indices (a fresh bank) costs only those; after a burst, a long-lived motion at a high
index keeps the walk as wide as that index.

### Values

| Type | Kind | Notes |
|---|---|---|
| `f32` | `.f32` | |
| `[2]f32`, `[3]f32`, `[4]f32` | `.vec2`, `.vec3`, `.vec4` | per lane |
| `Rgba` (`r,g,b,a: u8`) | `.color` | per channel, rounded and clamped |
| `i32` | `.int` | interpolated in f32, rounded |

`Spec.tween(T, from, to, opt)`, `Spec.punch(T, origin, strength, opt)`, `Spec.shake(T, origin, strength, opt)`.
`bank.get(T, h)` reads the current value as the same `T`; `bank.read(h)` returns the raw `Reading` (`kind`, `phase`
`pending|running|settled`, four f32 lanes).

### Shapes

- **tween:** `from` to `to`, shaped by `ease` or by a custom `curve`.
- **punch:** `origin + strength * sin(2 pi f t) * fade(t)`: a kick that rings back to `origin`. `frequency` is
  oscillations per loop, `damping` adds exponential decay on top of the linear fade. `ease` and `curve` are ignored.
- **shake:** random offsets in `[-strength, strength]` per lane, redrawn `frequency` times a second, fading to nothing.
  The noise is a pure function of the seed and the sample index from GabKit `Rng`, so it does not depend on the step
  size. `seed = 0` takes the next seed from the bank's own `Rng`. `ease` and `curve` are ignored.

### Options

`duration` (0.3 s), `delay`, `ease` (`gk.motion.Ease`, default linear), `curve`, `loops` (`.once`, `.{ .count = n }`,
`.infinite`), `loop_type` (`restart`, `yoyo`, `incremental`; incremental is for tweens only), `clock` (`.game` or
`.real`), `user`, `loop_events`, `frequency`, `damping`, `seed`. Items of a sequence take `clock`, `user` and `loop_events`
from the sequence: non-default values on an item (or on a nested sequence) are `error.InvalidArgument`.

- **Delay:** until the delay ends the motion reads `from` with phase `pending`; the UI adapter writes nothing then.
- **Clock:** `step(dt_game, dt_real)` advances each motion by the dt of its own clock, so a paused or slowed game keeps
  its UI motions on `.real`. A non-finite or negative dt counts as zero.
- **Custom curve:** `Curve{ .keys = ... }` with `Key{ time, value, in_tangent, out_tangent, interp }`, like Unity's
  AnimationCurve (Hermite, linear or hold per segment; the curve holds its end values outside the keys). The value is
  `from + (to - from) * curve(t)` for `t` in 0..1, and may overshoot. `Curve.validate()` checks the keys; the caller keeps
  the key array alive while the motion runs (a comptime array is ideal). An invalid curve, a non-finite value, a negative duration
  or delay, a zero loop count, an endless loop of zero duration, a shake without frequency and incremental punch, shake
  or sequence are `error.InvalidArgument` at `start` (or `sequence`).
- **Loops:** `restart` repeats from `from`; `yoyo` runs odd loops backwards; `incremental` continues from where the last
  loop ended. A finished yoyo with an even loop count ends at `from`.

### Handles and lifetime

`Handle{ index, generation }`. A stale handle is safe in every call (`isActive` false, `cancel` and `complete` false,
`read` and `get` null). A motion that finishes keeps its slot, and its final value readable, until the next `step`
(or until the capacity is needed, unless held); then its handle goes stale.

- `isActive(h)`: still running (a delay counts as running).
- `cancel(h)`: stops without finishing, the handle goes stale at once, a `cancelled` event is queued.
- `complete(h)`: jumps to the end value, queues `completed`; false for infinite loops.
- Items inside a sequence cannot be cancelled or completed on their own, only the sequence. `cancelRoot(h)` and
  `completeRoot(h)` act on the whole timeline an item belongs to.
- `hold(h)` / `unhold(h)`: an owner that must read the final value after the step that finished the timeline (the UI
  binding) holds it; `step` and a start that needs room leave a held finished slot alone until `unhold`. A held slot
  counts against `capacity`. The bank must not move once it has holders (a debug assert checks), and must outlive them.
- `releaseHold(h)`: `unhold` that also cancels the timeline when that was its last hold and it is still running (an owner
  going away). A holder in another tree keeps it alive.
- Holds of a child sequence move to the outer sequence when `addSequence` nests it.
- `sameSequence(a, b)`, `timelineOffset(h)` (one pass: the offsets plus the delay of every enclosing sequence, the root's
  included) and `timelineStart(h)` (that plus the item's own delay: when it begins to move) serve the binding.

### Events

`pollEvent`, `pollEvents(out)`, `pendingEvents`. `Event{ kind: completed|loop|cancelled, handle, user }`. `loop` events
are only queued with `loop_events = true`, at most one per step. A full event ring drops the new event and counts it in
`bank.events_dropped`; size `event_capacity` for the events a frame can produce and drain it every frame. Events of one
step are in slot order, not in the order the motions finished.

### Sequences

```zig
const seq = try bank.sequence(.{ .user = 9 });
_ = try bank.append(seq, Spec.tween(f32, -300, 0, .{ .duration = 0.4, .ease = .out_cubic })); // slide in
_ = try bank.join(seq, Spec.tween(i32, 0, 255, .{ .duration = 0.4 }));                       // fade in with it
_ = try bank.append(seq, Spec.punch(f32, 1, 0.3, .{ .duration = 0.4 }));                      // then punch
_ = try bank.insert(seq, 2.0, Spec.tween(f32, 0, 1, .{ .duration = 0.2 }));                   // at 2.0 s
```

`append` starts an item after everything so far, `join` together with the previous item, `insert` at a time.
`addSequence(seq, at, child)` nests a built, unstarted sequence with finite loops. `Options` on `sequence` (`delay`,
`loops`, `loop_type`, `clock`, `user`, `loop_events`) apply to the whole timeline; one handle controls it and it emits
one `completed` event. The items' own handles are for reading values (and for binding them to UI properties). A
sequence takes items only before its first `step` (`error.SequenceStarted`). Items share the bank's capacity.

An item's `phase` follows the timeline, not the step sizes: `pending` until the timeline first reaches it (a later loop of
the sequence counts as reached), `running` after, `settled` for every item once the sequence is done (also after
`complete`). `Reading.reached` is the per-pass version: whether the position in the current pass is at or past the item's
start (its own delay included). It is false again early in a restart loop or late in a yoyo's reversed pass. The same
timeline stepped in 0.1 s or in one 2.5 s step reads the same. An endless sequence that has no item, or only zero-length
items, at its first step is cancelled with a `cancelled` event (it has nothing to repeat).

## UI binding

`ui/src/motion_bind.zig` and `NodeHandle`/`Screen`/`Tree` methods. A motion is bound to a **target** of a node; the
tree writes its value through the same property path as `node.set`, so layout, display-list patches and text reshaping
behave exactly as for a direct write.

```zig
try screen.reserveMotionBinds(16);                      // setup: the bind table (default 0)
const node = screen.node(id);
_ = try node.tween(&bank, .{ .property = .x }, -340.0, 90.0, .{ .duration = 0.9, .ease = .out_back });
_ = try node.tweenTo(&bank, .{ .property = .tint }, Rgba{ .r = 230, .g = 80, .b = 0 }, .{ .duration = 1.2, .loops = .infinite, .loop_type = .yoyo });
_ = try node.punchFrom(&bank, .scale_uniform, 1.0, 0.3, .{ .duration = 0.45, .frequency = 3 });
// every host tick, in this order:
_ = bank.step(dt_game, dt_real);
_ = screen.applyMotions();
_ = screen.step(dt_real);                               // state transitions
```

**Targets** (`motion_bind.Target`):

| Target | Value | Relayout |
|---|---|---|
| `.property = p` for the interpolable set: `x`, `y`, `x_percent`, `y_percent`, `rotation`, `alpha` (int), `fill_amount` (a progress ring or bar), `tile_offset` (a scrolling sprite, vec2, any finite value), `tint` (colour), a size mode of one kind (`w`, `h` as px, percent...), set size bounds, `pivot`, `padding`, `gap`, `border`, `border_scale`, `line_height` | per property: f32, vec2, int or colour (`node.motionSource(target)` tells the kind and the current value) | as for `node.set` |
| `.scale` | vec2, paint scale about the paint pivot (`px`, `py`, or `PaintTransform.pivot` when set) | none |
| `.scale_uniform` | f32, both paint scale axes | none |
| `.paint_offset` | vec2, paint translation in canvas pixels | none |
| `.paint_rotation` | f32, degrees added to `rotation` | none |
| `.paint_tint` | colour, subtree multiplier (includes alpha) | none |

The paint targets drive `Tree.setPaintTransform`, so they are the cheap way to animate a button or an icon. Other
properties (`visible`, `text`, ...) are `error.InvalidProperty`. A value of the wrong shape is `error.InvalidValue`.

**API:** `NodeHandle.tween(bank, target, from, to, opt)`, `tweenTo` (from the current value), `punch` and `punchFrom`
(explicit rest value), `shake`, `bindMotion(bank, handle, target)` for a motion you built yourself (a sequence item),
`cancelMotion`, `motionBound`. Each starts the motion in the bank and binds it; if binding fails the motion is
cancelled again. `Screen.applyMotions() -> Applied{ bound, written }` writes every live binding and unbinds the ones
whose motion has ended, after writing the final value.

### Rules with transitions and `node.set`

- **One writer per channel.** A target (a property, or the paint scale, offset, rotation or tint) has at most one
  driver: starting a motion on it replaces an earlier motion (which gets a `cancelled` event) and cancels a running
  state transition of that property.
- **A direct `node.set` of a bound property cancels the motion** (a `cancelled` event is queued, the property keeps the
  set value), the same way it cancels a state transition. For an item of a sequence only the binding is dropped, and
  the sequence goes on while another item (of any tree) is still bound; once nothing holds it any more it is cancelled,
  as when the node is removed. `setPaintTransform` cancels the paint-target motions of the node. `setPaintChannels` writes only the given channels (scale, offset, rotation, tint, pivot; the pivot has no motion target) and cancels only the motions bound to those; `motionEnd` reads where the motions on a target end (`Motions.endLanes`: the value at the end of the last pass, so a yoyo with an even count ends on `from` and an incremental tween on `to` plus its steps, through the curve; a punch or shake's origin). It is of the bound item that ends last (`Motions.endTime`), and null when that motion, or an enclosing sequence, loops endlessly (or the sequence loops at all): such a motion has no end value.
- **A state selection that writes a bound property cancels the motion** and, with a transition declared, starts a state
  transition from the value on screen. A state that does not write the property leaves the motion running.
- **A state transition that starts on a property cancels the motion on it.**
- **Items of one sequence share a target.** Two or more items of the same sequence may be bound to one target (slide in,
  wait, slide out on `.x`; press then release on `.scale_uniform`). Of those the one with the latest start
  (`Reading.start`: the root-timeline time at which its current pass began, from the offset and delay at each level plus
  the current loop times the pass length of every enclosing sequence, so it also orders items across the loops of a
  nested child sequence) that the timeline has reached in the current pass writes, in every loop of a restart or yoyo
  sequence; ties go to the one bound last. When a later pass has just begun and no item is reached yet,
  the one that starts first writes, so its `from` resets the target. Before the first is reached in the first pass nothing
  is written. Binding the same motion to the same target again is a no-op. A motion from outside the sequence replaces
  all of them. Each item takes one table entry.
- **Writes are not `set`s:** `applyMotions` writes through the resolved-value path and never cancels a binding, so
  motions are not killed by their own writes.
- **Final value.** A finished motion gets its last write in `applyMotions` and is then unbound; the property keeps the
  end value. A cancelled motion leaves the last written value. The bound timeline is held in the bank until then, so the
  last write happens even if the host stepped the bank several times first or the bank was full (a held finished slot
  counts against `capacity` until `applyMotions` runs). Call `applyMotions` once after the steps of a frame.
- **End values are checked.** `tween`, `tweenTo`, `punch`, `punchFrom` and `shake` check the value the motion ends on
  against the property (`error.InvalidValue`, no motion left running): a negative size, say. Mid-flight values the property
  rejects (an overshooting ease) are skipped for that pass. For `bindMotion` of a motion you built yourself,
  `Tree.checkMotionValue(node, target, lanes)` does the same check. The paint scale accepts zero: it is written as the
  smallest scale (1e-4, the sign kept), because the paint transform cannot invert zero.
- **Pending:** a motion in its delay writes nothing (a bound `tween` with an explicit `from` and no delay writes `from`
  at bind).
- **Removed nodes:** `removeItem` drops the binds of the item and releases their motions: a plain motion is cancelled, an
  item only unbinds, and its sequence is cancelled once no node of any tree is bound to it any more (an endless sequence
  does not outlive the nodes it drives).
- **Lifetime of the bank.** A bind keeps a pointer to the bank: the bank must keep its address (do not move it after
  `hold`; a debug assert checks) and must outlive every screen bound to it. Freeing a screen (`Screen.deinit`, or
  `Screen.unbindMotions()` earlier) releases the motions still bound to it: each timeline (the whole sequence of an item)
  is cancelled unless another tree still holds it, so endless loops do not leak bank slots. Deinit screens before the bank.
- **Hot reload.** The swap ends the bound motions of the old tree first: finite timelines complete and write their end
  value, endless ones are cancelled where they stand, and every motion-driven property write counts as a written value,
  so the reloaded screen keeps the end state (`Tree.settleMotions`). The new screen has no bindings but a bind table
  as big as the old one's, so the reload callback can start the motions again. Cancelled and completed events are queued
  as usual. The settling happens before the swap's fallible carry-over (which reads the settled values), like finishing
  the transitions: if the reload then fails (out of memory) the old screens stay in use with their motions ended and
  their end values kept.
- **Storage:** `reserveMotionBinds(n)` sizes the table (one entry per target in flight). `BindingCapacity` when full;
  re-binding a bound target needs no free entry. Growing the table keeps the live binds. Binding a tint reserves its colour string once; `applyMotions` and the
  writes never allocate.

## Sprite poses

`gk_motion.Pose` (`src/motion/pose.zig`) is for world sprites that move because of something that just happened: a
lunge, a hit squash, a ring after a landing. It is a value, not a bank. The game keeps the age of each event and asks
for the pose of that age every frame, so there is no state to save, no handle to cancel and nothing to allocate. Use
`Motions` when the game wants a playback it can start, loop and poll, and `Pose` when the age is already in the game's
own state.

```zig
const m = gk.motion;
// t is seconds since the hero attacked.
const pose = m.Pose.lunge(toward, 5 * (1 - m.eased(.out_cubic, t / 0.08)))
    .with(.squash(0.3 * m.wobble(t, 5, 0.11)));
// pose.move, pose.scale, pose.turn, pose.flash go to the sprite fields.
```

| Piece | What it gives |
|---|---|
| `Pose = { move, scale, turn, flash }` | Offset, scale around the pivot, radians clockwise, flash weight. `.{}` is the rest pose. |
| `a.with(b)` | Moves, turns and flashes add, scales multiply. `a.with(b)` and `b.with(a)` have the same bits; chains fold from the left. |
| `Pose.lunge(toward, distance)` | `move = toward * distance`. `toward` is a unit direction. |
| `Pose.squash(a)` | Scale `{1 + a, 1 - a}`: wider and shorter for a positive `a`. |
| `eased(ease, t)` | An ease of `t` held to 0 to 1, so a finished animation is exactly at rest even for `out_back`. 0 for NaN. |
| `wobble(t, hz, decay)` | `sin(tau * hz * t) * e^(-t / decay)`. 0 before the kick (`t < 0`), for a `decay` of 0 or less, and for NaN or infinite input. |
| `bump(t)` | `sin(pi * t)`: 0 at 0 and 1, 1 in the middle, exactly 0 outside. |

Everything goes through `gk_numeric.dmath`, so the values are bit-identical on every platform (the goldens are in the
tests). To drive a field from a tween, read it from the bank: `pose.move = bank.get([2]f32, h) orelse .{ 0, 0 }`.

## Rewards flying to a counter

`gk_motion.RewardFlight` (`src/motion/reward_flight.zig`) plays the "you got N things" beat: icons leave one after
another, hop, fly along an arc to a counter, the counter steps up as each one lands and the counter's node rings. Like
`Pose` it is a value, not a bank: the game keeps the age (seconds since the flight started) and asks for the state at that age
every frame. Nothing is stored or allocated, the same age gives the same bits on every platform, and a rewind or a replay
needs nothing saved. It knows no currencies and no art. It gives positions, scales and integers.

```zig
const m = gk.motion;
// Start: remember the time, and where the icons rest and the counter sits (canvas pixels).
var flight: m.RewardFlight = .{ .count = 5, .to = counter_center, .config = .{ .reduced_motion = settings.reduced_motion } };
// Every frame, with age = now - started:
for (icons, rests, 0..) |node, rest, i| try node.placeFlightIcon(flight.icon(i, age, rest), rest);
const shown = flight.counter(age, before, after); // set the counter text when it changes
const ring = flight.ring(age);                    // scale of the counter's node
// done when age >= flight.settledAt()
```

| Call | Gives |
|---|---|
| `icon(i, age, from)` | `Icon{ phase, pos, scale, visible }`: `waiting`, `hop`, `flight` or `landed`. Visible only in `hop` and `flight`, and opaque the whole time |
| `arrivals(age)` | How many icons have landed. The same test decides when an icon disappears and when the counter steps |
| `counter(age, from, to)` | The integer to show. Each arrival adds an equal share, counted up over `count_time` |
| `ring(age)` | The counter's scale: 1 at rest, a damped swing after each arrival, exactly 1 once settled |
| `leavesAt(i)`, `arrivesAt(i)`, `duration()`, `settledAt()` | The schedule, for sound cues or for holding the screen open |

**Timings** (`Config`, seconds; defaults follow the [UI motion standard](ui-motion-standard.md), resss05's claim strip and
its Archero and Clash Royale like feel): `stagger` 0.07 between icons, `hop_time` 0.22 and `hop_height` 48 (an icon pops in
from `start_scale` 0.4 with `out_back`, opaque from its first frame), `hold` 0, `flight_time` 0.34 with `flight_ease` `in_quad`
(the standard's wipe and fold values: it accelerates into the counter), `end_scale` 0.55, `count_time` 0.18, and a ring
of `ring_strength` 0.3 at `ring_hz` 3 with `ring_decay` 0.12 (the standard's 0.12 s beat). A negative or non-finite time
counts as 0. The last icon lands at `delay + hop_time + hold + flight_time + stagger * (count - 1)`: 0.84 s for 5 icons.
The flight is settled (`settledAt()`) `count_time` later, plus 5 `ring_decay` while the ring is on: the last landing + 0.18 + 0.6 = 1.62 s,
which is about 0.78 s after the last arrival. Shorter or longer flights keep the ratios, as the standard says.

**The arc.** `arc.point(kind, from, to, bend, t)` is a quadratic or cubic Bezier. The middle of the path sits `bend / 2` of the distance off the straight line
(0.25 puts it an eighth of the distance off, the same for both kinds; positive bends to the left
of travel on screen, so up when flying right, negative to the right, 0 is a straight line). The cubic has a flatter top and steeper ends.
`bend_spread` (0.4) varies the bend per icon with a fixed sequence, so icons fan out and the same icon always takes the same
path. The path is a plain function: use it alone for any lob or pickup.

**The counter.** `countUp(from, to, t, ease)` (also public) counts whole numbers in integer arithmetic: `to` exactly at `t >= 1`,
never past it (an `out_back` ease is held between the ends). The number only moves toward `to` for an ease that does not turn
back between 0 and 1, which is every ease except the elastic and bounce families (those make the number swing). The ease runs in f32, so
mid-count steps are about `|to - from| * 2^-24` and the ends are exact. A `Motions` `.int` tween rounds in f32, which
cannot show every whole number above 16 777 216; use `countUp` for big totals. `Flight.counter` splits the total in
`count` exact shares (`from + total * k / count` in 128-bit integers), so the shares always add up to the total, and counts
each arrival's share over `count_time`; it is exactly the total from `settledAt()` on. Arrivals closer together than `count_time` count at the same time; only the 32
newest arrivals count at once, older ones show as finished.

**Ring.** Each arrival adds its own damped kick, and the kicks of the last 16 arrivals are summed (held to 1.5 kicks), so the scale never
snaps when the next icon lands. Apply `ring` to the counter node's scale
(`setPaintChannels(.{ .scale = true }, ...)`).

**Reduced motion.** `Config.reduced_motion` follows the player's setting. With `reduced = .skip` (the default) no icon is shown, the
counter is on its final value from age 0 and the ring stays 1. With `.straight` the icons fly in a straight line without a hop, in
at most 0.2 s and 0.03 s apart, the counter steps on each arrival and does not ring. Either way the final number is exact.

**UI.** `NodeHandle.placeFlightIcon(icon, rest)` (`ui/src/host.zig`) writes the paint offset and scale of a node so that
it sits where the flight says, with no relayout, and its `visible` flag: an icon that is not visible is hidden for real (no draw, no taps) and
rests at offset 0 and scale 1. The flag is written only when it changes, which relayouts twice per icon, never per frame. `rest` is the node's own layout centre, the same value you
gave `Flight.icon` as `from`. Read it once with `screen.read(id).rect` while the node is shown (a hidden node has no rect) and keep it. Give each icon its own node (or
list item): the flight owns its paint offset, paint scale and `visible`. A visible icon takes taps like any node, so give it no button behaviour. The counter text is your own `set(.text, ...)`; set it when the number
changes. Start a flight from the node that was tapped by passing that node's centre as `from` for every icon, or give each icon
its own origin (a broken crate, a card).

Demo: `host/tools/motion-demo.zig` has a Claim button with five coins flying to a counter at the top (a scripted claim at 2.0 s and a
second one at 5.2 s under reduced motion; in a window, click the button; `--shot` writes `coins-hop`, `coins-fly`, `coins-fly2` and `coins-ring` frames).
Not a bank motion, so `Motions` capacity and events are untouched.

## Choosing between motions, transitions and springs

| Need | Use |
|---|---|
| Visual states of a control (hover, pushed, selected) | `.ui.zon` state transitions |
| Slide in, pulse, bounce, colour loop, a number counting, a timeline of these | `Motions` bound to the node |
| Rewards that fly to a counter, with the counter stepping and ringing | `RewardFlight` (a pure function of an age) |
| Springs and shake of the world or the HUD driven by velocity | `ui_policy.spring`, `ui_policy.shake` (see the port catalog) |

`ui_policy.tween` stays for the C ABI and existing callers; new Zig code uses `Motions`.

## Button feel

`Controls.setFeel` (docs/ui-stack.md "Button behaviours and feel") is a client of this binding: hover, press and release
reactions are `tweenTo` calls on `.scale_uniform`, `.paint_offset`, `.paint_rotation` and `.paint_tint` with
`clock = .real` and `user = Controls.feel_user`, one writer per channel, so retriggering retargets from the current value.
The poses compose on a rest pose (the node's paint at `setFeel`, or `setFeelRest`), and the feel owns the paint channels
it uses while bound (animate a parent or child for other paint motion); a tween that cannot start writes the pose at once.
It needs `screen.reserveMotionBinds` room (done by `setFeel`) and the host stepping the bank. Drain the bank's events as
usual; the feel's completed events can be skipped by `user`.

## Limits

- Sequences are fixed once started: no insertion later, no pause or seek, no reversal.
- Items inside a sequence are controlled only through the sequence, and take clock, user and loop events from it.
- Events of one step come out in slot order, not finish order.
- Punch and shake ignore `ease` and `curve`; incremental loops are for tweens.
- At most one `loop` event per motion per step; a large dt that crosses several loops reports one.
- The event ring drops new events when full (counted, never a crash).
- A motion borrows its custom curve's keys.
- The bank never allocates after `init`, but the UI adapter reserves the tint string at the first tint bind of a node.
