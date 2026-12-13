# Motion: code-started tweens, punches, shakes and sequences

`gk_motion` (`src/motion/`) holds the easing table and, since U10, `Motions`: a LitMotion-style bank of struct-based
motions started from code. The UI adapter in `ui/src/motion_bind.zig` drives node properties from it. State
transitions declared in `.ui.zon` ([ui-stack.md](ui-stack.md#6-states-controls-animation)) stay the tool for "enter this state", and
clips ([ui-stack.md](ui-stack.md#playing-clips)) for an authored moment with fixed ends; motions are for animation
whose values come from the game: a number counting up, a punch sized by a hit, a slide to a node that moves. "Which tool
when" below compares the three.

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

`Motions.init` is the only allocation (the slot columns, free lists, event ring). `capacity` is shared by motions and sequences and
is fixed: `start` returns `error.CapacityExceeded` when every slot is used, never grows. Sequences and the motions on the
general path (see below) also take a slot from a second, smaller pool, sized by `general_capacity`: a quarter of `capacity`,
rounded up, unless you set it (a larger value counts as `capacity`). `start`, `sequence` and `append` return the same
`error.CapacityExceeded` when that pool is full, even if `capacity` has room, and take nothing. Plain tweens never use it.
`bank.generalCapacity()` and `bank.generalUsed()` report the pool like `capacity()` and `used()` do. `step` and everything else
allocate nothing. The same calls and dts always produce the same values on every platform: the eases (sine, expo,
elastic, back) and punch use `dmath.sin`, `cos`, `exp2` and `pow` from `gk_numeric`, damping uses `dmath.pow64(e, x)`, never the
platform libm, and shake noise comes from GabKit `Rng`. Only `@sqrt` and plain arithmetic remain, which IEEE fixes. `zig build ease-bench` (not part of `test`, always
ReleaseFast) times every transcendental ease against the old platform formulas: the expo eases are about twice as fast
as before (`dmath.exp2` replaces `pow(2, x)`), the elastic ones about 20 percent faster, the sine eases about 2 ns
slower per call (roughly 5 ns against 2.6 ns on the development machine).

**Cost of `step`.** `zig build motion-bench` (Linux only, not part of `test`, ReleaseFast; time it under `~/ws/bin/gk-bench-lock`) steps banks of 1,000, 10,000 and 64,000 motions and prints the time and user instructions per slot, with and without reading every value.

A plain tween (started from code, no curve, a duration above zero, a `restart`, `yoyo` or `incremental` loop, no delay on every loop, no callbacks, f32 lanes) is the cheapest kind: `step` advances plain tweens several at a time, wherever their slots are, with the same results as one at a time. Sequences, their items, punches, rings, shakes, curve tweens, zero-length tweens, `flip` loops, a delay on every loop, the `f64` and `i64` kinds, motions with callbacks, and a plain tween once it is paused or given a speed take the general path, one slot at a time. Free slots cost almost nothing.

On the development machine (i5-13600KF), with 64,000 motions:

| Kind | `step` per motion | `step` and a read |
|---|---|---|
| Linear f32 tween | 1.0 ns | 1.9 ns |
| f32 tween with `out_quad` | 1.3 ns | 2.2 ns |
| vec2 or colour tween | 1.2 ns | 2.3 ns (vec2), 3.8 ns (colour) |
| Sequence, punch, shake or curve tween | 13.0 ns | 14.2 ns |

User instructions per motion and `step` (ReleaseFast, 64,000 motions; with a read of every value in brackets). The
0.3.0 playback, loop and callback features left the plain path as it was. On the general path they first cost about 26
instructions a step (238.1, the pause, speed and every-loop checks and the wider evaluation); a general slot now keeps
one byte of timing flags (paused, sped up, flip, delay on every loop, endless sequence), and a root or item with none
of them set takes a step without those checks, which won back about half of it:

| Kind | 0.2.2 | 0.3.0 |
|---|---|---|
| Linear f32 tween | 20.5 (46.5) | 20.5 (46.5) |
| f32 tween with `out_quad` | 26.0 (54.0) | 26.0 (54.0) |
| vec2 tween | 23.6 (54.6) | 23.6 (54.6) |
| colour tween | 23.6 (81.6) | 23.6 (80.6) |
| Sequence, punch, shake or curve tween | 212.6 (244.8) | 226.1 (260.4) |
| Half plain, half general | 142.2 (177.1) | 150.4 (185.7) |

A plain tween takes about 180 bytes, all allocated in `init` (175 bytes of columns, 4 for the free list and half a byte for
the bit sets). A general slot takes 103 bytes more, which is why only a quarter of the slots have one by default. A bank of
64,000 slots with the default pool holds about 205 bytes per slot, and about 180 with `general_capacity = 0`. Give a bank that runs
many sequences, punches or shakes a bigger `general_capacity`; a bank with `general_capacity = capacity` holds about 283 bytes per slot.
The callback table (`callback_capacity`, 16 by default) adds about 3 KB per bank.

### Values

| Type | Kind | Notes |
|---|---|---|
| `f32` | `.f32` | |
| `[2]f32`, `[3]f32`, `[4]f32` | `.vec2`, `.vec3`, `.vec4` | per lane |
| `Rgba` (`r,g,b,a: u8`) | `.color` | per channel, rounded and clamped |
| `i32` | `.int` | interpolated in f32, rounded |
| `Quat` (`x,y,z,w: f32`) | `.quat` | a rotation: tweens only, the shorter way round, read normalised |
| `f64` | `.f64` | in double precision; general path |
| `i64` | `.i64` | in double precision, rounded: exact up to 2^53; general path |
| an extern struct of one to four `f32` | `.f32` to `.vec4` | a game's own vector type, read back as itself or as the array |

`Spec.tween(T, from, to, opt)`, `Spec.punch(T, origin, strength, opt)`, `Spec.ring(T, origin, strength, opt)`,
`Spec.shake(T, origin, strength, opt)`. `bank.get(T, h)` reads the current value as the same `T`; `bank.read(h)` returns
the raw `Reading` (`kind`, `phase` `pending|running|settled`, four f32 lanes).

A rotation tween is LitMotion's: the four lanes are interpolated, then normalised when read (`get(Quat, h)`), which is a
normalised lerp, not a slerp. At the start the two rotations are made unit length and put on the same side, so the turn
takes the shorter way. Between rotations less than about 90 degrees apart it is within a fraction of a degree of a slerp,
and it never passes through zero. `Reading.lanes` of a rotation are the lanes before normalising.

The 64-bit kinds follow LitMotion too, which runs `double` and `long` as a lerp in double precision from the same float
progress as every other kind (`DoubleMotionAdapter`, `LongMotionAdapter`). LitMotion keeps a store per value type;
GabKit needs no store of its own: the f64 value sits in two lanes of the general path that the f32 kinds leave free, so
a plain tween keeps its size and speed. `get(f64, h)` and `get(i64, h)` read the full value; `Reading.lanes[0]` holds it
rounded to f32 and the other lanes read 0. `Spec.from64` and `to64` hold the full values of a spec built by hand.

### Shapes

- **tween:** `from` to `to`, shaped by `ease` or by a custom `curve`.
- **punch:** `origin + strength * sin(2 pi f t) * fade(t)`: a kick that rings back to `origin`. `frequency` is
  oscillations per loop, `damping` adds exponential decay on top of the linear fade. `ease` and `curve` are ignored.
- **ring:** `origin + strength * sin(2 pi f t) * e^(-t / decay)` with `t` in seconds, `frequency` in Hz and `decay` in
  seconds: the [UI motion standard](ui-motion-standard.md)'s ring, bit for bit the same as `gk_motion.wobble` and the
  `RewardFlight` ring. It does not fade to zero by itself: it stops at `duration` and lands on `origin`, so give it about
  five decays (at five, what is cut is under 1 percent of the strength). A ring ends at rest: whatever its frequency, a
  finished pass shows `origin`, not the swing at `duration` (the rule for any timeline that replays a ring). A punch with the same numbers settles sooner,
  because its linear fade multiplies the decay. `ease` and `curve` are ignored.
- **shake:** random offsets in `[-strength, strength]` per lane, redrawn `frequency` times a second, fading to nothing.
  The noise is a pure function of the seed and the sample index from GabKit `Rng`, so it does not depend on the step
  size. `seed = 0` takes the next seed from the bank's own `Rng`. `ease` and `curve` are ignored.

### Options

`duration` (0.3 s), `delay`, `delay_every_loop`, `ease` (`gk.motion.Ease`, default linear), `curve`, `loops` (`.once`,
`.{ .count = n }`, `.infinite`), `loop_type` (`restart`, `yoyo`, `incremental`, `flip`; incremental and flip are for
tweens only), `clock` (`.game` or `.real`), `user`, `loop_events`, `frequency`, `damping`, `decay` (ring), `seed`, the
callbacks `on_complete`, `on_loop`, `on_cancel`, and `debug_name` (see [Debugging](#debugging)). Items of a sequence take `clock`, `user`, `loop_events` and the
callbacks from the sequence: non-default values on an item (or on a nested sequence) are `error.InvalidArgument`.

- **Delay:** until the delay ends the motion reads `from` with phase `pending`; the UI adapter writes nothing then.
- **Clock:** `step(dt_game, dt_real)` advances each motion by the dt of its own clock, so a paused or slowed game keeps
  its UI motions on `.real`. A non-finite or negative dt counts as zero.
- **Custom curve:** `Curve{ .keys = ... }` with `Key{ time, value, in_tangent, out_tangent, interp }`, like Unity's
  AnimationCurve (Hermite, linear or hold per segment; the curve holds its end values outside the keys). The value is
  `from + (to - from) * curve(t)` for `t` in 0..1, and may overshoot. `Curve.validate()` checks the keys; the caller keeps
  the key array alive while the motion runs (a comptime array is ideal). An invalid curve, a non-finite value, a negative duration
  or delay, a zero loop count, an endless loop of zero duration, a shake without frequency and incremental punch, shake
  or sequence are `error.InvalidArgument` at `start` (or `sequence`).
- **Loops:** `restart` repeats from `from`; `yoyo` runs odd loops backwards (`ease(1 - t)`); `incremental` continues
  from where the last loop ended; `flip` shows `1 - ease(t)` on odd loops, so the way back is the ease mirrored (an
  `out_back` overshoots past `from` on the way back, where a yoyo would undershoot before it). A finished yoyo or flip with
  an even loop count ends at `from`.
- **Delay on every loop:** with `delay_every_loop` the motion waits `delay` before every loop, not only the first
  (LitMotion's `DelayType.EveryLoop`). While a later loop waits, the motion shows the start of that loop (`from` for a
  restart, `to` on a yoyo's odd loop), as LitMotion does. `totalDuration` is `loops * (delay + duration)`.
- **Shared loop code:** `motions.passOf(delay, duration, loops, loop_type, delay_every_loop, elapsed)` is the loop
  arithmetic of every motion as a pure function of time, public so that other timelines loop the same way.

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
- `gk.motion.Group(n)`: a fixed list of up to `n` handles an owner keeps (LitMotion's `CompositeMotionHandle`).
  `add(bank, h)` (a full list first forgets the motions that ended, then `error.GroupFull`), `cancelAll(bank)`,
  `completeAll(bank)` (endless motions stay in the list), `isActive(bank)` (any still running: what an owner waits on),
  `prune`, `clear`. An item's handle stands for its whole timeline. Motions store nothing for it, so a bank costs the same
  with or without groups. Give an entity one and call `cancelAll` when it dies ([parts.md](parts.md)).
- Holds of a child sequence move to the outer sequence when `addSequence` nests it.
- `sameSequence(a, b)`, `timelineOffset(h)` (one pass: the offsets plus the delay of every enclosing sequence, the root's
  included) and `timelineStart(h)` (that plus the item's own delay: when it begins to move) serve the binding.

### Events

`pollEvent`, `pollEvents(out)`, `pendingEvents`. `Event{ kind: completed|loop|cancelled, handle, user }`. `loop` events
are only queued with `loop_events = true` (or `on_loop`), at most one per step. A full event ring drops the new event and
counts it in `bank.events_dropped`; size `event_capacity` for the events a frame can produce and drain it every frame.
Events of one step are in slot order, not in the order the motions finished.

**Callbacks.** `Options.on_complete`, `on_loop` and `on_cancel` take a `Callback{ function, context }`, called as
`function(context, event)`. They run at the end of `step`, after every motion has advanced, in the order of their
events, never in the middle of a step, so a replay that steps the same way calls them the same way. Events from calls
between steps (`cancel`, `complete`, a `seek` to the end) run theirs at the start of the next `step`, before anything
advances, so `on_complete` still reads the motion's end value through `event.handle`. A callback may start, cancel,
complete, seek and read motions; the callbacks those queue run in the same pass. It must not call `step` or `deinit` of
the bank (a debug assert checks). A finished motion whose callback has not run yet keeps its slot, so a start from a
callback never frees it first. A last callback (`on_complete`, `on_cancel`) gives back its entry and its motion's slot
just before it runs, so it can chain the next motion with callbacks even in a full bank; read the finished motion's
value before starting another. Polled events are unchanged and do not
depend on callbacks (the ring can drop an event whose callback still runs). Each motion or sequence with callbacks takes
an entry of `Config.callback_capacity` (16 by default, at most 255) until its last event has been handled, and a general
slot, which holds the entry's index, so an event finds its callbacks in one look-up and plain tweens pay nothing; a start
with no entry free is `error.CapacityExceeded`. Items of a sequence take none: give the callbacks to the sequence. The C ABI keeps polling.
To wait for a motion in game code, poll `isActive(h)` or a `Group`'s `isActive`, or use `on_complete`.

### Playback control

On a root motion or sequence (a plain motion is its own root). An item of a sequence is `error.InvalidHandle`: control
its sequence. LitMotion has the same set on `MotionHandle` (`Time`, `PlaybackSpeed`, `Duration`, `TotalDuration`,
`CompletedLoops`).

| Call | What it does |
|---|---|
| `pause(h)`, `unpause(h)`, `isPaused(h)` | `step` stops advancing the motion, which stays `isActive`; `unpause` goes on from there |
| `seek(h, seconds)` | Moves to a time since the start (delay included) and shows its values at once. No events, except that a time at or past the end completes it (`completed`, like `complete`). Paused or not, it goes on from there |
| `setSpeed(h, factor)`, `speed(h)` | Multiplies the dt of each step. 0 holds it. Below 0 plays it backwards: it reports no `loop` events, and when it reaches time zero it stops on its start value and reports `completed`. Forwards again, entering a later loop reports `loop` |
| `time(h)` | Seconds since the start, delay included |
| `duration(h)`, `totalDuration(h)` | One loop (a sequence's timeline), and delay plus every loop (infinite for endless loops). Also for items |
| `completedLoops(h)` | Loops finished so far: the loop count once completed |

A plain tween that is paused or given a speed other than 1 leaves the packed tweens for the general path and takes a
general slot (`error.CapacityExceeded` when the pool is full), so the others keep their speed. Its values stay bit for bit
those of the packed path. `seek` does not move it.

### Sequences

```zig
const seq = try bank.sequence(.{ .user = 9 });
_ = try bank.append(seq, Spec.tween(f32, -300, 0, .{ .duration = 0.4, .ease = .out_cubic })); // slide in
_ = try bank.join(seq, Spec.tween(i32, 0, 255, .{ .duration = 0.4 }));                       // fade in with it
_ = try bank.append(seq, Spec.punch(f32, 1, 0.3, .{ .duration = 0.4 }));                      // then punch
_ = try bank.insert(seq, 2.0, Spec.tween(f32, 0, 1, .{ .duration = 0.2 }));                   // at 2.0 s
```

`append` starts an item after everything so far, `join` together with the previous item, `insert` at a time.
`appendInterval(seq, seconds)` adds an empty gap at the end: the next `append` starts after it, a sequence that ends on
one waits it out, and the next `join` starts with the gap, as in LitMotion. `addSequence(seq, at, child)` nests a built,
unstarted sequence with finite loops. An item may loop endlessly (a pulse that runs while the rest plays): the sequence
then never ends, `complete` refuses it, `cancel` ends it, and nothing can be appended after the endless item (`join` and
`insert` still can). `Options` on `sequence` (`delay`, `delay_every_loop`, `loops`, `loop_type` (`restart` or `yoyo`),
`clock`, `user`, `loop_events` and the callbacks) apply to the whole timeline; one handle controls it and it emits one
`completed` event. The items' own handles are for reading values (and for binding them to UI properties). A
sequence takes items only before its first `step` (`error.SequenceStarted`). Items share the bank's capacity, and the sequence and each item take a slot of the general pool.

An item's `phase` follows the timeline, not the step sizes: `pending` until the timeline first reaches it (a later loop of
the sequence counts as reached), `running` after, `settled` for every item once the sequence is done (also after
`complete`). `Reading.reached` is the per-pass version: whether the position in the current pass is at or past the item's
start (its own delay included). It is false again early in a restart loop or late in a yoyo's reversed pass. The same
timeline stepped in 0.1 s or in one 2.5 s step reads the same. An endless sequence that has no item, or only zero-length
items, at its first step is cancelled with a `cancelled` event (it has nothing to repeat).

### Debugging

The dev tools list the live motions of a bank, like LitMotion's Motion Tracker window (`WithDebugName` and
`MotionDebugger`) and DOTween's inspector of active tweens:

```zig
// Setup, after dev.init and before the dev tools first open (docs/devtools.md "Motions window"):
try dev.addMotions("ui", &bank);
// Name the motions worth finding:
_ = try bank.start(Spec.tween(f32, 0, 1, .{ .duration = 0.4, .debug_name = "shop slide" }));
```

- **Names.** `Options.debug_name` gives a motion, a sequence or an item a name. The bank copies it (a name built in a
  stack buffer is fine) and cuts it at `debug_name_bytes` (31) on a character boundary. Only a bank with
  `Config.debug_names` keeps names, in a table of its own beside the slots: 32 bytes a slot, allocated in `init`. It is on
  by default in Debug builds, where the dev tools run (the dev profile is Debug), and off in release builds, where a bank
  has no table, the slot sizes stay as above (the slot-size assert in `motions.zig` is unchanged) and `step` never
  touches names, so the release bench is the same with or without names. A release build that keeps the dev tools
  (`.agent_control = true`) sets `.debug_names = true` itself to see the names.
- **Reading.** `bank.live()` walks every slot in use in slot order (running motions, sequences, their items and finished
  motions not freed yet), `bank.items(seq)` walks the items of a sequence in order, and `bank.inspect(h)` returns an
  `Info`: handle, name, shape (null for a sequence), kind, parent sequence, phase, paused, speed, time, duration, total,
  completed loops, loop count and type, value lanes and `user`. None of it allocates; it is for tools and tests, not for
  running motions.
- **`gk-ctl get motions`** prints every listed bank (capacity, slots and general slots in use, events dropped) and its
  live motions in slot order, each with `handle` (`"index:generation"`), `name`, `kind`, `shape` (`sequence` for one),
  `parent`, `phase`, `paused`, `speed`, `time`, `duration`, `total` (null when endless), `completed_loops`, `loops` (null
  when endless), `loop_type`, `user`, `value` (one to four numbers by kind, null for a sequence), and `node` and
  `target`: the path of the UI node a motion drives (`Tree.bindMotion`) in a screen registered with the agent
  (`Agent.addScreen`), as `gk-ctl tree` prints it, and the property or paint channel. Numbers have six decimals; an
  `int` value is rounded as the game reads it, an `f64` value is in full precision (scientific form) and an `i64` one
  exact. A bank whose listing would not fit the 56 KiB reply stops early with `"truncated": true`, and the reply has a
  `truncated` of its own for banks left out.
- **The Motions window** (F1, View > Motions) shows the same live, one line a motion, items indented under their
  sequence: `3:1 shop slide tween f32 running 0.25/0.40s = 62.5 > hud/Shop.x`.

`cd host && zig build motion-demo-dev -- --devtools-shot DIR` draws the window over the motion demo (`DIR/motions.png`).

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

**Under the engine.** `engine.ui` steps every screen attached to it in its `frame` hook, before the game's `frame`
(docs/engine.md, `engine.ui`), so a game there runs `bank.step` and `applyMotions` in its `frame`, after the screen's step:
the order is step, then the bound motions. That only matters when a state transition and a bound motion write the same
property of a node (the one written last wins). A game that needs the order above keeps its own `Screen.step` after
`applyMotions` and attaches the screen with `.step = false`.

**Targets** (`motion_bind.Target`):

| Target | Value | Relayout |
|---|---|---|
| `.property = p` for the interpolable set: `x`, `y`, `x_percent`, `y_percent`, `rotation`, `alpha` (int), `fill_amount` (a progress ring or bar), `tile_offset` (a scrolling sprite, vec2, any finite value), `tint` (colour), a size mode of one kind (`w`, `h` as px, percent...), set size bounds, `pivot`, `padding`, `gap`, `border`, `border_scale`, `line_height` | per property: f32, vec2, int or colour (`node.motionSource(target)` tells the kind and the current value) | as for `node.set` |
| `.scale` | vec2, paint scale about `PaintTransform.pivot` (the centre of the node when it is null), along the parent's axes when the node's `PaintTransform.parent_axes` is set (a turned node squashing flat, `docs/ui-stack.md` "Squash on the parent's axes") | none |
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
- **Hot reload.** A bound motion survives a reload when its node's path still exists in the new tree: the bind moves to
  that node (same handle, target and timeline) and keeps playing from where it was, so a looping idle does not stop on
  every edit. A bind whose node is gone, or that targets a runtime item (the game adds items again), is released as
  `Screen.deinit` releases it. The new screen's bind table is as big as the old one's. A reload that fails (out of
  memory) leaves the old screens in use with their binds untouched.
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

## Which tool when

GabKit has three tools for UI motion. Pick by who decides that the motion happens and whether its ends are known when
you write the screen.

| Tool | Use it for | Lives in |
|---|---|---|
| State transitions | A control changing state: hover, pushed, selected, disabled, a panel shown or hidden | `.transitions` in the `.ui.zon` ([ui-stack.md](ui-stack.md#6-states-controls-animation)) |
| Clips | An authored moment with fixed ends: a popup opening, a chest reveal, a level-up banner, a reward card landing, with sounds and particles on its beats | `.clips` in the `.ui.zon`, played with `Screen.play` ([ui-stack.md](ui-stack.md#playing-clips)) |
| Code tweens | Motion whose values come from the game at run time: a number counting up, a bar following a value, a slide to a node that moves, a punch whose size depends on the hit | `Motions` bound to a node (`node.tween`, `tweenTo`, `punch`, `shake`, this page) |

A state transition is the cheapest and needs no code: the screen plays it when a state is selected. Reach for a clip
when the motion has several beats, several nodes or event keys a designer times by eye, and when you want to scrub it in
`gk-ctl ui clip seek` or the editor. A clip moves nodes by offsets from the layout, so "fly to that other node" is not a
clip. Use a code tween when the motion depends on game state, or when its target is only known at run time.

The tools combine. A state can play a clip in place of a timed transition (`.shown = .{ .clip = "drop" }`), and a
clip's event key can hand over to code that starts a tween. When two of them drive the same value, the one started last
wins ([ui-stack.md](ui-stack.md#playing-clips) "Writers", and the rules above).

Two helpers sit beside them. Rewards that fly to a counter, with the counter stepping and ringing, use `RewardFlight`
(a pure function of an age). Springs and shake of the world or the HUD driven by velocity use `ui_policy.spring` and
`ui_policy.shake` (see the port catalog). `ui_policy.tween` stays for the C ABI and existing callers; new Zig code uses
`Motions`.

## Button feel

`Controls.setFeel` (docs/ui-stack.md "Button behaviours and feel") is a client of this binding: hover, press and release
reactions are `tweenTo` calls on `.scale_uniform`, `.paint_offset`, `.paint_rotation` and `.paint_tint` with
`clock = .real` and `user = Controls.feel_user`, one writer per channel, so retriggering retargets from the current value.
The poses compose on a rest pose (the node's paint at `setFeel`, or `setFeelRest`), and the feel owns the paint channels
it uses while bound (animate a parent or child for other paint motion); a tween that cannot start writes the pose at once.
It needs `screen.reserveMotionBinds` room (done by `setFeel`) and the host stepping the bank. Drain the bank's events as
usual; the feel's completed events can be skipped by `user`.

## Limits

- Sequences, their items and every motion that is not a plain tween (punches, rings, shakes, curve and zero-length tweens, flip loops, a delay on every loop, `f64` and `i64`, callbacks, a paused or retimed tween) share the general pool (`Config.general_capacity`, a quarter of `capacity` by default). A full pool refuses them with `error.CapacityExceeded` while plain tweens still start.
- At most `Config.callback_capacity` motions with callbacks at once, and never more than 255.
- Sequences are fixed once started: no insertion later. They can be paused, sought, sped up and played backwards.
- Items inside a sequence are controlled only through the sequence, and take clock, user and loop events from it.
- Events of one step come out in slot order, not finish order.
- Punch, ring and shake ignore `ease` and `curve`; incremental and flip loops are for tweens (not sequences), and a rotation only tweens.
- Played backwards, a motion reports no `loop` events.
- At most one `loop` event per motion per step; a large dt that crosses several loops reports one.
- The event ring drops new events when full (counted, never a crash).
- A motion borrows its custom curve's keys.
- The bank never allocates after `init`, but the UI adapter reserves the tint string at the first tint bind of a node.
