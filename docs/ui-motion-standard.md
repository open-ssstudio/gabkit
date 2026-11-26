# UI motion standard

Owner decision 2026-11-26: the motion of the result demo is the standard for UI motion in every GabKit game. New
screens, popups and transitions follow these rules. The reference implementation is `host/tools/result-demo.zig`
(`zig build result-demo -- --video out.mp4 --seconds 8`); read it next to this page. The tools are
[soft masks](ui-stack.md#soft-masks), [motions](motion.md) and [UI particles](ui-stack.md#ui-particles).

## Rules

1. **Transitions use a wave wipe.** A screen or band enters and leaves behind an S-curve edge: one shallow period,
   low on the left and high on the right. A plain slide, a straight-edged wipe or a crossfade is not the standard.
   - The edge is a ribbon of stacked stripes, thick, tapered and slightly irregular like brush strokes.
   - It casts a soft drop shadow (about 12 px, about 20 % warm dark) onto the layer below, so it reads as a layer.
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
| Wave wipe out | edges close to a sliver over 0.15, `in_out_quad` |
| Band open | from the sliver over 0.30, `out_cubic`; the edge's Y scale flexes 0.6 -> 1.0; the subject slides in (+80, -80) and scales 1.08 -> 1.0 |
| Hold | push-in 1.0 -> 1.06 with a slight rise; edges drift about 30 px/s; bob of a few px |
| Reveal drop | edge falls over 0.18, `out_back`; the subject pulls back 1.06 -> 1.0, `out_cubic` |
| Title slam | soft-edged mask wipe left to right over 0.15, `out_cubic`; scale 1.25 -> 1.0 and rotation 12 -> 0 degrees over 0.18, `out_back`; settles tilted (+6 degrees) |
| Screen punch | when the title lands: shake the screen root +-8 px for 0.15 s at 40 Hz (`NodeHandle.shake`, `Rng` seed), plus a particle burst |
| Stamp | 0.12 after the title lands: scale 1.8 -> 0.92 -> 1.0 and rotation -12 -> -6 degrees over 0.20, `out_back`; a ring behind it scales 0.6 -> 1.4 while fading over 0.25; a small burst |
| Fold exit | 0.20, `in_out_cubic`: content rides the edge to its new line, squashes to 0.6 in Y; fades during the last 40 % |
| Settled ambient | header stripes drift +-40 px over 4 s, yoyo; a few twinkles |
| Staggered pop | 0.2 apart; frame 0.7 -> 1.1 -> 1.0 over 0.18; a white flash 1 -> 0 over 0.2 reveals the content |
| Call to action | after the content (about 4.0 in a result screen); scale 0.5 -> 1.0, `out_back`; then alpha 1 -> 0.4 on a 1.2 s yoyo |
| Close | fade the screen root over 0.25, `in_out_quad` |

The values scale with the screen: shorter sequences keep the ratios and the easing names, not the absolute times.

## How to build it

- **Wave edges are mask covers.** Use inverted soft masks carrying the paper and ribbon. Do not mask the moving
  content itself: a mask's pose moves its whole subtree.
  - The cover's Y scale gives the flex.
  - Scrolling a wider wave texture inside the cover gives the drift.
- **Two-tone text split by an edge:** draw two copies, one under a mask and one under the same mask inverted. Text
  cannot be a mask. Soft masks nest at most 2 deep.
- **Fade with paint tint, not `alpha`.** An `alpha` write re-emits geometry.
- **Zero allocation per frame.** Reserve command capacity (`reserveCommands`), motion binds (`reserveMotionBinds`)
  and bank capacity at setup.
- **Endless loops are not sequence items.** Put an endless pulse on a wrapper node, so it does not replace the entry
  motion on the same channel.
- **Determinism.** Shakes and particles take a fixed `Rng` seed, so `--check` and videos are deterministic.
- Each game supplies its own art, palette and labels; the motion rules and values stay the same.

## Known gaps

- A texture mask flexes only by scaling, so the wave reads as a scaled S rather than a travelling one. A procedural
  wave band (amplitude, phase, stripes) in GabKit UI would remove this; it is not built.
- Text cannot be a mask.
