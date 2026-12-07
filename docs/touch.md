# Touch controls (`gk_touch`)

Sticks and buttons for a touch game, as logic. `gk_touch` turns `Event.finger` (docs/host.md "Fingers") into stick
values and button edges once per tick; the game draws from `Pad.visual`. Pure: it never imports the host, takes no
allocator, reads no clock and uses no `atan2` (vector lengths go through `gk_numeric`'s `dmath.sqrt`), so a replay gives
the same values. `zig build test-touch` runs its tests; `host/example/touch` and `cd host && zig build touch-smoke` show a stick and
a dash button on the engine App.

## Parts

- `Layout`: where the controls are. Game code or tunables own it; it holds slices, so it is not World data.
  - `sticks: []const StickDef`, `buttons: []const ButtonDef`, `exclusions: []const Placed`.
- `Viewport`: `{ size_px, safe_px, unit_px }`, from the host's metrics (`host.app.Metrics`): `size_px = metrics.pixels`, `safe_px =
  metrics.safe` (insets left, top, right, bottom), `unit_px` the drawable pixels of one layout unit. The game picks the
  unit (a dp, or the width over a design width as the example does).
- `Pad(n_sticks, n_buttons)`: the state. It is plain (`gk.parts.plain.assertPlain` passes, a test pins it), so it is a
  field of the World: it is hashed, saved and rewound with it. It holds the viewport, who owns each finger, the control
  state, a small ring of recent stick positions for flicks and the runtime exclusion rectangles.

## Placing controls

Nine anchors (`top_left` ... `bottom_right`) name a point of the **safe area**. A `Pos` is a point (`anchor`, `x`, `y`
in units); a `Placed` is a rectangle (`anchor`, `x`, `y`, `w`, `h`) whose own anchor point sits at that point: a
`bottom_right` rect at 0, 0 fills the corner. Offsets are in screen axes, so `y = -90` lifts a bottom-anchored control.
`Viewport.point` and `Viewport.rect` resolve them to drawable pixels.

| Def | Field (default) | Meaning |
|---|---|---|
| `StickDef` | `zone: Placed`, `rest: Pos` | A down inside `zone` starts the stick. `rest` is the base of a fixed stick and where a floating one is drawn idle. |
| | `floating = true`, `follow = false` | Floating: the base is the down point. Fixed: the base is `rest`. `follow`: a finger past `max_radius` drags the base along instead of clamping. |
| | `dead_zone = 0.15`, `max_radius = 60` | The dead zone is a fraction of the radius; the stick reads 0 inside it and 0..1 across the rest. `max_radius` is in units. |
| | `flick_speed = 0`, `flick_ticks = 4` | `flick_speed` in units per second over the last `flick_ticks` samples (at most `max_flick_ticks`, 8) makes a release a flick; 0 turns it off. |
| `ButtonDef` | `at: Pos`, `radius = 40`, `slop = 12` | Centre and radius in units; a down within `radius + slop` hits it. |
| | `kind = .tap`, `fire = .on_down` | `tap`: `presses` follow `fire` (at the down, or at the release). `hold`: `presses` count each down and `held` is the state; `fire` is ignored. `aim`: like `tap`, plus the finger's offset from the centre (below). |
| | `gate_on_empty = false` | A down with zero mirrored charges counts a `denied`, not a press. |
| | `aim_radius = 80`, `aim_dead_zone = 0.15` | Units of offset for a full aim, and its dead zone. |

## Who owns a finger

At `down` a finger gets one owner that lasts until its `up` or `cancel`:

1. `captured` (UI or dev tools claimed it), or inside a `Layout.exclusions` or a runtime exclusion: **ignored**.
2. Within a free, enabled button's `radius + slop`: owns that **button**. If the button under it is held by another
   finger: ignored.
3. Inside an enabled stick zone no other finger holds: owns that **stick**. The origin is the down point (floating) or
   the rest point.
4. Otherwise **free**: the pad does not use it and the game may.

A finger that moves into a zone later never takes it; ownership is decided once. A `down` on a slot still held resets
that slot (no press). A `move`, `up` or `cancel` for a slot the pad does not own (after `releaseAll` or a viewport
change) is ignored. `Pad.owners[id]` says who has a finger (`none`, `ignored`, `free`, `stick`, `button`).

## The tick

```zig
pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void {
    switch (ev) {
        .resized => |m| world.pad.setViewport(.{ .size_px = m.pixels, .safe_px = m.safe, .unit_px = m.pixels[0] / 360 }),
        .finger => |f| world.pad.feed(&layout, f),
        else => {},
    }
    _ = ctx;
}

pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    const input = world.pad.sample(&layout, ctx.dt);
    const stick = input.sticks[0];      // .value (y down), .active, .flick
    const dash = input.buttons[0];      // .held, .presses, .releases, .denied, .aim, .aim_released
    world.pad.setCharges(0, world.dash_charges, world.dash_wait / dash_recharge);
}
```

Set the viewport once in `start` from the host's metrics (`engine.host(ctx).?.metrics`; the host sends `.resized` only on a
change, and a headless run has no host, so set a default); `setViewport` with the same viewport changes nothing; any
change (size, safe insets or unit) cancels every held control, and a new drawable size also clears the runtime exclusions,
so a game sets them again on `.resized`.

- `feed(&layout, finger)` in `event`; call `sample(&layout, dt)` once per tick. Edges (`presses`, `releases`, `denied`,
  `aim_released`, `flick`) build up between samples and the **next** sample takes them, so a tap that goes down and up
  between two ticks is not lost. With several ticks in one frame only the first carries edges; `held`, `active` and
  `value` repeat.
- Stick `value` is the offset from the base over `max_radius`, dead zone removed and rescaled, length at most 1, y down.
  Feed it to steering: `desired = value.scale(steer.max_speed)`, then `gk.parts.steering.apply(steer, &body, force, dt)`
  with a force toward `desired` ([parts.md](parts.md)).
- `flick` is the unit direction of the finger's travel, once, when the release is at least `flick_speed` fast. The pad
  keeps the finger's position at each `sample` while it is held; the travel runs from the oldest of the last
  `flick_ticks` of those to the release point, over `flick_n * dt` seconds, `flick_n` being how many it had (at least
  one, so a down and up inside one tick flicks from the down point). Samples at 60, 100 and 140 and a release at 180
  travel 120 units in 3 ticks.
- **Aim** buttons: `aim` is the finger's offset from the centre over `aim_radius`, dead zone removed, while held;
  `aim_released` is the same at the release (zero when released in the dead zone: the game's "cancel"), once. `fire =
  .on_release` makes the press come with the release.
- **Cancel** (a `.cancel` phase, `releaseAll`, `restored`, a changed viewport, disabling a control): the stick reads zero with no
  flick, a button's `held` drops and counts a `release` (so presses and releases pair), and there is no `on_release`
  press and no `aim_released`.

## Charges, enabling and display

The rules own charges. `setCharges(i, n, cooldown)` mirrors them into button `i` for `gate_on_empty` and for display
(`cooldown` is the fraction still to wait, 0..1); the pad never changes them. A button with `gate_on_empty` starts with
zero charges, so it denies until the game sets some. `denied` is decided against the charges mirrored at the moment of
the down, so several downs inside one tick all pass while the mirror says there is a charge: the rules refuse the
presses beyond what they have left (the example counts those as denied too). `setStickEnabled` and `setButtonEnabled` turn a control off: it
cancels, its finger stops being ours, and later downs fall through to the next control or become free.

`visual(&layout)` gives the game what to draw, in drawable pixels: per stick `base`, `knob`, `radius`, `pressed`,
`enabled` (idle sticks sit at `rest`); per button `center`, `radius`, `pressed`, `enabled`, `charges`, `cooldown`, `aim`
and `knob`; and `touch_seen`, true once a real touch (`device == .touch`) has gone down, so a desktop build can hide the
pad until then. The pad draws nothing.

## Exclusions

- `Layout.exclusions` (`Placed`, units) and `Pad.setRuntimeExclusions(rects)` (pixels, at most
  `max_runtime_exclusions` = 8, for UI the game drew over the pad, such as a pause button) make a down ignored. A new
  drawable size clears the runtime ones (the same rule as the gesture exclusion): set them again on `.resized`.
- `controlRegions(&layout, out) error{TooManyRects}![]Rect` lists the stick zones and the button areas
  (`radius + slop`) in drawable pixels, for the system gesture exclusion. Pass the slice as it is to `host.gestures.setExclusion` after every `.resized` (`setExclusion` takes
  any slice of structs with `x`, `y`, `w`, `h`, so `touch.layout.Rect` needs no conversion) so the back gesture does not eat
  a stick at the screen edge; the host clears the exclusion when the drawable size changes. Only the left and right edge
  strips (`host.gestures.insets()`) can be excluded, and Android keeps at most 200 dp per edge, counted from the bottom
  (`host.gestures.applied()` shows what is kept): a stick zone taller than that is only partly excluded, so keep the part
  that needs it, the lower 200 dp, where the thumb rests. Never more than 8 regions (`TooManyRects`). See
  [host.md](host.md#system-bars-cutout-and-gesture-exclusion).

## After a restore

A restored World image puts the `Pad` back with it: the owners of fingers that are no longer down, held controls and the
viewport of that moment. A live restart with state, `--gk-restore`, and Play after a rewind (the history goes live) all do
this, and so does `Loop.restore`. Left alone, a stick or button stays held until the next touch of the same finger id, and
the controls sit where the old window had them.

The game's `restored` hook (docs/engine.md) runs right after, and the pad clears itself from it:

```zig
pub fn restored(world: *World, ctx: *engine.Ctx) !void {
    world.pad.restored(if (engine.host(ctx)) |hc| viewportOf(hc.metrics.pixels, hc.metrics.safe) else default_viewport);
}
```

`Pad.restored(viewport)` is `releaseAll()` followed by `setViewport(viewport)`, with the viewport of the current frame:

- Every finger is forgotten: their later moves and ups are strays and ignored. The next down starts clean.
- A held button counts one `release`, so presses and releases pair in the game's rules (its World came back from the same
  image, in which the press was already counted). A button with `fire = .on_release` has not pressed yet, so it counts a
  release with no press, as for a `.cancel` phase. A stick reads zero. There is **no** `on_release` press, no `aim_released` and
  no `flick`: a restore is a cancel, not a finger lift, so nothing fires.
- Button edges (`presses`, `releases`, `denied`) that built up before the image was taken stay: the rules in the same
  image have not read them yet. The charges and cooldown the game mirrors with `setCharges` stay too; the next tick sets
  them again.
- The runtime exclusions are cleared when the drawable size differs from the image's (set them again on the next
  `.resized`, or call `setRuntimeExclusions` from `restored`). `touch_seen` stays.

A rewind or a replay inside the history needs nothing: its World is the log's own past, and the logged `Event.finger`s
bring the pad to exactly the state it had.

## Limits

- Counts are fixed by the type: `layout.sticks.len` and `layout.buttons.len` must equal the `Pad`'s (asserted).
- A stick's flick ring keeps `max_flick_ticks` (8) samples.
- Event counters are `u16` and saturate.
- No gestures beyond these (no pinch, no double tap): read `Event.finger` for a free finger.
