// C wrapper over the vendored Effekseer runtime (host/third_party/effekseer). Host-internal: not part of
// GabKit's C ABI. See docs/host.md "Effects (Effekseer)".
//
// The manager (load, play, transform, update, counts) works headless. With `gk_efk_options.gpu` set it also owns a
// recording renderer (renderer.cpp): `gk_efk_record` runs Effekseer's draw and returns the vertices and draw commands
// for the host to upload and replay. GPU particles run through `gk_efk_record_compute`. All calls are
// single-threaded and not reentrant; call them from one thread (the host's update thread).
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
    GK_EFK_NO_RENDERER = 5, // the manager was created without options.gpu
    GK_EFK_INTERNAL = 6, // an unexpected C++ exception inside Effekseer or the recorder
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

// Host GPU hooks. Setting `gk_efk_options.gpu` enables rendering and effect textures.
typedef struct gk_efk_gpu {
    // Decodes an encoded image (PNG) and uploads it, with a full mip chain when `mipmaps`. Returns the host's opaque
    // texture handle (stored in gk_efk_draw.texture) and the size, or NULL. Called during gk_efk_effect_load.
    void* (*texture_create)(void* user, const void* data, size_t size, bool mipmaps, int32_t* width, int32_t* height);
    void* create_user;
    // Called when the last reference to a texture drops, which is when its effect is released (or the manager and
    // renderer go away). May run after gk_efk_manager_destroy: `destroy_user` must outlive every loaded effect.
    void (*texture_destroy)(void* user, void* texture);
    void* destroy_user;
    // Optional: one-time diagnostics (unsupported effect features). `log_user` must outlive the manager.
    void (*log)(void* user, const char* message);
    void* log_user;
    // GPU particles: the host supports the compute shaders (gk_efk_compute_frame) and sized the pool in particles.
    bool gpu_particles;
    uint32_t particle_capacity;
} gk_efk_gpu;

typedef struct gk_efk_options {
    int32_t max_instances; // capacity of the instance pool; must be > 0
    const gk_efk_allocator* allocator; // NULL: Effekseer's defaults (new / posix_memalign)
    const gk_efk_gpu* gpu; // NULL: no renderer (gk_efk_record returns GK_EFK_NO_RENDERER)
} gk_efk_options;

// Returns NULL on invalid options, allocator mismatch or out of memory.
gk_efk_manager* gk_efk_manager_create(const gk_efk_options* options) GK_EFK_NOEXCEPT;
// Effects may be released before or after their manager, in any order.
void gk_efk_manager_destroy(gk_efk_manager* manager) GK_EFK_NOEXCEPT;

// Parses an .efkefc/.efk blob. `base_path` (UTF-8, may be NULL) is prepended to dependent file paths. `loader` may
// be NULL: models and curves then stay empty. Textures are only requested when the manager has `options.gpu`.
// The loader is only used during this call. The effect does not keep `data`.
gk_efk_status gk_efk_effect_load(gk_efk_manager* manager, const void* data, size_t size, float magnification,
                                 const char* base_path, const gk_efk_file_loader* loader, gk_efk_effect** out) GK_EFK_NOEXCEPT;
void gk_efk_effect_release(gk_efk_effect* effect) GK_EFK_NOEXCEPT;

// Replaces the effect's data in place (hot reload). Playing instances are rebuilt from the new data and fast-forwarded to the
// frame they had reached, so handles stay valid and the effect keeps running. Dependent files (textures, models, curves)
// are read again through `loader`. The new data is parsed first: on GK_EFK_BAD_EFFECT the old effect is untouched.
gk_efk_status gk_efk_effect_reload(gk_efk_manager* manager, gk_efk_effect* effect, const void* data, size_t size,
                                   const gk_efk_file_loader* loader) GK_EFK_NOEXCEPT;

// Features of the effect's rendered nodes this renderer does not draw, as GK_EFK_UNSUPPORTED_* bits, found when it loaded.
typedef enum gk_efk_unsupported {
    GK_EFK_UNSUPPORTED_DISTORTION = 1u << 0, // back distortion and refraction: needs a copy of the target
    GK_EFK_UNSUPPORTED_MATERIAL = 1u << 1, // custom node material files (.efkmat)
    GK_EFK_UNSUPPORTED_SOFT_PARTICLES = 1u << 2, // a node has a soft distance: it fades only against a scene's depth (see gk_efk_set_soft_particles)
    GK_EFK_UNSUPPORTED_GPU_PARTICLES = 1u << 3, // GPU particle nodes, and the manager does not run them
    GK_EFK_UNSUPPORTED_SOUND = 1u << 4, // the effect has sounds: the host plays none
} gk_efk_unsupported;
uint32_t gk_efk_effect_unsupported(const gk_efk_effect* effect) GK_EFK_NOEXCEPT;
// The effect's name from its file, UTF-8, possibly empty. Valid until the effect is reloaded or released.
const char* gk_efk_effect_name(const gk_efk_effect* effect) GK_EFK_NOEXCEPT;
// Sets the soft particle distances (world units after the load magnification) of every rendered node of the effect, replacing
// what the file says; all zero turns the fade off. Takes effect for draws recorded after it. See gk_efk_set_soft_particles.
void gk_efk_effect_set_soft_distance(gk_efk_effect* effect, float far_distance, float near_distance, float near_offset) GK_EFK_NOEXCEPT;
// The effect file format version. Effekseer applies the load magnification only from version 8.
int32_t gk_efk_effect_version(const gk_efk_effect* effect) GK_EFK_NOEXCEPT;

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
// Hidden effects keep playing but are not drawn.
void gk_efk_set_shown(gk_efk_manager* manager, gk_efk_handle handle, bool shown) GK_EFK_NOEXCEPT;

// Camera for drawing, used by the renderer. Matrices are 16 floats in Effekseer's layout (row-major, row vectors, as
// produced by the helpers below).
void gk_efk_set_camera(gk_efk_manager* manager, const float view[16], const float projection[16]) GK_EFK_NOEXCEPT;
// Turns the soft particle fade on or off for the recorded draws; gk_efk_set_camera turns it off. On, the camera set before it
// must be the projection the depth texture was rendered with (reversed-Z, as the host's 3D scenes write it): the shaders then
// read the texture the host binds for GK_EFK_TEXTURE_DEPTH and compare it with each pixel's own depth.
void gk_efk_set_soft_particles(gk_efk_manager* manager, bool enabled) GK_EFK_NOEXCEPT;
void gk_efk_matrix_orthographic_rh(float width, float height, float near_z, float far_z, float out[16]) GK_EFK_NOEXCEPT;
void gk_efk_matrix_look_at_rh(const float eye[3], const float at[3], const float up[3], float out[16]) GK_EFK_NOEXCEPT;

// Advances every playing effect. Converts seconds to Effekseer's 60 fps frame units.
void gk_efk_update(gk_efk_manager* manager, float delta_seconds) GK_EFK_NOEXCEPT;

// Live instances (particles, nodes) of one playing effect, or of the whole manager.
int32_t gk_efk_instance_count(gk_efk_manager* manager, gk_efk_handle handle) GK_EFK_NOEXCEPT;
int32_t gk_efk_total_instance_count(gk_efk_manager* manager) GK_EFK_NOEXCEPT;

// Light for the lit shaders. `direction` points toward the light; colors are RGBA8.
void gk_efk_set_light(gk_efk_manager* manager, const float direction[3], uint32_t color_rgba, uint32_t ambient_rgba) GK_EFK_NOEXCEPT;

// Shader pairs, in Effekseer's names. The host maps each to a vertex and fragment shader and a vertex layout.
typedef enum gk_efk_shader {
    GK_EFK_SHADER_SPRITE_UNLIT,
    GK_EFK_SHADER_SPRITE_LIT,
    GK_EFK_SHADER_SPRITE_DISTORTION, // never recorded: distortion needs a back-buffer copy
    GK_EFK_SHADER_AD_SPRITE_UNLIT,
    GK_EFK_SHADER_AD_SPRITE_LIT,
    GK_EFK_SHADER_AD_SPRITE_DISTORTION,
    GK_EFK_SHADER_MODEL_UNLIT,
    GK_EFK_SHADER_MODEL_LIT,
    GK_EFK_SHADER_MODEL_DISTORTION,
    GK_EFK_SHADER_AD_MODEL_UNLIT,
    GK_EFK_SHADER_AD_MODEL_LIT,
    GK_EFK_SHADER_AD_MODEL_DISTORTION,
    GK_EFK_SHADER_GPU_PARTICLES, // instanced model draw, vertex shader reads particle storage buffers
    GK_EFK_SHADER_COUNT,
} gk_efk_shader;

typedef enum gk_efk_texture_kind {
    GK_EFK_TEXTURE_WHITE = 0, // 1x1 white, also where an effect has no texture
    GK_EFK_TEXTURE_NORMAL = 1, // 1x1 flat normal
    GK_EFK_TEXTURE_IMAGE = 2, // `texture` is the host handle
    GK_EFK_TEXTURE_DATA = 3, // compute only: pixels the renderer made (noise, gradient), see gk_efk_texref
    GK_EFK_TEXTURE_DEPTH = 4, // the depth of the 3D scene under the effects (soft particles): the host binds it, `texture` is NULL
} gk_efk_texture_kind;

// A storage buffer used by GPU particles, keyed by a never reused id. The host creates it the first time it sees the id.
// `data` holds the initial contents; NULL means zeroes. Read-write buffers are the particle and trail pools.
typedef struct gk_efk_buffer {
    uint64_t id;
    uint32_t bytes; // 0: slot unused
    uint32_t read_write;
    const void* data;
} gk_efk_buffer;

// A texture in a compute dispatch.
typedef struct gk_efk_texref {
    uint8_t kind; // gk_efk_texture_kind; WHITE when the slot is unused
    uint8_t filter; // 0 nearest, 1 linear
    uint8_t wrap; // 0 clamp, 1 repeat, 2 mirror
    uint8_t dimension; // DATA: 2 or 3
    void* texture; // IMAGE
    uint64_t id; // DATA: never reused
    const void* data; // DATA: RGBA8, width * height * depth texels
    uint32_t width, height, depth;
} gk_efk_texref;

#define GK_EFK_TEXTURE_SLOTS 8
// Sprites per batch. A batch draws with a shared 16-bit index buffer of this many quads, so 4 * this < 65536.
#define GK_EFK_SQUARE_MAX 8192

// One recorded draw: a batch of sprites (quads of ribbons, rings, tracks included) or an instanced model.
typedef struct gk_efk_draw {
    uint32_t layer;
    uint32_t shader; // gk_efk_shader
    uint32_t blend; // Effekseer AlphaBlendType: 0 opacity, 1 blend, 2 add, 3 sub, 4 mul; anything else is recorded as 1
    uint32_t cull; // CullingType: 0 front, 1 back, 2 double
    // 1 when the camera (view * projection) has a positive determinant, which flips the winding Effekseer's culling
    // assumes: the host then treats counter-clockwise faces as front faces. Irrelevant for cull 2.
    uint32_t mirrored;
    uint32_t model; // 0: quads from the frame's vertex stream, 1: a model's own buffers
    uint32_t vertex_stride;
    uint32_t vertex_offset; // sprites: byte offset of the first vertex in gk_efk_frame.vertices
    uint32_t index_count; // sprites: 6 per quad, drawn with the shared 16-bit quad indices; models: 32-bit indices
    uint32_t instance_count;
    // Uniform bytes to push, offsets into gk_efk_frame.uniforms.
    uint32_t vs_offset, vs_size;
    uint32_t ps_offset, ps_size;
    // Models: buffers keyed by a never reused id; the host uploads the bytes the first time it sees an id.
    uint64_t vertex_id, index_id;
    const void* vertex_data;
    const void* index_data;
    uint32_t vertex_bytes, index_bytes;
    // GK_EFK_SHADER_GPU_PARTICLES: vertex uniform slots 0..2 and fragment slots 0..1 (offsets into gk_efk_frame.uniforms,
    // replacing vs/ps above), the particle and trail pools for vertex storage slots 0 and 1, and textures at bindings 2 and 3.
    uint32_t gpu_offset[5], gpu_size[5];
    gk_efk_buffer storage[2];
    // Soft particles: the byte offset, in this draw's pixel uniform block, of the fade's weight (a float, 1 when the fade is on),
    // or 0 when the draw does not fade. A host with no depth texture for the draw writes 0.0f there.
    uint32_t soft_offset;
    uint32_t texture_count;
    uint8_t texture_kind[GK_EFK_TEXTURE_SLOTS]; // gk_efk_texture_kind
    uint8_t filter[GK_EFK_TEXTURE_SLOTS]; // 0 nearest, 1 linear
    uint8_t wrap[GK_EFK_TEXTURE_SLOTS]; // 0 clamp, 1 repeat, 2 mirror
    void* texture[GK_EFK_TEXTURE_SLOTS]; // gk_efk_gpu handles
} gk_efk_draw;

// What gk_efk_record produced. All pointers stay valid until the next record or the manager's destruction.
typedef struct gk_efk_frame {
    const gk_efk_draw* draws;
    uint32_t draw_count;
    const uint8_t* vertices;
    uint32_t vertex_bytes;
    const uint8_t* uniforms;
    uint32_t uniform_bytes;
    // Times the renderer's own buffers reallocated, ever. Constant once warm.
    uint32_t growths;
} gk_efk_frame;

// Runs Effekseer's draw once per layer set in `layer_mask` (bit n: effects set to layer n) and records the result.
// `only` limits it to one handle (every layer bit then applies to it, draws are tagged layer 0), or
// GK_EFK_INVALID_HANDLE for all. Uses the camera from gk_efk_set_camera.
gk_efk_status gk_efk_record(gk_efk_manager* manager, uint32_t layer_mask, gk_efk_handle only, gk_efk_frame* out) GK_EFK_NOEXCEPT;
typedef enum gk_efk_compute_shader {
    GK_EFK_COMPUTE_CLEAR, // 256 threads per group; read-write storage: particles
    GK_EFK_COMPUTE_SPAWN, // 1 thread per group; read-write storage slot 0: particles; read-only slot 1: emit points
    GK_EFK_COMPUTE_UPDATE, // 256 threads per group; read-write storage: particles, trails; samplers 2 (noise, 3D), 4 (gradient)
    GK_EFK_COMPUTE_SHADER_COUNT,
} gk_efk_compute_shader;

// One recorded GPU particle dispatch: uniform slots 0..2 (compute uniform slots), storage buffers and textures by
// Effekseer's resource slot (storage slot n is storage slot n of the shader, texture slot n is sampler binding n).
typedef struct gk_efk_dispatch {
    uint32_t shader; // gk_efk_compute_shader
    uint32_t groups[3];
    uint32_t uniform_offset[3], uniform_size[3];
    gk_efk_buffer storage[2];
    gk_efk_texref textures[5];
} gk_efk_dispatch;

typedef struct gk_efk_compute_frame {
    const gk_efk_dispatch* ops;
    uint32_t count;
    const uint8_t* uniforms;
    uint32_t uniform_bytes;
    uint32_t growths; // like gk_efk_frame.growths
} gk_efk_compute_frame;

// Runs Effekseer's GPU particle compute step for every update since the last call and records its dispatches: emitters
// are cleared, spawned and updated in that order. GK_EFK_OK with no ops when nothing is pending. Call it before
// gk_efk_record and execute the ops before the frame's render passes. Needs options.gpu->gpu_particles.
gk_efk_status gk_efk_record_compute(gk_efk_manager* manager, gk_efk_compute_frame* out) GK_EFK_NOEXCEPT;
// Alive GPU particle emitters and the particles they hold (an estimate Effekseer computes from time, not a readback).
uint32_t gk_efk_gpu_emitters(gk_efk_manager* manager) GK_EFK_NOEXCEPT;
int32_t gk_efk_gpu_particles(gk_efk_manager* manager) GK_EFK_NOEXCEPT;
// Blend types (bit n: AlphaBlendType n) the effect's GPU particle nodes draw with, so a host can create pipelines early.
uint32_t gk_efk_effect_gpu_blends(const gk_efk_effect* effect) GK_EFK_NOEXCEPT;

// Advances one effect by `frames` Effekseer frames (1/60 s) without touching the others.
void gk_efk_update_handle(gk_efk_manager* manager, gk_efk_handle handle, float frames) GK_EFK_NOEXCEPT;
// The manager's random stream: every gk_efk_play of an effect without a default seed takes one value from it, so an effect played aside
// (a warm-up) shifts the seeds of every effect played after it. Save it before, restore it after, and the later plays see the stream
// they would have seen without the warm-up. (Handle ids are not restored: Effekseer's counter is private, and reusing an id of a
// stopped effect that is not collected yet would clash.)
uint32_t gk_efk_rand_state(gk_efk_manager* manager) GK_EFK_NOEXCEPT;
void gk_efk_set_rand_state(gk_efk_manager* manager, uint32_t state) GK_EFK_NOEXCEPT;
// Ids of model buffers (gk_efk_draw.vertex_id/index_id) freed since the last call; the host releases its copies.
uint32_t gk_efk_take_released(gk_efk_manager* manager, uint64_t* out, uint32_t capacity) GK_EFK_NOEXCEPT;

#ifdef __cplusplus
}
#endif

#endif
