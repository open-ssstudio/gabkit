/* The GabKit runtime wrapper over ozz-animation (docs/3d.md "Animation"): load a baked skeleton and animations, then
 * sample, blend and convert to model space through one per-instance object whose buffers are sized at creation, so
 * evaluating allocates nothing. Plain C so Zig can import it; the implementation is C++ without exceptions or RTTI.
 *
 * Every function that can fail returns a GK_OZZ_* code and never throws. Objects hold no global state: the wrapper
 * replaces ozz's allocator and logger (gk_ozz_support.cc) with a counting heap allocator and a silent logger. */
#ifndef GK_OZZ_H_
#define GK_OZZ_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
  GK_OZZ_OK = 0,
  GK_OZZ_ERR_ARCHIVE = 1, /* the bytes are not an ozz archive of the expected kind and version */
  GK_OZZ_ERR_ARG = 2,
  GK_OZZ_ERR_OOM = 3,
  GK_OZZ_ERR_JOB = 4 /* an ozz job refused its input */
};

typedef struct gk_ozz_skeleton gk_ozz_skeleton;
typedef struct gk_ozz_animation gk_ozz_animation;
typedef struct gk_ozz_instance gk_ozz_instance;

/* The archives are copied, so `bytes` need not outlive the call. */
int gk_ozz_skeleton_load(const uint8_t* bytes, size_t len, gk_ozz_skeleton** out);
void gk_ozz_skeleton_free(gk_ozz_skeleton* s);
int gk_ozz_skeleton_joint_count(const gk_ozz_skeleton* s);
const char* gk_ozz_skeleton_joint_name(const gk_ozz_skeleton* s, int joint);
/* -1 for a root. */
int gk_ozz_skeleton_joint_parent(const gk_ozz_skeleton* s, int joint);

int gk_ozz_animation_load(const uint8_t* bytes, size_t len, gk_ozz_animation** out);
void gk_ozz_animation_free(gk_ozz_animation* a);
float gk_ozz_animation_duration(const gk_ozz_animation* a);
int gk_ozz_animation_track_count(const gk_ozz_animation* a);

typedef struct gk_ozz_layer {
  const gk_ozz_animation* animation;
  /* Position in the animation, 0 to 1 (clamped). */
  float ratio;
  /* Blend weight; a layer with a weight of 0 or less (or NaN) is skipped and changes nothing. */
  float weight;
  /* Nonzero: the animation was baked additive and is added on top of the blend of the other layers. */
  int additive;
} gk_ozz_layer;

/* An instance holds the per-character state: one sampling context per layer slot, the sampled and blended poses and the
 * model-space matrices, all allocated here. `skeleton` must outlive it. */
int gk_ozz_instance_new(const gk_ozz_skeleton* skeleton, int max_layers, gk_ozz_instance** out);
void gk_ozz_instance_free(gk_ozz_instance* i);

/* Samples every active layer (layer k uses sampling context k, which caches the keyframes of its last animation),
 * blends them (the rest pose fills in when the weights sum to less than `threshold`, ozz's default is 0.1) and converts
 * the result to model space. No allocation. Every animation must have as many tracks as the skeleton has joints. */
int gk_ozz_instance_evaluate(gk_ozz_instance* i, const gk_ozz_layer* layers, int count, float threshold);

/* joint_count * 16 floats, column-major 4x4 (m[col * 4 + row]), 16-byte aligned, valid until the next evaluate. */
const float* gk_ozz_instance_model(const gk_ozz_instance* i);

/* Allocations ozz made through the wrapper's allocator: live blocks and the running total. */
void gk_ozz_alloc_stats(size_t* live, size_t* total);

#ifdef __cplusplus
}
#endif
#endif
