//! Build-time patch of SDL 3.4.20's Vulkan GPU backend (`gpu/vulkan/SDL_gpu_vulkan.c`), two independent edits:
//! 1. texture creation no longer acquires and submits a command buffer of its own. Its first layout transition is recorded
//!    at the next submit, into a preamble command buffer that goes into the same `vkQueueSubmit` ahead of the submitted buffer.
//! 2. one VkPipelineCache for every graphics and compute pipeline, seeded by the host with the previous run's blob
//!    (GKIT-85; `GK_SetVulkanPipelineCacheSeed`, `GK_GetVulkanPipelineCacheData`, `GK_GetVulkanPipelineCacheLoadedBytes`).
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
        \\static SDL_PropertiesID VULKAN_GetDeviceProperties(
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
