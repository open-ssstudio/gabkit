#include <dlfcn.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "rlgl.h"

enum {
    EGL_NONE = 0x3038,
    EGL_SURFACE_TYPE = 0x3033,
    EGL_PBUFFER_BIT = 0x0001,
    EGL_RENDERABLE_TYPE = 0x3040,
    EGL_OPENGL_BIT = 0x0008,
    EGL_OPENGL_API = 0x30A2,
    EGL_RED_SIZE = 0x3024,
    EGL_GREEN_SIZE = 0x3023,
    EGL_BLUE_SIZE = 0x3022,
    EGL_ALPHA_SIZE = 0x3021,
    EGL_WIDTH = 0x3057,
    EGL_HEIGHT = 0x3056,
    EGL_CONTEXT_MAJOR_VERSION = 0x3098,
    EGL_CONTEXT_MINOR_VERSION = 0x30FB,
    EGL_CONTEXT_OPENGL_PROFILE_MASK = 0x30FD,
    EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT = 0x0001,
    EGL_PLATFORM_SURFACELESS_MESA = 0x31DD
};

static void *egl;
static void *display;
static void *context;
static void *surface;
static unsigned (*make_current)(void *, void *, void *, void *);
static unsigned (*destroy_context)(void *, void *);
static unsigned (*destroy_surface)(void *, void *);
static unsigned (*terminate)(void *);

static void close_context(void)
{
    if (display && terminate) {
        if (context && make_current) make_current(display, NULL, NULL, NULL);
        if (context) destroy_context(display, context);
        if (surface) destroy_surface(display, surface);
        terminate(display);
    }
    dlclose(egl);
}

bool gk_text_demo_offscreen_init(void)
{
    egl = dlopen("libEGL.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!egl) return false;

    void *(*get_display)(unsigned, void *, const intptr_t *) = dlsym(egl, "eglGetPlatformDisplay");
    unsigned (*initialize)(void *, int *, int *) = dlsym(egl, "eglInitialize");
    unsigned (*bind_api)(unsigned) = dlsym(egl, "eglBindAPI");
    unsigned (*choose_config)(void *, const int *, void **, int, int *) = dlsym(egl, "eglChooseConfig");
    void *(*create_context)(void *, void *, void *, const int *) = dlsym(egl, "eglCreateContext");
    void *(*create_surface)(void *, void *, const int *) = dlsym(egl, "eglCreatePbufferSurface");
    void *get_proc_address = dlsym(egl, "eglGetProcAddress");
    make_current = dlsym(egl, "eglMakeCurrent");
    destroy_context = dlsym(egl, "eglDestroyContext");
    destroy_surface = dlsym(egl, "eglDestroySurface");
    terminate = dlsym(egl, "eglTerminate");
    if (!get_display || !initialize || !bind_api || !choose_config || !create_context ||
        !create_surface || !get_proc_address || !make_current || !destroy_context ||
        !destroy_surface || !terminate) goto fail;

    const int attrs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE
    };
    const int version[] = {
        EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 3,
        EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, EGL_NONE
    };
    const int pixels[] = { EGL_WIDTH, 64, EGL_HEIGHT, 64, EGL_NONE };
    void *config = NULL;
    int count = 0;
    display = get_display(EGL_PLATFORM_SURFACELESS_MESA, NULL, NULL);
    if (!display || !initialize(display, NULL, NULL) || !bind_api(EGL_OPENGL_API) ||
        !choose_config(display, attrs, &config, 1, &count) || count == 0) goto fail;
    surface = create_surface(display, config, pixels);
    context = create_context(display, config, NULL, version);
    if (!surface || !context || !make_current(display, surface, surface, context)) goto fail;
    rlLoadExtensions(get_proc_address);
    rlglInit(64, 64);
    return true;

fail:
    close_context();
    return false;
}

void gk_text_demo_offscreen_deinit(void)
{
    rlglClose();
    close_context();
}
