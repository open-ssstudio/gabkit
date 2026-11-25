/* The offline (bake-time) wrapper over ozz-animation's builders. Used by gk-asset-bake and the gk_anim3d tests; it never
 * ships in a game. Plain C, no exceptions. Archives are written little-endian, as docs/formats/anim3d.md says.
 * Buffers returned through `out_bytes` are malloc'd: release them with gk_ozzo_free. */
#ifndef GK_OZZ_OFFLINE_H_
#define GK_OZZ_OFFLINE_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
  GK_OZZO_OK = 0,
  GK_OZZO_ERR_ARG = 1,     /* malformed input (counts, parents, key times) */
  GK_OZZO_ERR_BUILD = 2,   /* ozz refused the raw data (names, joint count, key order) */
  GK_OZZO_ERR_OOM = 3
};

void gk_ozzo_free(void* p);

/* Builds an ozz skeleton from `n` joints in any order where a parent comes before its children (parent[i] < i, or -1 for a
 * root). `names` are unique. `trs` holds 10 floats per joint: translation xyz, rotation xyzw, scale xyz (the rest pose).
 * ozz orders joints depth-first, so `out_map[i]` receives the ozz joint index of input joint i. */
int gk_ozzo_skeleton_build(int n, const int32_t* parent, const char* const* names, const float* trs, uint8_t** out_bytes,
                           size_t* out_len, int32_t* out_map);

/* Keys of one ozz joint. Times are seconds in [0, duration], strictly ascending; values are 3, 4 and 3 floats per key.
 * A joint with no keys for a component keeps ozz's identity for it, so the baker supplies rest-pose keys itself. */
typedef struct gk_ozzo_track {
  uint32_t nt, nr, ns;
  const float *tt, *tv;
  const float *rt, *rv;
  const float *st, *sv;
} gk_ozzo_track;

typedef struct gk_ozzo_options {
  /* Nonzero: run ozz's AnimationOptimizer with this tolerance (meters at `distance`) and distance (meters). */
  int optimize;
  float tolerance;
  float distance;
  /* Nonzero: turn the clip into a delta against its own first keys before optimising (ozz AdditiveAnimationBuilder). */
  int additive;
} gk_ozzo_options;

/* `tracks` has one entry per ozz joint of the skeleton (in ozz order). */
int gk_ozzo_animation_build(const uint8_t* skeleton, size_t skeleton_len, const char* name, float duration, const gk_ozzo_track* tracks,
                            int num_tracks, const gk_ozzo_options* options, uint8_t** out_bytes, size_t* out_len);

/* Test and tool helper: loads a skeleton and an animation archive, samples the animation at `ratio` (0 to 1) and writes the
 * model-space matrices, 16 floats per joint, column-major. `out_joints` receives the joint count. Not for the runtime: it
 * allocates freely. Returns GK_OZZO_OK or an error. */
int gk_ozzo_sample_model(const uint8_t* skeleton, size_t skeleton_len, const uint8_t* animation, size_t animation_len, float ratio,
                         float* out_model, int out_capacity_joints, int* out_joints);

#ifdef __cplusplus
}
#endif
#endif
