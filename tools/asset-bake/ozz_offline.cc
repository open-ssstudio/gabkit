// Offline wrapper over ozz builders (see ozz_offline.h). No exceptions, no RTTI.

#include "ozz_offline.h"

#include <cmath>
#include <cstdlib>
#include <cstring>

#include "ozz/animation/offline/additive_animation_builder.h"
#include "ozz/animation/offline/animation_builder.h"
#include "ozz/animation/offline/animation_optimizer.h"
#include "ozz/animation/offline/raw_animation.h"
#include "ozz/animation/offline/raw_skeleton.h"
#include "ozz/animation/offline/skeleton_builder.h"
#include "ozz/animation/runtime/animation.h"
#include "ozz/animation/runtime/local_to_model_job.h"
#include "ozz/animation/runtime/sampling_job.h"
#include "ozz/base/maths/simd_math.h"
#include "ozz/base/maths/soa_transform.h"
#include "ozz/animation/runtime/skeleton.h"
#include "ozz/base/io/archive.h"
#include "ozz/base/io/stream.h"
#include "ozz/base/maths/quaternion.h"

using namespace ozz::animation;
using namespace ozz::animation::offline;

namespace {

template <typename T>
int Serialize(const T& object, uint8_t** out_bytes, size_t* out_len) {
  ozz::io::MemoryStream stream;
  {
    ozz::io::OArchive archive(&stream, ozz::kLittleEndian);
    archive << object;
  }
  const size_t len = static_cast<size_t>(stream.Size());
  uint8_t* bytes = static_cast<uint8_t*>(std::malloc(len ? len : 1));
  if (!bytes) return GK_OZZO_ERR_OOM;
  stream.Seek(0, ozz::io::Stream::kSet);
  if (stream.Read(bytes, len) != len) {
    std::free(bytes);
    return GK_OZZO_ERR_BUILD;
  }
  *out_bytes = bytes;
  *out_len = len;
  return GK_OZZO_OK;
}

bool Finite(const float* p, size_t n) {
  for (size_t i = 0; i < n; ++i)
    if (!std::isfinite(p[i])) return false;
  return true;
}

ozz::math::Quaternion MakeQuat(const float* q) {
  const float len = std::sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
  const float inv = len > 0.f ? 1.f / len : 0.f;
  if (inv == 0.f) return ozz::math::Quaternion::identity();
  return ozz::math::Quaternion(q[0] * inv, q[1] * inv, q[2] * inv, q[3] * inv);
}

// Adds joint `i` and, recursively, its children (input order) to `joint`; records ozz's depth-first index.
struct Tree {
  int n;
  const int32_t* parent;
  const char* const* names;
  const float* trs;
  int32_t* map;
  int counter = 0;
};

void Fill(Tree& t, int i, RawSkeleton::Joint& joint) {
  joint.name = t.names[i];
  const float* v = t.trs + i * 10;
  joint.transform.translation = ozz::math::Float3(v[0], v[1], v[2]);
  joint.transform.rotation = MakeQuat(v + 3);
  joint.transform.scale = ozz::math::Float3(v[7], v[8], v[9]);
  t.map[i] = t.counter++;
  int children = 0;
  for (int c = i + 1; c < t.n; ++c)
    if (t.parent[c] == i) ++children;
  joint.children.resize(static_cast<size_t>(children));
  int k = 0;
  for (int c = i + 1; c < t.n; ++c)
    if (t.parent[c] == i) Fill(t, c, joint.children[static_cast<size_t>(k++)]);
}

}  // namespace

extern "C" {

void gk_ozzo_free(void* p) { std::free(p); }

int gk_ozzo_skeleton_build(int n, const int32_t* parent, const char* const* names, const float* trs, uint8_t** out_bytes,
                           size_t* out_len, int32_t* out_map) {
  if (n < 1 || n > Skeleton::kMaxJoints || !parent || !names || !trs || !out_bytes || !out_len || !out_map) return GK_OZZO_ERR_ARG;
  if (!Finite(trs, static_cast<size_t>(n) * 10)) return GK_OZZO_ERR_ARG;
  int roots = 0;
  for (int i = 0; i < n; ++i) {
    if (parent[i] >= i || parent[i] < -1 || !names[i]) return GK_OZZO_ERR_ARG;
    if (parent[i] < 0) ++roots;
  }
  RawSkeleton raw;
  raw.roots.resize(static_cast<size_t>(roots));
  Tree tree{n, parent, names, trs, out_map};
  int k = 0;
  for (int i = 0; i < n; ++i)
    if (parent[i] < 0) Fill(tree, i, raw.roots[static_cast<size_t>(k++)]);
  if (!raw.Validate()) return GK_OZZO_ERR_BUILD;
  SkeletonBuilder builder;
  ozz::unique_ptr<Skeleton> skeleton = builder(raw);
  if (!skeleton) return GK_OZZO_ERR_BUILD;
  // The order we recorded must be ozz's: compare every name.
  for (int i = 0; i < n; ++i) {
    if (std::strcmp(skeleton->joint_names()[out_map[i]], names[i]) != 0) return GK_OZZO_ERR_BUILD;
  }
  return Serialize(*skeleton, out_bytes, out_len);
}

int gk_ozzo_animation_build(const uint8_t* skeleton_bytes, size_t skeleton_len, const char* name, float duration, const gk_ozzo_track* tracks,
                            int num_tracks, const gk_ozzo_options* options, uint8_t** out_bytes, size_t* out_len) {
  if (!skeleton_bytes || !tracks || !options || !out_bytes || !out_len || !(duration > 0.f) || !std::isfinite(duration)) return GK_OZZO_ERR_ARG;
  Skeleton skeleton;
  {
    ozz::io::MemoryStream stream;
    if (stream.Write(skeleton_bytes, skeleton_len) != skeleton_len) return GK_OZZO_ERR_OOM;
    stream.Seek(0, ozz::io::Stream::kSet);
    ozz::io::IArchive archive(&stream);
    if (!archive.TestTag<Skeleton>()) return GK_OZZO_ERR_ARG;
    archive >> skeleton;
  }
  if (num_tracks != skeleton.num_joints()) return GK_OZZO_ERR_ARG;

  RawAnimation raw;
  raw.name = name ? name : "";
  raw.duration = duration;
  raw.tracks.resize(static_cast<size_t>(num_tracks));
  for (int j = 0; j < num_tracks; ++j) {
    const gk_ozzo_track& t = tracks[j];
    RawAnimation::JointTrack& out = raw.tracks[static_cast<size_t>(j)];
    if ((t.nt && (!t.tt || !t.tv)) || (t.nr && (!t.rt || !t.rv)) || (t.ns && (!t.st || !t.sv))) return GK_OZZO_ERR_ARG;
    if (!Finite(t.tt, t.nt) || !Finite(t.tv, size_t(t.nt) * 3) || !Finite(t.rt, t.nr) || !Finite(t.rv, size_t(t.nr) * 4) ||
        !Finite(t.st, t.ns) || !Finite(t.sv, size_t(t.ns) * 3))
      return GK_OZZO_ERR_ARG;
    out.translations.resize(t.nt);
    for (uint32_t k = 0; k < t.nt; ++k) out.translations[k] = {t.tt[k], ozz::math::Float3(t.tv[k * 3], t.tv[k * 3 + 1], t.tv[k * 3 + 2])};
    out.rotations.resize(t.nr);
    for (uint32_t k = 0; k < t.nr; ++k) out.rotations[k] = {t.rt[k], MakeQuat(t.rv + k * 4)};
    out.scales.resize(t.ns);
    for (uint32_t k = 0; k < t.ns; ++k) out.scales[k] = {t.st[k], ozz::math::Float3(t.sv[k * 3], t.sv[k * 3 + 1], t.sv[k * 3 + 2])};
  }
  if (!raw.Validate()) return GK_OZZO_ERR_ARG;

  RawAnimation current;
  if (options->additive) {
    AdditiveAnimationBuilder additive;
    if (!additive(raw, &current)) return GK_OZZO_ERR_BUILD;
  } else {
    current = raw;
  }
  RawAnimation optimized;
  if (options->optimize) {
    AnimationOptimizer optimizer;
    optimizer.setting = AnimationOptimizer::Setting(options->tolerance, options->distance);
    if (!optimizer(current, skeleton, &optimized)) return GK_OZZO_ERR_BUILD;
  } else {
    optimized = current;
  }
  AnimationBuilder builder;
  ozz::unique_ptr<Animation> animation = builder(optimized);
  if (!animation) return GK_OZZO_ERR_BUILD;
  return Serialize(*animation, out_bytes, out_len);
}

int gk_ozzo_sample_model(const uint8_t* skeleton_bytes, size_t skeleton_len, const uint8_t* animation_bytes, size_t animation_len, float ratio,
                         float* out_model, int out_capacity_joints, int* out_joints) {
  if (!skeleton_bytes || !animation_bytes || !out_model || !out_joints) return GK_OZZO_ERR_ARG;
  Skeleton skeleton;
  Animation animation;
  {
    ozz::io::MemoryStream stream;
    if (stream.Write(skeleton_bytes, skeleton_len) != skeleton_len) return GK_OZZO_ERR_OOM;
    stream.Seek(0, ozz::io::Stream::kSet);
    ozz::io::IArchive archive(&stream);
    if (!archive.TestTag<Skeleton>()) return GK_OZZO_ERR_ARG;
    archive >> skeleton;
  }
  {
    ozz::io::MemoryStream stream;
    if (stream.Write(animation_bytes, animation_len) != animation_len) return GK_OZZO_ERR_OOM;
    stream.Seek(0, ozz::io::Stream::kSet);
    ozz::io::IArchive archive(&stream);
    if (!archive.TestTag<Animation>()) return GK_OZZO_ERR_ARG;
    archive >> animation;
  }
  const int joints = skeleton.num_joints();
  if (joints <= 0 || joints > out_capacity_joints || animation.num_tracks() != joints) return GK_OZZO_ERR_ARG;
  SamplingJob::Context context(joints);
  ozz::vector<ozz::math::SoaTransform> local(static_cast<size_t>(skeleton.num_soa_joints()));
  SamplingJob sampling;
  sampling.animation = &animation;
  sampling.context = &context;
  sampling.ratio = ratio;
  sampling.output = ozz::make_span(local);
  if (!sampling.Run()) return GK_OZZO_ERR_BUILD;
  ozz::vector<ozz::math::Float4x4> model(static_cast<size_t>(joints));
  LocalToModelJob ltm;
  ltm.skeleton = &skeleton;
  ltm.input = ozz::make_span(local);
  ltm.output = ozz::make_span(model);
  if (!ltm.Run()) return GK_OZZO_ERR_BUILD;
  for (int j = 0; j < joints; ++j)
    for (int c = 0; c < 4; ++c) ozz::math::StorePtrU(model[static_cast<size_t>(j)].cols[c], out_model + j * 16 + c * 4);
  *out_joints = joints;
  return GK_OZZO_OK;
}

}  // extern "C"
