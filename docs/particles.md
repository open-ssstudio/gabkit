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
| `kind` | `.point` | all | `.point`, `.circle`, `.rectangle`, `.line` |
| `radius` | `0` | circle | Radius, pixels |
| `arc` | `360` | circle | Sector in degrees, centred on `angle`, in (0, 360] |
| `edge` | `false` | circle | Spawn on the rim only |
| `size` | `.{ 0, 0 }` | rectangle | Width and height |
| `length` | `0` | line | Length along x |
| `angle` | `-90` | all | Direction of travel (point, rectangle, line) or centre of the arc (circle: particles fly outward) |
| `spread` | `0` | all | Cone width in degrees: each particle deviates by up to half of it either way, 0..360 |
| `random_direction` | `false` | all | Ignore `angle` and `spread`: any direction |

Shapes are centred on the emitter. A cone is a `.point` (or a `.line`) with a `spread`.

### `over_lifetime`

Every field is optional (`null` skips it). Scalars are read at the particle's life.

| Field | Meaning |
|---|---|
| `velocity_x`, `velocity_y` | Pixels per second added to the motion (not integrated into the base velocity) |
| `radial` | Pixels per second away from the spawn centre |
| `size` | Multiplies the start size |
| `color` | Colour multiplied into the start colour |
| `alpha` | Multiplies the colour's alpha |
| `angular_velocity` | Degrees per second added to the rotation |

### `texture`

| Field | Default | Meaning |
|---|---|---|
| `frames` | `.{}` | Region ids of the sprite set. Empty with no `clip`: the host draws a solid square |
| `clip` | `null` | A clip of the sprite set **by name**; its frames replace `frames`. Setting both is an error |
| `play` | `.over_lifetime` | `.over_lifetime` spreads the frames evenly over the particle's life; `.fps` advances `fps` frames per second from birth; `.still` shows one frame for the whole life |
| `fps` | `12` | For `.fps` |
| `loop` | `true` | For `.fps`: wrap, or hold the last frame |
| `random_start` | `false` | Start on a random frame (a random variant for `.still`, a phase offset otherwise) |

### `renderer`

| Field | Default | Meaning |
|---|---|---|
| `blend` | `.alpha` | `.alpha`, `.additive`, `.premultiplied`. The host adapter maps `.alpha` and `.additive` to the premultiplied or straight host blend that matches the sprite page's alpha mode; `.premultiplied` always means premultiplied-over, so use it only with premultiplied art |
| `sort` | `.none` | Draw order of this instance's particles: `.oldest_first` draws the oldest first (youngest on top), `.youngest_first` the reverse |
| `layer` | `0` | Draw-order hint (`i8`). `emit` sorts by it, lowest first |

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
| `System.init(gpa, .{ .max_particles, .max_emitters, .seed = 0, .sprites = null })` | Preallocates the pools. `sprites` (an `anim.SpriteSet`) resolves `texture.clip` names |
| `play(effect: *const Effect, at: [2]f32, opts) Handle` | Starts an effect; returns `Handle.none` when the emitter pool is full. Options: `seed` (default: drawn from the system's stream), `scale` (sizes, speeds, shape dimensions, gravity, over-lifetime velocities), `tint` (RGBA multiplier), `owner` (an opaque tag) |
| `stop(h, .{ .clear = false })` | Stop emitting; particles finish, or vanish with `.clear = true`. A stale handle is ignored |
| `setPosition(h, at)` | New particles spawn there; in local space the live ones move with it |
| `alive(h)` | The handle's emitter still runs (emitting or with live particles) |
| `step(dt)` | One simulation step, seconds |
| `emit(out: []Instance) usize` | Fills `out`, sorted by `renderer.layer`, then by emitter (older plays first), then the effect's `sort`. Returns the count; what does not fit (all of it for an empty `out`) is counted in `stats.truncated`. Cost is linear: emitters are sorted, particles are grouped by a counting pass, and only a group whose effect sorts is ordered (radix sort on the age rank) |
| `count()`, `emitterCount()`, `stats` | Live particles and emitters; `spawned`, `died`, `dropped`, `emitters_dropped`, `peak_alive`, `truncated` |
| `clear()` | Remove everything |
| `ownerAlive(tag)` | Whether any emitter carries `tag` |

An `Instance` is `{ x, y, size, rotation, color, region, blend, layer }`: the centre in the effect's space, pixels
(longer sprite edge), radians clockwise, straight RGBA with the tint and over-lifetime multipliers applied, the sprite
set's region id (`Instance.no_region` for a solid square), and the renderer's blend and layer.

- **Handles** are generation-checked (`collections.Handle`): a reused slot never answers to an old handle.
- **Pools:** a full emitter pool refuses a `play`; a full particle pool, or an effect at its `max_particles`, drops the
  new particle. Both are counted in `stats`, and a step computes each emitter's room first, so a flood (a heavy burst, a
  long step) costs one subtraction, not one attempt per particle. Nothing allocates after `init`.
- **A step** advances every emitter that existed before it (clock, emission), integrates every particle by the full `dt`
  (a particle spawned in a step has already moved once), removes the dead (running `on_death` sub-emitters) and releases
  finished emitters. Integration per particle: `v += gravity * dt; v *= exp(-drag * dt); position += (v + over-lifetime
  velocity) * dt`. Rate emission does not spread spawns inside a step; at 60 Hz that is invisible.
- **Determinism:** every draw is GabKit's `Rng`, one stream per emitter seeded from the play seed. The same seed, play
  sequence and `dt` sequence give identical instances. Presentation float math is otherwise ordinary.
- **Lifetime of definitions:** an effect, and the effects nested in its sub-emitters, must outlive its emitters.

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

- `particleLayers` fills `records` (a `[]gpu.ParticleInstance` with room for every instance) through `particleInstances`
  once per host blend (`straight_alpha`, `premultiplied_alpha`, `additive`, `additive_premultiplied`) and returns one
  `gpu.ParticleLayer` per blend that has particles, borrowing `records`. **One particle layer per blend mode:** the host
  blend follows the instance's effect blend and its page's alpha mode (`hostBlend`), so a set with several pages of
  different alpha modes can need up to four. `particleInstances(out, instances, set, diag, blend)` is the single-blend
  building block. The record's anchor is the pivot's position after turning the frame about its centre, `scale` is the
  size over the frame's longer edge, `scale_y` stays 0 (uniform), `rotation` is the instance's, and `tint` is the
  straight colour and alpha (the shader premultiplies for premultiplied blends).
- Draw order is blend by blend (the order of `layer_blends`), not the emit order, so particles of different blends do
  not interleave by `renderer.layer` or emitter. Within a blend the emit order holds. When exact interleaving matters,
  use `world`, which draws one command per instance in emit order.
- An instance without a region is a solid square, which the particle layer cannot draw: `particleInstances` skips it and
  counts it in `diag.solids`. `host.particles.solids(&squares, instances[0..n], view)` writes those as `gpu.World` solid
  squares (the same ones `world` draws, without rotation) to submit as a `.world` layer after the particle layers, so
  they sit on top rather than in emit order. `fx-preview` does this, so an effect without a `.texture` draws fully in
  both modes.
- `world` writes one `gpu.World` per instance: a sprite with the region's page, rotation, a per-particle tint
  (premultiplied for the premultiplied blends) and the blend mapped from the effect and the page's alpha mode. An
  instance without a region becomes a solid square (which does not rotate); so does one naming a region the set lacks,
  which is also counted in the caller-owned `diag.unknown_regions` (the adapter keeps no global state). Sprites rotate and scale about the centre of
  the **untrimmed** frame, so trimmed and off-centre-pivot art behaves.
- The army sprite layer (`Layer.sprites`) has no rotation, per-sprite tint or per-sprite blend, so it cannot draw
  fading, spinning particles. `spriteInstances` fills its 16-byte records anyway for the cases it fits (a crowd of upright,
  uniformly coloured particles; the layer carries one tint and blend); it drops rotation and colour.
- On the 2,000-particle `stress.zon` (additive, one blend) the particle layer draws in 1 draw with about 63 KB uploaded
  per frame against 634 KB for `world`, and the drawer's prepare plus staging drops from about 0.077 ms to 0.0024 ms
  (ReleaseFast, llvmpipe; `fx-preview --check` against `--check --world`). The adapter fill is about equal (0.08 ms, mostly
  `emit`), so the saving is in the drawer and the upload.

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
- A file that cannot be read, parsed or validated keeps the current definition. The diagnostic goes to `report` once per
  change. Source nested deeper than `particles.max_nesting` (64 braces) is refused before parsing: std's parser recurses per
  level.
- Allocation happens only when a file loads. This is a desktop development tool; shipped games import the `.zon` at
  compile time.

## Preview tool

```sh
cd host
zig build fx-preview -- <effect.zon> [--sprites <baked set prefix>] [--watch] [--shot out.png] [--seconds S] [--check] [--world]
```

Run from the repository root by the build step, so paths are relative to it. It opens a window with a dark background and
plays the effect at the centre (replayed half a second after it finishes); click to play it at the cursor; counts go to
the log. It draws through the instanced particle layer; `--world` draws per-particle `gpu.World` quads instead, for
comparison. `--watch` reloads the file when it changes. Without `--sprites` it draws with the built-in `fx` set generated by
`tools/fx-gen.zig` (clips `dot`, `star`, `ring`, `spark`, `smoke`, `coin`, `twinkle`; no third-party art); a baked set
prefix names `<prefix>.gkss` and `<prefix>-0.png`, ... from `zig build sprite-bake`.

- `--shot out.png --seconds S` simulates S seconds (default 0.4) of a fresh play offscreen and writes one frame.
- `--check` is headless (`host/tools/fx/stress.zon` is its high-volume case). It plays the effect for 480 fixed steps, with offscreen rendering when a GPU device exists, and
  prints particles peak, emitted, dropped, instances drawn, draws, the median step time, the median adapter fill time
  (drain plus records), the median drawer prepare time (prepare plus staging), the median upload bytes per frame, and the
  allocation bytes and calls through a counting allocator over the 300 measured frames. It fails on any warm allocation.

`cd host && zig build test` runs `--check` for each example and the adapter's unit tests.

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
- **Heat, fire, energy:** `.additive`. **Smoke, dust, blood, leaves:** `.alpha`.

Pitfalls: `lifetime` and `duration` are different (a particle's life versus the emission cycle); a looping effect needs
`stop` to end; `texture.clip` names must exist in the set the system was given (`validate` with `.sprites` and the preview
check this); a `range` needs its ends in order; curve key times must ascend within 0..1.

## Limits

- 2D only. Particles do not face their velocity, collide, or emit trails; spawns are not spread inside a step; a
  step longer than many emission cycles walks each cycle. Per-segment easing is one easing per curve.
- Sub-emitter effects are inline; there is no by-name reference between effect files.
