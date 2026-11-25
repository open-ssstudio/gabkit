//! Build recipes for the G3 third-party libraries (docs/3d.md "Libraries"). Each returns a static library for the
//! given target. cgltf, meshoptimizer and bc7enc_rdo are bake-time only (used by tools/asset-bake; never linked into
//! a game); ozz-animation is the G3-2 runtime library, pinned and proven to build here but not wired in yet.
//!
//! Float contract: `-ffp-contract=off` keeps FMA fusion from changing baked bytes between machines.

const std = @import("std");
const Build = std.Build;

const fp_flags = [_][]const u8{ "-ffp-contract=off", "-fno-math-errno" };

fn module(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, cpp: bool) *Build.Module {
    return b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = if (cpp) true else null });
}

pub fn cgltf(b: *Build, dep: *Build.Dependency, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Build.Step.Compile {
    const mod = module(b, target, optimize, false);
    mod.addIncludePath(dep.path("."));
    mod.addCSourceFile(.{ .file = b.path("tools/3d-libs/cgltf_impl.c"), .flags = &fp_flags });
    return b.addLibrary(.{ .linkage = .static, .name = "cgltf", .root_module = mod });
}

pub fn meshoptimizer(b: *Build, dep: *Build.Dependency, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Build.Step.Compile {
    const mod = module(b, target, optimize, true);
    mod.addCSourceFiles(.{
        .root = dep.path("src"),
        .files = &.{
            "allocator.cpp",    "clusterizer.cpp",  "indexanalyzer.cpp",     "indexcodec.cpp", "indexgenerator.cpp", "meshletcodec.cpp",
            "meshletutils.cpp", "opacitymap.cpp",   "overdrawoptimizer.cpp", "partition.cpp",  "quantization.cpp",   "rasterizer.cpp",
            "remesher.cpp",     "simplifier.cpp",   "spatialorder.cpp",      "stripifier.cpp", "tangentspace.cpp",   "vcacheoptimizer.cpp",
            "vertexcodec.cpp",  "vertexfilter.cpp", "vfetchoptimizer.cpp",
        },
        .flags = &fp_flags,
    });
    return b.addLibrary(.{ .linkage = .static, .name = "meshoptimizer", .root_module = mod });
}

/// The CPU encoder only: the optional ISPC `bc7e.ispc` fast path is left out (it needs the ISPC compiler).
pub fn bc7enc(b: *Build, dep: *Build.Dependency, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Build.Step.Compile {
    const mod = module(b, target, optimize, true);
    mod.addCSourceFiles(.{
        .root = dep.path("."),
        .files = &.{ "bc7enc.cpp", "bc7decomp.cpp", "rgbcx.cpp", "ert.cpp", "utils.cpp", "rdo_bc_encoder.cpp", "lodepng.cpp" },
        .flags = &fp_flags,
    });
    return b.addLibrary(.{ .linkage = .static, .name = "bc7enc_rdo", .root_module = mod });
}

/// ozz_base, the runtime (sampling, blending, local-to-model, IK) and the offline builders. SSE on x86, the scalar
/// reference elsewhere (ozz has no NEON path).
pub fn ozz(b: *Build, dep: *Build.Dependency, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Build.Step.Compile {
    const mod = module(b, target, optimize, true);
    mod.addIncludePath(dep.path("include"));
    mod.addIncludePath(dep.path("src"));
    mod.addCSourceFiles(.{
        .root = dep.path("src"),
        .files = &.{
            "base/containers/string_archive.cc",         "base/encode/group_varint.cc",                     "base/io/archive.cc",                         "base/io/stream.cc",
            "base/log.cc",                               "base/maths/box.cc",                               "base/maths/math_archive.cc",                 "base/maths/simd_math_archive.cc",
            "base/maths/simd_math.cc",                   "base/maths/soa_math_archive.cc",                  "base/memory/allocator.cc",                   "base/platform.cc",
            "animation/runtime/animation.cc",            "animation/runtime/animation_utils.cc",            "animation/runtime/blending_job.cc",          "animation/runtime/ik_aim_job.cc",
            "animation/runtime/ik_two_bone_job.cc",      "animation/runtime/local_to_model_job.cc",         "animation/runtime/motion_blending_job.cc",   "animation/runtime/sampling_job.cc",
            "animation/runtime/skeleton.cc",             "animation/runtime/skeleton_utils.cc",             "animation/runtime/track.cc",                 "animation/runtime/track_sampling_job.cc",
            "animation/runtime/track_triggering_job.cc", "animation/offline/additive_animation_builder.cc", "animation/offline/animation_builder.cc",     "animation/offline/animation_optimizer.cc",
            "animation/offline/motion_extractor.cc",     "animation/offline/raw_animation.cc",              "animation/offline/raw_animation_archive.cc", "animation/offline/raw_animation_utils.cc",
            "animation/offline/raw_skeleton.cc",         "animation/offline/raw_skeleton_archive.cc",       "animation/offline/raw_track.cc",             "animation/offline/raw_track_utils.cc",
            "animation/offline/skeleton_builder.cc",     "animation/offline/track_builder.cc",              "animation/offline/track_optimizer.cc",
        },
        .flags = &(fp_flags ++ [_][]const u8{"-std=c++17"}),
    });
    return b.addLibrary(.{ .linkage = .static, .name = "ozz", .root_module = mod });
}
