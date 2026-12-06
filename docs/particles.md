# Particles

`gabkit.particles` (also `gk_particles`) is GabKit's own particle module: effects defined as plain data in `.zon`,
Unity-Shuriken-style modules, a CPU simulation with zero allocation per step, and draw instances the host sends through
its sprite layers (the instanced particle layer by default). It is headless (no SDL), 2D, and meant for **simple high-volume gameplay effects written by hand or
by agents**: hit sparks, coin bursts, dust, auras, level-up flourishes. Presentation only: nothing in the simulation of
a game may depend on a particle.

## Particles or Effekseer

| Use particles when | Use [Effekseer](host.md#effects-effekseer) when |
|---|---|
| The effect is a few modules of numbers: a burst, a stream, a fountain | An artist authors a showpiece in the Effekseer editor |
| It is written or tuned by code or by an agent from a description | It needs ribbons, trails, meshes, distortion or 3D |
| It is high volume (hundreds of particles, many instances) and must be cheap | Few instances, large and rich |
| It must diff and review as text and reload while the game runs | The authored `.efkefc` is the source of truth |

Both can share a frame; neither depends on the other. Effekseer is **opt-in and off by default**: it is parked in the host
behind `.effekseer = true` (`zig build -Deffekseer=true`), see `docs/host.md` "Effects (Effekseer)" (and `docs/effects.md`
once it lands). Particles need no option.

The measured cost of the two on one workload is in [Benchmark vs Effekseer](#benchmark-vs-effekseer).

## An effect

`particles.Effect` is one Zig struct whose fields mirror Unity's modules. Every field has a default, so a minimal
effect is a few lines. The same type is used two ways:

- **Shipping:** `const hit_spark: particles.Effect = @import("hit_spark.zon");`. The ZON is type-checked at compile time
  against `Effect`; there is no run-time parse. Add `comptime particles.validate(&hit_spark, .{}) catch unreachable;`
  to check the values too.
- **Development:** `particles.load(gpa, label, source, report, .{})` parses with `std.zon.parse.fromSlice` and validates;
  `particles.Watcher` adds hot reload ([below](#hot-reload)). Parse errors carry `label:line:column`, validation errors
  name the field (`over_lifetime.size: curve keys must ascend`).

```zig
// hit_spark.zon: sparks flying out of a hit, additive.
.{
    .duration = 0.3,
    .lifetime = .{ .range = .{ 0.25, 0.5 } },
    .speed = .{ .range = .{ 320, 720 } },
    .size = .{ .range = .{ 36, 64 } },
    .rotation = .{ .range = .{ 0, 360 } },
    .color = .{ .gradient = .{ .{ 0, 1, 0.95, 0.7, 1 }, .{ 1, 1, 0.55, 0.15, 1 } } },
    .gravity = .{ 0, 260 },
    .drag = 5,
    .emission = .{ .bursts = .{.{ .count = 12, .count_max = 18 }} },
    .shape = .{ .random_direction = true },
    .over_lifetime = .{
        .size = .{ .curve = .{ .{ 0, 1 }, .{ 0.5, 0.75 }, .{ 1, 0 } } },
        .alpha = .{ .curve = .{ .{ 0, 1 }, .{ 0.6, 1 }, .{ 1, 0 } } },
    },
    .texture = .{ .clip = "star" },
    .renderer = .{ .blend = .additive },
}
```

The shipped examples are in `host/tools/fx/`: `hit_spark`, `coin_burst`, `dust_puff`, `heal_glow` (looping, local
space), `level_up` (bursts and sub-emitters) and `stress` (about 2,000 live particles, for the checks). `zig build test` proves each imports with the `Effect` type at compile
time, passes `validate`, and equals what the run-time parser makes of the same file.

### Conventions

- Space is screen pixels, y down. Angles are degrees: 0 is +x (right), 90 is down, -90 is up, positive is clockwise
  (the host's sprite rotation). Time is seconds. Speeds are pixels per second.
- Colours are RGBA floats, straight alpha, nominally 0..1.
- In ZON a number literal fills any number field (`.speed = .{ .constant = 5 }`), an enum is `.name`, an optional is
  its value or `null`, and `//` comments are allowed.

## Value kinds

Numbers (`Scalar`) and colours (`ColorValue`) come in the kinds Unity has. `sample(t, u)` reads them: `t` is the
normalized time a curve is read at, `u` the random draw (0..1) a range interpolates with.

| Kind | ZON | Meaning |
|---|---|---|
| constant | `.{ .constant = 5 }` | One value |
| range | `.{ .range = .{ 80, 140 } }` | Uniform between the ends, drawn once per particle. The first end must not exceed the second |
| curve | `.{ .curve = .{ .{ 0, 1 }, .{ 1, 0 } } }` | Keys `.{ time, value }`, time 0..1 and ascending, linear between them, held before the first and after the last |
| eased | `.{ .eased = .{ .ease = .out_cubic, .keys = ... } }` | Like `curve`, with every segment shaped by a `gk_motion` easing (`motion.Ease` names) |
| gradient (colours) | `.{ .gradient = .{ .{ 0, 1, 0.9, 0.3, 1 }, ... } }` | Keys `.{ time, r, g, b, a }`, linear between them |
| colour constant / range | `.{ .constant = .{ r, g, b, a } }`, `.{ .range = .{ c0, c1 } }` | One colour; per-channel lerp between two by the draw |

Where a value is read:

- **Start values** (`lifetime`, `speed`, `size`, `rotation`, `color`) are drawn once at birth. A curve there is read at the
  emitter's normalized cycle time (`time / duration`), as Unity's "curve" mode. A colour gradient picks a random point
  along it.
- **Over-lifetime values** are read at the particle's life (`age / lifetime`, 0..1). A `range` there is a random constant
  per particle, hashed from the particle's seed, so it costs no storage. A colour gradient is evaluated at the life.

## Fields and defaults

### Main (top level)

| Field | Default | Meaning |
|---|---|---|
| `duration` | `1` | Length of one emission cycle, seconds. Must be positive |
| `looping` | `false` | Repeat the cycle until stopped. Otherwise emission ends after one cycle and the effect finishes when its particles are gone |
| `start_delay` | `0` | Seconds before emission starts |
| `lifetime` | `.{ .constant = 1 }` | Seconds a particle lives. Must be positive |
| `speed` | `.{ .constant = 0 }` | Initial speed |
| `size` | `.{ .constant = 16 }` | Start size in pixels: the longer edge of the sprite (the side of the square without one) |
| `size_y` | `null` | Start height in pixels, for a particle that is not square. Without it the height follows `size`. For a sprite it multiplies the sprite's own height by `size_y / size` |
| `rotation` | `.{ .constant = 0 }` | Start rotation, degrees |
| `color` | `.{ .constant = .{ 1, 1, 1, 1 } }` | Start colour |
| `gravity` | `.{ 0, 0 }` | Acceleration, pixels per second squared |
| `drag` | `0` | Exponential velocity decay: `v *= exp(-drag * dt)` |
| `space` | `.world` | `.local` moves live particles with the emitter (`setPosition`) |
| `max_particles` | `256` | Cap on one effect instance's live particles |

### `emission`

| Field | Default | Meaning |
|---|---|---|
| `rate` | `0` | Particles per second during the cycle, at most `particles.max_rate` (100,000). Fractions carry between steps, so the count over a cycle is exact |
| `bursts` | `.{}` | A list of bursts |

A burst `.{ .time, .count, .count_max, .cycles, .interval }`: `time = 0` seconds after the delay; `count = 1`, and a
random count in `count..count_max` when `count_max` exceeds it; `cycles = 1` fires, `interval = 0.1` seconds apart
(`cycles = 0` repeats until the cycle ends). A burst fires in the step whose time window `[t, t + dt)` contains its time.
A burst's `time` must be below `duration` (`validate` rejects the rest: it would never fire), and `count` and `count_max`
are at most `particles.max_burst_count` (65,536). In a looping effect a burst fires every cycle.

### `shape`

One flat struct with a `kind` and the fields that kind uses; the rest are ignored.

| Field | Default | Used by | Meaning |
|---|---|---|---|
| `kind` | `.point` | all | `.point`, `.circle`, `.rectangle`, `.line`, `.custom` |
| `radius` | `0` | circle | Radius, pixels |
| `arc` | `360` | circle | Sector in degrees, centred on `angle`, in (0, 360] |
| `edge` | `false` | circle, rectangle | Spawn on the rim only: a circle's arc, a rectangle's outline (uniform along its perimeter) |
| `size` | `.{ 0, 0 }` | rectangle | Width and height |
| `length` | `0` | line | Length along x |
| `angle` | `-90` | all | Direction of travel (point, rectangle, line) or centre of the arc (circle: particles fly outward) |
| `spread` | `0` | all | Cone width in degrees: each particle deviates by up to half of it either way, 0..360 |
| `random_direction` | `false` | all | Ignore `angle` and `spread`: any direction |
| `custom` | none | custom | Name of a registered shape hook (up to 32 bytes); required for `.custom`. A hook reads the other fields as it likes ([Hooks](#hooks)) |

Shapes are centred on the emitter. A cone is a `.point` (or a `.line`) with a `spread`.

### `over_lifetime`

Every field is optional (`null` skips it). Scalars are read at the particle's life.

| Field | Meaning |
|---|---|
| `velocity_x`, `velocity_y` | Pixels per second added to the motion (not integrated into the base velocity) |
| `radial` | Pixels per second away from the spawn centre |
| `size` | Multiplies the start size, width and height |
| `size_x`, `size_y` | Multiply the width, or the height, on top of `size`. A disc that is tall while it rises and flat when it lands uses one curve each |
| `color` | Colour multiplied into the start colour |
| `alpha` | Multiplies the colour's alpha |
| `angular_velocity` | Degrees per second added to the rotation |
| `custom`, `custom_params` | Name of a registered modifier hook (up to 32 bytes) and four floats it receives; the hook edits the effect's particles once per step ([Hooks](#hooks)). Null `custom` runs none |

### `texture`

| Field | Default | Meaning |
|---|---|---|
| `frames` | `.{}` | Region ids of the sprite set. Empty with no `clip`: the host draws a solid square |
| `clip` | `null` | A clip of the sprite set **by name**; its frames replace `frames`. Setting both is an error |
| `play` | `.over_lifetime` | `.over_lifetime` spreads the frames evenly over the particle's life; `.fps` advances `fps` frames per second from birth; `.still` shows one frame for the whole life |
| `fps` | `12` | For `.fps` |
| `loop` | `true` | For `.fps`: wrap, or hold the last frame |
| `random_start` | `false` | Start on a random frame (a random variant for `.still`, a phase offset otherwise) |
| `builtin` | `.none` | A built-in shape instead of a sprite ([Built-in shapes](#built-in-shapes)). Setting it with `frames` or `clip` is an error |
| `stroke` | `0.2` | For `.ring`: the band's thickness as a fraction of the radius, 0 to 1 |

### `renderer`

| Field | Default | Meaning |
|---|---|---|
| `blend` | `.alpha` | `.alpha`, `.additive`, `.premultiplied`. The host adapter maps `.alpha` and `.additive` to the premultiplied or straight host blend that matches the sprite page's alpha mode; `.premultiplied` always means premultiplied-over, so use it only with premultiplied art |
| `sort` | `.none` | Draw order of this instance's particles: `.oldest_first` draws the oldest first (youngest on top), `.youngest_first` the reverse |
| `layer` | `0` | Draw-order hint (`i8`). `emit` sorts by it, lowest first |
| `stretch` | `null` | Turns each particle to its velocity and lengthens it ([Stretch, size axes and built-in shapes](#stretch-size-axes-and-built-in-shapes)) |

### Stretch, size axes and built-in shapes

These four fields were added in 0.2.1. They are all optional, and an effect that does not set them draws exactly as before.

**Width and height.** A particle has a width (`size`) and a height. By default the height equals the width. `size_y` gives a
different start height, and `over_lifetime.size_x` and `over_lifetime.size_y` scale each axis over the particle's life, on top
of `over_lifetime.size`. This is Unity's 3D Start Size and per-axis Size over Lifetime. The draw instance carries the result as
`size` (the width) and `scale_y` (the height over the width). A sprite is scaled by `size` across and by `size * scale_y` down.
A particle with `size_y` draws one more value from its random stream when it spawns, so an effect that adds `size_y` changes
the draws that come after it; an effect without `size_y` keeps its stream.

**Stretch.** `renderer.stretch = .{ .length = 1, .speed = 0 }` is Unity's Stretched Billboard. Each particle turns its x axis to
the direction it moves (`rotation` is added on top) and becomes `width * length + speed_in_pixels_per_second * speed` long, so a
fast particle leaves a streak and a slow one shrinks back to `width * length`. `speed` is in seconds of travel: 0.05 draws the
distance covered in 50 ms. The height stays the thickness across the motion. A particle at rest has no direction, so it keeps its
own rotation. The direction is the velocity the built-in motion gave the particle (start velocity, gravity, drag and the
`over_lifetime` terms); a custom modifier that moves x and y directly does not turn it. Godot's "align Y to velocity" is the same idea with the other axis, so draw art that points right.

**Built-in shapes.** `texture.builtin` draws a particle from the host's shape distance field instead of a sprite, so a glow, a
ball or a streak needs no art and no atlas. Each is `size` wide by `size * scale_y` high, with the x axis along the rotation
(or along the motion with `stretch`). Colour, alpha and `blend` work as for sprites; `.additive` adds, anything else draws
over.

| `builtin` | Looks like |
|---|---|
| `.glow` | A soft round light that falls off to nothing at its edge (two stacked radial discs, close to a squared falloff) |
| `.disc` | A filled circle, an ellipse when the width and height differ |
| `.ring` | A circle outline, `texture.stroke` of the radius thick |
| `.pill` | A bar with half-round ends |
| `.comet` | A round head on the +x side as high as the particle, and a tail of the full width that narrows and fades toward -x |

A `.pill` or `.comet` with `stretch` is a spark or a shooting star. The host draws built-ins as `gpu.Shape`s, so the drawer needs
`enableShapes()` once, and the built-in particles are drawn by `host.particles.shapes` or `world` ([Drawing](#drawing-host-adapter)).
They are not drawn in UI particle nodes yet.

### `sub_emitters`

`on_birth` and `on_death` are lists of `.{ .effect = <an Effect>, .inherit_color = false }`. The child effect is written
inline, plays at the particle's position when it is born or dies, takes the parent's scale and owner tag, and takes the
parent's tint (or the particle's colour with `inherit_color`). A child runs on its own emitter slot from the system's
pools and starts at the next step. Nesting is bounded by `particles.max_sub_depth` (3) and, at run time, by the pools:
a full pool drops the child. Both `on_birth` and `on_death` are supported. **A sub-emitter's effect must not loop**
(`validate` rejects it, at any depth): nothing stops a child's emitter, so a looping child would run forever. A one-shot
child ends by itself, so stopping a parent never leaves orphans.

## Runtime

```zig
const particles = @import("gabkit").particles;

var system = try particles.System.init(gpa, .{ .max_particles = 4096, .max_emitters = 256, .sprites = set });
defer system.deinit();

const h = system.play(&hit_spark, .{ x, y }, .{ .scale = 1.5, .tint = .{ 1, 0.8, 0.8, 1 } });
system.step(dt_seconds);                // every frame
var buf: [4096]particles.Instance = undefined;
const n = system.emit(&buf);            // draw instances, sorted
```

| Call | Meaning |
|---|---|
| `System.init(gpa, .{ .max_particles, .max_emitters, .seed = 0, .sprites = null, .time_scale = 1 })` | Preallocates the pools. `sprites` (an `anim.SpriteSet`) resolves `texture.clip` names |
| `time_scale` (a field) | Multiplies the `dt` of every `step`. 0.5 is slow motion; 0, a negative number or NaN pauses the system. Set it at any time, for a hit stop or a pause menu. It scales the whole system: every effect in it runs slower, emission included |
| `play(effect: *const Effect, at: [2]f32, opts) Handle` | Starts an effect; returns `Handle.none` when the emitter pool is full. Options: `seed` (default: drawn from the system's stream), `scale` (sizes, speeds, shape dimensions, gravity, over-lifetime velocities), `tint` (RGBA multiplier), `owner` (an opaque tag) |
| `stop(h, .{ .clear = false })` | Stop emitting; particles finish, or vanish with `.clear = true`. A stale handle is ignored |
| `setPosition(h, at)` | New particles spawn there; in local space the live ones move with it |
| `alive(h)` | The handle's emitter still runs (emitting or with live particles) |
| `step(dt)` | One simulation step, seconds |
| `emit(out: []Instance) usize` | Fills `out`, sorted by `renderer.layer`, then by emitter (older plays first), then the effect's `sort`. Returns the count; what does not fit (all of it for an empty `out`) is counted in `stats.truncated`. Cost is linear: emitters are sorted, particles are grouped by a counting pass, and only a group whose effect sorts is ordered (radix sort on the age rank) |
| `count()`, `emitterCount()`, `stats` | Live particles and emitters; `spawned`, `died`, `dropped`, `emitters_dropped`, `peak_alive`, `truncated`, `unknown_hooks` |
| `registerShape(name, ShapeHook)`, `registerModifier(name, ModifierHook)` | Add a named hook ([Hooks](#hooks)); errors when full, duplicate or the name is invalid |
| `clear()` | Remove everything |
| `ownerAlive(tag)` | Whether any emitter carries `tag` |

An `Instance` is `{ x, y, size, rotation, color, region, blend, layer, scale_y, builtin, stroke }`: the centre in the effect's
space, pixels (the width: the longer sprite edge, or the length along the motion with `stretch`), radians clockwise, straight
RGBA with the tint and over-lifetime multipliers applied, the sprite set's region id (`Instance.no_region` for a solid square
or a built-in shape), the renderer's blend and layer, the height over the width (1 for a square particle), the built-in shape
(`.none` for sprites and solid squares) and its ring `stroke`. The last three are new in 0.2.1 and have defaults, so code that
builds or reads instances by field keeps compiling.

- **Handles** are generation-checked (`collections.Handle`): a reused slot never answers to an old handle.
- **Pools:** a full emitter pool refuses a `play`; a full particle pool, or an effect at its `max_particles`, drops the
  new particle. Both are counted in `stats`, and a step computes each emitter's room first, so a flood (a heavy burst, a
  long step) costs one subtraction, not one attempt per particle. Nothing allocates after `init`.
- **A step** advances every emitter that existed before it (clock, emission), integrates every particle by the full `dt`
  (a particle spawned in a step has already moved once), removes the dead (running `on_death` sub-emitters) and releases
  finished emitters. Integration per particle: `v += gravity * dt; v *= exp(-drag * dt); position += (v + over-lifetime
  velocity) * dt`. Custom modifiers run after the integration and before the removal ([Hooks](#hooks)). Rate emission does not spread spawns inside a step; at 60 Hz that is invisible.
- **Determinism:** every draw is GabKit's `Rng`, one stream per emitter seeded from the play seed. The same seed, play
  sequence and `dt` sequence give identical instances. Presentation float math is otherwise ordinary.
- **Lifetime of definitions:** an effect, and the effects nested in its sub-emitters, must outlive its emitters.

### Stateless mode

`System` keeps its particles between steps, so a picture depends on every `dt` that led to it. When the picture must be a pure
function of time (a still frame for a shot or a rewind bar, a replay that has to match a recording, an effect placed from a game
clock) use the stateless mode:

```zig
var buf: [256]particles.Instance = undefined;
const n = particles.stateless.emit(&effect, .{ .seed = entity_id, .at = .{ x, y }, .sprites = set }, now_seconds, &buf);
```

`emit(effect, options, now, out)` writes the instances of `effect` at `now` seconds after it started and returns the count. Nothing
is stored. Each particle has an id (its emission index in its cycle, or for a burst the fire and the index in it), its random
draws come from GabKit's `Rng` seeded by a hash of `(seed, id)`, and its place at `now` is that start state moved forward in fixed
steps of `stateless.step_seconds` (1/60) from its birth time with the same integration a `System` uses. So the same
`(effect, options, now)` always gives the same instances, in any order of calls, at any frame rate, forward or backward, and it
allocates nothing. A `now` that is not finite, or before the effect starts, gives no instances. Rate emission starts its first particle at time 0 and then every `1 / rate` seconds; a burst fires at its
`time` (plus `interval` for repeats); a looping effect starts a new cycle every `duration`.

Options: `seed` (use an entity id so two effects in one frame differ), `at`, `scale`, `tint` and `sprites`, as for `play`. The
result is not the same particles a `System` would make from the same seed (the draws are keyed by id there, by order here), but
it looks the same kind of effect. It leaves out what needs state or a system: sub-emitters, custom spawn shapes (they spawn like a
point) and modifiers, `max_particles`, `setPosition` (the effect does not move) and `renderer.sort`.

- **Order and a full buffer.** The size of `out` is the cap. The walk goes newest cycle first, and inside a cycle the rate stream and
  then each burst, each newest first. When `out` is full it stops, so the oldest particles are the ones left out. The instances are
  written oldest first (inside a cycle that is the last burst first, then the earlier bursts, then the rate stream), or newest
  first with `renderer.sort = .youngest_first` (the rate stream first, then the bursts). The rate stream and the bursts of one cycle are
  runs of their own, not merged by birth time, so across them the oldest-first order is by run, not exact.
- **Cost.** A particle costs one fixed step per 1/60 s of age, so it suits tens to a few hundred particles per effect, not the
  2,000 of a stress effect. A call is bounded: it starts at most `stateless.max_candidates` (65,536) particles, shares
  `stateless.step_budget` (about a million) integration steps between them, and looks back at most `stateless.max_cycles` (4,096)
  cycles of a looping effect. Every particle takes at least 16 steps, so the real bound is about `step_budget` plus 16 times
  `max_candidates` (about two million steps). Past the step budget the older particles integrate in coarser steps. The result is
  still a pure function of the inputs, but it is not continuous in time there: an old particle can jump between two frames when
  the budget pressure changes. Past the other two limits the oldest particles are left out. Times above 10^12 seconds are held at
  it, and a time beyond 4e15 cycles of a tiny `duration` is held at that.

The engine's `gallery` plugin drives this mode from a clock you can pause and scrub, and takes a still per scene
(docs/dev-loop.md "Effect gallery").

### Hooks

Two extension points keep the module small and let a game add behaviour on the same data path: a **custom spawn shape**
and a **custom over-lifetime modifier**. Both are registered on the `System` by name, and effect data refers to them
by name, so a `.zon` file (hot-reloaded like any other) can use them. `src/particles/hooks.zig` has the types and
`src/particles/examples.zig` the samples: `Spiral` (shape), `Swirl` and `Turbulence` (modifiers). `fx-preview` registers
them as `"spiral"`, `"swirl"` and `"shake"`, and `host/tools/fx/hooked.zon` is an effect that uses a spiral shape and the shake
modifier (about 2,000 live particles; it runs in the examples test and `fx-preview --check`).

```zig
var spiral: particles.examples.Spiral = .{};
var swirl: particles.examples.Swirl = .{};
try system.registerShape("spiral", spiral.hook());        // owners must outlive the system
try system.registerModifier("swirl", swirl.hook());
// effect.zon: .shape = .{ .kind = .custom, .custom = "spiral", .radius = 40, .arc = 270 },
//             .over_lifetime = .{ .custom = "swirl", .custom_params = .{ 120, 0, 0, 0 } },
```

A hook is `{ owner: *anyopaque, vtable: *const VTable }`, called with the owner first (the style of the host's hook kit,
`host/src/gpu/hook.zig`).

| Hook | Called | Receives | Returns |
|---|---|---|---|
| `ShapeVTable.sample(owner, *const ShapeContext)` | once per particle spawned from the shape | the emitter's `rng`, the play `scale`, the effect's `shape` fields, the cycle `time` (0..1), the two uniform draws `u` and the cone deviation `jitter` the system takes for every shape | `ShapeSample{ x, y, dir }`: the offset in the effect's units (the system applies the play scale), the direction in degrees (null: `shape.angle + jitter`; `random_direction` overrides) |
| `ModifierVTable.apply(owner, *Batch)` | once per emitter per step, for an emitter that has live particles, as one batch | views of the emitter's particle columns (`x`, `y`, `vx`, `vy`, `size`, `rot`, `color` writable; `age`, `lifetime`, `seed` read-only) through `index`, plus `dt`, `scale`, `local`, `origin`, `time`, `params` (`custom_params`) and the emitter's `rng` | nothing: it edits the columns |

- **Registry.** Fixed capacity, 16 shapes and 16 modifiers, in two separate tables (the same name is free in each).
  `registerShape` / `registerModifier` return `error.RegistryFull`, `error.DuplicateName` or `error.InvalidName` (empty
  or over 32 bytes); names are copied, nothing allocates. Register before the first `play` that needs the hook.
- **Resolution** happens in `play` and is cached in the emitter, so a step never looks up a name. Sub-emitter effects
  resolve through the same system when their parent's event plays them. A hook registered after a `play` serves only
  later plays.
- **Unknown name (decision).** The effect plays without the hook and `stats.unknown_hooks` counts it per play: an unknown
  shape behaves as `.point` (the particle spawns at the emitter, direction from `angle` and `spread`), an unknown modifier
  is not run. `validate` accepts any name of 1 to 32 bytes (the registry is a run-time fact, and a shared effect file
  must not fail to load in a tool that registered fewer hooks), but rejects `.custom` without a name and non-finite
  `custom_params`. For a `.custom` shape, `radius`, `arc` and `size` only have to be finite (the hook reads them as it likes: an
  arc of 540, a negative size), where the built-in shapes keep their ranges. Check `stats.unknown_hooks` in a debug build.
- **Modifier step order.** Inside one `step`: emitters advance (clock, emission, spawns), every particle integrates
  (gravity, drag, over-lifetime velocity and radial, rotation), **then the modifiers run**, then dead particles are
  removed. A modifier therefore sees this step's age and the positions already integrated; a velocity it changes moves the
  particle from the next step on, and a particle that dies this step is still offered once. The column values are the
  *base* values; the built-in `over_lifetime` size, colour and alpha curves are applied when the instance is
  emitted, on top of what the modifier wrote.
- **Hooks must not call into the `System`** (`play`, `stop`, `clear`, `step`, `emit`): it is mid-update while a hook runs. A debug
  build panics; a release build ignores the call (`play` returns `Handle.none`, `emit` returns 0, `stop`, `clear` and `step` do
  nothing). Reading the hook's own `Batch` and drawing from its `rng` is the whole interface.
- **Modifier output is cleaned.** After each `apply` the system cleans that batch's particles only: a non-finite position,
  velocity, rotation or colour channel becomes 0 and the size is `max(size, 0)` (non-finite counts as 0), like the shape hook's
  offset and direction; a particle whose x or y was not finite also gets size 0, so it is hidden instead of drawn at the origin. Emitters without a hook pay nothing for this, and `emit` never sees NaN or infinity from a modifier. A
  size of 0 is not drawn (the host adapter skips it).
- **Determinism and cost.** Hooks take their randomness only from the `rng` they are handed, so one seed and one step
  sequence still give one result (the modifier's draws shift the emitter's later spawns, so keep a modifier's draw count
  independent of timing if you rely on that). The modifier pass is skipped entirely while no live emitter names a hook,
  and gathers each hooked emitter's particles with a counting pass into the buffers `emit` uses, so it allocates nothing.
  Effects without hooks give byte-identical instances to before the hooks existed.

## Drawing (host adapter)

`host.particles` (`host/src/particles.zig`) fills the host's draw data from instances. Like `Drawer.loadSpriteSet` it
takes the instances and the sprite set structurally (`particles.Instance`, `anim.SpriteSet`), so the host package imports
neither module. **The default path is the instanced particle layer** (`Layer.particles`, `docs/host.md`): one draw per
blend, with rotation, a per-particle straight tint (alpha included) and flip done in the vertex shader, and 32 bytes per
particle instead of a `gpu.World` quad (4 vertices) each:

```zig
const sheet = try drawer.loadSpriteSheet(set, pages, .{});    // once; set.regions is the 28-byte gk_anim.Region
const n = system.emit(&instances);
var layers: [host.particles.layer_blends.len]gpu.Layer = undefined;   // at most one per blend
const used = host.particles.particleLayers(&layers, &records, instances[0..n], set, sheet, .{ .origin = view_origin, .scale = view_scale, .diag = &diag });
// submit `used` in paint order (`gpu.Frame.layers`, with `.ui` and other layers around it)
```

- `View.material` (default `.default`) is the material of every layer `particleLayers` returns: the built-ins and a
  registered custom shader draw particles as they draw sprites ([host.md, "Sprite materials"](host.md#sprite-materials)).
  Tint is the material's source tint and the low byte of the record's `reserved` is its per-instance amount (the adapter
  writes 0).
- `particleLayers` fills `records` (a `[]gpu.ParticleInstance` with room for every instance) through `particleInstances`
  once per host blend (`straight_alpha`, `premultiplied_alpha`, `additive`, `additive_premultiplied`) and returns one
  `gpu.ParticleLayer` per blend that has particles, borrowing `records`. **One particle layer per blend mode:** the host
  blend follows the instance's effect blend and its page's alpha mode (`hostBlend`), so a set with several pages of
  different alpha modes can need up to four. `particleInstances(out, instances, set, diag, blend)` is the single-blend
  building block. The record's anchor is the pivot's position after turning the frame about its centre, `scale` is the
  size over the frame's longer edge, `scale_y` is the vertical scale (0, meaning the same, when the instance is square),
  `rotation` is the instance's, and `tint` is the
  straight colour and alpha (the shader premultiplies for premultiplied blends).
- Draw order is blend by blend (the order of `layer_blends`), not the emit order, so particles of different blends do
  not interleave by `renderer.layer` or emitter. Within a blend the emit order holds. When exact interleaving matters,
  use `world`, which draws one command per instance in emit order.
- An instance without a region is a solid square, which the particle layer cannot draw: `particleInstances` skips it and
  counts it in `diag.solids`. `host.particles.solids(&squares, instances[0..n], view)` writes those as `gpu.World` solid
  squares (the same ones `world` draws, without rotation, `size * scale_y` high) to submit as a `.world` layer after the particle layers, so
  they sit on top rather than in emit order. `fx-preview` does this, so an effect without a `.texture` draws fully in
  both modes.
- Built-in shapes (`Instance.builtin`) have no region and no sprite. The particle layer skips them and counts them in
  `diag.shapes`. `host.particles.shapes(&out, instances[0..n], view)` writes them as `gpu.Shape`s (`max_shapes_per_instance`
  = 2 each: a glow is two discs, a comet a tail and a head) to submit as `.shape` commands of a `.world` layer, after the
  particle layers. `Drawer.enableShapes()` must have been called, or the frame fails with `error.ShapesNotEnabled`. `world`
  puts them into its list in place, so they interleave with sprites in emit order. Zero-size built-ins draw nothing.
- `world` writes one `gpu.World` per instance (or per shape of a built-in, so it can write more commands than instances; its
  result is the number of commands): a sprite with the region's page, rotation, a per-particle tint
  (premultiplied for the premultiplied blends) and the blend mapped from the effect and the page's alpha mode. An
  instance without a region becomes a solid square (which does not rotate); so does one naming a region the set lacks,
  which is also counted in the caller-owned `diag.unknown_regions` (the adapter keeps no global state). A sprite is `size * scale_y` high. Sprites rotate and scale about the centre of
  the **untrimmed** frame, so trimmed and off-centre-pivot art behaves.
- The army sprite layer (`Layer.sprites`) has no rotation, per-sprite tint or per-sprite blend, so it cannot draw
  fading, spinning particles. `spriteInstances` fills its 16-byte records anyway for the cases it fits (a crowd of upright,
  uniformly coloured particles; the layer carries one tint and blend); it drops rotation, colour and the height scale, and skips built-ins.
- A sprite instance whose height scale is zero, negative or not finite draws nothing in the particle layer and UI nodes (a
  `scale_y` of 0 in a record would mean "same as the width"). A solid square cannot follow `renderer.stretch`, so a stretched
  effect needs a sprite or a built-in shape.
- UI particle nodes (`uiParticles`) draw sprites only for now: built-in shapes in a UI effect are skipped and counted in `diag.shapes`.
- On the 2,000-particle `stress.zon` (additive, one blend) the particle layer draws in 1 draw with about 63 KB uploaded
  per frame against 634 KB for `world`, and the drawer's prepare plus staging drops from about 0.077 ms to 0.0024 ms
  (ReleaseFast, llvmpipe; `fx-preview --check` against `--check --world`). The adapter fill is about equal (0.08 ms, mostly
  `emit`), so the saving is in the drawer and the upload.

## In the UI

A `gk_ui` node with `.particles` plays an effect inside a screen, at the node's place in the paint order, under its clip,
soft mask and paint pose ([ui-stack.md](ui-stack.md#ui-particles), `gk_ui_fx`). The effect files are the same; what
changes is the space and the shape:

- **Node-local space.** Positions are canvas pixels from the centre of the node's rectangle, whatever the effect's
  `space`: the node's frame already moves with the node, so a rotating or scrolling parent carries its particles.
- **Emission from the rectangle.** A `.rectangle` shape with `edge = true` spawns on its outline instead of inside it
  (the random stream does not depend on `edge`). A UI node with `emit = .area` or `.outline` replaces the effect's shape
  with a rectangle of the node's size (filled, or `edge`), `.effect` keeps the effect's own shape.
- **Real time.** A UI node steps with the real `dt` by default, so effects keep playing while the game is paused.
- **One system per node,** its pools reserved at bind from the effect's `max_particles` (and its sub-emitters'), so
  `burst`, `play` and `step` allocate nothing.
- **Fly.** Fly-to-target is a UI feature, not an effect: it reuses an effect's texture, size and colour for a flock of
  sprites on a bezier path.

## Hot reload

```zig
var watcher = try particles.Watcher.init(gpa, io, "fx/hit_spark.zon", &report_writer, .{ .sprites = set });
// every frame:
if (watcher.update(dt, &report_writer)) { /* a new definition took over */ }
const h = watcher.play(&system, at, .{});   // plays the current definition
watcher.collect(&system);
```

- The watcher looks at the file's modification time and size at most once per second (`update` takes the frame time, it
  reads no clock), re-parses, validates and swaps the definition used by **new** plays.
- **Running instances keep the old definition until they finish.** `Watcher.play` tags emitters (its options have no
  `owner`; the tag is a per-watcher id in the high 16 bits and the generation in the low 16, so several watchers can share
  one system) and `collect` keeps a replaced generation alive until no emitter carries its tag. `watcher.effect()` is
  valid only until the next `update` that returns true; play through `watcher.play`.
- **With UI particles** (`gk_ui_fx.Fx`, [ui-stack.md](ui-stack.md#ui-particles)) the `Fx` plays through its own systems, not
  `Watcher.play`, so no emitter tag keeps an old generation alive: `update` only retires the old one, and the next
  `watcher.collect` frees it. In the frame `update` returns true, call `fx.setEffects(&tree, entries)` with the new
  `watcher.effect()` **before `watcher.collect` and before any other `Fx` call** (`step`, `fly`, `burst`); when it
  returns the `Fx` holds nothing of the old definition.
- A file that cannot be read, parsed or validated keeps the current definition. The diagnostic goes to `report` once per
  change. Source nested deeper than `particles.max_nesting` (64 braces) is refused before parsing: std's parser recurses per
  level.
- Allocation happens only when a file loads. This is a desktop development tool; shipped games import the `.zon` at
  compile time.

## Preview tool

```sh
cd host
zig build fx-preview -- <effect.zon> [--sprites <baked set prefix>] [--watch] [--shot out.png] [--seconds S] [--check] [--world] [--stateless] [--time-scale K]
```

Run from the repository root by the build step, so paths are relative to it. It opens a window with a dark background and
plays the effect at the centre (replayed half a second after it finishes); click to play it at the cursor; counts go to
the log. It draws through the instanced particle layer; `--world` draws per-particle `gpu.World` quads instead, for
comparison. `--watch` reloads the file when it changes. Without `--sprites` it draws with the built-in `fx` set generated by
`tools/fx-gen.zig` (clips `dot`, `star`, `ring`, `spark`, `smoke`, `coin`, `twinkle`; no third-party art); a baked set
prefix names `<prefix>.gkss` and `<prefix>-0.png`, ... from `zig build sprite-bake`.

- `--shot out.png --seconds S` simulates S seconds (default 0.4) of a fresh play offscreen and writes one frame.
- `--stateless` draws with `particles.stateless` at a clock that runs from 0 (in a window) or at `--seconds` (with `--shot`). With
  `--shot` it renders the still twice, with other times drawn in between, compares the two images and fails unless they are
  identical. It is not combined with `--check`.
- `--time-scale K` sets the system's `time_scale`.
- `--check` is headless (`host/tools/fx/stress.zon` is its high-volume case). It plays the effect for 480 fixed steps, with offscreen rendering when a GPU device exists, and
  prints particles peak, emitted, dropped, instances drawn, draws, the median step time, the median adapter fill time
  (drain plus records), the median drawer prepare time (prepare plus staging), the median upload bytes per frame, and the
  allocation bytes and calls through a counting allocator over the 300 measured frames. It fails on any warm allocation.

`cd host && zig build test` runs `--check` for each example and the adapter's unit tests; `zig build test-particles-adapter`
runs only the adapter's. The 0.2.1 examples are `sparks_stretched` (pills, stretched), `comet_shots` (comets, stretched),
`glow_embers` (glows), `shockwave_rings` (rings, separate axes) and `blobs_squash` (discs, separate axes), all without art.

## Benchmark vs Effekseer

`zig build fx-bench -Deffekseer=true` (`host/tools/fx-bench.zig`) plays the same effect shape in both systems in one offscreen frame loop and prints
the tables below. Run it from `host/`:

```sh
cd host
VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.x86_64.json taskset -c 6-11 \
  zig build fx-bench -Deffekseer=true -- --counts 500,2000,10000 [--frames 600] [--shot-dir artifacts/fx-bench] [--shot-count 2000]
```

**Machine and date:** homefed (Core i5-13600KF, 6 P-cores + 8 E-cores; the run is pinned to P-core threads 6-11 so a thread never lands on an
E-core), lavapipe (llvmpipe, LLVM 22.1.8) at 800x600, Zig 0.17.1, ReleaseFast, 2026-11-21. 600 warm and 600 measured frames at 60 Hz; each cell is
the median of three full runs (medians and 95th percentiles per run). CPU time is the thread CPU clock, so lavapipe's own worker threads do not
count. **GPU time is not measured**: lavapipe is a CPU rasterizer and says nothing about a phone's GPU.

**Workload.** K staggered plays of one finite sprite effect, each replayed every 3 s so the live count is steady, spread over the screen at the
same positions in both systems; K comes from a one-play calibration so both reach about the same live count (the tables show the real counts).
Effekseer plays its own MIT sample `Simple_Sprite_FixedYAxis.efk` (`host/tests/data/efk/`, the closest plain sprite emitter among the samples:
60 sprites per second for 1.2 s from a horizontal line, 1.6 s lifetime, textured with the soft dot `Particle01.png`, random pastel colour, almost
static). Our effect is `host/tools/fx/bench_stream.zon`, matched to it: the same rate, emission time, lifetime, line spawn, additive soft-dot
sprite (the fx set's `dot`), random colour between two pastels, alpha fading over life. Differences: Effekseer's sprites are about six times
taller than wide (our sprites are square, so ours look like round dots, theirs like vertical streaks), its colour is a random hue and ours a
random mix of two pastels, its blend and motion were matched by eye (the blend is not readable from the file, and the sample is binary), and its
nodes are 3D (one root instance per play is subtracted from the live count). The shots (`artifacts/fx-bench/fx-bench-<system>-2000.png`, written
by the run) show dense additive blobs saturating to white on horizontal lines; Effekseer's and ours are comparable in density, colour family and
blend, not pixel-alike, and the `gabkit-particle-layer` shot is indistinguishable from the `gabkit` (`world`) one.

**Columns.** `gabkit`: `System.step`, `System.emit` and `host.particles.world` (one `gpu.World` sprite per particle, rotation, colour and
blend per particle). `gabkit-particle-layer`: the same simulation drawn through `host.particles.particleLayers` and the instanced particle layer
(`Layer.particles`, one 32-byte record and one draw per blend); it draws the same picture as `world` (colour, fade, rotation).
`effekseer`: `Manager.update`, then `Layer.external` (record and upload inside the drawer's prepare, replay in its render pass).


#### 500 live particles

| per frame | gabkit | gabkit-particle-layer | effekseer |
|---|---:|---:|---:|
| live particles, mean (peak) | 499 (500) | 499 (500) | 513 (528) |
| plays of the effect (K) | 13 | 13 | 13 |
| simulation, ns median / p95 | 3219 / 3584 | 3216 / 3543 | 34969 / 37492 |
| draw build (emit + adapter \| camera), ns median / p95 | 10073 / 10990 | 10039 / 10970 | 258 / 341 |
| drawer prepare (setup, geometry, staging, Effekseer record + upload), ns median / p95 | 15471 / 16683 | 1409 / 1784 | 40598 / 44654 |
| drawer encode + submit, ns median / p95 | 2131 / 3181 | 2172 / 3037 | 4419 / 7288 |
| total effect CPU, ns median / p95 | 31065 / 33561 | 16948 / 19420 | 80234 / 89073 |
| total effect CPU per particle, ns median | 62.2 | 34.0 | 156.5 |
| empty-frame floor inside the total, ns median | 2030 | 2006 | 1997 |
| total minus floor per particle, ns median | 58.2 | 29.9 | 152.6 |
| draw calls (Effekseer: recorded | drawer) | 1.0 | 1.0 | 12.3 \| 12.3 |
| upload bytes, mean (Effekseer: recorded | drawer) | 159745 | 15975 | 49226 \| 0 |
| GabKit allocation, bytes (calls) over warm frames | 0 (0) | 0 (0) | 0 (0) |
| Effekseer hook allocation, bytes (calls) over warm frames | n/a | n/a | 2927312 (7582) |
| memory after warm-up: counted live | C heap delta, bytes | 167150 \| 1434416 | 112222 \| 791216 | 7253702 \| 18418928 |

#### 2000 live particles

| per frame | gabkit | gabkit-particle-layer | effekseer |
|---|---:|---:|---:|
| live particles, mean (peak) | 1997 (1998) | 1997 (1998) | 2012 (2062) |
| plays of the effect (K) | 52 | 52 | 51 |
| simulation, ns median / p95 | 12101 / 12665 | 12060 / 13029 | 150091 / 176152 |
| draw build (emit + adapter \| camera), ns median / p95 | 41735 / 43440 | 41857 / 45412 | 651 / 790 |
| drawer prepare (setup, geometry, staging, Effekseer record + upload), ns median / p95 | 58359 / 61321 | 3031 / 3681 | 165331 / 186443 |
| drawer encode + submit, ns median / p95 | 2958 / 5193 | 2763 / 4863 | 13250 / 15332 |
| total effect CPU, ns median / p95 | 115409 / 121494 | 59613 / 65519 | 329950 / 374350 |
| total effect CPU per particle, ns median | 57.8 | 29.9 | 164.0 |
| empty-frame floor inside the total, ns median | 2024 | 2007 | 2205 |
| total minus floor per particle, ns median | 56.8 | 28.8 | 162.9 |
| draw calls (Effekseer: recorded | drawer) | 1.0 | 1.0 | 48.2 \| 48.2 |
| upload bytes, mean (Effekseer: recorded | drawer) | 638979 | 63898 | 193120 \| 0 |
| GabKit allocation, bytes (calls) over warm frames | 0 (0) | 0 (0) | 0 (0) |
| Effekseer hook allocation, bytes (calls) over warm frames | n/a | n/a | 11486560 (29750) |
| memory after warm-up: counted live | C heap delta, bytes | 614152 \| 1502800 | 409224 \| 226864 | 11451598 \| 22458432 |

#### 10000 live particles

| per frame | gabkit | gabkit-particle-layer | effekseer |
|---|---:|---:|---:|
| live particles, mean (peak) | 9984 (9984) | 9984 (9984) | 10019 (10262) |
| plays of the effect (K) | 260 | 260 | 254 |
| simulation, ns median / p95 | 65385 / 73327 | 62208 / 69045 | 2061158 / 2409102 |
| draw build (emit + adapter \| camera), ns median / p95 | 254978 / 290030 | 227165 / 255597 | 1091 / 1639 |
| drawer prepare (setup, geometry, staging, Effekseer record + upload), ns median / p95 | 506928 / 609979 | 23212 / 30327 | 1597293 / 1757881 |
| drawer encode + submit, ns median / p95 | 17969 / 20841 | 10855 / 16323 | 42346 / 47471 |
| total effect CPU, ns median / p95 | 839160 / 987910 | 323020 / 363878 | 3707015 / 4192382 |
| total effect CPU per particle, ns median | 84.1 | 32.4 | 370.0 |
| empty-frame floor inside the total, ns median | 1982 | 2010 | 2019 |
| total minus floor per particle, ns median | 83.9 | 32.2 | 369.8 |
| draw calls (Effekseer: recorded | drawer) | 1.0 | 1.0 | 170.1 \| 170.1 |
| upload bytes, mean (Effekseer: recorded | drawer) | 3194880 | 319488 | 961814 \| 0 |
| GabKit allocation, bytes (calls) over warm frames | 0 (0) | 0 (0) | 0 (0) |
| Effekseer hook allocation, bytes (calls) over warm frames | n/a | n/a | 57208208 (148168) |
| memory after warm-up: counted live | C heap delta, bytes | 2997832 \| 7426832 | 1992904 \| 1877328 | 33827298 \| 47712960 |

Rows: `simulation` is the play calls and `step` or `update`. `draw build` is our `emit` and adapter (Effekseer: camera update). `drawer prepare` is the
drawer's setup, geometry, staging and acquire stages (for Effekseer this is where it records its draws and uploads, `Layer.external`'s prepare);
`drawer encode + submit` follows. `total` is the sum of the four, including an empty frame's own cost (`floor`, shown separately and subtracted in
the next row). Draw calls and upload bytes are per frame; Effekseer shows its own recorded count and bytes, then the drawer's. Allocation is over the
600 measured frames: GabKit's counting allocator, and Effekseer's custom-allocator hooks (its other C++ `new` is not counted). Memory is the live bytes
the counting allocators hold after warm-up (Effekseer's instance pool is preallocated from `max_instances`, so it is a ceiling-based figure),
then the glibc heap growth, which also includes driver allocations and is only a rough pointer.

**Reading.** On this desktop CPU, for this workload: our simulation costs about 6 to 7 ns per particle against 70 to 210 ns for Effekseer
(`Manager.update`); our whole per-frame effect cost (simulation, draw build, drawer) is 2.6 to 4.4 times lower with `world` sprites and 4.7 to 11.5
times lower with the particle layer, which is itself 1.8 to 2.6 times cheaper than `world` for the same picture; after warm-up we allocate nothing
while Effekseer still allocates through its hooks every frame (about 19 KB per frame at 2,000 particles). Effekseer does more per particle (3D
transforms, per-node parameters, a general renderer interface) and records about one draw call per play (170 at 10,000 particles) where ours issues
one. What the particle layer removes from `world` is the drawer's per-sprite geometry (the drawer prepare row drops by 11 to 22 times) and nine
tenths of the upload bytes; what it keeps is our simulation and `emit` plus the record fill, so the remaining cost is mostly `emit` and the adapter
(draw build), then the simulation.

**Caveats.** Desktop CPU only: no phone numbers yet, and a phone's ratios will differ (memory bandwidth, in-order cores, a real GPU driver). One
effect shape and one Effekseer sample: Effekseer's cost is far more sensitive to what an artist authors (ribbons, models, distortion) than ours is
to a `.zon`, and this workload is the cheap end of both. The equivalence limits above (aspect, colour, motion matched by eye) mean the two columns
draw similar, not identical, pictures. Per-particle figures of `gabkit` and `effekseer` grow with count (10,000 particles do not stay in cache the way 500 do), so read
the 2,000 table as the typical case. The machine was otherwise quiet for these runs; the three runs agreed within about 10 percent except for occasional single-run outliers (one
Effekseer run at 2,000 particles was 1.7 times slower), which the three-run median rejects. Read differences below about 10 percent as noise.

## For agents: writing an effect from a description

Start from the smallest effect and add one module at a time. Check it with `--shot` at a time where the effect is in
full swing, look at the picture, and adjust.

Template (a one-shot burst):

```zig
.{
    .duration = 0.3,                       // emission window of a one-shot
    .lifetime = .{ .range = .{ 0.4, 0.8 } },
    .speed = .{ .range = .{ 100, 300 } },
    .size = .{ .range = .{ 20, 40 } },
    .emission = .{ .bursts = .{.{ .count = 12 }} },
    .shape = .{ .random_direction = true },
    .over_lifetime = .{ .alpha = .{ .curve = .{ .{ 0, 1 }, .{ 1, 0 } } } },
    .texture = .{ .clip = "dot" },         // a clip of the game's sprite set; omit for solid squares
}
```

Recipes:

- **Burst out of a point:** `.bursts` with `.count`, `.shape = .{ .random_direction = true }`, a `speed` range, `drag` 3 to
  6 so it blooms and stops, alpha curve to 0.
- **Fountain or coins:** `.shape = .{ .angle = -90, .spread = 60 }`, high `speed`, `gravity = .{ 0, 900 }`.
- **Smoke or dust:** big soft sprite, `size` curve growing (0.5 to 1.6), alpha fading, low speed with `drag` 2, a small
  negative `gravity` y to rise, `angular_velocity` range for variety, `.alpha` blend.
- **Glow or aura (looping):** `.looping = true`, `.emission = .{ .rate = 20 }`, `.space = .local` so it follows the
  character, `.renderer = .{ .blend = .additive }`, small particles rising with an alpha curve 0, 1, 0.
- **Ring or shockwave:** one particle (`.bursts = .{.{}}`), a ring sprite, `size` large with an `.eased` `out_cubic` curve
  from 0.1 to 1, alpha to 0.
- **Spark that twinkles:** a multi-frame clip with `.play = .fps` and `.random_start = true`.
- **Chained effects:** `.sub_emitters` with `.on_death` for a final puff or `.on_birth` for a trail of something. Write the
  child inline.
- **Variants without animation:** `.frames = .{ 3, 4, 5 }`, `.play = .still`, `.random_start = true`.
- **Streaks and shots with no art:** `.texture = .{ .builtin = .pill }` (or `.comet`), `.renderer = .{ .blend = .additive, .stretch =
  .{ .speed = 0.07 } }`, a small `size` (the thickness) and a fast `speed`.
- **Glowing orbs and embers with no art:** `.builtin = .glow`, additive, a larger `size`, an alpha curve 0, 1, 0.
- **Squash and stretch:** `.builtin = .disc` with `over_lifetime.size_x` and `size_y` curves that move in opposite directions.
- **A still frame that a replay must match:** `particles.stateless.emit` with an entity id as the seed ([Stateless mode](#stateless-mode)).
- **Heat, fire, energy:** `.additive`. **Smoke, dust, blood, leaves:** `.alpha`.

Pitfalls: `lifetime` and `duration` are different (a particle's life versus the emission cycle); a looping effect needs
`stop` to end; `texture.clip` names must exist in the set the system was given (`validate` with `.sprites` and the preview
check this); a `range` needs its ends in order; curve key times must ascend within 0..1.

## Limits

- 2D only. Particles do not collide or emit trails (`renderer.stretch` turns a particle to its velocity but draws one streak,
  not a trail of past positions); built-in shapes are not drawn by UI particle nodes; spawns are not spread inside a step; a
  step longer than many emission cycles walks each cycle. Per-segment easing is one easing per curve.
- Sub-emitter effects are inline; there is no by-name reference between effect files. Hooks are by name: at most 16 shapes
  and 16 modifiers per system, names up to 32 bytes, one custom shape and one modifier per effect, and a modifier runs
  once per emitter per step, not per particle.
