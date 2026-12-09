# GabKit

A Zig rewrite of GabCore (Hexpion's C# game framework), with no engine dependency. Games write all their rules in
Zig on top of GabKit. A host (the SDL3 host, raylib, anything that can call C) only renders, plays audio, samples
input and binds platform SDKs. Modules are ported one at a time, as games need them.

**Status:** first implementation. Every module in the catalog is built (the services E1 and E2 as new designs, `gk_auth` and `gk_store`).

**Platforms:** desktop and Android are checked on hardware every release. iOS is experimental: it compiles in every release but
is not run on an iPhone for each one ([docs/host.md](docs/host.md#ios)).

```bash
zig build test                 # every module of the core package
zig build test-rng             # one module (test-<name>)
zig build                      # libgabkit.so / .a, gk-bake
zig build bindings             # zig-out/bindings/gabkit.h
zig build cross                # Android .so (arm64, x86_64; API 29) and iOS .a (Debug compile check; -Dcross-optimize=safe to ship)
cd suite && zig build test-all # every package's tests (core, ui, host) in one build graph
```

**Toolchain:** Zig 0.17.1.

## Docs

| Doc | What |
|---|---|
| [docs/architecture.md](docs/architecture.md) | The rules: all game logic in Zig, async only for I/O, the C ABI boundary, determinism, comptime instead of source generators, compatibility policy |
| [docs/port-catalog.md](docs/port-catalog.md) | Every GabCore system: size, verdict (port / redesign / comptime / drop / host), effort, consumers, suggested waves, open decisions |
| [docs/ui-stack.md](docs/ui-stack.md) | GabKit UI (gkui), which replaced Gum: `.ui.zon` format, bake, layout model, text, states, editor, milestones (`ui/`, separate package) |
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

## Extensions

Optional packages that sit next to GabKit, each in its own repository. A game adds the ones it needs; GabKit itself never
depends on them.

| Repository | What |
|---|---|
| [gabkit-tooltips](https://github.com/open-ssstudio/gabkit-tooltips) | Keyword tooltips: a table of keywords in Zig, links from any text, cards built on the UI tooltip session (needs GabKit 0.2.0) |
| [gabkit-localize-editor](https://github.com/open-ssstudio/gabkit-localize-editor) | GabKit Localize Editor (formerly Lokate): the desktop app and `lokate` CLI that write the files `gk-loc-bake` reads |
| [gabkit-f2p-extension](https://github.com/open-ssstudio/gabkit-f2p-extension) | Free-to-play meta systems shared by games: economy, banners, gear, idle income, store offers, quests, passes, events |
