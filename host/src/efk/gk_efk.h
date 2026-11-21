// C wrapper over the vendored Effekseer runtime (host/third_party/effekseer). Host-internal: not part of
// GabKit's C ABI. See docs/host.md "Effects (Effekseer)".
//
// Step 1 covers the manager: load, play, transform, update, counts. Drawing (compute, prepare, draw) is
// step 2 and returns GK_EFK_NOT_IMPLEMENTED. All calls are single-threaded and not reentrant; call them from
// one thread (the host's update thread).
#ifndef GK_EFK_H
#define GK_EFK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// C++ callers (the wrapper itself) get noexcept: no exception may cross this boundary.
#ifdef __cplusplus
#define GK_EFK_NOEXCEPT noexcept
extern "C" {
#else
#define GK_EFK_NOEXCEPT
#endif

typedef struct gk_efk_manager gk_efk_manager;
typedef struct gk_efk_effect gk_efk_effect;

// Playing instance of an effect. Valid until the effect ends or is stopped; a stale handle is harmless
// (gk_efk_exists returns false, setters do nothing).
typedef int32_t gk_efk_handle;
#define GK_EFK_INVALID_HANDLE ((gk_efk_handle) - 1)

typedef enum gk_efk_status {
    GK_EFK_OK = 0,
    GK_EFK_INVALID_ARGUMENT = 1,
    GK_EFK_OUT_OF_MEMORY = 2,
    GK_EFK_BAD_EFFECT = 3, // not a valid effect file, or a version this runtime cannot read
    GK_EFK_NOT_IMPLEMENTED = 4, // rendering entry points until step 2
} gk_efk_status;

// Allocation hooks for Effekseer's custom-allocator containers and its instance globals. The rest of Effekseer
// (reference-counted objects, many std::vector and std::string uses, SIMD-aligned types) still uses global
// new/malloc/posix_memalign. Effekseer keeps the hooks process-wide: they are installed by the first manager or
// loaded effect and restored when the last of them is gone, and every live manager must pass the same pair.
// `alignment` is 16 for plain blocks and 32 for aligned blocks, and `free` receives the alignment and size its
// block was allocated with. Effekseer does not check for failure, so `alloc` must not return NULL: abort instead.
// Calls are single-threaded (we never launch Effekseer worker threads).
typedef struct gk_efk_allocator {
    void* user;
    void* (*alloc)(void* user, size_t size, size_t alignment); // never NULL
    void (*free)(void* user, void* ptr, size_t size, size_t alignment);
} gk_efk_allocator;

// Reads one dependent file (texture, model, curve) by UTF-8 path, i.e. the effect's own relative path joined to
// the base path given to gk_efk_effect_load. Return false when missing. On success `*data` must stay valid until
// the callback returns; the wrapper copies it.
typedef struct gk_efk_file_loader {
    void* user;
    bool (*read)(void* user, const char* path_utf8, const void** data, size_t* size);
} gk_efk_file_loader;

typedef struct gk_efk_options {
    int32_t max_instances; // capacity of the instance pool; must be > 0
    const gk_efk_allocator* allocator; // NULL: Effekseer's defaults (new / posix_memalign)
} gk_efk_options;

// Returns NULL on invalid options, allocator mismatch or out of memory.
gk_efk_manager* gk_efk_manager_create(const gk_efk_options* options) GK_EFK_NOEXCEPT;
// Effects may be released before or after their manager, in any order.
void gk_efk_manager_destroy(gk_efk_manager* manager) GK_EFK_NOEXCEPT;

// Parses an .efkefc/.efk blob. `base_path` (UTF-8, may be NULL) is prepended to dependent file paths. `loader` may
// be NULL: models and curves then stay empty. Textures are not requested until the renderer exists (step 2).
// The loader is only used during this call. The effect does not keep `data`.
gk_efk_status gk_efk_effect_load(gk_efk_manager* manager, const void* data, size_t size, float magnification,
                                 const char* base_path, const gk_efk_file_loader* loader, gk_efk_effect** out) GK_EFK_NOEXCEPT;
void gk_efk_effect_release(gk_efk_effect* effect) GK_EFK_NOEXCEPT;

// Starts an effect at a position. GK_EFK_INVALID_HANDLE only for a NULL effect: when the instance pool is full the
// handle is valid but spawns nothing.
gk_efk_handle gk_efk_play(gk_efk_manager* manager, gk_efk_effect* effect, float x, float y, float z) GK_EFK_NOEXCEPT;
void gk_efk_stop(gk_efk_manager* manager, gk_efk_handle handle) GK_EFK_NOEXCEPT;
void gk_efk_stop_all(gk_efk_manager* manager) GK_EFK_NOEXCEPT;
bool gk_efk_exists(gk_efk_manager* manager, gk_efk_handle handle) GK_EFK_NOEXCEPT;

void gk_efk_set_location(gk_efk_manager* manager, gk_efk_handle handle, float x, float y, float z) GK_EFK_NOEXCEPT;
// Euler angles in radians.
void gk_efk_set_rotation(gk_efk_manager* manager, gk_efk_handle handle, float x, float y, float z) GK_EFK_NOEXCEPT;
void gk_efk_set_scale(gk_efk_manager* manager, gk_efk_handle handle, float x, float y, float z) GK_EFK_NOEXCEPT;
void gk_efk_set_speed(gk_efk_manager* manager, gk_efk_handle handle, float speed) GK_EFK_NOEXCEPT;
void gk_efk_set_paused(gk_efk_manager* manager, gk_efk_handle handle, bool paused) GK_EFK_NOEXCEPT;
// Layers select which effects a draw call renders (0..31).
void gk_efk_set_layer(gk_efk_manager* manager, gk_efk_handle handle, int32_t layer) GK_EFK_NOEXCEPT;

// Camera for drawing, stored for step 2. Matrices are 16 floats in Effekseer's layout (row-major, row vectors, as
// produced by the helpers below).
void gk_efk_set_camera(gk_efk_manager* manager, const float view[16], const float projection[16]) GK_EFK_NOEXCEPT;
void gk_efk_matrix_orthographic_rh(float width, float height, float near_z, float far_z, float out[16]) GK_EFK_NOEXCEPT;
void gk_efk_matrix_look_at_rh(const float eye[3], const float at[3], const float up[3], float out[16]) GK_EFK_NOEXCEPT;

// Advances every playing effect. Converts seconds to Effekseer's 60 fps frame units.
void gk_efk_update(gk_efk_manager* manager, float delta_seconds) GK_EFK_NOEXCEPT;

// Live instances (particles, nodes) of one playing effect, or of the whole manager.
int32_t gk_efk_instance_count(gk_efk_manager* manager, gk_efk_handle handle) GK_EFK_NOEXCEPT;
int32_t gk_efk_total_instance_count(gk_efk_manager* manager) GK_EFK_NOEXCEPT;

// Step 2: render entry points. Declared so the host API is stable; they do nothing yet.
gk_efk_status gk_efk_compute(gk_efk_manager* manager) GK_EFK_NOEXCEPT;
gk_efk_status gk_efk_prepare(gk_efk_manager* manager) GK_EFK_NOEXCEPT;
gk_efk_status gk_efk_draw(gk_efk_manager* manager, int32_t layer) GK_EFK_NOEXCEPT;

#ifdef __cplusplus
}
#endif

#endif
