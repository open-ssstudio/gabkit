# UI motion standard

Owner decision 2026-11-26: the motion of the result demo is the standard for UI motion in every GabKit game. New
screens, popups and transitions follow these rules.

The standard is the **timing, the beats and the role of each element** (a transition edge, a title slam, a stamp, a
staggered list, a call to action), not the demo's look. Owner clarification 2026-11-26: games take the concept, not a
100 % copy; a game is not required to use the curvy wave edge, the striped ribbons, the paper or the palette. Each game
draws these elements in its own visual style. The reference implementation is `host/tools/result-demo.zig`
(`zig build result-demo -- --video out.mp4 --seconds 8`); read it next to this page. The tools are
[soft masks](ui-stack.md#soft-masks), [motions](motion.md) and [UI particles](ui-stack.md#ui-particles).

## Rules

1. **Transitions are a wipe behind a leading edge.** A screen or band enters and leaves behind a visible edge that
   reads as a layer (a decorated border with a soft drop shadow onto the layer below), with the wipe timing below.
   A bare crossfade is not the standard. The edge's shape and decoration belong to the game's style: the demo's
   S-curve with brush-stroke stripes is one example, a straight, angled or framed edge is equally valid.
2. **Nothing ghosts in.** An element is fully opaque from its first visible frame. It enters through a mask reveal,
   scale, rotation or position. Alpha is for:
   - exits, during their last 40 %;
   - ambient pulses;
   - flash overlays.
3. **Impacts come in beats.** The primary element lands first, then the secondary element 0.12 s later, so the two
   read as a 1-2.
4. **Holds are alive.** A pause of more than about 0.3 s keeps something moving:
   - a slow push-in on the subject;
   - wave edges drifting sideways;
   - a small bob.
   A settled screen keeps an ambient drift and a few twinkles.
5. **The camera breathes.** A reveal pulls back: the subject scales down while the edge drops past it.
6. **Exits fold into the next layout.** Content rides the closing edge into its place on the next screen: it moves
   with the edge, squashes in Y, and fades only at the end. The next screen's layout is where the motion lands.
7. **Lists pop in staggered**, each item with a pop and a flash.
8. **The call to action comes last**, then pulses until it is used.

## Values

| Beat | Values (seconds, canvas px at 1080 x 2160) |
|---|---|
| Wipe out | edges close to a sliver over 0.15, `in_out_quad` |
| Band open | from the sliver over 0.30, `out_cubic`; the edge flexes or settles 0.6 -> 1.0 (if its style has a flex); the subject slides in (+80, -80) and scales 1.08 -> 1.0 |
| Hold | push-in 1.0 -> 1.06 with a slight rise; decorated edges drift about 30 px/s; bob of a few px |
| Reveal drop | edge falls over 0.18, `out_back`; the subject pulls back 1.06 -> 1.0, `out_cubic` |
| Title slam | soft-edged mask wipe left to right over 0.15, `out_cubic`; scale 1.25 -> 1.0 and rotation 12 -> 0 degrees over 0.18, `out_back`; settles tilted (+6 degrees) |
| Screen punch | when the title lands: shake the screen root +-8 px for 0.15 s at 40 Hz (`NodeHandle.shake`, `Rng` seed), plus a particle burst |
| Stamp | 0.12 after the title lands: scale 1.8 -> 0.92 -> 1.0 and rotation -12 -> -6 degrees over 0.20, `out_back`; a ring behind it scales 0.6 -> 1.4 while fading over 0.25; a small burst |
| Fold exit | 0.20, `in_out_cubic`: content rides the edge to its new line, squashes to 0.6 in Y; fades during the last 40 % |
| Settled ambient | header decoration drifts +-40 px over 4 s, yoyo; a few twinkles |
| Staggered pop | 0.2 apart; frame 0.7 -> 1.1 -> 1.0 over 0.18; a white flash 1 -> 0 over 0.2 reveals the content |
| Call to action | after the content (about 4.0 in a result screen); scale 0.5 -> 1.0, `out_back`; then alpha 1 -> 0.4 on a 1.2 s yoyo |
| Reward flight | icons 0.07 apart; pop in 0.4 -> 1.0 with a 48 px hop over 0.22, `out_back`; fly to the counter in 0.34, `in_quad`, along an arc, shrinking to 0.55; each arrival steps the counter (0.18, `out_cubic`) and rings it 0.3 at 3 Hz decaying in 0.12 ([RewardFlight](motion.md#rewards-flying-to-a-counter)); under reduced motion the icons are skipped or fly straight |
| Close | fade the screen root over 0.25, `in_out_quad` |

The values scale with the screen: shorter sequences keep the ratios and the easing names, not the absolute times.

## Clip library

`ui/src/lib/GkMotion.ui.zon` writes the beats above as clips ([ui-stack.md](ui-stack.md#clips)), so a game stops retyping them. Every
track is on the node the clip plays on (path `""`), so one clip fits any node. The times and the pixel offsets are the table's, for a
1080 x 2160 canvas.

| Clip | Length | What it does |
|---|---|---|
| `pop_in` | 0.18 | Staggered pop: scale 0.7 -> 1.1 over 0.10 (`out_cubic`), then 1.1 -> 1.0 (`in_out_quad`). The white flash needs an overlay node, so it is the screen's |
| `slide_in` | 0.30 | Band open: offset (+80, -80) -> 0 and scale 1.08 -> 1.0, `out_cubic` |
| `press` | 0.06 | Goes down: scale 1 -> 0.94 and squash 1 -> 0.95, `out_quad`, and holds that pose |
| `release` | 0.30 | Lets go from wherever the press is (the first tweens have no `from`, so an early release starts from the current pose): scale back to 1.0 over 0.12 and squash over 0.08, both `out_quad`, each with a ring at 4 Hz decaying in 0.12 (0.08 on scale, 0.14 on squash) |
| `cta` | 0.25 | Call to action: scale 0.5 -> 1.0, `out_back`. The pulse after it is `cta_pulse`, chained by the game (below) |
| `cta_pulse` | 2.4 | One cycle of the pulse: alpha 1 -> 0.4 on a 1.2 s yoyo, written as a tint so no geometry is emitted again. It does not loop, because a use cannot repeat a clip. The game loops it (below) |
| `fold_away` | 0.20 | Fold exit: scale in Y 1 -> 0.6, `in_out_cubic`, and fades during the last 40 %. Riding the edge to the new line is the screen's own offset track |

The table has no values for a press, so `press` and `release` are the library's own. The squash of both is a scale only,
along the node's own axes. On a turned node that should squash flat against the screen, set `PaintTransform.parent_axes`
on the node and the same beats squash along its parent's axes ([ui-stack.md](ui-stack.md), "Squash on the parent's axes").

**Using it.** A clip of a game's own screen uses a library clip by its qualified name, on any node:

```zig
.clips = .{
    .open = .{ .length = 1.0, .uses = .{
        .{ .clip = "GkMotion/slide_in", .on = "Panel" },
        .{ .clip = "GkMotion/pop_in", .on = .{ "Slots/A", "Slots/B", "Slots/C" }, .at = 0.3, .stagger = 0.2 },
    } },
    // The call to action arrives, then pulses until the screen stops it.
    .cta = .{ .length = 0.25, .then = "pulse", .uses = .{.{ .clip = "GkMotion/cta", .on = "Button" }} },
    .pulse = .{ .length = 2.4, .loop = true, .uses = .{.{ .clip = "GkMotion/cta_pulse", .on = "Button" }} },
},
```

A use drops `then` and cannot repeat a clip, so the baker refuses a use of a clip that has `then` or loops. That is why the library
has no chain: the game writes the wrapper, a looping clip of its own that uses `GkMotion/cta_pulse`, and chains it from its `cta` with
`then`. The test `the motion standard's example clips bake` bakes exactly this example.

The library is built into the baker, so it works in `addUiBake`, in UI hot reload and in the editor with nothing to copy. It adds
no screen and no clip to the game's model. To change a beat for one game, add a document named `GkMotion` to the project: it wins
over the built-in one, so copy `ui/src/lib/GkMotion.ui.zon` and edit it. A library clip that has keys is refused. The format is in
[ui-stack.md](ui-stack.md#clips), under Uses.

**Looking at a library clip.** The library's own root draws nothing, so a render of `GkMotion` shows an empty node. Render a screen that
uses the clip instead, for example `ui-shot game.uib Game W H OUT.png FONTS --clip open --frames 8`. A project fork of `GkMotion`
whose root has a sprite can be played on an instance (`Options.on`) and rendered on its own.

## How to build it

- **Shaped edges are mask covers** (the demo's wave; any non-straight edge). Use inverted soft masks carrying the paper and ribbon. Do not mask the moving
  content itself: a mask's pose moves its whole subtree.
  - The cover's Y scale gives the flex.
  - Scrolling a wider wave texture inside the cover gives the drift.
- **Whole-screen wipes are frame transitions.** A full-screen wipe from the old screen to the new one (straight, angled or wavy edge, band, shadow) is the renderer's `EdgeWipe`
  frame effect, which sees the finished frame including the UI (host.md, "Frame transitions"); drive its `progress` with the beats above ("Wipe out", "Band open" with their `ease` names).
- **Two-tone text split by an edge:** draw two copies, one under a mask and one under the same mask inverted. Text
  cannot be a mask. Soft masks nest at most 2 deep.
- **A ring is `Spec.ring`, not a punch.** Every ring in this standard (and in a game's own tables, written `Ring(size, f, d)`)
  is `size * sin(2 pi f t) * e^(-t / d)`, with `t` in seconds: `Spec.ring(T, rest, size, .{ .frequency = f, .decay = d,
  .duration = 5 * d })` in a motion bank, `gk_motion.wobble` as a function of an age, the `RewardFlight` ring. A
  `punch` is another shape: its frequency counts swings per loop and a linear fade to zero multiplies its decay, so it
  settles sooner than the ring with the same numbers.
- **Fade with paint tint, not `alpha`.** An `alpha` write re-emits geometry.
- **Zero allocation per frame.** Reserve command capacity (`reserveCommands`), motion binds (`reserveMotionBinds`)
  and bank capacity at setup.
- **Endless loops are not sequence items.** Put an endless pulse on a wrapper node, so it does not replace the entry
  motion on the same channel.
- **Determinism.** Shakes and particles take a fixed `Rng` seed, so `--check` and videos are deterministic.
- Each game supplies its own art, palette, edge shapes, frames and labels; the motion rules and values stay the same.

## Reduced motion

Every game honours the system's reduced-motion setting (iOS Reduce Motion, Android Remove animations, a game's own toggle).
`host.accessibility.reducedMotion()` gives the switch and the engine's ui plugin passes it to every screen it paints
(`Screen.setReducedMotion`, [clip rules](ui-stack.md#playing-clips)). The rules, following Apple's guidance to replace movement with
a fade or a dissolve and CSS's `prefers-reduced-motion` practice of keeping the state change and dropping the travel:

1. **Replace, do not strip.** The player must still see that something happened. Give each beat a `reduced` clip variant: a short
   fade (about 0.15 s) or a still pose, with the same event keys. A clip with no variant jumps to its end, which is right for
   decoration and wrong for a reveal, so write a variant for any clip the player waits on.
2. **Nothing travels, spins, shakes or zooms.** Slams, shakes, rings, wipes, parallax, camera pulls and flying rewards become a fade or an
   instant change. Reward flights are skipped or fly straight (the flight tables above).
3. **No ambient loop.** Pulses, bobs, drifts and twinkles stand down. A call to action may keep a slow alpha pulse as a
   `reduced` variant, never a scale pulse.
4. **Flashes stay under three a second and never cover the screen.** A white flash overlay becomes a tint fade.
5. **State transitions are instant**, with a clip variant where the change needs a cue. Waits for a transition end still work.
6. **Cues still happen, once.** The sound and haptic of the outcome play from the variant's key. A jump never fires every cue
   of the clip at once.
7. **Keep the beats and their order when you write a variant.** A variant is as long as the clip it stands for, or shorter,
   and fires the same event keys, so a hold or a wait for `.done` still works: reduced motion changes what moves, not what
   happens or in what order.

## Known gaps

- Inside a UI tree, a texture mask flexes only by scaling, so the wave reads as a scaled S rather than a travelling one. A procedural
  wave band (amplitude, phase, stripes) in GabKit UI would remove this; it is not built. For a whole-screen transition the renderer's
  `EdgeWipe` frame effect has the procedural wave (amplitude, wavelength, phase), a band and a shadow.
- Text cannot be a mask.
