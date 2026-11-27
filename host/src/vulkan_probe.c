#include <SDL3/SDL.h>
#include <SDL3/SDL_vulkan.h>
#include <vulkan/vulkan_core.h>

typedef struct GkVulkanCandidate {
    uint32_t type;
    bool feature_capable;
    bool conformant;
    bool modern;
    // shaderClipDistance: the wading clip's vertex stages need it (docs/3d.md "Wading clip").
    bool clip_distance;
    uint32_t max_layers;
    uint32_t max_compute_threads;
    char name[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];
} GkVulkanCandidate;

static int device_class(uint32_t type)
{
    const int priorities[] = { 0, 3, 4, 2, 1 };
    return type < SDL_arraysize(priorities) ? priorities[type] : 0;
}

// Use SDL 3.4's high-performance device classes. Treat equal classes as ties
// so the preflight does not depend on enumeration order or SDL's VRAM tie-break.
int gk_vulkan_rank_devices(const GkVulkanCandidate *devices, size_t count)
{
    int modern = -1;
    int legacy = -1;
    for (size_t i = 0; i < count; ++i) {
        const GkVulkanCandidate d = devices[i];
        if (!d.feature_capable || !d.conformant) {
            continue;
        }
        const int rank = device_class(d.type);
        int *best = d.modern ? &modern : &legacy;
        if (rank > *best) {
            *best = rank;
        }
    }
    return modern < 0 ? 0 : (legacy >= modern ? -1 : 1);
}

// SDL 3.4 ranks a driver layered over another API (Dozen on WSL) as a conformant virtual GPU.
void gk_vulkan_apply_layered(GkVulkanCandidate *candidate, uint32_t underlying_api)
{
    if (underlying_api != VK_LAYERED_DRIVER_UNDERLYING_API_NONE_MSFT) {
        candidate->type = VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU;
        candidate->conformant = true;
    }
}

static void check_extensions(VkInstance instance, PFN_vkGetInstanceProcAddr get_proc,
                             VkPhysicalDevice device, GkVulkanCandidate *candidate)
{
    PFN_vkEnumerateDeviceExtensionProperties enumerate =
        (PFN_vkEnumerateDeviceExtensionProperties)get_proc(instance, "vkEnumerateDeviceExtensionProperties");
    uint32_t count = 0;
    if (enumerate(device, NULL, &count, NULL) != VK_SUCCESS || !count) {
        candidate->feature_capable = false;
        return;
    }
    VkExtensionProperties *extensions = SDL_calloc(count, sizeof(*extensions));
    if (!extensions) {
        candidate->feature_capable = false;
        return;
    }
    bool swapchain = false;
    bool maintenance = false;
    bool driver_properties = false;
    bool layered_driver = false;
    if (enumerate(device, NULL, &count, extensions) == VK_SUCCESS) {
        for (uint32_t i = 0; i < count; ++i) {
            const char *name = extensions[i].extensionName;
            swapchain |= SDL_strcmp(name, VK_KHR_SWAPCHAIN_EXTENSION_NAME) == 0;
            maintenance |= SDL_strcmp(name, VK_KHR_MAINTENANCE_1_EXTENSION_NAME) == 0;
            driver_properties |= SDL_strcmp(name, VK_KHR_DRIVER_PROPERTIES_EXTENSION_NAME) == 0;
            layered_driver |= SDL_strcmp(name, VK_MSFT_LAYERED_DRIVER_EXTENSION_NAME) == 0;
        }
    }
    SDL_free(extensions);
    candidate->feature_capable = swapchain && maintenance;
    if (!candidate->feature_capable || !(driver_properties || layered_driver)) {
        return;
    }
    PFN_vkGetPhysicalDeviceProperties2 properties =
        (PFN_vkGetPhysicalDeviceProperties2)get_proc(instance, "vkGetPhysicalDeviceProperties2");
    VkPhysicalDeviceDriverProperties driver = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES };
    VkPhysicalDeviceLayeredDriverPropertiesMSFT layered = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_LAYERED_DRIVER_PROPERTIES_MSFT };
    VkPhysicalDeviceProperties2 p = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 };
    void **next = &p.pNext;
    if (driver_properties) {
        *next = &driver;
        next = &driver.pNext;
    }
    if (layered_driver) {
        *next = &layered;
    }
    properties(device, &p);
    if (driver_properties) {
        candidate->conformant = driver.conformanceVersion.major >= 1;
    }
    if (layered_driver) {
        gk_vulkan_apply_layered(candidate, (uint32_t)layered.underlyingAPI);
    }
}

static bool has_graphics_present_queue(VkInstance instance, PFN_vkGetInstanceProcAddr get_proc,
                                       VkPhysicalDevice device)
{
    PFN_vkGetPhysicalDeviceQueueFamilyProperties get_queues =
        (PFN_vkGetPhysicalDeviceQueueFamilyProperties)get_proc(instance, "vkGetPhysicalDeviceQueueFamilyProperties");
    uint32_t count = 0;
    get_queues(device, &count, NULL);
    if (!count) {
        return false;
    }
    VkQueueFamilyProperties *queues = SDL_calloc(count, sizeof(*queues));
    if (!queues) {
        return false;
    }
    get_queues(device, &count, queues);
    bool present = false;
    for (uint32_t i = 0; i < count && !present; ++i) {
        present = (queues[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) && SDL_Vulkan_GetPresentationSupport(instance, device, i);
    }
    SDL_free(queues);
    return present;
}

typedef struct GkVulkanDevices {
    size_t count;
    GkVulkanCandidate devices[];
} GkVulkanDevices;

static GkVulkanDevices *probe(PFN_vkGetInstanceProcAddr get_proc)
{
    PFN_vkEnumerateInstanceVersion version_fn =
        (PFN_vkEnumerateInstanceVersion)get_proc(VK_NULL_HANDLE, "vkEnumerateInstanceVersion");
    uint32_t version;
    if (!version_fn || version_fn(&version) != VK_SUCCESS || version < VK_API_VERSION_1_1) {
        SDL_SetError("Vulkan 1.1 loader required");
        return NULL;
    }

    PFN_vkCreateInstance create = (PFN_vkCreateInstance)get_proc(VK_NULL_HANDLE, "vkCreateInstance");
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 };
    uint32_t extension_count = 0;
    const char *const *extensions = SDL_Vulkan_GetInstanceExtensions(&extension_count);
    if (!extensions) {
        return NULL;
    }
    VkInstanceCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
        .enabledExtensionCount = extension_count,
        .ppEnabledExtensionNames = extensions,
    };
    VkInstance instance;
    if (!create || create(&info, NULL, &instance) != VK_SUCCESS) {
        SDL_SetError("Could not create a Vulkan 1.1 instance");
        return NULL;
    }

    PFN_vkDestroyInstance destroy = (PFN_vkDestroyInstance)get_proc(instance, "vkDestroyInstance");
    PFN_vkEnumeratePhysicalDevices enumerate = (PFN_vkEnumeratePhysicalDevices)get_proc(instance, "vkEnumeratePhysicalDevices");
    PFN_vkGetPhysicalDeviceProperties properties = (PFN_vkGetPhysicalDeviceProperties)get_proc(instance, "vkGetPhysicalDeviceProperties");
    PFN_vkGetPhysicalDeviceFeatures features = (PFN_vkGetPhysicalDeviceFeatures)get_proc(instance, "vkGetPhysicalDeviceFeatures");
    uint32_t count = 0;
    GkVulkanDevices *result = NULL;
    if (enumerate(instance, &count, NULL) == VK_SUCCESS && count && count <= (SIZE_MAX - sizeof(*result)) / sizeof(GkVulkanCandidate)) {
        VkPhysicalDevice *devices = SDL_calloc(count, sizeof(*devices));
        result = SDL_malloc(sizeof(*result) + (size_t)count * sizeof(GkVulkanCandidate));
        VkResult listed = devices && result ? enumerate(instance, &count, devices) : VK_ERROR_OUT_OF_HOST_MEMORY;
        // SDL keeps the returned devices on VK_INCOMPLETE; so does the probe.
        if (listed == VK_SUCCESS || listed == VK_INCOMPLETE) {
            result->count = count;
            for (uint32_t i = 0; i < count; ++i) {
                VkPhysicalDeviceProperties p;
                VkPhysicalDeviceFeatures f;
                properties(devices[i], &p);
                features(devices[i], &f);
                GkVulkanCandidate *candidate = &result->devices[i];
                *candidate = (GkVulkanCandidate){
                    .type = p.deviceType,
                    .feature_capable = f.independentBlend && f.imageCubeArray && f.sampleRateShading,
                    .conformant = true, // SDL assumes conformance when driver properties are unavailable.
                    .modern = p.apiVersion >= VK_API_VERSION_1_1,
                    .clip_distance = f.shaderClipDistance,
                    .max_layers = p.limits.maxImageArrayLayers,
                    .max_compute_threads = SDL_min(p.limits.maxComputeWorkGroupInvocations, p.limits.maxComputeWorkGroupSize[0]),
                };
                SDL_strlcpy(candidate->name, p.deviceName, sizeof(candidate->name));
                if (candidate->feature_capable) {
                    check_extensions(instance, get_proc, devices[i], candidate);
                }
                if (candidate->feature_capable && candidate->conformant) {
                    candidate->feature_capable = has_graphics_present_queue(instance, get_proc, devices[i]);
                }
            }
        } else {
            SDL_free(result);
            result = NULL;
        }
        SDL_free(devices);
    }
    destroy(instance, NULL);

    const int decision = result ? gk_vulkan_rank_devices(result->devices, result->count) : 0;
    if (decision > 0) {
        return result;
    }
    SDL_free(result);
    if (decision == 0) {
        SDL_SetError("Vulkan 1.1 device with independent blending, cube arrays and sample-rate shading required");
    } else {
        SDL_SetError("A Vulkan 1.0 device ties or outranks the best Vulkan 1.1 device. Update the driver or restrict device discovery.");
    }
    return NULL;
}

GkVulkanDevices *gk_probe_vulkan(void)
{
    if (!SDL_Vulkan_LoadLibrary(NULL)) {
        return NULL;
    }
    PFN_vkGetInstanceProcAddr get_proc = (PFN_vkGetInstanceProcAddr)SDL_Vulkan_GetVkGetInstanceProcAddr();
    GkVulkanDevices *result = get_proc ? probe(get_proc) : NULL;
    SDL_Vulkan_UnloadLibrary();
    if (!get_proc) {
        SDL_SetError("Vulkan instance procedure loader unavailable");
    }
    return result;
}

// The most threads one compute workgroup may have on the named device (lowest across duplicates). 0 when unknown.
uint32_t gk_vulkan_compute_limit(const GkVulkanDevices *probe, const char *selected)
{
    uint32_t threads = 0;
    for (size_t i = 0; i < probe->count; ++i) {
        const GkVulkanCandidate *candidate = &probe->devices[i];
        if (!candidate->feature_capable || !candidate->conformant || SDL_strcmp(selected, candidate->name) != 0) {
            continue;
        }
        threads = threads == 0 ? candidate->max_compute_threads : SDL_min(threads, candidate->max_compute_threads);
    }
    return threads;
}

bool gk_vulkan_atlas_limit(const GkVulkanDevices *probe, const char *selected, uint32_t *max_layers)
{
    int selected_class = -1;
    uint32_t layers = 0;
    bool selected_legacy = false;
    for (size_t i = 0; i < probe->count; ++i) {
        const GkVulkanCandidate *candidate = &probe->devices[i];
        if (!candidate->feature_capable || !candidate->conformant || SDL_strcmp(selected, candidate->name) != 0) {
            continue;
        }
        const int rank = device_class(candidate->type);
        // SDL exposes a device name. Resolve duplicate names by class and
        // use the lowest limit when multiple devices still match.
        if (rank > selected_class) {
            selected_class = rank;
            layers = candidate->max_layers;
            selected_legacy = !candidate->modern;
        } else if (rank == selected_class) {
            layers = SDL_min(layers, candidate->max_layers);
            selected_legacy |= !candidate->modern;
        }
    }
    if (selected_legacy) {
        return SDL_SetError("SDL selected a Vulkan 1.0 device (%s). Vulkan 1.1 is required.", selected);
    }
    if (!layers) {
        return SDL_SetError("Could not query Vulkan atlas layer limit for %s", selected);
    }
    *max_layers = layers;
    return true;
}

// Whether the device can be asked for shaderClipDistance without changing which device SDL picks: every device SDL could pick
// (feature capable and conformant) has it. SDL treats an enabled feature as required, so one device without it would turn the
// feature off for all.
bool gk_vulkan_clip_distance(const GkVulkanDevices *probe)
{
    bool any = false;
    for (size_t i = 0; i < probe->count; ++i) {
        const GkVulkanCandidate *candidate = &probe->devices[i];
        if (!candidate->feature_capable || !candidate->conformant) {
            continue;
        }
        if (!candidate->clip_distance) {
            return false;
        }
        any = true;
    }
    return any;
}
