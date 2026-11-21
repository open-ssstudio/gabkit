// C entry points for the two Dear ImGui backends the animation editor uses. cimgui covers imgui.h only;
// the backend functions are C++ with default arguments, so they get thin extern "C" wrappers here.
#include <SDL3/SDL.h>
#include "imgui.h"
#include "imgui_impl_sdl3.h"
#include "imgui_impl_sdlgpu3.h"

extern "C" {

bool gk_imgui_sdl3_init(SDL_Window* window) { return ImGui_ImplSDL3_InitForSDLGPU(window); }
void gk_imgui_sdl3_shutdown(void) { ImGui_ImplSDL3_Shutdown(); }
void gk_imgui_sdl3_new_frame(void) { ImGui_ImplSDL3_NewFrame(); }
bool gk_imgui_sdl3_process_event(const SDL_Event* event) { return ImGui_ImplSDL3_ProcessEvent(event); }

// `format` is the color target's format: the swapchain's, or RGBA8 for an offscreen target.
bool gk_imgui_gpu_init(SDL_GPUDevice* device, SDL_GPUTextureFormat format) {
    ImGui_ImplSDLGPU3_InitInfo info = {};
    info.Device = device;
    info.ColorTargetFormat = format;
    return ImGui_ImplSDLGPU3_Init(&info);
}
void gk_imgui_gpu_shutdown(void) { ImGui_ImplSDLGPU3_Shutdown(); }
void gk_imgui_gpu_new_frame(void) { ImGui_ImplSDLGPU3_NewFrame(); }
void gk_imgui_gpu_prepare(ImDrawData* data, SDL_GPUCommandBuffer* cmd) { ImGui_ImplSDLGPU3_PrepareDrawData(data, cmd); }
void gk_imgui_gpu_render(ImDrawData* data, SDL_GPUCommandBuffer* cmd, SDL_GPURenderPass* pass) {
    ImGui_ImplSDLGPU3_RenderDrawData(data, cmd, pass);
}

}
