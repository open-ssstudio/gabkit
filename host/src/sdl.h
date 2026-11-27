#define SDL_MAIN_HANDLED
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>

/* The video driver for GPU tests and offscreen tools. Metal can only be created through the Cocoa driver (it owns the
   Metal view hook, and the offscreen driver cannot create a window without EGL), so macOS runs hidden Cocoa windows. */
#ifdef SDL_PLATFORM_MACOS
#define GK_HEADLESS_VIDEO_DRIVER "cocoa"
#else
#define GK_HEADLESS_VIDEO_DRIVER "offscreen"
#endif
