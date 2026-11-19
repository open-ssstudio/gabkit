#include <SDL3/SDL.h>
#include <SDL3/SDL_vulkan.h>
#include <vulkan/vulkan_core.h>

static bool probe(PFN_vkGetInstanceProcAddr get_proc)
{
    PFN_vkEnumerateInstanceVersion version_fn =
        (PFN_vkEnumerateInstanceVersion)get_proc(VK_NULL_HANDLE, "vkEnumerateInstanceVersion");
    uint32_t version;
    if (!version_fn || version_fn(&version) != VK_SUCCESS || version < VK_API_VERSION_1_1) {
        return SDL_SetError("Vulkan 1.1 loader required");
    }

    PFN_vkCreateInstance create = (PFN_vkCreateInstance)get_proc(VK_NULL_HANDLE, "vkCreateInstance");
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 };
    VkInstanceCreateInfo info = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    VkInstance instance;
    if (!create || create(&info, NULL, &instance) != VK_SUCCESS) {
        return SDL_SetError("Could not create a Vulkan 1.1 instance");
    }

    PFN_vkDestroyInstance destroy = (PFN_vkDestroyInstance)get_proc(instance, "vkDestroyInstance");
    PFN_vkEnumeratePhysicalDevices enumerate = (PFN_vkEnumeratePhysicalDevices)get_proc(instance, "vkEnumeratePhysicalDevices");
    PFN_vkGetPhysicalDeviceProperties properties = (PFN_vkGetPhysicalDeviceProperties)get_proc(instance, "vkGetPhysicalDeviceProperties");
    PFN_vkGetPhysicalDeviceFeatures features = (PFN_vkGetPhysicalDeviceFeatures)get_proc(instance, "vkGetPhysicalDeviceFeatures");
    uint32_t count = 0;
    bool valid = false;
    bool legacy = false;
    if (enumerate(instance, &count, NULL) == VK_SUCCESS && count) {
        VkPhysicalDevice *devices = SDL_calloc(count, sizeof(*devices));
        if (devices && enumerate(instance, &count, devices) == VK_SUCCESS) {
            for (uint32_t i = 0; i < count; ++i) {
                VkPhysicalDeviceFeatures f;
                features(devices[i], &f);
                if (!f.independentBlend || !f.imageCubeArray || !f.sampleRateShading) {
                    continue;
                }
                VkPhysicalDeviceProperties p;
                properties(devices[i], &p);
                // SDL 3.4 can rank a device without filtering on its apiVersion.
                legacy |= p.apiVersion < VK_API_VERSION_1_1;
                valid |= p.apiVersion >= VK_API_VERSION_1_1;
            }
        }
        SDL_free(devices);
    }
    destroy(instance, NULL);
    if (!valid) {
        return SDL_SetError("Vulkan 1.1 device with independent blending, cube arrays and sample-rate shading required");
    }
    if (legacy) {
        return SDL_SetError("A Vulkan 1.0 device is visible to SDL's GPU selector. Use a Vulkan 1.1 driver or restrict device discovery to Vulkan 1.1 devices.");
    }
    return true;
}

bool gk_probe_vulkan(void)
{
    if (!SDL_Vulkan_LoadLibrary(NULL)) {
        return false;
    }
    PFN_vkGetInstanceProcAddr get_proc = (PFN_vkGetInstanceProcAddr)SDL_Vulkan_GetVkGetInstanceProcAddr();
    bool valid = get_proc ? probe(get_proc) : SDL_SetError("Vulkan instance procedure loader unavailable");
    SDL_Vulkan_UnloadLibrary();
    return valid;
}
