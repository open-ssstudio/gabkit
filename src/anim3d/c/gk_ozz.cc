// The runtime wrapper over ozz-animation (see gk_ozz.h). No exceptions, no RTTI, no globals of its own.

#include "gk_ozz.h"

#include <cstring>
#include <new>

#include "ozz/animation/runtime/animation.h"
#include "ozz/animation/runtime/blending_job.h"
#include "ozz/animation/runtime/local_to_model_job.h"
#include "ozz/animation/runtime/sampling_job.h"
#include "ozz/animation/runtime/skeleton.h"
#include "ozz/base/io/archive.h"
#include "ozz/base/io/stream.h"
#include "ozz/base/maths/simd_math.h"
#include "ozz/base/maths/soa_transform.h"
#include "ozz/base/memory/allocator.h"
#include "ozz/base/span.h"

using ozz::animation::Animation;
using ozz::animation::BlendingJob;
using ozz::animation::LocalToModelJob;
using ozz::animation::SamplingJob;
using ozz::animation::Skeleton;
using ozz::math::Float4x4;
using ozz::math::SoaTransform;

struct gk_ozz_skeleton {
  Skeleton skeleton;
};

struct gk_ozz_animation {
  Animation animation;
};

struct gk_ozz_instance {
  const Skeleton* skeleton;
  int max_layers;
  int num_joints;
  int num_soa;
  // One block holds everything below, 16-byte aligned.
  void* block;
  SamplingJob::Context* contexts;  // max_layers
  SoaTransform* poses;             // max_layers * num_soa: the sampled layers
  SoaTransform* blended;           // num_soa
  Float4x4* model_simd;            // num_joints
  BlendingJob::Layer* layers;      // max_layers
  BlendingJob::Layer* additive;    // max_layers
  float* model;                    // num_joints * 16
};

namespace {

// Reads one archive of type T from `bytes` into `object` (a default-constructed T).
template <typename T>
int LoadArchive(const uint8_t* bytes, size_t len, T* object) {
  if (!bytes || len == 0 || len > 0x7fffffffu) return GK_OZZ_ERR_ARG;
  ozz::io::MemoryStream stream;
  if (stream.Write(bytes, len) != len) return GK_OZZ_ERR_OOM;
  stream.Seek(0, ozz::io::Stream::kSet);
  ozz::io::IArchive archive(&stream);
  if (!archive.TestTag<T>()) return GK_OZZ_ERR_ARCHIVE;
  archive >> *object;
  // An archive that was not read to its end is not the one the baker wrote.
  if (static_cast<size_t>(stream.Tell()) != len) return GK_OZZ_ERR_ARCHIVE;
  return GK_OZZ_OK;
}

size_t AlignUp(size_t n) { return (n + 15) & ~static_cast<size_t>(15); }

}  // namespace

extern "C" {

int gk_ozz_skeleton_load(const uint8_t* bytes, size_t len, gk_ozz_skeleton** out) {
  if (!out) return GK_OZZ_ERR_ARG;
  *out = nullptr;
  gk_ozz_skeleton* s = ozz::New<gk_ozz_skeleton>();
  if (!s) return GK_OZZ_ERR_OOM;
  int r = LoadArchive(bytes, len, &s->skeleton);
  if (r == GK_OZZ_OK && s->skeleton.num_joints() == 0) r = GK_OZZ_ERR_ARCHIVE;
  if (r != GK_OZZ_OK) {
    ozz::Delete(s);
    return r;
  }
  *out = s;
  return GK_OZZ_OK;
}

void gk_ozz_skeleton_free(gk_ozz_skeleton* s) { ozz::Delete(s); }

int gk_ozz_skeleton_joint_count(const gk_ozz_skeleton* s) { return s ? s->skeleton.num_joints() : 0; }

const char* gk_ozz_skeleton_joint_name(const gk_ozz_skeleton* s, int joint) {
  if (!s || joint < 0 || joint >= s->skeleton.num_joints()) return "";
  return s->skeleton.joint_names()[joint];
}

int gk_ozz_skeleton_joint_parent(const gk_ozz_skeleton* s, int joint) {
  if (!s || joint < 0 || joint >= s->skeleton.num_joints()) return -1;
  return s->skeleton.joint_parents()[joint];
}

int gk_ozz_animation_load(const uint8_t* bytes, size_t len, gk_ozz_animation** out) {
  if (!out) return GK_OZZ_ERR_ARG;
  *out = nullptr;
  gk_ozz_animation* a = ozz::New<gk_ozz_animation>();
  if (!a) return GK_OZZ_ERR_OOM;
  int r = LoadArchive(bytes, len, &a->animation);
  if (r == GK_OZZ_OK && (a->animation.num_tracks() <= 0 || !(a->animation.duration() > 0.f))) r = GK_OZZ_ERR_ARCHIVE;
  if (r != GK_OZZ_OK) {
    ozz::Delete(a);
    return r;
  }
  *out = a;
  return GK_OZZ_OK;
}

void gk_ozz_animation_free(gk_ozz_animation* a) { ozz::Delete(a); }

float gk_ozz_animation_duration(const gk_ozz_animation* a) { return a ? a->animation.duration() : 0.f; }

int gk_ozz_animation_track_count(const gk_ozz_animation* a) { return a ? a->animation.num_tracks() : 0; }

int gk_ozz_instance_new(const gk_ozz_skeleton* skeleton, int max_layers, gk_ozz_instance** out) {
  if (!out) return GK_OZZ_ERR_ARG;
  *out = nullptr;
  if (!skeleton || max_layers < 1 || max_layers > 64) return GK_OZZ_ERR_ARG;
  const int joints = skeleton->skeleton.num_joints();
  const int soa = skeleton->skeleton.num_soa_joints();

  // One aligned block: the instance, then each array, every one 16-byte aligned.
  size_t at = AlignUp(sizeof(gk_ozz_instance));
  const size_t contexts_off = at;
  at += AlignUp(sizeof(SamplingJob::Context) * max_layers);
  const size_t poses_off = at;
  at += AlignUp(sizeof(SoaTransform) * soa * max_layers);
  const size_t blended_off = at;
  at += AlignUp(sizeof(SoaTransform) * soa);
  const size_t model_simd_off = at;
  at += AlignUp(sizeof(Float4x4) * joints);
  const size_t layers_off = at;
  at += AlignUp(sizeof(BlendingJob::Layer) * max_layers);
  const size_t additive_off = at;
  at += AlignUp(sizeof(BlendingJob::Layer) * max_layers);
  const size_t model_off = at;
  at += AlignUp(sizeof(float) * 16 * joints);

  char* block = reinterpret_cast<char*>(ozz::memory::default_allocator()->Allocate(at, 16));
  if (!block) return GK_OZZ_ERR_OOM;
  std::memset(block, 0, at);
  gk_ozz_instance* inst = new (block) gk_ozz_instance();
  inst->skeleton = &skeleton->skeleton;
  inst->max_layers = max_layers;
  inst->num_joints = joints;
  inst->num_soa = soa;
  inst->block = block;
  inst->contexts = reinterpret_cast<SamplingJob::Context*>(block + contexts_off);
  inst->poses = reinterpret_cast<SoaTransform*>(block + poses_off);
  inst->blended = reinterpret_cast<SoaTransform*>(block + blended_off);
  inst->model_simd = reinterpret_cast<Float4x4*>(block + model_simd_off);
  inst->layers = reinterpret_cast<BlendingJob::Layer*>(block + layers_off);
  inst->additive = reinterpret_cast<BlendingJob::Layer*>(block + additive_off);
  inst->model = reinterpret_cast<float*>(block + model_off);
  for (int k = 0; k < max_layers; ++k) new (&inst->contexts[k]) SamplingJob::Context(joints);
  for (int k = 0; k < soa * max_layers; ++k) new (&inst->poses[k]) SoaTransform();
  for (int k = 0; k < soa; ++k) new (&inst->blended[k]) SoaTransform();
  for (int k = 0; k < joints; ++k) new (&inst->model_simd[k]) Float4x4();
  for (int k = 0; k < max_layers; ++k) {
    new (&inst->layers[k]) BlendingJob::Layer();
    new (&inst->additive[k]) BlendingJob::Layer();
  }
  *out = inst;
  return GK_OZZ_OK;
}

void gk_ozz_instance_free(gk_ozz_instance* inst) {
  if (!inst) return;
  for (int k = 0; k < inst->max_layers; ++k) inst->contexts[k].~Context();
  void* block = inst->block;
  ozz::memory::default_allocator()->Deallocate(block);
}

int gk_ozz_instance_evaluate(gk_ozz_instance* inst, const gk_ozz_layer* layers, int count, float threshold) {
  if (!inst || count < 0 || count > inst->max_layers || (count > 0 && !layers) || !(threshold > 0.f)) return GK_OZZ_ERR_ARG;
  const int soa = inst->num_soa;
  int n_blend = 0;
  int n_add = 0;
  for (int k = 0; k < count; ++k) {
    const gk_ozz_layer& l = layers[k];
    if (!l.animation || !(l.weight > 0.f)) continue;
    const Animation& anim = l.animation->animation;
    if (anim.num_tracks() != inst->num_joints) return GK_OZZ_ERR_ARG;
    SoaTransform* pose = inst->poses + static_cast<size_t>(k) * soa;
    SamplingJob sampling;
    sampling.animation = &anim;
    sampling.context = &inst->contexts[k];
    sampling.ratio = l.ratio;
    sampling.output = ozz::span<SoaTransform>(pose, static_cast<size_t>(soa));
    if (!sampling.Run()) return GK_OZZ_ERR_JOB;
    BlendingJob::Layer layer;
    layer.weight = l.weight;
    layer.transform = ozz::span<const SoaTransform>(pose, static_cast<size_t>(soa));
    if (l.additive) {
      inst->additive[n_add++] = layer;
    } else {
      inst->layers[n_blend++] = layer;
    }
  }
  BlendingJob blending;
  blending.threshold = threshold;
  blending.layers = ozz::span<const BlendingJob::Layer>(inst->layers, static_cast<size_t>(n_blend));
  blending.additive_layers = ozz::span<const BlendingJob::Layer>(inst->additive, static_cast<size_t>(n_add));
  blending.rest_pose = inst->skeleton->joint_rest_poses();
  blending.output = ozz::span<SoaTransform>(inst->blended, static_cast<size_t>(soa));
  if (!blending.Run()) return GK_OZZ_ERR_JOB;

  LocalToModelJob ltm;
  ltm.skeleton = inst->skeleton;
  ltm.input = ozz::span<const SoaTransform>(inst->blended, static_cast<size_t>(soa));
  ltm.output = ozz::span<Float4x4>(inst->model_simd, static_cast<size_t>(inst->num_joints));
  if (!ltm.Run()) return GK_OZZ_ERR_JOB;
  for (int j = 0; j < inst->num_joints; ++j) {
    for (int c = 0; c < 4; ++c) ozz::math::StorePtrU(inst->model_simd[j].cols[c], inst->model + j * 16 + c * 4);
  }
  return GK_OZZ_OK;
}

const float* gk_ozz_instance_model(const gk_ozz_instance* inst) { return inst ? inst->model : nullptr; }

}  // extern "C"
