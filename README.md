# GabKit

A Zig rewrite of GabCore (Hexpion's C# game framework), with no engine dependency. Games write all their rules in
Zig on top of GabKit. A host (MonoGame/C#, raylib, anything that can call C) only renders, plays audio, samples
input and binds platform SDKs. Modules are ported one at a time, as games need them.

**Status:** first implementation. Every module in the catalog is built (the services E1 and E2 as new designs, `gk_auth` and `gk_store`),
plus the Gum runtime in `gum/`.

```bash
zig build test                 # every module
zig build test-rng             # one module (test-<name>)
zig build                      # libgabkit.so / .a, gk-bake
zig build bindings             # zig-out/bindings/gabkit.h + GabKit.g.cs
zig build cross                # Android .so (arm64, x86_64, armv7; API 29) and iOS .a
scripts/csharp-smoke.sh        # C# smoke test against the real library
scripts/mono-conformance.sh [--bench]   # GabKit.Mono vs Gum.MonoGame: pixel conformance (Forge, Shop, snkrx Home, Home zoomed) or per-frame cost
cd gum && zig build test       # Gum runtime
cd gum && zig build test-gum -Dgum-project=<path>.gumx   # pixel conformance against Gum's own renders
```

**Toolchain:** Zig 0.17.1.

## Docs

| Doc | What |
|---|---|
| [docs/architecture.md](docs/architecture.md) | The rules: all game logic in Zig, async only for I/O, the C ABI boundary and MonoGame consumption, determinism, comptime instead of source generators, compatibility policy |
| [docs/port-catalog.md](docs/port-catalog.md) | Every GabCore system: size, verdict (port / redesign / comptime / drop / host), effort, consumers, suggested waves, open decisions |
| [docs/gum-runtime.md](docs/gum-runtime.md) | The Zig runtime for Gum UI projects on Zig/raylib hosts (`gum/`, separate package): baker, layout, controls, raylib backend, pixel conformance |
| [docs/ui-stack.md](docs/ui-stack.md) | GabKit UI (gkui), replacing Gum: `.ui.zon` format, bake, layout model, text, states, editor, milestones (`ui/`, separate package) |
| [docs/host.md](docs/host.md) | SDL3 host and SDL GPU drawer, offscreen tools, examples and mobile builds in `host/` |
| [docs/particles.md](docs/particles.md) | Particle effects: `.zon` format, modules, `particles.System`, hot reload, the `fx-preview` tool, particles vs Effekseer |
| [docs/anim.md](docs/anim.md) | Frame-by-frame sprites: sprite-bake (scale, Caelus and Aseprite import), `anim` players, texture-array loading, the horde demo |
| [docs/loc.md](docs/loc.md) | Localization: Lokate GabKit output, `gk-loc-bake`, `Catalog` and generated keys, the UI `LocBridge`, pseudo-locale |
| [docs/store.md](docs/store.md) | In-app purchases: the headless order coordinator (`gk_store`), wire contract, what the server must verify, fake store, threat notes |
| [docs/auth.md](docs/auth.md) | Account auth protocol core (`gk_auth`): session state machine, PKCE, platform identity linking, wire contract, what the server must verify, threat notes |
| [docs/parts.md](docs/parts.md) | Shared entity parts (`gk_parts`): Body, Sprite, Health, Status, Lifetime, Steering, Hitbox as plain structs with functions on one value |
| [docs/text.md](docs/text.md) | The shaped text engine: HarfBuzz, FreeType SDF, line breaking, atlas, caches, fonts and fallback |
| [docs/numeric-dmath.md](docs/numeric-dmath.md) | Deterministic simulation math and bit vectors |
| [docs/formats/](docs/formats/) | On-disk formats: config blob, save, recording, `.uib`, sprite set, locale blob, store order table |
| [AGENTS.md](AGENTS.md) | Rules for agents changing GabKit; games use the skill in [.agents/skills/gabkit](.agents/skills/gabkit/SKILL.md) |
