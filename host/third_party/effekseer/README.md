# Vendored Effekseer runtime

Particle and effect runtime for the GabKit SDL3 host. Documented in `docs/host.md`, "Effects (Effekseer)".

- Upstream: https://github.com/effekseer/Effekseer
- Tag: `1808` (commit `b5700082b49bc5f919610880dafddc90211a9a4e`), the latest stable 1.8x release
- Licence: MIT, `LICENSE` here is upstream's root `LICENSE` (copyright Effekseer Project). The runtime directories
  carry no other licence. Effekseer's DirectX and Vulkan runtime licences, `LICENSE_RUNTIME_*`, cover renderer
  backends we do not vendor.

## What is here

Upstream paths are kept so upstream includes work with `-I Effekseer -I . -I EffekseerRendererCommon`:

| Directory | Upstream path | Notes |
|---|---|---|
| `Effekseer/` | `Dev/Cpp/Effekseer/` | Core runtime: manager, effect format, instances, math |
| `EffekseerRendererCommon/` | `Dev/Cpp/EffekseerRendererCommon/` | Renderer-independent half of the renderers; GabKit's own recording renderer is `host/src/efk/renderer.cpp` |

Left out: every `CMakeLists.txt`, the flatbuffers `.fbs` sources (their generated headers are kept), the
`Effekseer/Effekseer/Network/*.cpp` sockets (their headers are kept, `Effekseer.h` includes them), and
`EffekseerRenderer.PngTextureLoader.*` (libpng). The default PNG, DDS and TGA texture loaders are compiled out
with `-D__DISABLED_DEFAULT_TEXTURE_LOADER__`; the host decodes images itself.

`sources.zig` lists the 73 `.cpp` files `host/build.zig` compiles (C++17, no generated files, no third-party
dependencies). The wrapper `host/src/efk/gk_efk.cpp` is ours, not upstream's. Upstream files are edited only as listed
under "Local patches".

## Local patches

Each patch needs the owner's OK (GKIT-19) and is reapplied after an update. `host/src/efk/gk_efk.cpp` checks each one
with a `static_assert`, so an update that drops a patch does not compile.

| File | Change | Why |
|---|---|---|
| `Effekseer/Effekseer/Effekseer.InstanceGlobal.h` | `RenderedInstanceContainers` is a `CustomVector` (was `std::vector`); includes `Utils/Effekseer.CustomAllocator.h` | Allocated on every `play`; on `CustomAllocator` it goes through the hooks, which `host.efk` pools (GKIT-55, owner OK GKIT-D110) |

## Updating

1. Pick the release tag: `git ls-remote --tags https://github.com/effekseer/Effekseer.git`.
2. In a clone at that tag, from the repo root, with `$D` this directory:
   `cp LICENSE $D/ && rsync -a --delete --exclude CMakeLists.txt --exclude '*.fbs' --exclude 'Network/*.cpp' --exclude '*PngTextureLoader*' Dev/Cpp/Effekseer Dev/Cpp/EffekseerRendererCommon $D/`
3. Regenerate `sources.zig`: every `*.cpp` under `Effekseer/` and `EffekseerRendererCommon/`, sorted.
   Reapply the local patches above (`git diff` the previous update's commit for them) unless upstream made them unnecessary.
4. Update the tag and commit above, then run the host tests (`cd host && zig build test`) and `zig build cross`.
