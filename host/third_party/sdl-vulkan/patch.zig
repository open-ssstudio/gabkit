//! Build-time patch of SDL 3.4.20's Vulkan GPU backend (`gpu/vulkan/SDL_gpu_vulkan.c`): texture creation records its
//! initial layout transition into the next command buffer instead of acquiring and submitting one of its own.
//! Reason, behaviour and limits: `third_party/sdl-vulkan/README.md` and `docs/host.md` ("SDL Vulkan patch").
//!
//! The pinned source stays untouched: `apply` reads it, replaces exact text (each target must occur exactly once, or
//! the build panics with the missing text) and compiles the patched copy in place of the original file.
const std = @import("std");

const file_suffix = "gpu/vulkan/SDL_gpu_vulkan.c";

const Edit = struct { old: []const u8, new: []const u8 };

const edits = [_]Edit{
    // Per-texture flag.
    .{
        .old =
        \\    bool markedForDestroy; // so that defrag doesn't double-free
        \\    SDL_AtomicInt referenceCount;
        \\};
        \\
        \\struct VulkanTextureContainer
        ,
        .new =
        \\    bool markedForDestroy; // so that defrag doesn't double-free
        \\    SDL_AtomicInt referenceCount;
        \\    SDL_AtomicInt initialPending; // gabkit patch: 1 while the UNINITIALIZED -> default transition is unrecorded
        \\};
        \\
        \\struct VulkanTextureContainer
        ,
    },
    // Renderer-wide pending list, guarded by disposeLock.
    .{
        .old =
        \\    SDL_Mutex *disposeLock;
        \\    SDL_Mutex *submitLock;
        ,
        .new =
        \\    SDL_Mutex *disposeLock;
        \\    VulkanTexture **pendingInitialTextures; // gabkit patch, guarded by disposeLock
        \\    Uint32 pendingInitialCount;
        \\    Uint32 pendingInitialCapacity;
        \\    SDL_Mutex *submitLock;
        ,
    },
    // Forward declaration plus the hook in the core texture barrier: every transfer, render pass and defrag transition
    // of a texture whose initial transition is still pending records that transition first.
    .{
        .old =
        \\static void VULKAN_INTERNAL_TextureMemoryBarrier(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *commandBuffer,
        \\    VulkanTextureUsageMode sourceUsageMode,
        \\    VulkanTextureUsageMode destinationUsageMode,
        \\    Uint32 baseLevel,
        \\    Uint32 levelCount,
        \\    Uint32 baseLayer,
        \\    Uint32 layerCount,
        \\    VulkanTexture *texture)
        \\{
        \\    VkPipelineStageFlags srcStages = 0;
        ,
        .new =
        \\static void VULKAN_INTERNAL_ApplyInitialTransition(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *commandBuffer,
        \\    VulkanTexture *texture);
        \\
        \\static void VULKAN_INTERNAL_TextureMemoryBarrier(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *commandBuffer,
        \\    VulkanTextureUsageMode sourceUsageMode,
        \\    VulkanTextureUsageMode destinationUsageMode,
        \\    Uint32 baseLevel,
        \\    Uint32 levelCount,
        \\    Uint32 baseLayer,
        \\    Uint32 layerCount,
        \\    VulkanTexture *texture)
        \\{
        \\    VkPipelineStageFlags srcStages = 0;
        \\
        \\    // gabkit patch: a texture created since the last command buffer was acquired still needs its first transition.
        \\    if (SDL_GetAtomicInt(&texture->initialPending) != 0) {
        \\        VULKAN_INTERNAL_ApplyInitialTransition(renderer, commandBuffer, texture);
        \\    }
        ,
    },
    // The helpers, the submit counter and the drain.
    .{
        .old =
        \\// Resource Disposal
        \\
        \\static void VULKAN_INTERNAL_ReleaseFramebuffer(
        ,
        .new =
        \\// gabkit patch: deferred initial texture transitions.
        \\//
        \\// VULKAN_CreateTexture used to acquire a command buffer, record UNINITIALIZED -> default usage and submit it, so
        \\// every texture creation was a vkEndCommandBuffer + vkQueueSubmit. Creation now only flags the texture and queues
        \\// it. The transition is recorded into the first command buffer that touches the texture through the barrier path
        \\// (transfer, render pass, defrag) or, for textures only sampled, into the next acquired command buffer. This
        \\// assumes command buffers are submitted in the order they are acquired, as the gabkit host does.
        \\static SDL_AtomicInt gkQueueSubmits;
        \\
        \\SDL_DECLSPEC int SDLCALL GK_GetVulkanQueueSubmits(void);
        \\SDL_DECLSPEC int SDLCALL GK_GetVulkanQueueSubmits(void)
        \\{
        \\    return SDL_GetAtomicInt(&gkQueueSubmits);
        \\}
        \\
        \\static void VULKAN_INTERNAL_RemovePendingInitial(
        \\    VulkanRenderer *renderer,
        \\    VulkanTexture *texture)
        \\{
        \\    SDL_LockMutex(renderer->disposeLock);
        \\    for (Uint32 i = 0; i < renderer->pendingInitialCount; i += 1) {
        \\        if (renderer->pendingInitialTextures[i] == texture) {
        \\            renderer->pendingInitialCount -= 1;
        \\            renderer->pendingInitialTextures[i] = renderer->pendingInitialTextures[renderer->pendingInitialCount];
        \\            break;
        \\        }
        \\    }
        \\    SDL_UnlockMutex(renderer->disposeLock);
        \\}
        \\
        \\static void VULKAN_INTERNAL_ApplyInitialTransition(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *commandBuffer,
        \\    VulkanTexture *texture)
        \\{
        \\    if (!SDL_CompareAndSwapAtomicInt(&texture->initialPending, 1, 0)) {
        \\        return;
        \\    }
        \\    VULKAN_INTERNAL_RemovePendingInitial(renderer, texture);
        \\    VULKAN_INTERNAL_TextureTransitionToDefaultUsage(
        \\        renderer,
        \\        commandBuffer,
        \\        VULKAN_TEXTURE_USAGE_MODE_UNINITIALIZED,
        \\        texture);
        \\    VULKAN_INTERNAL_TrackTexture(commandBuffer, texture);
        \\}
        \\
        \\static void VULKAN_INTERNAL_DrainInitialTransitions(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *commandBuffer)
        \\{
        \\    SDL_LockMutex(renderer->disposeLock);
        \\    while (renderer->pendingInitialCount > 0) {
        \\        renderer->pendingInitialCount -= 1;
        \\        VulkanTexture *texture = renderer->pendingInitialTextures[renderer->pendingInitialCount];
        \\        if (SDL_CompareAndSwapAtomicInt(&texture->initialPending, 1, 0)) {
        \\            VULKAN_INTERNAL_TextureTransitionToDefaultUsage(
        \\                renderer,
        \\                commandBuffer,
        \\                VULKAN_TEXTURE_USAGE_MODE_UNINITIALIZED,
        \\                texture);
        \\            VULKAN_INTERNAL_TrackTexture(commandBuffer, texture);
        \\        }
        \\    }
        \\    SDL_UnlockMutex(renderer->disposeLock);
        \\}
        \\
        \\// Resource Disposal
        \\
        \\static void VULKAN_INTERNAL_ReleaseFramebuffer(
        ,
    },
    // A texture destroyed before its transition was recorded leaves the pending list.
    .{
        .old =
        \\static void VULKAN_INTERNAL_DestroyTexture(
        \\    VulkanRenderer *renderer,
        \\    VulkanTexture *texture)
        \\{
        ,
        .new =
        \\static void VULKAN_INTERNAL_DestroyTexture(
        \\    VulkanRenderer *renderer,
        \\    VulkanTexture *texture)
        \\{
        \\    if (SDL_CompareAndSwapAtomicInt(&texture->initialPending, 1, 0)) {
        \\        VULKAN_INTERNAL_RemovePendingInitial(renderer, texture);
        \\    }
        \\
        ,
    },
    // VULKAN_CreateTexture: queue instead of acquire + submit.
    .{
        .old =
        \\    // Let's transition to the default barrier state, because for some reason Vulkan doesn't let us do that with initialLayout.
        \\    // Only do this after "container" is set, so the texture
        \\    // is fully initialized before any Submit that could trigger defrag.
        \\    {
        \\        VulkanCommandBuffer *barrierCommandBuffer = (VulkanCommandBuffer *)VULKAN_AcquireCommandBuffer((SDL_GPURenderer *)renderer);
        \\        VULKAN_INTERNAL_TextureTransitionToDefaultUsage(
        \\            renderer,
        \\            barrierCommandBuffer,
        \\            VULKAN_TEXTURE_USAGE_MODE_UNINITIALIZED,
        \\            texture);
        \\
        \\        VULKAN_INTERNAL_TrackTexture(barrierCommandBuffer, texture);
        \\
        \\        if (!VULKAN_Submit((SDL_GPUCommandBuffer *)barrierCommandBuffer)) {
        \\            VULKAN_ReleaseTexture((SDL_GPURenderer *)renderer, (SDL_GPUTexture *)container);
        \\            return NULL;
        \\        }
        \\    }
        \\
        \\    return (SDL_GPUTexture *)container;
        ,
        .new =
        \\    // gabkit patch: Vulkan can't set the default layout with initialLayout, so the UNINITIALIZED -> default transition
        \\    // is needed, but no longer in a command buffer of its own (acquire + vkEndCommandBuffer + vkQueueSubmit). Queue
        \\    // it for the next command buffer that acquires or uses the texture. "container" is set above, as the barrier
        \\    // reads it.
        \\    SDL_LockMutex(renderer->disposeLock);
        \\    if (renderer->pendingInitialCount == renderer->pendingInitialCapacity) {
        \\        Uint32 capacity = renderer->pendingInitialCapacity ? renderer->pendingInitialCapacity * 2 : 16;
        \\        VulkanTexture **grown = (VulkanTexture **)SDL_realloc(renderer->pendingInitialTextures, capacity * sizeof(VulkanTexture *));
        \\        if (grown == NULL) {
        \\            SDL_UnlockMutex(renderer->disposeLock);
        \\            VULKAN_ReleaseTexture((SDL_GPURenderer *)renderer, (SDL_GPUTexture *)container);
        \\            return NULL;
        \\        }
        \\        renderer->pendingInitialTextures = grown;
        \\        renderer->pendingInitialCapacity = capacity;
        \\    }
        \\    SDL_SetAtomicInt(&texture->initialPending, 1);
        \\    renderer->pendingInitialTextures[renderer->pendingInitialCount] = texture;
        \\    renderer->pendingInitialCount += 1;
        \\    SDL_UnlockMutex(renderer->disposeLock);
        \\
        \\    return (SDL_GPUTexture *)container;
        ,
    },
    // Drain at the start of every acquired command buffer.
    .{
        .old =
        \\    if (!VULKAN_INTERNAL_BeginCommandBuffer(renderer, commandBuffer)) {
        \\        return NULL;
        \\    }
        \\
        \\    return (SDL_GPUCommandBuffer *)commandBuffer;
        \\}
        \\
        \\static bool VULKAN_QueryFence(
        ,
        .new =
        \\    if (!VULKAN_INTERNAL_BeginCommandBuffer(renderer, commandBuffer)) {
        \\        return NULL;
        \\    }
        \\
        \\    VULKAN_INTERNAL_DrainInitialTransitions(renderer, commandBuffer);
        \\
        \\    return (SDL_GPUCommandBuffer *)commandBuffer;
        \\}
        \\
        \\static bool VULKAN_QueryFence(
        ,
    },
    // Submit counter.
    .{
        .old =
        \\    if (vulkanResult != VK_SUCCESS) {
        \\        SDL_UnlockMutex(renderer->submitLock);
        \\        CHECK_VULKAN_ERROR_AND_RETURN(vulkanResult, vkQueueSubmit, false);
        \\    }
        ,
        .new =
        \\    if (vulkanResult != VK_SUCCESS) {
        \\        SDL_UnlockMutex(renderer->submitLock);
        \\        CHECK_VULKAN_ERROR_AND_RETURN(vulkanResult, vkQueueSubmit, false);
        \\    }
        \\    (void)SDL_AddAtomicInt(&gkQueueSubmits, 1);
        ,
    },
    // Free the list with the device.
    .{
        .old =
        \\    SDL_free(renderer->allocationsToDefrag);
        \\
        \\    SDL_DestroyMutex(renderer->allocatorLock);
        ,
        .new =
        \\    SDL_free(renderer->allocationsToDefrag);
        \\    SDL_free(renderer->pendingInitialTextures);
        \\
        \\    SDL_DestroyMutex(renderer->allocatorLock);
        ,
    },
};

/// Replaces `<...>/gpu/vulkan/SDL_gpu_vulkan.c` in the module's C sources with the patched copy. `source` is the SDL
/// dependency that holds the file; the module must have been given the file through `addCSourceFiles`.
pub fn apply(b: *std.Build, module: *std.Build.Module, source: *std.Build.Dependency) void {
    const found = blk: {
        for (module.link_objects.items) |object| switch (object) {
            .c_source_files => |set| {
                for (set.files, 0..) |name, i| {
                    if (!std.mem.endsWith(u8, name, file_suffix)) continue;
                    const kept = b.allocator.alloc([]const u8, set.files.len - 1) catch @panic("out of memory");
                    @memcpy(kept[0..i], set.files[0..i]);
                    @memcpy(kept[i..], set.files[i + 1 ..]);
                    set.files = kept;
                    break :blk .{ name, set.flags };
                }
            },
            else => {},
        };
        @panic("SDL Vulkan patch: the SDL build does not compile gpu/vulkan/SDL_gpu_vulkan.c");
    };
    const name, const flags = found;
    // The castholm build lists "src/gpu/vulkan/...", the release one (Android) "gpu/vulkan/..." under src.
    const rel = if (std.mem.startsWith(u8, name, "src/")) name else std.mem.concat(b.allocator, u8, &.{ "src/", name }) catch @panic("out of memory");
    b.dependOnFileMetadata(source.path(rel));
    const io = b.graph.io;
    const dir = source.builder.root.openDir(io, ".", .{}) catch @panic("SDL Vulkan patch: cannot open the pinned SDL directory");
    defer dir.close(io);
    var text: []const u8 = dir.readFileAlloc(io, rel, b.allocator, .limited(4 << 20)) catch @panic("SDL Vulkan patch: cannot read SDL_gpu_vulkan.c");
    for (edits) |edit| {
        if (std.mem.count(u8, text, edit.old) != 1) {
            std.debug.panic("SDL Vulkan patch: the pinned SDL_gpu_vulkan.c changed; this text must occur exactly once:\n{s}", .{edit.old});
        }
        text = std.mem.replaceOwned(u8, b.allocator, text, edit.old, edit.new) catch @panic("out of memory");
    }
    const patched = b.addWriteFiles().add("SDL_gpu_vulkan.c", text);
    module.addCSourceFile(.{ .file = patched, .flags = flags });
    // The file's relative includes ("../SDL_sysgpu.h", "../../video/...") resolve against its original directory.
    module.addIncludePath(source.path("src/gpu/vulkan"));
}
