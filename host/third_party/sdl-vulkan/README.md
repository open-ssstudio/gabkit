# SDL Vulkan patch

Two independent edits to SDL 3.4.20's `SDL_gpu_vulkan.c`: deferred texture transitions (below) and the persistent pipeline cache
(last section).

## Texture creation

`host/third_party/sdl-vulkan/patch.zig` patches SDL 3.4.20's Vulkan GPU backend (`src/gpu/vulkan/SDL_gpu_vulkan.c`) at build time.
The pinned SDL source is not modified or copied into the repository: the build reads the file, replaces exact text and
compiles the patched copy in its place (the file's relative includes keep resolving against the original directory).
Each replaced text must occur exactly once; if SDL is bumped and the text moved, the build **panics** and prints the text
it could not find. Re-derive the edit against the new source, never skip it silently.

## Why

`VULKAN_CreateTexture` in SDL 3.4.20 ends with `VULKAN_INTERNAL_AcquireCommandBuffer`, a layout barrier
(UNINITIALIZED to the texture's default usage), and `VULKAN_Submit`: every texture creation is its own
`vkEndCommandBuffer` + `vkQueueSubmit`. Buffers, transfer buffers and mapping do not submit. Texture creation therefore
puts a hidden second submit inside a frame that is being built.

Hypothesis, not a confirmed diagnosis: that per-texture submit is what faulted on a Mali device (`SIGSEGV` in
`vkEndCommandBuffer`, a texture loaded lazily while the game composed its frame). We have no Mali reproduction here.
The host acts on the hypothesis twice: the drawer never creates a texture in the compose window (docs/host.md "No GPU
work mid-frame"), and this patch removes the submit from texture creation altogether, so an SDL-internal create (an SDL
swapchain texture, a path we do not control) cannot add one either.

## What it changes

- Creating a texture only flags it (`initialPending`, an atomic) and queues it on a renderer-wide list (under `disposeLock`).
- `VULKAN_Submit`, under `submitLock`, takes the whole list. If it is not empty it records UNINITIALIZED to default usage
  for each texture into a separate preamble command buffer and submits it in the **same `vkQueueSubmit`**, ahead of the
  buffer being submitted (`pCommandBuffers` order). Queue order guarantees every texture created before the submit is
  initialised before the buffer runs, whatever thread created or used it and whatever order buffers were acquired. A
  cancelled buffer takes nothing: the list stays for the next submit. The preamble shares the buffer's fence (the fence
  handle is reference counted) and is cleaned up with it.
- The preamble ends a command buffer at submit time, not mid-frame, so it is not the per-texture submit the hypothesis
  blames: one extra command buffer in an existing submit, however many textures were created.
- A failed submit puts the textures back (flags re-armed) and abandons the preamble.
- A texture destroyed before its transition was recorded leaves the list. Swapchain textures (created by SDL's own
  `malloc`) start with the flag at zero.
- `GK_GetVulkanQueueSubmits()` returns the number of `vkQueueSubmit`s SDL made (one per `VULKAN_Submit`) and
  `GK_GetVulkanPendingInitialTransitions()` the number of textures still waiting. `host/tests/drawer.zig` proves 24
  mixed-kind creates cost zero submits and the first submit costs one, a texture created after the buffer was acquired,
  one created before a cancelled buffer, and submits in a different order than acquisition all keep their data, on
  lavapipe (which does not enforce layouts, so the tests check where the transition is taken, not a validation result).
- `apply` checks the SHA-256 of the whole original `SDL_gpu_vulkan.c` against the reviewed file: an SDL bump stops the
  build until the patch is re-reviewed and `reviewed_sha256` updated.

## Limits

- A texture that one command buffer samples while its first write is recorded in another buffer, on another thread, that is
  submitted later is not ordered by the patch (the preamble runs ahead of the first submit that follows creation, which
  may be the sampler). The host creates its textures before the frame's command buffer and uploads in it, so it does not
  do this.
- A preamble goes out with whichever buffer is submitted next. `Drawer.warm` sends an empty buffer first so it does not
  ride with the first of a batch whose siblings are still recording; the UI editor's own upload buffer (Dear ImGui)
  has no such lead-in. A failed preamble recording abandons its command buffer like SDL does for a failed End.
- Vulkan only: Metal and the offscreen test path share no code with it. Android applies it to the release SDL source
  through `host/sdl_android.zig`.
- Untested on a Mali device: the patch removes the suspected trigger and keeps the host-level rule; it does not prove the
  fix.

## Pipeline cache (GKIT-85)

`VULKAN_CreateGraphicsPipeline` and `VULKAN_CreateComputePipeline` in SDL 3.4.20 pass `VK_NULL_HANDLE` as the pipeline cache
(a `// TODO: enable pipeline caching` in the source), and SDL 3.4.20 has no device property, option or API to supply one. On a
driver that compiles at pipeline creation (Mali: about a minute of `mali-compiler` CPU on a Mali-G57) every launch repeats
that work.

What it changes (about 90 added lines, all additions except the two cache arguments and one `TODO` comment):

- `VulkanRenderer` gets `pipelineCache` and `pipelineCacheLoadedBytes`. `VULKAN_INTERNAL_CreatePipelineCache` runs at the end of
  `VULKAN_INTERNAL_CreateLogicalDevice` and creates one `VkPipelineCache`, seeded with the host's blob when it matches. A failed
  create (retried once without the seed) leaves the handle `VK_NULL_HANDLE`: pipelines then compile uncached, as before.
- Both `vkCreate*Pipelines` calls pass `renderer->pipelineCache`. `VULKAN_DestroyDevice` destroys it before `vkDestroyDevice`.
- `GK_SetVulkanPipelineCacheSeed(data, size, driverVersion)` stores a pointer the host keeps valid until `SDL_CreateGPUDevice` returns (the
  driver copies it at creation); `GK_GetVulkanPipelineCacheLoadedBytes(device)` and `GK_GetVulkanPipelineCacheData(device, out,
  size, &driverVersion)` read back (the latter also reports the device's `driverVersion`). They return 0 or false for a non-Vulkan device. No paths and no file I/O are in SDL: `host/src/gpu/pipeline_cache.zig`
  owns them.
- The seed is accepted only if its `VkPipelineCacheHeaderVersionOne` (length, version, vendor id, device id,
  `pipelineCacheUUID`) and the seed's `driverVersion` match the selected physical device; drivers validate this too, the patch makes the outcome observable.

Limits: the seed is a process global read on the thread that creates the device (one device at a time); the cache is not
shared between devices; Mali behaviour is untested here (desktop lavapipe covers load, save and rejection). Re-check on an SDL
upgrade: the SHA-256 guard in `patch.zig` stops the build, then confirm the `TODO` call sites still pass the cache and that
SDL has not added its own cache API (a newer SDL may make this patch unnecessary).
