# SDL Vulkan texture-creation patch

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

- Creating a texture only flags it (`initialPending`) and queues it on a renderer-wide list (under `disposeLock`).
- The UNINITIALIZED to default-usage transition is recorded into the first command buffer that touches the texture through
  the barrier path (copy pass, render pass, defrag), or, for a texture that is only sampled, at the start of the next
  command buffer SDL acquires (drain).
- A texture destroyed before its transition was recorded leaves the list.
- `GK_GetVulkanQueueSubmits()` returns the number of `vkQueueSubmit`s SDL made (every `VULKAN_Submit`), so the host can
  count SDL-internal submits. `host/tests/drawer.zig` proves 24 mixed-kind creates cost zero and that a first-use upload
  costs one (its own command buffer), on lavapipe.

## Limits

- It assumes command buffers are submitted in the order they are acquired (true for the host: one frame command buffer
  at a time, three fenced slots). A transition recorded into a command buffer that runs after one that already uses the
  texture would be wrong. The host never reorders submits.
- Vulkan only: Metal and the offscreen test path share no code with it. Android applies it to the release SDL source
  through `host/sdl_android.zig`.
- Untested on a Mali device: the patch removes the suspected trigger and keeps the host-level rule; it does not prove the
  fix.
