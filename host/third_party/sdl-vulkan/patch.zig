//! Build-time patch of SDL 3.4.20's Vulkan GPU backend (`gpu/vulkan/SDL_gpu_vulkan.c`), four independent edits:
//! 1. texture creation no longer acquires and submits a command buffer of its own. Its first layout transition is recorded
//!    at the next submit, into a preamble command buffer that goes into the same `vkQueueSubmit` ahead of the submitted buffer.
//! 2. one VkPipelineCache for every graphics and compute pipeline, seeded by the host with the previous run's blob
//!    (GKIT-85; `GK_SetVulkanPipelineCacheSeed`, `GK_GetVulkanPipelineCacheData`, `GK_GetVulkanPipelineCacheLoadedBytes`, `GK_GetVulkanPipelinesCreated`).
//! 3. per-pass GPU timestamp queries (GKIT-93; `GK_GpuTimingInit`, `GK_GpuTimingBegin`, `GK_GpuTimingLabel`, `GK_GpuTimingRead`): a
//!    VkQueryPool per frame slot, a bottom-of-pipe timestamp pair around every render, compute and copy pass of a command buffer the host
//!    attached, and a non-blocking read-back.
//! 4. Android surface scale (GKIT-91; `GK_SetVulkanSurfaceScale`): the swapchain extent is the window's pixel size times the host's scale,
//!    because SDL sizes the swapchain from the window and `vkCreateSwapchainKHR` overrides `ANativeWindow_setBuffersGeometry`.
//! Reason, behaviour and limits: `third_party/sdl-vulkan/README.md` and `docs/host.md` ("SDL Vulkan patch").
//!
//! The pinned source stays untouched: `apply` reads it, checks its SHA-256 against the reviewed file, replaces exact text
//! (each target must occur exactly once, or the build panics with the missing text) and compiles the patched copy in
//! place of the original file. A different SDL file therefore stops the build until the patch is re-reviewed.
const std = @import("std");

const file_suffix = "gpu/vulkan/SDL_gpu_vulkan.c";

/// SHA-256 of the SDL 3.4.20 `SDL_gpu_vulkan.c` this patch was written and reviewed against (the castholm build's and the
/// release tarball's file are identical).
const reviewed_sha256 = "68c43e1c2b984d9e3cc559e52ca71c4a5c7cdee107de221067ddd40a4c070d3f";

/// Modules already patched: `apply` is idempotent per module. It grows on the build graph's arena, so any number of host
/// variants (one per ABI and profile of an Android app) can ask for the patch.
var applied: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;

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
        \\// it. VULKAN_Submit takes the queue and records every pending transition into a preamble command buffer that goes into
        \\// the same vkQueueSubmit, ahead of the submitted buffer. Queue order then guarantees a texture is initialised before
        \\// any buffer that uses it runs, whichever thread created or used it and in whichever order buffers were acquired; a
        \\// cancelled buffer takes nothing, so nothing is lost with it.
        \\static SDL_AtomicInt gkQueueSubmits;
        \\static SDL_AtomicInt gkPendingInitial; // textures whose first transition is not recorded yet, over all devices
        \\
        \\SDL_DECLSPEC int SDLCALL GK_GetVulkanQueueSubmits(void);
        \\SDL_DECLSPEC int SDLCALL GK_GetVulkanQueueSubmits(void)
        \\{
        \\    return SDL_GetAtomicInt(&gkQueueSubmits);
        \\}
        \\
        \\SDL_DECLSPEC int SDLCALL GK_GetVulkanPendingInitialTransitions(void);
        \\SDL_DECLSPEC int SDLCALL GK_GetVulkanPendingInitialTransitions(void)
        \\{
        \\    return SDL_GetAtomicInt(&gkPendingInitial);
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
        \\        (void)SDL_AddAtomicInt(&gkPendingInitial, -1);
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
        \\    // it: the next VULKAN_Submit records it into a preamble buffer ahead of the buffer it submits. "container" is set above, as the barrier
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
        \\    (void)SDL_AddAtomicInt(&gkPendingInitial, 1);
        \\    renderer->pendingInitialTextures[renderer->pendingInitialCount] = texture;
        \\    renderer->pendingInitialCount += 1;
        \\    SDL_UnlockMutex(renderer->disposeLock);
        \\
        \\    return (SDL_GPUTexture *)container;
        ,
    },
    // Preamble helpers.
    .{
        .old =
        \\static void VULKAN_INTERNAL_ReleaseCommandBuffer(VulkanCommandBuffer *vulkanCommandBuffer)
        \\{
        ,
        .new =
        \\// gabkit patch: the preamble (see VULKAN_INTERNAL_RemovePendingInitial). Called with submitLock held.
        \\
        \\// Takes the whole pending list; the caller owns the returned array (free it with SDL_free). An empty list stays in
        \\// place and NULL is returned.
        \\static VulkanTexture **VULKAN_INTERNAL_TakePendingInitial(
        \\    VulkanRenderer *renderer,
        \\    Uint32 *count)
        \\{
        \\    SDL_LockMutex(renderer->disposeLock);
        \\    if (renderer->pendingInitialCount == 0) {
        \\        *count = 0;
        \\        SDL_UnlockMutex(renderer->disposeLock);
        \\        return NULL;
        \\    }
        \\    VulkanTexture **taken = renderer->pendingInitialTextures;
        \\    *count = renderer->pendingInitialCount;
        \\    renderer->pendingInitialTextures = NULL;
        \\    renderer->pendingInitialCount = 0;
        \\    renderer->pendingInitialCapacity = 0;
        \\    SDL_UnlockMutex(renderer->disposeLock);
        \\    return taken;
        \\}
        \\
        \\// Puts a taken list back (the submit failed), flags set again; consumes the array.
        \\static void VULKAN_INTERNAL_RestorePendingInitial(
        \\    VulkanRenderer *renderer,
        \\    VulkanTexture **textures,
        \\    Uint32 count)
        \\{
        \\    SDL_LockMutex(renderer->disposeLock);
        \\    // Grow once to hold everything, so a failure cannot leave some textures restored and some not.
        \\    Uint32 needed = renderer->pendingInitialCount + count;
        \\    if (renderer->pendingInitialCapacity < needed) {
        \\        VulkanTexture **grown = (VulkanTexture **)SDL_realloc(renderer->pendingInitialTextures, needed * sizeof(VulkanTexture *));
        \\        if (grown != NULL) {
        \\            renderer->pendingInitialTextures = grown;
        \\            renderer->pendingInitialCapacity = needed;
        \\        } else if (renderer->pendingInitialCount == 0) {
        \\            // Nothing queued meanwhile: the taken array itself becomes the list again.
        \\            SDL_free(renderer->pendingInitialTextures);
        \\            renderer->pendingInitialTextures = textures;
        \\            renderer->pendingInitialCapacity = count;
        \\            textures = NULL;
        \\        } else {
        \\            SDL_LogError(SDL_LOG_CATEGORY_GPU, "%s", "Out of memory restoring pending texture transitions");
        \\            SDL_UnlockMutex(renderer->disposeLock);
        \\            SDL_free(textures);
        \\            return;
        \\        }
        \\    }
        \\    // textures == NULL: the taken array was adopted as the list, its entries are in place.
        \\    VulkanTexture **source = textures != NULL ? textures : renderer->pendingInitialTextures;
        \\    Uint32 first = textures != NULL ? renderer->pendingInitialCount : 0;
        \\    for (Uint32 i = 0; i < count; i += 1) {
        \\        VulkanTexture *texture = source[i];
        \\        if (SDL_CompareAndSwapAtomicInt(&texture->initialPending, 0, 1)) {
        \\            (void)SDL_AddAtomicInt(&gkPendingInitial, 1);
        \\        }
        \\        renderer->pendingInitialTextures[first + i] = texture;
        \\    }
        \\    renderer->pendingInitialCount = first + count;
        \\    SDL_UnlockMutex(renderer->disposeLock);
        \\    SDL_free(textures);
        \\}
        \\
        \\// Throws an unsubmitted preamble away the way VULKAN_Cancel does.
        \\static void VULKAN_INTERNAL_AbandonPreamble(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *preamble)
        \\{
        \\    (void)renderer->vkResetCommandBuffer(preamble->commandBuffer, VK_COMMAND_BUFFER_RESET_RELEASE_RESOURCES_BIT);
        \\    VULKAN_INTERNAL_CleanCommandBuffer(renderer, preamble, true);
        \\}
        \\
        \\// Records UNINITIALIZED -> default usage for every texture of the list into a new command buffer that shares `fence`
        \\// with the buffer it will precede. Returns NULL on failure with nothing recorded to keep (the flags are re-armed by the
        \\// caller through VULKAN_INTERNAL_RestorePendingInitial).
        \\static VulkanCommandBuffer *VULKAN_INTERNAL_RecordInitialTransitions(
        \\    VulkanRenderer *renderer,
        \\    VulkanFenceHandle *fence,
        \\    VulkanTexture **textures,
        \\    Uint32 count)
        \\{
        \\    VulkanCommandBuffer *preamble = (VulkanCommandBuffer *)VULKAN_AcquireCommandBuffer((SDL_GPURenderer *)renderer);
        \\    if (preamble == NULL) {
        \\        return NULL;
        \\    }
        \\    for (Uint32 i = 0; i < count; i += 1) {
        \\        if (SDL_CompareAndSwapAtomicInt(&textures[i]->initialPending, 1, 0)) {
        \\            (void)SDL_AddAtomicInt(&gkPendingInitial, -1);
        \\            VULKAN_INTERNAL_TextureTransitionToDefaultUsage(
        \\                renderer,
        \\                preamble,
        \\                VULKAN_TEXTURE_USAGE_MODE_UNINITIALIZED,
        \\                textures[i]);
        \\            VULKAN_INTERNAL_TrackTexture(preamble, textures[i]);
        \\        }
        \\    }
        \\    if (!VULKAN_INTERNAL_EndCommandBuffer(renderer, preamble)) {
        \\        // Abandoned like SDL abandons a command buffer whose End failed (it does not recover its resources either).
        \\        preamble->autoReleaseFence = false; // no fence yet
        \\        VULKAN_INTERNAL_AbandonPreamble(renderer, preamble);
        \\        return NULL;
        \\    }
        \\    // Like any command buffer it holds a reference to the in-flight fence and releases it when cleaned.
        \\    preamble->inFlightFence = fence;
        \\    (void)SDL_AtomicIncRef(&fence->referenceCount);
        \\    return preamble;
        \\}
        \\
        \\static void VULKAN_INTERNAL_ReleaseCommandBuffer(VulkanCommandBuffer *vulkanCommandBuffer)
        \\{
        ,
    },
    // VULKAN_Submit: take the pending list and record the preamble.
    .{
        .old =
        \\    submitInfo.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        \\    submitInfo.pNext = NULL;
        \\    submitInfo.commandBufferCount = 1;
        \\    submitInfo.pCommandBuffers = &vulkanCommandBuffer->commandBuffer;
        \\
        ,
        .new =
        \\    // gabkit patch: every texture created and not yet initialised gets its first transition in a preamble command
        \\    // buffer submitted ahead of this one in the same vkQueueSubmit.
        \\    Uint32 initialCount = 0;
        \\    VulkanTexture **initialTextures = VULKAN_INTERNAL_TakePendingInitial(renderer, &initialCount);
        \\    VulkanCommandBuffer *initialCommandBuffer = NULL;
        \\    if (initialCount > 0) {
        \\        initialCommandBuffer = VULKAN_INTERNAL_RecordInitialTransitions(
        \\            renderer,
        \\            vulkanCommandBuffer->inFlightFence,
        \\            initialTextures,
        \\            initialCount);
        \\        if (initialCommandBuffer == NULL) {
        \\            VULKAN_INTERNAL_RestorePendingInitial(renderer, initialTextures, initialCount);
        \\            SDL_UnlockMutex(renderer->submitLock);
        \\            return false;
        \\        }
        \\    }
        \\
        \\    submitInfo.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        \\    submitInfo.pNext = NULL;
        \\    submitInfo.commandBufferCount = 1;
        \\    submitInfo.pCommandBuffers = &vulkanCommandBuffer->commandBuffer;
        \\
        ,
    },
    // VULKAN_Submit: one vkQueueSubmit for the preamble and the buffer; counted.
    .{
        .old =
        \\    vulkanResult = renderer->vkQueueSubmit(
        \\        renderer->unifiedQueue,
        \\        1,
        \\        &submitInfo,
        \\        vulkanCommandBuffer->inFlightFence->fence);
        \\
        \\    if (vulkanResult != VK_SUCCESS) {
        \\        SDL_UnlockMutex(renderer->submitLock);
        \\        CHECK_VULKAN_ERROR_AND_RETURN(vulkanResult, vkQueueSubmit, false);
        \\    }
        \\
        ,
        .new =
        \\    VkSubmitInfo batch[2];
        \\    Uint32 batchCount = 0;
        \\    if (initialCommandBuffer != NULL) {
        \\        SDL_zero(batch[0]);
        \\        batch[0].sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        \\        batch[0].commandBufferCount = 1;
        \\        batch[0].pCommandBuffers = &initialCommandBuffer->commandBuffer;
        \\        batchCount = 1;
        \\    }
        \\    batch[batchCount] = submitInfo;
        \\    batchCount += 1;
        \\
        \\    vulkanResult = renderer->vkQueueSubmit(
        \\        renderer->unifiedQueue,
        \\        batchCount,
        \\        batch,
        \\        vulkanCommandBuffer->inFlightFence->fence);
        \\
        \\    if (vulkanResult != VK_SUCCESS) {
        \\        if (initialCommandBuffer != NULL) {
        \\            VULKAN_INTERNAL_AbandonPreamble(renderer, initialCommandBuffer);
        \\            VULKAN_INTERNAL_RestorePendingInitial(renderer, initialTextures, initialCount);
        \\        }
        \\        SDL_UnlockMutex(renderer->submitLock);
        \\        CHECK_VULKAN_ERROR_AND_RETURN(vulkanResult, vkQueueSubmit, false);
        \\    }
        \\    (void)SDL_AddAtomicInt(&gkQueueSubmits, 1);
        \\    if (initialCommandBuffer != NULL) {
        \\        VULKAN_INTERNAL_ReleaseCommandBuffer(initialCommandBuffer);
        \\        SDL_free(initialTextures);
        \\    }
        \\
        ,
    },
    // Swapchain textures are malloc'd, not zeroed: their flag must start at 0.
    .{
        .old =
        \\        SDL_SetAtomicInt(&windowData->textureContainers[i].activeTexture->referenceCount, 0);
        \\
        ,
        .new =
        \\        SDL_SetAtomicInt(&windowData->textureContainers[i].activeTexture->referenceCount, 0);
        \\        SDL_SetAtomicInt(&windowData->textureContainers[i].activeTexture->initialPending, 0); // gabkit patch: malloc'd above
        \\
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
    // Persistent pipeline cache (GKIT-85): the renderer's cache handle.
    .{
        .old =
        \\    Uint32 queueFamilyIndex;
        \\    VkQueue unifiedQueue;
        \\
        ,
        .new =
        \\    Uint32 queueFamilyIndex;
        \\    VkQueue unifiedQueue;
        \\    VkPipelineCache pipelineCache; // gabkit patch: VK_NULL_HANDLE when creation failed
        \\    SDL_AtomicInt gkPipelinesCreated; // gabkit patch: graphics and compute pipelines created so far, successes only
        \\    size_t pipelineCacheLoadedBytes; // gabkit patch: seed bytes the cache was created with, 0 when none or rejected
        \\
        ,
    },
    // The seed and its header check, ahead of the logical device creation that makes the cache.
    .{
        .old =
        \\static Uint8 VULKAN_INTERNAL_CreateLogicalDevice(
        \\    VulkanRenderer *renderer,
        \\    VulkanFeatures *features)
        \\{
        ,
        .new =
        \\// gabkit patch: persistent pipeline cache. SDL 3.4.20 passes VK_NULL_HANDLE to vkCreate{Graphics,Compute}Pipelines, so
        \\// every launch recompiles every pipeline. The host hands in the previous run's blob before SDL_CreateGPUDevice
        \\// (GK_SetVulkanPipelineCacheSeed) and reads the cache back with GK_GetVulkanPipelineCacheData; file paths and
        \\// atomic writes stay in the host. Valid only on the thread that creates the device.
        \\static const void *gkPipelineCacheSeed;
        \\static size_t gkPipelineCacheSeedSize;
        \\static Uint32 gkPipelineCacheSeedDriverVersion;
        \\
        \\// The host verifies its own file envelope first (docs/formats/pipeline-cache.md) and passes only the driver's bytes
        \\// and the driverVersion they were saved with; Vulkan needs initialDataSize to be exactly what the driver returned.
        \\SDL_DECLSPEC void SDLCALL GK_SetVulkanPipelineCacheSeed(const void *data, size_t size, Uint32 driverVersion);
        \\SDL_DECLSPEC void SDLCALL GK_SetVulkanPipelineCacheSeed(const void *data, size_t size, Uint32 driverVersion)
        \\{
        \\    gkPipelineCacheSeed = data;
        \\    gkPipelineCacheSeedSize = data != NULL ? size : 0;
        \\    gkPipelineCacheSeedDriverVersion = driverVersion;
        \\}
        \\
        \\// VkPipelineCacheHeaderVersionOne: u32 length, u32 version, u32 vendorID, u32 deviceID, u8 pipelineCacheUUID[16]. Vulkan
        \\// validates it too and drivers silently drop a foreign blob; checking it here makes "rejected" observable.
        \\static bool VULKAN_INTERNAL_PipelineCacheSeedMatches(VulkanRenderer *renderer)
        \\{
        \\    const VkPhysicalDeviceProperties *properties = &renderer->physicalDeviceProperties.properties;
        \\    const Uint32 headerBytes = 16 + VK_UUID_SIZE;
        \\    Uint32 header[4];
        \\    if (gkPipelineCacheSeed == NULL || gkPipelineCacheSeedSize < headerBytes) {
        \\        return false;
        \\    }
        \\    SDL_memcpy(header, gkPipelineCacheSeed, sizeof(header));
        \\    return header[0] >= headerBytes && header[0] <= gkPipelineCacheSeedSize &&
        \\           header[1] == VK_PIPELINE_CACHE_HEADER_VERSION_ONE &&
        \\           header[2] == properties->vendorID && header[3] == properties->deviceID &&
        \\           gkPipelineCacheSeedDriverVersion == properties->driverVersion &&
        \\           SDL_memcmp((const Uint8 *)gkPipelineCacheSeed + 16, properties->pipelineCacheUUID, VK_UUID_SIZE) == 0;
        \\}
        \\
        \\static void VULKAN_INTERNAL_CreatePipelineCache(VulkanRenderer *renderer)
        \\{
        \\    VkPipelineCacheCreateInfo createInfo;
        \\    SDL_zero(createInfo);
        \\    createInfo.sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO;
        \\    if (VULKAN_INTERNAL_PipelineCacheSeedMatches(renderer)) {
        \\        createInfo.initialDataSize = gkPipelineCacheSeedSize;
        \\        createInfo.pInitialData = gkPipelineCacheSeed;
        \\    }
        \\    VkResult vulkanResult = renderer->vkCreatePipelineCache(renderer->logicalDevice, &createInfo, NULL, &renderer->pipelineCache);
        \\    if (vulkanResult != VK_SUCCESS && createInfo.initialDataSize != 0) {
        \\        createInfo.initialDataSize = 0;
        \\        createInfo.pInitialData = NULL;
        \\        vulkanResult = renderer->vkCreatePipelineCache(renderer->logicalDevice, &createInfo, NULL, &renderer->pipelineCache);
        \\    }
        \\    if (vulkanResult != VK_SUCCESS) {
        \\        // Pipelines then compile uncached, as before the patch.
        \\        SDL_LogWarn(SDL_LOG_CATEGORY_GPU, "%s %s", "vkCreatePipelineCache", VkErrorMessages(vulkanResult));
        \\        renderer->pipelineCache = VK_NULL_HANDLE;
        \\        return;
        \\    }
        \\    renderer->pipelineCacheLoadedBytes = createInfo.initialDataSize;
        \\}
        \\
        \\static Uint8 VULKAN_INTERNAL_CreateLogicalDevice(
        \\    VulkanRenderer *renderer,
        \\    VulkanFeatures *features)
        \\{
        ,
    },
    .{
        .old =
        \\        0,
        \\        &renderer->unifiedQueue);
        \\
        \\    return 1;
        ,
        .new =
        \\        0,
        \\        &renderer->unifiedQueue);
        \\
        \\    VULKAN_INTERNAL_CreatePipelineCache(renderer);
        \\
        \\    return 1;
        ,
    },
    .{
        .old =
        \\    // TODO: enable pipeline caching
        \\    vulkanResult = renderer->vkCreateGraphicsPipelines(
        \\        renderer->logicalDevice,
        \\        VK_NULL_HANDLE,
        ,
        .new =
        \\    vulkanResult = renderer->vkCreateGraphicsPipelines(
        \\        renderer->logicalDevice,
        \\        renderer->pipelineCache, // gabkit patch
        ,
    },
    .{
        .old =
        \\    vulkanResult = renderer->vkCreateComputePipelines(
        \\        renderer->logicalDevice,
        \\        (VkPipelineCache)VK_NULL_HANDLE,
        ,
        .new =
        \\    vulkanResult = renderer->vkCreateComputePipelines(
        \\        renderer->logicalDevice,
        \\        renderer->pipelineCache, // gabkit patch
        ,
    },
    .{
        .old =
        \\        &graphicsPipeline->pipeline);
        \\
        \\    SDL_stack_free(vertexInputBindingDescriptions);
        ,
        .new =
        \\        &graphicsPipeline->pipeline);
        \\    if (vulkanResult == VK_SUCCESS) { // gabkit patch: the host saves the cache once this stops moving
        \\        SDL_AddAtomicInt(&renderer->gkPipelinesCreated, 1);
        \\    }
        \\
        \\    SDL_stack_free(vertexInputBindingDescriptions);
        ,
    },
    .{
        .old =
        \\        &vulkanComputePipeline->pipeline);
        \\
        \\    if (vulkanResult != VK_SUCCESS) {
        ,
        .new =
        \\        &vulkanComputePipeline->pipeline);
        \\    if (vulkanResult == VK_SUCCESS) { // gabkit patch
        \\        SDL_AddAtomicInt(&renderer->gkPipelinesCreated, 1);
        \\    }
        \\
        \\    if (vulkanResult != VK_SUCCESS) {
        ,
    },
    .{
        .old =
        \\    renderer->vkDestroyDevice(renderer->logicalDevice, NULL);
        ,
        .new =
        \\    if (renderer->pipelineCache != VK_NULL_HANDLE) { // gabkit patch
        \\        renderer->vkDestroyPipelineCache(renderer->logicalDevice, renderer->pipelineCache, NULL);
        \\    }
        \\    renderer->vkDestroyDevice(renderer->logicalDevice, NULL);
        ,
    },
    // The host-facing queries, next to the device's own property getter.
    .{
        .old =
        \\static SDL_PropertiesID VULKAN_GetDeviceProperties(
        ,
        .new =
        \\static VulkanRenderer *VULKAN_INTERNAL_PipelineCacheRenderer(SDL_GPUDevice *device)
        \\{
        \\    if (device == NULL || device->backend == NULL || SDL_strcmp(device->backend, "vulkan") != 0) {
        \\        return NULL;
        \\    }
        \\    return (VulkanRenderer *)device->driverData;
        \\}
        \\
        \\// Bytes of the seed the device's cache was created with; 0 when there was none, it did not match this GPU and driver
        \\// (header check), or the device is not Vulkan.
        \\SDL_DECLSPEC size_t SDLCALL GK_GetVulkanPipelineCacheLoadedBytes(SDL_GPUDevice *device);
        \\SDL_DECLSPEC size_t SDLCALL GK_GetVulkanPipelineCacheLoadedBytes(SDL_GPUDevice *device)
        \\{
        \\    VulkanRenderer *renderer = VULKAN_INTERNAL_PipelineCacheRenderer(device);
        \\    return renderer != NULL ? renderer->pipelineCacheLoadedBytes : 0;
        \\}
        \\
        \\// vkGetPipelineCacheData: with out == NULL, stores the current size in *size; otherwise copies up to *size bytes and
        \\// stores the count. Also stores the physical device's driverVersion. False when the device has no cache or the driver
        \\// fails or truncates (VK_INCOMPLETE).
        \\SDL_DECLSPEC bool SDLCALL GK_GetVulkanPipelineCacheData(SDL_GPUDevice *device, void *out, size_t *size, Uint32 *driverVersion);
        \\SDL_DECLSPEC bool SDLCALL GK_GetVulkanPipelineCacheData(SDL_GPUDevice *device, void *out, size_t *size, Uint32 *driverVersion)
        \\{
        \\    VulkanRenderer *renderer = VULKAN_INTERNAL_PipelineCacheRenderer(device);
        \\    if (renderer == NULL || renderer->pipelineCache == VK_NULL_HANDLE || size == NULL || driverVersion == NULL) {
        \\        return false;
        \\    }
        \\    *driverVersion = renderer->physicalDeviceProperties.properties.driverVersion;
        \\    return renderer->vkGetPipelineCacheData(renderer->logicalDevice, renderer->pipelineCache, size, out) == VK_SUCCESS;
        \\}
        \\
        \\// Graphics and compute pipelines this device created (successes only, whether or not the cache already held them). The host
        \\// compares it from frame to frame to see when the cache has stopped changing; one atomic load, any thread.
        \\SDL_DECLSPEC Uint32 SDLCALL GK_GetVulkanPipelinesCreated(SDL_GPUDevice *device);
        \\SDL_DECLSPEC Uint32 SDLCALL GK_GetVulkanPipelinesCreated(SDL_GPUDevice *device)
        \\{
        \\    VulkanRenderer *renderer = VULKAN_INTERNAL_PipelineCacheRenderer(device);
        \\    return renderer != NULL ? (Uint32)SDL_GetAtomicInt(&renderer->gkPipelinesCreated) : 0;
        \\}
        \\
        \\static SDL_PropertiesID VULKAN_GetDeviceProperties(
        ,
    },
    // GPU pass timing (GKIT-93): the slot type and the command buffer's timing state.
    .{
        .old =
        \\typedef struct VulkanCommandBuffer
        \\{
        \\    CommandBufferCommonHeader common;
        \\    VulkanRenderer *renderer;
        ,
        .new =
        \\// gabkit patch: GPU pass timing (GKIT-93, docs/host.md "GPU pass timing"). One VkQueryPool per host frame slot.
        \\#define GK_TIMING_MAX_SLOTS 8
        \\#define GK_TIMING_PAIRS 64 // timestamp pairs per frame: GK_TIMING_PAIRS - 1 passes, then one shared "other" pair
        \\#define GK_TIMING_QUERIES (2 + 2 * GK_TIMING_PAIRS)
        \\#define GK_TIMING_NO_LABEL 0xFFFF
        \\#define GK_TIMING_OTHER_LABEL 0xFFFE
        \\
        \\typedef struct GkTimingSlot
        \\{
        \\    VkQueryPool pool;
        \\    SDL_AtomicInt state; // 0 idle, 1 recording, 2 finished recording, 3 submitted (readable once the fence signals)
        \\    Uint32 passes; // bracketed passes, without the "other" pair
        \\    bool hasOther;
        \\    Uint32 dropped; // passes that went into the "other" pair
        \\    Uint16 labels[GK_TIMING_PAIRS];
        \\    Uint8 kinds[GK_TIMING_PAIRS]; // 0 render, 1 compute, 2 copy, 3 other
        \\} GkTimingSlot;
        \\
        \\typedef struct GkGpuTimingPass
        \\{
        \\    Uint16 label;
        \\    Uint8 kind;
        \\    Uint8 reserved;
        \\    Uint32 ns;
        \\} GkGpuTimingPass;
        \\
        \\typedef struct VulkanCommandBuffer
        \\{
        \\    CommandBufferCommonHeader common;
        \\    VulkanRenderer *renderer;
        \\
        \\    Sint32 gkTimingSlot; // gabkit patch: the timing slot this buffer records into, -1 when it is not timed
        \\    Uint32 gkTimingPass; // pairs written so far
        \\    Uint32 gkTimingLabel; // label of the passes begun now, GK_TIMING_NO_LABEL when none was given
        \\    Sint32 gkTimingOpen; // pair of the pass being recorded, -1 between passes
        \\    bool gkTimingOther; // the "other" pair has begun
        ,
    },
    .{
        .old =
        \\    size_t pipelineCacheLoadedBytes; // gabkit patch: seed bytes the cache was created with, 0 when none or rejected
        ,
        .new =
        \\    size_t pipelineCacheLoadedBytes; // gabkit patch: seed bytes the cache was created with, 0 when none or rejected
        \\    Uint32 gkTimingSlotCount; // gabkit patch (GKIT-93): 0 until GK_GpuTimingInit succeeds
        \\    double gkTimingPeriod; // nanoseconds per timestamp tick
        \\    Uint64 gkTimingMask; // valid timestamp bits of the queue family
        \\    GkTimingSlot gkTimingSlots[GK_TIMING_MAX_SLOTS];
        \\    PFN_vkCreateQueryPool gkCreateQueryPool;
        \\    PFN_vkDestroyQueryPool gkDestroyQueryPool;
        \\    PFN_vkCmdResetQueryPool gkCmdResetQueryPool;
        \\    PFN_vkCmdWriteTimestamp gkCmdWriteTimestamp;
        \\    PFN_vkGetQueryPoolResults gkGetQueryPoolResults;
        ,
    },
    .{
        .old =
        \\static bool VULKAN_INTERNAL_EndCommandBuffer(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *commandBuffer)
        \\{
        ,
        .new =
        \\// gabkit patch: per-pass GPU timestamps (GKIT-93).
        \\//
        \\// The host attaches a timing slot to the one command buffer it submits each frame (GK_GpuTimingBegin): the slot's pool is reset
        \\// at the start of the buffer and a first timestamp written. Every render, compute and copy pass recorded afterwards is bracketed by
        \\// a pair of bottom-of-pipe timestamps written outside the pass (the begin before SDL's barriers, the end after its
        \\// transitions); VULKAN_Submit writes the frame's last one. Inside a render pass nothing is written: a tiler runs a pass's draws
        \\// together per tile, so only the pass is a meaningful unit. Passes past the slot's capacity share one "other" pair. The host reads
        \\// the slot back with GK_GpuTimingRead after the frame's fence has signalled; nothing here waits.
        \\static void VULKAN_INTERNAL_TimingStamp(VulkanCommandBuffer *commandBuffer, Uint32 query)
        \\{
        \\    VulkanRenderer *renderer = commandBuffer->renderer;
        \\    renderer->gkCmdWriteTimestamp(
        \\        commandBuffer->commandBuffer,
        \\        VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,
        \\        renderer->gkTimingSlots[commandBuffer->gkTimingSlot].pool,
        \\        query);
        \\}
        \\
        \\static void VULKAN_INTERNAL_TimingPassBegin(VulkanCommandBuffer *commandBuffer, Uint8 kind)
        \\{
        \\    if (commandBuffer->gkTimingSlot < 0) {
        \\        return;
        \\    }
        \\    GkTimingSlot *slot = &commandBuffer->renderer->gkTimingSlots[commandBuffer->gkTimingSlot];
        \\    Uint16 label = (Uint16)commandBuffer->gkTimingLabel;
        \\    commandBuffer->gkTimingOpen = -1;
        \\    if (commandBuffer->gkTimingPass + 1 < GK_TIMING_PAIRS) {
        \\        Uint32 pair = commandBuffer->gkTimingPass;
        \\        commandBuffer->gkTimingPass += 1;
        \\        slot->labels[pair] = label;
        \\        slot->kinds[pair] = kind;
        \\        commandBuffer->gkTimingOpen = (Sint32)pair;
        \\        VULKAN_INTERNAL_TimingStamp(commandBuffer, 2 + 2 * pair);
        \\        return;
        \\    }
        \\    slot->dropped += 1;
        \\    if (!commandBuffer->gkTimingOther) {
        \\        Uint32 pair = commandBuffer->gkTimingPass;
        \\        commandBuffer->gkTimingOther = true;
        \\        slot->labels[pair] = GK_TIMING_OTHER_LABEL;
        \\        slot->kinds[pair] = 3;
        \\        VULKAN_INTERNAL_TimingStamp(commandBuffer, 2 + 2 * pair);
        \\    }
        \\}
        \\
        \\static void VULKAN_INTERNAL_TimingPassEnd(VulkanCommandBuffer *commandBuffer)
        \\{
        \\    if (commandBuffer->gkTimingSlot < 0 || commandBuffer->gkTimingOpen < 0) {
        \\        return;
        \\    }
        \\    VULKAN_INTERNAL_TimingStamp(commandBuffer, 3 + 2 * (Uint32)commandBuffer->gkTimingOpen);
        \\    commandBuffer->gkTimingOpen = -1;
        \\}
        \\
        \\// Called by VULKAN_Submit before the present transition and the end of the buffer.
        \\static void VULKAN_INTERNAL_TimingFinish(VulkanCommandBuffer *commandBuffer)
        \\{
        \\    if (commandBuffer->gkTimingSlot < 0) {
        \\        return;
        \\    }
        \\    GkTimingSlot *slot = &commandBuffer->renderer->gkTimingSlots[commandBuffer->gkTimingSlot];
        \\    VULKAN_INTERNAL_TimingPassEnd(commandBuffer);
        \\    if (commandBuffer->gkTimingOther) {
        \\        VULKAN_INTERNAL_TimingStamp(commandBuffer, 3 + 2 * commandBuffer->gkTimingPass);
        \\    }
        \\    VULKAN_INTERNAL_TimingStamp(commandBuffer, 1);
        \\    slot->passes = commandBuffer->gkTimingPass;
        \\    slot->hasOther = commandBuffer->gkTimingOther;
        \\    SDL_SetAtomicInt(&slot->state, 2);
        \\}
        \\
        \\static void VULKAN_INTERNAL_TimingDestroy(VulkanRenderer *renderer)
        \\{
        \\    for (Uint32 i = 0; i < renderer->gkTimingSlotCount; i += 1) {
        \\        if (renderer->gkTimingSlots[i].pool != VK_NULL_HANDLE) {
        \\            renderer->gkDestroyQueryPool(renderer->logicalDevice, renderer->gkTimingSlots[i].pool, NULL);
        \\            renderer->gkTimingSlots[i].pool = VK_NULL_HANDLE;
        \\        }
        \\    }
        \\    renderer->gkTimingSlotCount = 0;
        \\}
        \\
        \\static bool VULKAN_INTERNAL_EndCommandBuffer(
        \\    VulkanRenderer *renderer,
        \\    VulkanCommandBuffer *commandBuffer)
        \\{
        ,
    },
    .{
        .old =
        \\    if (renderer->pipelineCache != VK_NULL_HANDLE) { // gabkit patch
        ,
        .new =
        \\    VULKAN_INTERNAL_TimingDestroy(renderer); // gabkit patch
        \\    if (renderer->pipelineCache != VK_NULL_HANDLE) { // gabkit patch
        ,
    },
    .{
        .old =
        \\    commandBuffer->autoReleaseFence = true;
        \\
        \\    commandBuffer->swapchainRequested = false;
        ,
        .new =
        \\    commandBuffer->autoReleaseFence = true;
        \\    commandBuffer->gkTimingSlot = -1; // gabkit patch: untimed until GK_GpuTimingBegin
        \\
        \\    commandBuffer->swapchainRequested = false;
        ,
    },
    .{
        .old =
        \\    SDL_LockMutex(renderer->submitLock);
        \\
        \\    // FIXME: Can this just be permanent?
        ,
        .new =
        \\    VULKAN_INTERNAL_TimingFinish(vulkanCommandBuffer); // gabkit patch
        \\
        \\    SDL_LockMutex(renderer->submitLock);
        \\
        \\    // FIXME: Can this just be permanent?
        ,
    },
    .{
        .old =
        \\    (void)SDL_AddAtomicInt(&gkQueueSubmits, 1);
        ,
        .new =
        \\    (void)SDL_AddAtomicInt(&gkQueueSubmits, 1);
        \\    if (vulkanCommandBuffer->gkTimingSlot >= 0) {
        \\        GkTimingSlot *timingSlot = &renderer->gkTimingSlots[vulkanCommandBuffer->gkTimingSlot];
        \\        if (SDL_GetAtomicInt(&timingSlot->state) == 2) {
        \\            SDL_SetAtomicInt(&timingSlot->state, 3);
        \\        }
        \\    }
        ,
    },
    .{
        .old =
        \\    vulkanCommandBuffer = (VulkanCommandBuffer *)commandBuffer;
        \\    renderer = vulkanCommandBuffer->renderer;
        \\
        \\    result = renderer->vkResetCommandBuffer(
        \\        vulkanCommandBuffer->commandBuffer,
        \\        VK_COMMAND_BUFFER_RESET_RELEASE_RESOURCES_BIT);
        \\    CHECK_VULKAN_ERROR_AND_RETURN(result, vkResetCommandBuffer, false);
        \\
        \\    vulkanCommandBuffer->autoReleaseFence = false;
        ,
        .new =
        \\    vulkanCommandBuffer = (VulkanCommandBuffer *)commandBuffer;
        \\    renderer = vulkanCommandBuffer->renderer;
        \\
        \\    if (vulkanCommandBuffer->gkTimingSlot >= 0) { // gabkit patch: a cancelled frame frees its timing slot, before anything here can fail
        \\        SDL_SetAtomicInt(&renderer->gkTimingSlots[vulkanCommandBuffer->gkTimingSlot].state, 0);
        \\        vulkanCommandBuffer->gkTimingSlot = -1;
        \\    }
        \\
        \\    result = renderer->vkResetCommandBuffer(
        \\        vulkanCommandBuffer->commandBuffer,
        \\        VK_COMMAND_BUFFER_RESET_RELEASE_RESOURCES_BIT);
        \\    CHECK_VULKAN_ERROR_AND_RETURN(result, vkResetCommandBuffer, false);
        \\
        \\    vulkanCommandBuffer->autoReleaseFence = false;
        ,
    },
    .{
        .old =
        \\static void VULKAN_BeginRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUColorTargetInfo *colorTargetInfos,
        \\    Uint32 numColorTargets,
        \\    const SDL_GPUDepthStencilTargetInfo *depthStencilTargetInfo)
        \\{
        ,
        .new =
        \\static void VULKAN_INTERNAL_BeginRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUColorTargetInfo *colorTargetInfos,
        \\    Uint32 numColorTargets,
        \\    const SDL_GPUDepthStencilTargetInfo *depthStencilTargetInfo);
        \\
        \\// gabkit patch: the timestamp pair around a pass wraps SDL's own pass functions, which stay as they were.
        \\static void VULKAN_BeginRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUColorTargetInfo *colorTargetInfos,
        \\    Uint32 numColorTargets,
        \\    const SDL_GPUDepthStencilTargetInfo *depthStencilTargetInfo)
        \\{
        \\    VULKAN_INTERNAL_TimingPassBegin((VulkanCommandBuffer *)commandBuffer, 0);
        \\    VULKAN_INTERNAL_BeginRenderPass(commandBuffer, colorTargetInfos, numColorTargets, depthStencilTargetInfo);
        \\}
        \\
        \\static void VULKAN_INTERNAL_BeginRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUColorTargetInfo *colorTargetInfos,
        \\    Uint32 numColorTargets,
        \\    const SDL_GPUDepthStencilTargetInfo *depthStencilTargetInfo)
        \\{
        ,
    },
    .{
        .old =
        \\static void VULKAN_EndRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        ,
        .new =
        \\static void VULKAN_INTERNAL_EndRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer);
        \\
        \\static void VULKAN_EndRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        \\    VULKAN_INTERNAL_EndRenderPass(commandBuffer);
        \\    VULKAN_INTERNAL_TimingPassEnd((VulkanCommandBuffer *)commandBuffer);
        \\}
        \\
        \\static void VULKAN_INTERNAL_EndRenderPass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        ,
    },
    .{
        .old =
        \\static void VULKAN_BeginComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUStorageTextureReadWriteBinding *storageTextureBindings,
        \\    Uint32 numStorageTextureBindings,
        \\    const SDL_GPUStorageBufferReadWriteBinding *storageBufferBindings,
        \\    Uint32 numStorageBufferBindings)
        \\{
        ,
        .new =
        \\static void VULKAN_INTERNAL_BeginComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUStorageTextureReadWriteBinding *storageTextureBindings,
        \\    Uint32 numStorageTextureBindings,
        \\    const SDL_GPUStorageBufferReadWriteBinding *storageBufferBindings,
        \\    Uint32 numStorageBufferBindings);
        \\
        \\static void VULKAN_BeginComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUStorageTextureReadWriteBinding *storageTextureBindings,
        \\    Uint32 numStorageTextureBindings,
        \\    const SDL_GPUStorageBufferReadWriteBinding *storageBufferBindings,
        \\    Uint32 numStorageBufferBindings)
        \\{
        \\    VULKAN_INTERNAL_TimingPassBegin((VulkanCommandBuffer *)commandBuffer, 1);
        \\    VULKAN_INTERNAL_BeginComputePass(commandBuffer, storageTextureBindings, numStorageTextureBindings, storageBufferBindings, numStorageBufferBindings);
        \\}
        \\
        \\static void VULKAN_INTERNAL_BeginComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer,
        \\    const SDL_GPUStorageTextureReadWriteBinding *storageTextureBindings,
        \\    Uint32 numStorageTextureBindings,
        \\    const SDL_GPUStorageBufferReadWriteBinding *storageBufferBindings,
        \\    Uint32 numStorageBufferBindings)
        \\{
        ,
    },
    .{
        .old =
        \\static void VULKAN_EndComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        ,
        .new =
        \\static void VULKAN_INTERNAL_EndComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer);
        \\
        \\static void VULKAN_EndComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        \\    VULKAN_INTERNAL_EndComputePass(commandBuffer);
        \\    VULKAN_INTERNAL_TimingPassEnd((VulkanCommandBuffer *)commandBuffer);
        \\}
        \\
        \\static void VULKAN_INTERNAL_EndComputePass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        ,
    },
    .{
        .old =
        \\static void VULKAN_BeginCopyPass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        \\    // no-op
        \\    (void)commandBuffer;
        \\}
        ,
        .new =
        \\static void VULKAN_BeginCopyPass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        \\    // gabkit patch: SDL records nothing here; the timestamp pair still marks where the copies start and end
        \\    VULKAN_INTERNAL_TimingPassBegin((VulkanCommandBuffer *)commandBuffer, 2);
        \\}
        ,
    },
    .{
        .old =
        \\static void VULKAN_EndCopyPass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        \\    // no-op
        \\    (void)commandBuffer;
        \\}
        ,
        .new =
        \\static void VULKAN_EndCopyPass(
        \\    SDL_GPUCommandBuffer *commandBuffer)
        \\{
        \\    VULKAN_INTERNAL_TimingPassEnd((VulkanCommandBuffer *)commandBuffer); // gabkit patch
        \\}
        ,
    },
    .{
        .old =
        \\static SDL_PropertiesID VULKAN_GetDeviceProperties(
        ,
        .new =
        \\// gabkit patch: the host side of the per-pass timestamps (VULKAN_INTERNAL_TimingStamp). Result codes of GK_GpuTimingInit: 0 ready,
        \\// 1 the device is not Vulkan, 2 the queue family has no valid timestamp bits, 3 unused (timestampComputeAndGraphics is not checked:
        \\// the queue family's timestampValidBits is the test), 4 the timestamp period is zero, 5 an entry point is missing, 6 vkCreateQueryPool failed, 7 bad arguments.
        \\// Valid on the thread that created the device, once, after SDL_CreateGPUDevice.
        \\SDL_DECLSPEC int SDLCALL GK_GpuTimingInit(SDL_GPUDevice *device, Uint32 slotCount, double *periodNs, Uint32 *validBits);
        \\SDL_DECLSPEC int SDLCALL GK_GpuTimingInit(SDL_GPUDevice *device, Uint32 slotCount, double *periodNs, Uint32 *validBits)
        \\{
        \\    VulkanRenderer *renderer = VULKAN_INTERNAL_PipelineCacheRenderer(device);
        \\    VkQueueFamilyProperties *families;
        \\    Uint32 familyCount = 0;
        \\    Uint32 bits;
        \\    if (renderer == NULL) {
        \\        return 1;
        \\    }
        \\    if (slotCount == 0 || slotCount > GK_TIMING_MAX_SLOTS || periodNs == NULL || validBits == NULL) {
        \\        return 7;
        \\    }
        \\    const VkPhysicalDeviceLimits *limits = &renderer->physicalDeviceProperties.properties.limits;
        \\    renderer->vkGetPhysicalDeviceQueueFamilyProperties(renderer->physicalDevice, &familyCount, NULL);
        \\    if (renderer->queueFamilyIndex >= familyCount) {
        \\        return 2;
        \\    }
        \\    families = SDL_stack_alloc(VkQueueFamilyProperties, familyCount);
        \\    renderer->vkGetPhysicalDeviceQueueFamilyProperties(renderer->physicalDevice, &familyCount, families);
        \\    bits = renderer->queueFamilyIndex < familyCount ? families[renderer->queueFamilyIndex].timestampValidBits : 0;
        \\    SDL_stack_free(families);
        \\    *validBits = bits;
        \\    *periodNs = limits->timestampPeriod;
        \\    if (renderer->gkTimingSlotCount != 0) {
        \\        for (Uint32 i = 0; i < renderer->gkTimingSlotCount; i += 1) {
        \\            SDL_SetAtomicInt(&renderer->gkTimingSlots[i].state, 0); // a re-attach clears any slot a failed submit left wedged
        \\        }
        \\        return 0;
        \\    }
        \\    if (bits == 0) {
        \\        return 2;
        \\    }
        \\    if (!(limits->timestampPeriod > 0.0f)) {
        \\        return 4;
        \\    }
        \\    renderer->gkCreateQueryPool = (PFN_vkCreateQueryPool)renderer->vkGetDeviceProcAddr(renderer->logicalDevice, "vkCreateQueryPool");
        \\    renderer->gkDestroyQueryPool = (PFN_vkDestroyQueryPool)renderer->vkGetDeviceProcAddr(renderer->logicalDevice, "vkDestroyQueryPool");
        \\    renderer->gkCmdResetQueryPool = (PFN_vkCmdResetQueryPool)renderer->vkGetDeviceProcAddr(renderer->logicalDevice, "vkCmdResetQueryPool");
        \\    renderer->gkCmdWriteTimestamp = (PFN_vkCmdWriteTimestamp)renderer->vkGetDeviceProcAddr(renderer->logicalDevice, "vkCmdWriteTimestamp");
        \\    renderer->gkGetQueryPoolResults = (PFN_vkGetQueryPoolResults)renderer->vkGetDeviceProcAddr(renderer->logicalDevice, "vkGetQueryPoolResults");
        \\    if (renderer->gkCreateQueryPool == NULL || renderer->gkDestroyQueryPool == NULL || renderer->gkCmdResetQueryPool == NULL ||
        \\        renderer->gkCmdWriteTimestamp == NULL || renderer->gkGetQueryPoolResults == NULL) {
        \\        return 5;
        \\    }
        \\    VkQueryPoolCreateInfo createInfo;
        \\    SDL_zero(createInfo);
        \\    createInfo.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
        \\    createInfo.queryType = VK_QUERY_TYPE_TIMESTAMP;
        \\    createInfo.queryCount = GK_TIMING_QUERIES;
        \\    for (Uint32 i = 0; i < slotCount; i += 1) {
        \\        renderer->gkTimingSlotCount = i; // so a failure below destroys the pools made so far
        \\        if (renderer->gkCreateQueryPool(renderer->logicalDevice, &createInfo, NULL, &renderer->gkTimingSlots[i].pool) != VK_SUCCESS) {
        \\            renderer->gkTimingSlots[i].pool = VK_NULL_HANDLE;
        \\            VULKAN_INTERNAL_TimingDestroy(renderer);
        \\            return 6;
        \\        }
        \\    }
        \\    renderer->gkTimingSlotCount = slotCount;
        \\    renderer->gkTimingPeriod = (double)limits->timestampPeriod;
        \\    renderer->gkTimingMask = bits >= 64 ? ~(Uint64)0 : (((Uint64)1 << bits) - 1);
        \\    return 0;
        \\}
        \\
        \\// Attaches `slotIndex` to the command buffer: resets the slot's queries and writes the frame's first timestamp. Call right after
        \\// acquiring the buffer, outside any pass. False when timing is not ready, the slot does not exist, the buffer is already timed or the slot
        \\// is being recorded or submitted by another buffer.
        \\SDL_DECLSPEC bool SDLCALL GK_GpuTimingBegin(SDL_GPUCommandBuffer *commandBuffer, Uint32 slotIndex);
        \\SDL_DECLSPEC bool SDLCALL GK_GpuTimingBegin(SDL_GPUCommandBuffer *commandBuffer, Uint32 slotIndex)
        \\{
        \\    VulkanCommandBuffer *vulkanCommandBuffer = (VulkanCommandBuffer *)commandBuffer;
        \\    if (vulkanCommandBuffer == NULL) {
        \\        return false;
        \\    }
        \\    VulkanRenderer *renderer = vulkanCommandBuffer->renderer;
        \\    if (slotIndex >= renderer->gkTimingSlotCount || vulkanCommandBuffer->gkTimingSlot >= 0) {
        \\        return false;
        \\    }
        \\    GkTimingSlot *slot = &renderer->gkTimingSlots[slotIndex];
        \\    Sint32 busy = SDL_GetAtomicInt(&slot->state);
        \\    if (busy == 1 || busy == 2) {
        \\        return false; // another buffer is recording into or about to submit this slot: never overwrite its labels and queries
        \\    }
        \\    vulkanCommandBuffer->gkTimingSlot = (Sint32)slotIndex;
        \\    vulkanCommandBuffer->gkTimingPass = 0;
        \\    vulkanCommandBuffer->gkTimingLabel = GK_TIMING_NO_LABEL;
        \\    vulkanCommandBuffer->gkTimingOpen = -1;
        \\    vulkanCommandBuffer->gkTimingOther = false;
        \\    slot->passes = 0;
        \\    slot->hasOther = false;
        \\    slot->dropped = 0;
        \\    SDL_SetAtomicInt(&slot->state, 1);
        \\    renderer->gkCmdResetQueryPool(vulkanCommandBuffer->commandBuffer, slot->pool, 0, GK_TIMING_QUERIES);
        \\    VULKAN_INTERNAL_TimingStamp(vulkanCommandBuffer, 0);
        \\    return true;
        \\}
        \\
        \\// Frees a slot whose frame was never submitted for timing (the host's submit failed after GK_GpuTimingBegin): its state goes back to
        \\// idle so the next frame can take it. Only the drawer that begins a slot submits it, so nothing is recording into it.
        \\SDL_DECLSPEC void SDLCALL GK_GpuTimingAbandon(SDL_GPUDevice *device, Uint32 slotIndex);
        \\SDL_DECLSPEC void SDLCALL GK_GpuTimingAbandon(SDL_GPUDevice *device, Uint32 slotIndex)
        \\{
        \\    VulkanRenderer *renderer = VULKAN_INTERNAL_PipelineCacheRenderer(device);
        \\    if (renderer != NULL && slotIndex < renderer->gkTimingSlotCount) {
        \\        SDL_SetAtomicInt(&renderer->gkTimingSlots[slotIndex].state, 0);
        \\    }
        \\}
        \\
        \\// Names the passes begun on a timed command buffer from now on, until the next call (an opaque 16-bit id the host maps back to a
        \\// name; GK_TIMING_NO_LABEL clears it). Returns the previous label so scopes nest. Does nothing on an untimed buffer.
        \\SDL_DECLSPEC Uint32 SDLCALL GK_GpuTimingLabel(SDL_GPUCommandBuffer *commandBuffer, Uint32 label);
        \\SDL_DECLSPEC Uint32 SDLCALL GK_GpuTimingLabel(SDL_GPUCommandBuffer *commandBuffer, Uint32 label)
        \\{
        \\    VulkanCommandBuffer *vulkanCommandBuffer = (VulkanCommandBuffer *)commandBuffer;
        \\    if (vulkanCommandBuffer == NULL || vulkanCommandBuffer->gkTimingSlot < 0) {
        \\        return GK_TIMING_NO_LABEL;
        \\    }
        \\    Uint32 previous = vulkanCommandBuffer->gkTimingLabel;
        \\    vulkanCommandBuffer->gkTimingLabel = label;
        \\    return previous;
        \\}
        \\
        \\// Reads a submitted slot without waiting: 1 and `out[0..*count]` (capacity at least GK_TIMING_PAIRS) with the passes' durations in
        \\// nanoseconds, `*dropped` passes folded into the last "other" entry and `*frameNs` from the first to the last timestamp and `*startTicks` the first timestamp (masked ticks, for the interval between frames); 0 when the
        \\// slot was not submitted or its results are not all available; -1 when Vulkan reports an error (device loss). Call after the frame's
        \\// fence has signalled and before the slot is begun again.
        \\SDL_DECLSPEC int SDLCALL GK_GpuTimingRead(SDL_GPUDevice *device, Uint32 slotIndex, GkGpuTimingPass *out, Uint32 capacity, Uint32 *count, Uint32 *dropped, Uint64 *frameNs, Uint64 *startTicks);
        \\SDL_DECLSPEC int SDLCALL GK_GpuTimingRead(SDL_GPUDevice *device, Uint32 slotIndex, GkGpuTimingPass *out, Uint32 capacity, Uint32 *count, Uint32 *dropped, Uint64 *frameNs, Uint64 *startTicks)
        \\{
        \\    VulkanRenderer *renderer = VULKAN_INTERNAL_PipelineCacheRenderer(device);
        \\    if (renderer == NULL || slotIndex >= renderer->gkTimingSlotCount || out == NULL || count == NULL || dropped == NULL || frameNs == NULL || startTicks == NULL) {
        \\        return 0;
        \\    }
        \\    GkTimingSlot *slot = &renderer->gkTimingSlots[slotIndex];
        \\    if (SDL_GetAtomicInt(&slot->state) != 3) {
        \\        return 0;
        \\    }
        \\    Uint32 pairs = slot->passes + (slot->hasOther ? 1 : 0);
        \\    Uint32 queries = 2 + 2 * pairs;
        \\    Uint64 data[2 * GK_TIMING_QUERIES];
        \\    if (pairs > capacity) {
        \\        return 0;
        \\    }
        \\    VkResult result = renderer->gkGetQueryPoolResults(
        \\        renderer->logicalDevice,
        \\        slot->pool,
        \\        0,
        \\        queries,
        \\        sizeof(Uint64) * 2 * queries,
        \\        data,
        \\        sizeof(Uint64) * 2,
        \\        VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT);
        \\    if (result != VK_SUCCESS && result != VK_NOT_READY) {
        \\        return -1;
        \\    }
        \\    for (Uint32 i = 0; i < queries; i += 1) {
        \\        if (data[2 * i + 1] == 0) {
        \\            return 0;
        \\        }
        \\    }
        \\    SDL_SetAtomicInt(&slot->state, 0);
        \\    const Uint64 mask = renderer->gkTimingMask;
        \\    const double period = renderer->gkTimingPeriod;
        \\    *frameNs = (Uint64)((double)(((data[2] & mask) - (data[0] & mask)) & mask) * period);
        \\    *startTicks = data[0] & mask;
        \\    for (Uint32 p = 0; p < pairs; p += 1) {
        \\        Uint64 ticks = ((data[2 * (3 + 2 * p)] & mask) - (data[2 * (2 + 2 * p)] & mask)) & mask;
        \\        double ns = (double)ticks * period;
        \\        out[p].label = slot->labels[p];
        \\        out[p].kind = slot->kinds[p];
        \\        out[p].reserved = 0;
        \\        out[p].ns = ns >= 4294967295.0 ? 0xFFFFFFFFu : (Uint32)ns;
        \\    }
        \\    *count = pairs;
        \\    *dropped = slot->dropped;
        \\    return 1;
        \\}
        \\
        \\static SDL_PropertiesID VULKAN_GetDeviceProperties(
        ,
    },
    // Surface scale: the extent of the swapchain (Android only).
    .{
        .old =
        \\static Uint32 VULKAN_INTERNAL_CreateSwapchain(
        \\    VulkanRenderer *renderer,
        \\    WindowData *windowData)
        \\{
        ,
        .new =
        \\// gabkit patch: surface scale (GKIT-91). The bits of a float in (0, 1]; 1 is off and the default. Android only: it is read when a
        \\// swapchain is created and the host sets it with GK_SetVulkanSurfaceScale.
        \\static SDL_AtomicInt gkSurfaceScaleBits = { 0x3f800000 };
        \\
        \\static Uint32 VULKAN_INTERNAL_CreateSwapchain(
        \\    VulkanRenderer *renderer,
        \\    WindowData *windowData)
        \\{
        ,
    },
    .{
        .old =
        \\    windowData->height = SDL_clamp(windowData->swapchainCreateHeight,
        \\        swapchainSupportDetails.capabilities.minImageExtent.height,
        \\        swapchainSupportDetails.capabilities.maxImageExtent.height);
        \\#endif
        ,
        .new =
        \\    windowData->height = SDL_clamp(windowData->swapchainCreateHeight,
        \\        swapchainSupportDetails.capabilities.minImageExtent.height,
        \\        swapchainSupportDetails.capabilities.maxImageExtent.height);
        \\#ifdef SDL_PLATFORM_ANDROID
        \\    // gabkit patch: the host asked for a smaller swapchain than the window; the display scales it up. The window's pixel size stays
        \\    // the host's layout size, so swapchainCreateWidth and Height (the window's) are not changed. The rounding matches host/src/surface.zig.
        \\    {
        \\        float gkScale;
        \\        Sint32 gkBits = SDL_GetAtomicInt(&gkSurfaceScaleBits);
        \\        SDL_memcpy(&gkScale, &gkBits, sizeof(gkScale));
        \\        if (gkScale > 0.0f && gkScale < 1.0f) {
        \\            float scaledWidth = SDL_floorf((float)windowData->swapchainCreateWidth * gkScale + 0.5f);
        \\            float scaledHeight = SDL_floorf((float)windowData->swapchainCreateHeight * gkScale + 0.5f);
        \\            windowData->width = SDL_clamp(SDL_max((Uint32)scaledWidth, 1),
        \\                swapchainSupportDetails.capabilities.minImageExtent.width,
        \\                swapchainSupportDetails.capabilities.maxImageExtent.width);
        \\            windowData->height = SDL_clamp(SDL_max((Uint32)scaledHeight, 1),
        \\                swapchainSupportDetails.capabilities.minImageExtent.height,
        \\                swapchainSupportDetails.capabilities.maxImageExtent.height);
        \\        }
        \\    }
        \\#endif
        \\#endif
        ,
    },
    .{
        .old =
        \\static bool VULKAN_INTERNAL_OnWindowResize(void *userdata, SDL_Event *e)
        \\{
        ,
        .new =
        \\// gabkit patch: sets the surface scale (0.5 to 1; 1 is off) the swapchain of every window is made at, and makes the window's
        \\// swapchain be recreated at the next acquire when the scale changed. Call from the thread that owns the window. A window that is not
        \\// claimed yet only gets the new scale for its first swapchain. Does nothing off Android.
        \\SDL_DECLSPEC void SDLCALL GK_SetVulkanSurfaceScale(SDL_Window *window, float scale);
        \\SDL_DECLSPEC void SDLCALL GK_SetVulkanSurfaceScale(SDL_Window *window, float scale)
        \\{
        \\#ifdef SDL_PLATFORM_ANDROID
        \\    Sint32 bits;
        \\    if (!(scale > 0.0f) || scale > 1.0f) {
        \\        scale = 1.0f;
        \\    }
        \\    SDL_memcpy(&bits, &scale, sizeof(bits));
        \\    if (SDL_SetAtomicInt(&gkSurfaceScaleBits, bits) != bits) {
        \\        WindowData *windowData = window != NULL ? VULKAN_INTERNAL_FetchWindowData(window) : NULL;
        \\        if (windowData != NULL) {
        \\            windowData->needsSwapchainRecreate = true;
        \\        }
        \\    }
        \\#else
        \\    (void)window;
        \\    (void)scale;
        \\#endif
        \\}
        \\
        \\static bool VULKAN_INTERNAL_OnWindowResize(void *userdata, SDL_Event *e)
        \\{
        ,
    },
};

/// Replaces `<...>/gpu/vulkan/SDL_gpu_vulkan.c` in the module's C sources with the patched copy. `source` is the SDL
/// dependency that holds the file; the module must have been given the file through `addCSourceFiles`.
pub fn apply(b: *std.Build, module: *std.Build.Module, source: *std.Build.Dependency) void {
    const entry = applied.getOrPut(b.graph.arena, module) catch @panic("out of memory");
    if (entry.found_existing) return;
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
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, reviewed_sha256)) {
        std.debug.panic(
            "SDL Vulkan patch: SDL_gpu_vulkan.c is not the file the patch was reviewed against (sha256 {s}, reviewed {s}). " ++
                "SDL was changed or bumped: re-review host/third_party/sdl-vulkan/patch.zig against the new source, then update reviewed_sha256.",
            .{ &hex, reviewed_sha256 },
        );
    }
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
