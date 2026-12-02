# GabKit architecture

GabKit is a Zig rewrite of Hexpion's C# framework GabCore. It is not a port of GabCore's shape: GabCore exists to
make C# behave like a data-oriented engine inside Unity, and much of it disappears in a native language. This
document fixes the rules that every module follows. [port-catalog.md](port-catalog.md) applies them to each
GabCore system.

Toolchain: **Zig 0.17.1** (installed at `~/.local/bin/zig`). Every std API named here was checked against the
0.17.1 standard library. Zig is pre-1.0, so re-check when the pin moves.

## 1. Two rules

1. **Game logic runs in one of two host modes.** GabKit replaces GabCore in both.
   - **Zig logic** (the default; resss02 and new games): the sim, meta progression, content behaviours (perks,
     skills, enemies, rules), config tables, saves and RNG live in GabKit or in the game's own Zig code built on
     it. No game rule stays in the host language.
   - **C# logic on a Zig core** (existing C# games; snkrx): the game's rules stay in C#. Coarse-grained services
     run in Zig behind the C ABI: config baking, saves, the Gum UI runtime, hashing and I/O. What C# logic calls
     many times per frame lives in **GabKit.Mono** (§3), a C# module in this repo: RNG draws, keys, behaviour
     dispatch, columnar stores. No GabCore code remains in such a game.
2. **Async is for I/O only.** Zig's `std.Io` (`io.async`, `io.concurrent`, `Future.await`/`cancel`, `Io.Group`)
   is used for loading resources, reading and writing saves, and network calls. State machines, battle flow,
   timelines and stage flow are synchronous and driven by ticks. Nothing is ported from C#'s
   UniTask/`IAsyncInitializable` patterns.

## 2. Layers

```text
 Game (Zig)           rules, content behaviours, schemas, balance       ← per game, e.g. resss02-core
   │
 GabKit (Zig)         foundation, rng, numeric stores, config, save,    ← this repo, game-agnostic
   │                  flow, ui-policy, sprite presentation, boundary helpers
   │  C ABI (generated header + bindings)
   ▼
 Host                 rendering, audio playback, input sampling,        ← SDL3/Zig (new games), MonoGame/C# (snkrx)
                      platform SDKs (IAP, ads, sign-in UI), packaged asset bytes
```

- **The game and GabKit compile into one native library** per platform: an Android `.so` per ABI, an iOS static
  `.a`, and a desktop `.so`/`.dll`/`.dylib`. The host links one library.
- **New games use an SDL3 host** (decided 2026-11-19): SDL 3.4 for the window, app lifecycle, input including the
  phone soft keyboard and IME, audio, and platform glue (JNI through SDL's Android activity, Objective-C on iOS).
  It draws GabKit's draw list with SDL's GPU API only (Vulkan on Android, Metal on iOS, Vulkan/D3D12 on desktop;
  no GLES), so Android needs Vulkan 1.1 (Android 10+); shaders are compiled offline per backend. raylib stays for
  GabKit's desktop tools and test screenshots. MonoGame is only for existing C# games.
  The shared SDL package is documented in [host.md](host.md).
- **A Zig host calls GabKit directly** as a Zig package, with no C ABI in between. The C ABI exists for hosts in
  other languages.
- **Game rules depend only on GabKit and std**, never on the host. A test asserts that the rules build and run
  headless (`zig build test`) with no host present. This is the same rule as resss02's G2.

- [Sprite animation](anim.md) is a headless presentation subsystem. The game advances it from explicit time
  deltas, and the host renders its quads using the baked atlas pages. The simulation owns gameplay timing.

## 3. The host boundary

Rules run inside GabKit, so the boundary is narrow and coarse-grained: **commands in, events and views out.**
Calls are per tick or per user action, never per stat read or per RNG draw.

| Direction | Shape | Example |
|---|---|---|
| Lifecycle | `gk_world_create(const gk_config*) → gk_world*`, `gk_world_destroy` | one world per save slot |
| Commands in | `gk_world_submit(world, const gk_cmd* cmds, u32 count)` | tap ability, equip item, set speed |
| Time | `gk_world_step(world, u32 ticks)` | the host converts frame time to whole ticks |
| Events out | `gk_world_events(world, const gk_event** out, u32* count)` | beats: damage, death, loot. Valid until the next step |
| Views out | `gk_world_view_<name>(world, gk_<name>_view* out)` | hero list, currencies, forge queue |
| I/O | `gk_io_*` tickets, see §5 | load config, save, load save |

Rules for every exported function:

- **Plain data only.** Use integers, `f32`/`f64`, `extern struct` (C layout), pointer plus length, and opaque
  handles. `bool` crosses as `u8`. Strings are UTF-8 pointer plus length, never null-terminated by contract.
- **Errors are `i32` codes** (`gk_status`), with optional detail fetched through `gk_last_error(world, buf, len)`.
  No Zig error union, slice or allocator crosses the boundary.
- **Ownership is explicit.** GabKit-owned memory (events, views, config bytes) stays valid until a documented
  point, such as the next `step` or the next reload. The host copies it if it needs it longer. Host-owned input
  buffers are read during the call only.
- **Handles are `u64`** holding `{index: u32, generation: u32}`, so a stale handle is detected, not dereferenced.
- **No global state.** Everything hangs off a `gk_world` or `gk_runtime` context created with the host's
  allocator choice. Two worlds can coexist (a battle preview next to the real run).
- **One thread per world.** A world is not thread-safe; the host calls it from one thread. I/O completion is
  delivered through polling, not callbacks onto the host's threads.
- **Callbacks are rare.** Rules never call the host. The only callbacks are platform services the core cannot
  reach itself, for example "read packaged asset bytes" on Android (§5).

### Generated bindings, never hand-written

A build step (`zig build bindings`) runs a small Zig program that `@import`s the ABI module, walks
`@typeInfo` of every exported declaration, and writes:

- `gabkit.h` for C hosts and as documentation;
- `GabKit.g.cs` for C# hosts: `[LibraryImport("gabkit")]` declarations, `[StructLayout(LayoutKind.Sequential)]`
  mirrors of every `extern struct`, enums with explicit values, and `delegate* unmanaged` callback types.

Zig's own C-header emission is not used; it is unreliable in current releases.

### MonoGame host (C#)

- **Loading the library:**
  - Desktop: native assets under `runtimes/<rid>/native/`.
  - Android: one `.so` per ABI (`arm64-v8a` required; `armeabi-v7a` and `x86_64` for older devices and
    emulators) packed through `AndroidNativeLibrary` items.
  - iOS: static link, so imports resolve against `__Internal`.
- **Calling:** `[LibraryImport]` is source-generated and works under NativeAOT/trimming. Never use `[DllImport]`
  with marshalling, because hidden marshalling allocates.
- **Reading events and views:** read GabKit-owned buffers through `unsafe` pointers or `ReadOnlySpan<T>` over
  them. No copying is needed until the C# side keeps data past the next step.
- **What C# still does:** rendering (including the Gum draw list), animation playback (driven by events), audio,
  input sampling, platform SDK bindings. In the Zig-logic mode it never computes a game number; in the C#-logic
  mode it also runs the game's rules (§1).

### GabKit.Mono (C#)

`mono/GabKit.Mono/` holds the C# a MonoGame host needs that cannot live behind the boundary. It ships the
generated bindings with it, so a host references one project.

| Part | What | When |
|---|---|---|
| Bindings | `GabKit.g.cs` from `zig build bindings`, compiled in | always |
| Gum | Tree handle wrapper, and an executor that draws the cached draw list with `SpriteBatch` (quads, nine-slices, scissor) | Gum stage |
| C#-logic support | RNG with GabKit's `gk_rng` draw contract (shared golden test with Zig); read-only config accessors over GabKit blobs, generated by bindgen; behaviour dispatch; columnar stores | as a C#-logic game migrates each one |

- **Contents:** only code that a host calls per draw or per rule evaluation, or generated code. Everything else
  goes behind the C ABI.
- **Framework:** targets the lowest consumer's framework (net10.0, snkrx). Compiles against
  `MonoGame.Framework.DesktopGL` 3.8.6 with `PrivateAssets="all"`, so each head brings its own MonoGame
  platform package. No other NuGet dependencies.

## 4. Determinism

A game that verifies results on a server, replays, rewinds or keeps golden runs (a *replay game*) needs the sim to be
deterministic. GabKit's own modules therefore guarantee the points below, and a replay game keeps its own rules to them.
A game that needs none of this is not bound by them and pays nothing for them (GKIT-D85): `ctx.rng` and the snapshot and
hash tools cost nothing unless the game uses them, and live restart copies state rather than
recomputing it. GabKit guarantees:

- **The sim never reads a wall clock, the filesystem, or unordered iteration.** Time is `step(ticks)`. Iteration
  over hash maps uses insertion-ordered maps (`std.ArrayHashMap`) or sorted keys.
- **Floats stay strict.** Zig's default float mode is strict IEEE; sim code never uses
  `@setFloatMode(.optimized)` and calls `@mulAdd` only where both client and verifier do. The golden tests run on
  x86_64 in CI; aarch64 verification is pending (no device or QEMU run yet, see below).
- **RNG is GabKit's own seeded generator**, with its state serialisable and restorable mid-run. Draw order is
  part of the contract; changing it is a versioned format change.
- **Hashes are fixed algorithms:** `std.hash.Fnv1a_32`/`Fnv1a_64` and `std.hash.XxHash3` for content and state
  fingerprints, `std.crypto.hash.sha2.Sha256` for schema locks.
- **The same code verifies on the server.** The Rust server links the GabKit-built static library (C ABI from
  `build.rs`) and runs the same `step`, so verification is the client code, not a re-implementation.

## 5. I/O and async

- **One `std.Io` per runtime.** A library loaded by MonoGame has no Zig `main`, so `gk_runtime_create` builds its
  own `std.Io.Threaded`. A Zig host passes its `Io` in instead.
- **The sim never receives an `Io`.** Only the loader, the save store and the network client do. That keeps
  determinism and headless tests trivial.
- **Async calls become tickets at the boundary.** For example, `gk_save_begin_write(rt, slot, …) → ticket`, then
  `gk_io_poll(rt, ticket) → pending | done | error`. Inside, the work runs as `io.async(...)`, its `Future` is held
  by the ticket, and `cancel` maps to `Future.cancel`, which surfaces as `error.Canceled` at the next I/O call.
- **Packaged assets are bytes the host provides.** Android packs assets inside the APK, where `std.Io` file
  access cannot see them. The host reads them with its own API and passes bytes to `gk_config_load_bytes`.
  Writable data (saves, caches) uses `std.Io` file I/O in the directory path the host passes at creation.
- **Atomic writes:** write `<path>.tmp`, flush, then rename over the target (GabCore's `FileSaveStore`/
  `ConfigOutputWriter` rule).

## 6. Code generation: comptime first

GabCore leans on Roslyn source generators because C# cannot inspect its own types at compile time. Zig can, so
most generators become plain comptime functions:

| GabCore generator | GabKit replacement |
|---|---|
| TypedConfig (typed tables over blobs) | `Table(Schema, opts)` built at comptime from a Zig struct, with field order and offsets from `@typeInfo`/`@offsetOf`; a baker CLI writes the blob |
| GConst (constants from JSON) | Build step: parse the constants JSON with `std.json`, emit a `.zig` file of constants and offsets |
| TypeBinder (key → behaviour) | Comptime registry over a tuple of behaviour types, checking duplicate keys with `@compileError`; dispatch through a tagged union or vtable array |
| DataGenerator (`[GenerateMerge]`) | `merge(T, a, b)` iterating fields, with strategy declared on the type (`pub const merge = .{ .hp = .max }`) |
| HashProfileGenerator | `hash(profile, value, *Hasher)` walking fields; schema id = comptime SHA-256 of the field signature |
| ClipDataGenerator (`[ColumnarStore]`) | `std.MultiArrayList(T)` |
| QueuedCallbackGenerator | `CallbackQueue(func)` deriving argument types from `@typeInfo(@TypeOf(func))` |
| StaticCleanup | Gone. There are no hidden statics; state lives in contexts with `init`/`deinit` |
| Runestone generator | Comptime field collection over save structs; the lock-file check runs as a build step |
| UiContract | Not portable (it pattern-matches C# method bodies); replaced by declarative screen and event tables if needed |

In the Zig-logic mode the only generated C# is the boundary binding (§3); C# never gets generated rule or config
accessors, because C# never runs rules. A C#-logic game additionally gets read-only config accessors over GabKit
blobs, generated by bindgen into GabKit.Mono.

## 7. Compatibility with GabCore data

GabCore formats encode CLR details: managed struct padding in config blobs, UTF-16 schema hashes, Newtonsoft
`$type` names, System.Text.Json number formatting, culture-sensitive sort in save shape hashes, and .NET's legacy
`System.Random` algorithm in `StateRandom`. Matching them byte for byte is the most expensive part of every port.

**Default: GabKit formats are their own.** They are little-endian, explicitly laid out, documented in this repo,
and versioned. GabCore data enters through **one-time converters** (a CLI per format) when a game migrates.
Bit-exact GabCore compatibility is opt-in per module, when a game needs live players' saves or pinned replays to
carry over. The catalog lists the cost of that option for each module.

## 8. Testing

- **Goldens are the contract.** GabCore ships golden JSON for most portable modules (Foundation, RNG, stats,
  resources, badges, state machine, governor, card hand, host policies). They hold IEEE bit patterns and exact
  draw sequences. Each GabKit module either passes the matching golden (compatibility mode) or replaces it with
  its own golden, which then becomes the contract.
- `zig build test` runs every module's tests headless. There is no aarch64 golden run in CI (no emulator is installed).
  `gk_dmath` avoids platform libm, FMA and `@mulAdd` by construction, and its vectors are checked on x86_64 in every build
  mode. aarch64 verification is pending: no device or QEMU run exists yet, and assembly inspection is the only check so
  far. Future work: run the dmath vectors and the RNG goldens on an aarch64 device.
- **Zero allocation per tick and per frame** once warm is proved with a counting allocator, not assumed. The listed
  exceptions (the engine saves, regrowth after a `low_memory` trim, the profiler's accounting of event allocations) are in
  [engine.md](engine.md), "Saves" and "Zero allocation, with exceptions".
- **Boundary tests** call the built library through the generated C# bindings from a small .NET test project, so
  layout drift between `extern struct` and C# struct is caught.

## 9. Repository layout

```text
build.zig, build.zig.zon   one named module per src/ directory; `zig build test-<name>` per module
src/
  root.zig              umbrella module `gabkit`, re-exports the modules below
  foundation/           status codes, error detail, bits, rounding, the plain-data walk (`plain`)
  hash/                 fnv, xxhash3, schema ids, struct hashing and signatures
  rng/                  GabKit PRNG, weighted pick, unstable weights, cyclic, spatial sampling
  collections/          generational handle pools, leases, fixed strings (std covers lists, maps, bit sets)
  dmath/                deterministic float math (sin, cos, pow, ...); below rng so rng never touches the platform libm
  numeric/              stats store, resource store, big numbers, number formatting, Vec2 (deterministic 2D vector)
  io/                   std.Io runtime, I/O tickets, atomic file helpers
  config/               blob format, Table(Schema), string pool, baker, registry, constants, LiveApply
  save/                 envelope, migrations, shape lock, slot store
  flow/                 tick-driven state machines, badges, stage events, time scale
  sequencing/           SoA columns, recording, clip scheduler, speed-up governor
  world/                headless game world: generational tables and lists (SoA or rows), type registry, snapshot and restore with migration, world hash, headless App (see world.md)
  motion/               easing table, Catmull-Rom paths, projectile points, the `Motions` bank (tween, punch, shake, sequences; see motion.md); also used by gk_ui
  parts/                shared entity parts as plain structs with functions on one value: Body, Sprite, Health, Status, Lifetime, Steering, Hitbox (see parts.md)
  ui_policy/            input, button timing, layout and safe-area math, tweens, navigation, resources
  touch/                touch controls as logic: Pad (finger ownership, sticks, buttons) and Layout, fed by Event.finger (see touch.md)
  anim/                 baked sprite sets, frame players, pivoted quads, stable Y sorting
  particles/            .zon particle effects, CPU simulation, draw instances (see particles.md)
  mesh/                 GKMS static mesh format: reader (validating), writer; the glTF bake lives in tools/asset-bake (see 3d.md)
  scene3d/              headless 3D maths, cameras (reversed-Z), frustum culling, ray tests, flat node table (see 3d.md)
  store/                in-app purchase order coordinator: no I/O, fake store and server (see store.md)
  auth/                 account auth protocol core: session machine, PKCE, no I/O (see auth.md)
  abi/                  exported C functions (the only place `export fn` appears)
tools/
  bake/                 config baker CLI (JSON/CSV → blob, constants)
  sprite-bake/          sprite set baker (PNG frames or JSON-hash sheets → GKSS, atlases, Zig IDs)
  bindgen/              gabkit.h + GabKit.g.cs generator
mono/GabKit.Mono/       C# module for MonoGame hosts: bindings, Gum draw-list executor, C#-logic support (§3)
tests/csharp/           C# smoke test against the real library (scripts/csharp-smoke.sh)
gum/                    Gum runtime, a separate package (gum-runtime.md)
docs/                   design docs; docs/formats/ holds the on-disk formats
```

GabCore → GabKit format converters (§7) are added when a game first needs one.

## 10. Agent-native workflow

GabKit is built so that coding agents can make games with it end to end, and later grows into a full 3D engine
(owner direction, 2026-11-21). Every module and tool follows these rules:

- **Data is text; art stays art.** Behaviour, configuration, UI, effects, manifests and asset metadata are text
  (`.zon`) that agents read, diff and write. Art, audio and models stay in the binary formats people and their tools
  make (PNG, WAV, Aseprite exports); what the game loads from them is generated by a reproducible bake, never
  hand-edited.
- **Every tool has a headless check.** Bakers, demos and previews offer a `--check` mode that exits non-zero on
  failure and prints the numbers that matter (counts, timings, allocation bytes), so an agent verifies its own work
  without a person.
- **Every visual feature has a shot command.** A `--shot` (or `--video`) path renders the feature offscreen, and
  visual changes end with a render that someone, person or agent, looks at. A passing test is not a visual check.
- **Every game is drivable from the command line.** The host runs a `.zon` script (`--gk-script`, with
  `--gk-headless`) that injects taps by UI node path, keys and text, waits, asserts on UI state and takes shots, and
  exits non-zero on a failed step, so an agent verifies a flow without a person
  ([Agent control](host.md#agent-control-scripted-runs)); a running development build can also be inspected and driven
  live over a loopback socket with `gk-ctl` ([live control](host.md#agent-control-live-gk-ctl)), compiled out of
  shipping builds.
- **Every frame is measurable.** The host profiler keeps recent frame counters and thread timelines, draws an overlay,
  answers `gk-ctl profile` and lets a script assert a budget (`expect frame_ms < 16.6`). It compiles out of release
  builds by default
  ([Frame profiler](host.md#frame-profiler)). The drawer also creates no GPU object mid-frame
  ([No GPU work mid-frame](host.md#no-gpu-work-mid-frame)).
- **Iteration is live.** Where it is cheap, edits apply without a rebuild (hot reload of effects and of UI,
  [`ui.HotReload`](ui-stack.md#hot-reload)) in desktop development builds.
- **Docs are instructions.** Each module has a doc an agent can act on: its contract, a minimal template and
  common recipes, plus a line in the consumer skill `.agents/skills/gabkit/SKILL.md`.
- **No closed doors for 3D.** Nothing is abstracted for 3D before a 3D renderer exists, but choices that would
  block it are avoided (for example, Effekseer stays available behind the host `.effekseer` option).
