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
7. **Time does not change.** Holds, timers and the order of beats are the same: reduced motion changes what moves, not how long the
   player waits.

## Known gaps

- Inside a UI tree, a texture mask flexes only by scaling, so the wave reads as a scaled S rather than a travelling one. A procedural
  wave band (amplitude, phase, stripes) in GabKit UI would remove this; it is not built. For a whole-screen transition the renderer's
  `EdgeWipe` frame effect has the procedural wave (amplitude, wavelength, phase), a band and a shadow.
- Text cannot be a mask.
