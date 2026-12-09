# Shared parts (`gk_parts`)

Reusable entity behaviour that works with any entity model. Headless: no SDL, no allocation, no container types.

Each part is a plain struct with a default on every field (no pointers, slices or allocators, so it can be hashed,
snapshotted and migrated). Its functions work on one value, take other parts as arguments, and never walk a container:
the game writes the loop, so every call stays visible. `gk.parts.plain.assertPlain(T)` fails to compile with the
offending field path when a type breaks the rule; the module's own tests apply it to every part. `isPlain(T)` returns
the same check as a bool, on the shape only (it does not require defaults).

Maths use `Vec2` (`gk.numeric.Vec2`, re-exported as `gk.parts.Vec2`: an `extern struct { x, y: f32 }` with `add`, `sub`, `scale`, `dot`, `len`, `dist`, `normalized`,
`clampLen`). `len` goes through `dmath.sqrt`, so results do not depend on the platform libm. Parts use no randomness.

| Part | Fields | Functions |
|---|---|---|
| `Body` | `pos`, `vel`, `radius`, `drag` | `body.step(*Body, dt)` (drag, then `pos += vel * dt`), `accelerate(*Body, accel, dt)`, `gap(a, b)` (edge distance) |
| `Sprite` | `id`, `tint` (0xRRGGBBAA), `layer`, `flip_x`, `flip_y`, `frame`, `frames`, `fps`, `time`, `looping` | `sprite.step(*Sprite, dt)` advances the frame animation, `play(*Sprite, frames, fps, looping)`, `finished(s)`, `rgba(r, g, b, a)` |
| `Health` | `hp`, `max`, `shield` | `health.damage(*Health, amount) f32` (shield first; returns hp lost), `heal(*Health, amount) f32`, `isDead`, `fraction` |
| `Status` | slots `burn`, `slow`, `stun`, each `{ ticks, power }` | `status.step(*Status) f32` (one tick; returns damage over time), `apply(*Status, kind, ticks, power)`, `has`, `clear`, `speedScale(s)` |
| `Lifetime` | `age`, `life` | `lifetime.step(*Lifetime, dt) bool` (expired), `remaining`, `progress` |
| `Steering` | `max_speed`, `max_force`, `arrive_radius`, `separation_radius`, `separation_weight` | `steering.seek/arrive/flee(s, body, target) Vec2`, `separate(s, body, other, tie) Vec2` (one neighbour; `tie` is +1 or -1 and must differ between the two bodies), `apply(s, *Body, force, dt)` |
| `Hitbox` | `shape` (`circle`, `box`), `radius`, `half`, `offset`, `layer`, `mask` | `hitbox.overlaps(a, a_pos, b, b_pos)`, `canHit(a, b)`, `contains(h, pos, point)` |

Notes:
- **Status counts ticks, not seconds.** `status.step` takes no dt: durations are in simulation ticks, and a burn's `power` is damage per tick. `apply` compares whole effects: a stronger power replaces both ticks and power, an equal power keeps the longer ticks, a weaker one is ignored (so a long weak effect and a short strong one never combine into something stronger than either). Slow power is clamped to 0..1.
- **Sprite has no `draw`.** Drawing needs the host frame, and parts are headless. The host or the game reads `id`, `frame`, `tint`, `layer` and the flip flags next to `Body.pos` and calls its own draw.
- **Hitbox positions come from the owner.** `overlaps` takes the two owners' positions (`body.pos`) and applies each box's `offset`. It tests shape only; `canHit` tests layers.
- **Separation is per neighbour.** `steering.separate(s, body, other, tie)` returns one neighbour's push; the game sums it over the neighbours it picks (for example from a spatial grid), then calls `steering.apply`. Two bodies at exactly the same point have no push direction, so the push is `tie * +x`: pass +1 for one body and -1 for the other, taken from slot or id order (for example `if (i < j) 1 else -1`), or they would move together forever.
- **A touch stick drives steering.** `gk_touch` ([touch.md](touch.md)) gives a stick value in -1..1; `desired = value.scale(steer.max_speed)` and `steering.apply(steer, &body, desired.sub(body.vel).scale(gain), dt)` follow it.
- **Slowed or stunned units** pass `status.speedScale(s) * dt` to `body.step`.
- **Motions die with their entity.** Parts hold no motion handles. An entity that starts tweens, punches or shakes in a `gk_motion.Motions` bank (a hit flash, a squash) keeps them in a `gk.motion.Group(n)` field and calls `group.cancelAll(&bank)` when it dies or is removed, so its motions stop with it instead of running on into a recycled slot ([motion.md](motion.md) "Handles and lifetime"). The group costs the entity `n` handles of 8 bytes and the bank nothing.

## Example: a giant-struct unit

```zig
const Unit = struct {
    body: gk.parts.Body = .{ .radius = 8 },
    sprite: gk.parts.Sprite = .{},
    health: gk.parts.Health = .{ .hp = 50, .max = 50 },
    status: gk.parts.Status = .{},
    life: gk.parts.Lifetime = .{ .life = 30 },
    steer: gk.parts.Steering = .{},
    team: Team = .dogs, // game-only field
};

// `tie` breaks the push direction for bodies at the same point: the caller passes opposite signs for the pair,
// e.g. `if (i < j) 1 else -1` from slot order.
fn tickUnit(u: *Unit, target: gk.parts.Vec2, neighbour: gk.parts.Body, tie: f32, dt: f32) bool {
    var force = gk.parts.steering.arrive(u.steer, u.body, target);
    force = force.add(gk.parts.steering.separate(u.steer, u.body, neighbour, tie));
    gk.parts.steering.apply(u.steer, &u.body, force, dt);
    gk.parts.body.step(&u.body, dt * gk.parts.status.speedScale(u.status));
    _ = gk.parts.health.damage(&u.health, gk.parts.status.step(&u.status));
    gk.parts.sprite.step(&u.sprite, dt);
    return gk.parts.lifetime.step(&u.life, dt) or gk.parts.health.isDead(u.health); // true: despawn
}
```

Planned (`gk_world`, in progress; not built yet): with `gk_world` the same functions take the row's part pointer (`gk.parts.body.step(u.body, dt)`), and a column of
parts works the same way (`for (world.bullets.col(.body)) |*b| gk.parts.body.step(b, dt)`).

Test: `zig build test-parts`.
