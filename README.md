# GabKit

A Zig rewrite of GabCore (Hexpion's C# game framework), with no engine dependency. Games write all their rules in
Zig on top of GabKit. A host (MonoGame/C#, raylib, anything that can call C) only renders, plays audio, samples
input and binds platform SDKs. Modules are ported one at a time, as games need them.

**Status:** design. No code yet. Pick modules from the catalog.

**Toolchain:** Zig 0.17.1.

## Docs

| Doc | What |
|---|---|
| [docs/architecture.md](docs/architecture.md) | The rules: all game logic in Zig, async only for I/O, the C ABI boundary and MonoGame consumption, determinism, comptime instead of source generators, compatibility policy |
| [docs/port-catalog.md](docs/port-catalog.md) | Every GabCore system: size, verdict (port / redesign / comptime / drop / gated), effort, consumers, suggested waves, open decisions |
| [docs/gum-runtime.md](docs/gum-runtime.md) | Future: a Zig runtime for Gum UI projects, for Zig/raylib hosts (separate package, not core) |
