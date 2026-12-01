#include "gk_efk.h"
#include "renderer.h"

#include <Effekseer.h>
#include <Effekseer/Effekseer.EffectNode.h>
#include <Effekseer/Effekseer.InstanceGlobal.h>

#include <algorithm>
#include <cassert>
#include <cstring>
#include <new>
#include <string>
#include <type_traits>
#include <vector>

// Local patch to the vendored Effekseer (third_party/effekseer/README.md, "Local patches"): every play allocates this
// vector, and on CustomAllocator it goes through the pooled hooks instead of global new (GKIT-55). An update that
// drops the patch fails here.
static_assert(std::is_same_v<decltype(Effekseer::InstanceGlobal::RenderedInstanceContainers),
                             Effekseer::CustomVector<Effekseer::InstanceContainer*>>,
              "reapply the InstanceGlobal patch from third_party/effekseer/README.md");

namespace {

using namespace Effekseer;

constexpr uint32_t kDefaultAlignment = 16;
constexpr uint32_t kAlignedAlignment = 32;

// Effekseer keeps one process-wide allocator: the first holder (a manager or a loaded effect) installs ours and the
// last one restores what was there, so hook-allocated memory is never freed after the hooks are reset.
struct AllocatorState {
    gk_efk_allocator hooks{};
    MallocFunc malloc_saved;
    FreeFunc free_saved;
    AlignedMallocFunc aligned_malloc_saved;
    AlignedFreeFunc aligned_free_saved;
    int holders = 0;
} g_allocator;

// A later manager must agree with the allocator in force (or the absence of one).
bool acquire_allocator(const gk_efk_allocator* a) {
    auto& g = g_allocator;
    if (g.holders > 0) {
        const bool same = a == nullptr ? g.hooks.alloc == nullptr
                                       : a->user == g.hooks.user && a->alloc == g.hooks.alloc && a->free == g.hooks.free;
        if (!same) return false;
    } else if (a != nullptr) {
        g.hooks = *a;
        g.malloc_saved = GetMallocFunc();
        g.free_saved = GetFreeFunc();
        g.aligned_malloc_saved = GetAlignedMallocFunc();
        g.aligned_free_saved = GetAlignedFreeFunc();
        const gk_efk_allocator hooks = *a;
        SetMallocFunc([hooks](uint32_t n) { return hooks.alloc(hooks.user, n, kDefaultAlignment); });
        SetFreeFunc([hooks](void* p, uint32_t n) { hooks.free(hooks.user, p, n, kDefaultAlignment); });
        // Effekseer asks for 16 or 32 byte alignment and does not pass it back to the free hook, so aligned
        // blocks are always 32-aligned: the host sees the same alignment in alloc and free.
        SetAlignedMallocFunc([hooks](uint32_t n, uint32_t align) {
            assert(align <= kAlignedAlignment);
            return hooks.alloc(hooks.user, n, kAlignedAlignment);
        });
        SetAlignedFreeFunc([hooks](void* p, uint32_t n) { hooks.free(hooks.user, p, n, kAlignedAlignment); });
    }
    ++g.holders;
    return true;
}

// An effect keeps the hooks in force until it is released, whatever order its manager and it are destroyed in.
void retain_allocator() { ++g_allocator.holders; }

void release_allocator() {
    auto& g = g_allocator;
    if (--g.holders > 0 || g.hooks.alloc == nullptr) return;
    SetMallocFunc(g.malloc_saved);
    SetFreeFunc(g.free_saved);
    SetAlignedMallocFunc(g.aligned_malloc_saved);
    SetAlignedFreeFunc(g.aligned_free_saved);
    g.hooks = {};
}

std::string to_utf8(const char16_t* s) {
    std::string out;
    for (; *s; ++s) {
        uint32_t c = *s;
        if (c >= 0xD800 && c < 0xDC00 && s[1] >= 0xDC00 && s[1] < 0xE000) {
            c = 0x10000 + ((c - 0xD800) << 10) + (*++s - 0xDC00);
        }
        if (c < 0x80) {
            out += static_cast<char>(c);
        } else if (c < 0x800) {
            out += static_cast<char>(0xC0 | (c >> 6));
            out += static_cast<char>(0x80 | (c & 0x3F));
        } else if (c < 0x10000) {
            out += static_cast<char>(0xE0 | (c >> 12));
            out += static_cast<char>(0x80 | ((c >> 6) & 0x3F));
            out += static_cast<char>(0x80 | (c & 0x3F));
        } else {
            out += static_cast<char>(0xF0 | (c >> 18));
            out += static_cast<char>(0x80 | ((c >> 12) & 0x3F));
            out += static_cast<char>(0x80 | ((c >> 6) & 0x3F));
            out += static_cast<char>(0x80 | (c & 0x3F));
        }
    }
    return out;
}

// Malformed UTF-8 becomes U+FFFD; the result is only used as a base path prefix.
std::u16string to_utf16(const char* s) {
    std::u16string out;
    while (*s) {
        auto b = static_cast<uint8_t>(*s);
        int extra = b < 0x80 ? 0 : (b >> 5) == 6 ? 1 : (b >> 4) == 14 ? 2 : (b >> 3) == 30 ? 3 : -1;
        uint32_t c = extra == 0 ? b : extra == 1 ? b & 0x1F : extra == 2 ? b & 0x0F : b & 0x07;
        ++s;
        for (int i = 0; i < extra; ++i, ++s) {
            if ((static_cast<uint8_t>(*s) & 0xC0) != 0x80) {
                extra = -1;
                break;
            }
            c = (c << 6) | (static_cast<uint8_t>(*s) & 0x3F);
        }
        if (extra < 0 || c > 0x10FFFF || (c >= 0xD800 && c < 0xE000)) c = 0xFFFD;
        if (c >= 0x10000) {
            c -= 0x10000;
            out += static_cast<char16_t>(0xD800 + (c >> 10));
            out += static_cast<char16_t>(0xDC00 + (c & 0x3FF));
        } else {
            out += static_cast<char16_t>(c);
        }
    }
    return out;
}

class MemoryReader final : public FileReader {
public:
    explicit MemoryReader(std::vector<uint8_t> bytes) : bytes_(std::move(bytes)) {}
    size_t Read(void* buffer, size_t size) override {
        size = std::min(size, bytes_.size() - pos_);
        std::memcpy(buffer, bytes_.data() + pos_, size);
        pos_ += size;
        return size;
    }
    void Seek(int position) override { pos_ = std::min(static_cast<size_t>(std::max(position, 0)), bytes_.size()); }
    int GetPosition() const override { return static_cast<int>(pos_); }
    size_t GetLength() const override { return bytes_.size(); }

private:
    std::vector<uint8_t> bytes_;
    size_t pos_ = 0;
};

// Serves Effekseer's dependent-file requests from the loader passed to the current gk_efk_effect_load.
class CallbackFile final : public FileInterface {
public:
    const gk_efk_file_loader* current = nullptr;

    bool read(const char16_t* path, std::vector<uint8_t>& out) const {
        if (current == nullptr || current->read == nullptr) return false;
        const void* data = nullptr;
        size_t size = 0;
        if (!current->read(current->user, to_utf8(path).c_str(), &data, &size)) return false;
        out.assign(static_cast<const uint8_t*>(data), static_cast<const uint8_t*>(data) + size);
        return true;
    }
    FileReaderRef OpenRead(const char16_t* path) override {
        std::vector<uint8_t> bytes;
        if (!read(path, bytes)) return nullptr;
        return MakeRefPtr<MemoryReader>(std::move(bytes));
    }
    FileWriterRef OpenWrite(const char16_t*) override { return nullptr; }
};

// Parses the model on the CPU only; GPU buffers are the renderer's job.
class CallbackModelLoader final : public ModelLoader {
public:
    explicit CallbackModelLoader(RefPtr<CallbackFile> file) : file_(std::move(file)) {}
    ModelRef Load(const char16_t* path) override {
        std::vector<uint8_t> bytes;
        if (!file_->read(path, bytes)) return nullptr;
        return Load(bytes.data(), static_cast<int32_t>(bytes.size()));
    }
    ModelRef Load(const void* data, int32_t size) override { return MakeRefPtr<Model>(data, size); }

private:
    RefPtr<CallbackFile> file_;
};

// Reads the image through the effect's file loader and hands it to the host to decode and upload.
class CallbackTextureLoader final : public TextureLoader {
public:
    CallbackTextureLoader(RefPtr<CallbackFile> file, const gk_efk_gpu& gpu) : file_(std::move(file)), gpu_(gpu) {}
    TextureRef Load(const char16_t* path, TextureType) override {
        std::vector<uint8_t> bytes;
        if (gpu_.texture_create == nullptr || !file_->read(path, bytes)) return nullptr;
        const bool mipmaps = TextureLoaderHelper::GetIsMipmapEnabled(path);
        int32_t width = 0, height = 0;
        void* handle = gpu_.texture_create(gpu_.create_user, bytes.data(), bytes.size(), mipmaps, &width, &height);
        if (handle == nullptr) return nullptr;
        auto backend = MakeRefPtr<gk_efk::Texture>(GK_EFK_TEXTURE_IMAGE, gpu_, handle, width, height, mipmaps);
        auto texture = MakeRefPtr<Texture>();
        texture->SetBackend(backend);
        return texture;
    }
    void Unload(TextureRef) override {} // the host texture goes with the last reference

private:
    RefPtr<CallbackFile> file_;
    gk_efk_gpu gpu_;
};

// GPU particle nodes only keep their parameters when a factory exists. This one lets the feature check see them; the
// emitters never run because no GPU particle system is installed.
class StubGpuResource final : public GpuParticles::Resource {
public:
    explicit StubGpuResource(const GpuParticles::ParamSet& params) : params_(params) {}
    const GpuParticles::ParamSet& GetParamSet() const override { return params_; }

private:
    GpuParticles::ParamSet params_;
};

class StubGpuFactory final : public GpuParticleFactory {
public:
    GpuParticles::ResourceRef CreateResource(const GpuParticles::ParamSet& params, const Effect*) override {
        return MakeRefPtr<StubGpuResource>(params);
    }
};

// `gpu_particles`: the manager can run GPU particle nodes, so they are not reported.
uint32_t find_unsupported(Effect* effect, bool gpu_particles) {
    uint32_t flags = 0;
    auto* root = static_cast<EffectNodeImplemented*>(effect->GetRoot());
    if (root != nullptr) {
        root->Traverse([&](EffectNodeImplemented* node) {
            if (!node->IsRendered) return true;
            const auto type = node->GetType();
            if (type == EffectNodeType::Sprite || type == EffectNodeType::Ribbon || type == EffectNodeType::Ring ||
                type == EffectNodeType::Model || type == EffectNodeType::Track) {
                const auto basic = node->GetBasicRenderParameter();
                if (basic.MaterialType == RendererMaterialType::BackDistortion || basic.Distortion) flags |= GK_EFK_UNSUPPORTED_DISTORTION;
                if (basic.MaterialType == RendererMaterialType::File) flags |= GK_EFK_UNSUPPORTED_MATERIAL;
                if (basic.SoftParticleDistanceFar != 0.0f || basic.SoftParticleDistanceNear != 0.0f || basic.SoftParticleDistanceNearOffset != 0.0f)
                    flags |= GK_EFK_UNSUPPORTED_SOFT_PARTICLES;
            }
            if (node->GpuParticlesResource != nullptr && !gpu_particles) flags |= GK_EFK_UNSUPPORTED_GPU_PARTICLES;
            return true;
        });
    }
    if (effect->GetWaveCount() > 0) flags |= GK_EFK_UNSUPPORTED_SOUND;
    return flags;
}

// The soft particle distances in world units on every rendered node. The renderer multiplies them by the effect's magnification
// again: divide it out.
void apply_soft_distance(Effect* effect, const float (&distance)[3]) {
    auto* root = static_cast<EffectNodeImplemented*>(effect->GetRoot());
    if (root == nullptr) return;
    const float magnification = effect->GetMaginification();
    const float scale = magnification > 0.0f ? 1.0f / magnification : 1.0f;
    root->Traverse([&](EffectNodeImplemented* node) {
        const auto type = node->GetType();
        if (type == EffectNodeType::Sprite || type == EffectNodeType::Ribbon || type == EffectNodeType::Ring ||
            type == EffectNodeType::Model || type == EffectNodeType::Track) {
            auto& basic = node->RendererCommon.BasicParameter;
            basic.SoftParticleDistanceFar = distance[0] * scale;
            basic.SoftParticleDistanceNear = distance[1] * scale;
            basic.SoftParticleDistanceNearOffset = distance[2] * scale;
        }
        return true;
    });
}

} // namespace

struct gk_efk_manager {
    ManagerRef manager;
    RefPtr<CallbackFile> file;
    gk_efk::Renderer* renderer = nullptr;
    bool gpu_particles = false;
    // Updates since the last gk_efk_record_compute, each one a compute step to run. Capped at 4: a host that does not
    // call compute every frame (a stalled or skipped frame) drops the older steps and its particles lag, rather than
    // simulating an unbounded burst in one frame.
    int compute_pending = 0;
    Matrix44 view;
    Matrix44 projection;
    bool soft_particles = false;
    // The manager's random stream (each Play without a default seed draws one value from it): kept here, not in the generator's closure, so a
    // host can save and restore it around work that plays effects aside (gk_efk_rand_state).
    uint32_t rand_state = 0x9E3779B9u;
};

struct gk_efk_effect {
    EffectRef effect;
    uint32_t unsupported = 0;
    std::string name;
    // Identity only, for the play assert: the manager may be gone, so never dereference it.
    const gk_efk_manager* owner;
    // The last gk_efk_effect_set_soft_distance, applied again after a reload (which restores the file's own distances).
    bool soft_set = false;
    float soft[3] = {0.0f, 0.0f, 0.0f};
};

extern "C" {

gk_efk_manager* gk_efk_manager_create(const gk_efk_options* options) GK_EFK_NOEXCEPT {
    if (options == nullptr || options->max_instances <= 0) return nullptr;
    const gk_efk_allocator* a = options->allocator;
    if (a != nullptr && (a->alloc == nullptr || a->free == nullptr)) return nullptr;
    if (!acquire_allocator(a)) return nullptr;

    gk_efk_manager* m = nullptr;
    try {
        m = new gk_efk_manager();
        m->manager = Manager::Create(options->max_instances);
        m->file = MakeRefPtr<CallbackFile>();
        m->manager->SetModelLoader(MakeRefPtr<CallbackModelLoader>(m->file));
        m->manager->SetCurveLoader(MakeRefPtr<CurveLoader>(m->file));
        m->manager->GetSetting()->SetGpuParticleFactory(MakeRefPtr<StubGpuFactory>());
        if (options->gpu != nullptr) {
            m->renderer = gk_efk::renderer_create(m->manager.Get(), *options->gpu);
            if (m->renderer == nullptr) throw std::bad_alloc();
            m->manager->SetTextureLoader(MakeRefPtr<CallbackTextureLoader>(m->file, *options->gpu));
            m->gpu_particles = gk_efk::renderer_has_gpu_particles(m->renderer);
        }
        // A per-manager generator keeps effect playback reproducible and independent of the C library's rand().
        m->manager->SetRandFunc([m]() {
            uint32_t& state = m->rand_state;
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            return static_cast<int>(state >> 1);
        });
        m->view.Indentity();
        m->projection.Indentity();
    } catch (...) { // nothing may cross extern "C"
        if (m != nullptr) gk_efk::renderer_destroy(m->renderer);
        delete m;
        m = nullptr;
    }
    if (m == nullptr || m->manager == nullptr) {
        delete m;
        release_allocator();
        return nullptr;
    }
    return m;
}

void gk_efk_manager_destroy(gk_efk_manager* m) GK_EFK_NOEXCEPT {
    if (m == nullptr) return;
    m->manager->StopAllEffects();
    // The sub-renderers hold raw pointers to the renderer: drop the manager first.
    m->manager.Reset();
    gk_efk::renderer_destroy(m->renderer);
    delete m;
    release_allocator();
}

gk_efk_status gk_efk_effect_load(gk_efk_manager* m, const void* data, size_t size, float magnification,
                                 const char* base_path, const gk_efk_file_loader* loader, gk_efk_effect** out) GK_EFK_NOEXCEPT {
    if (out != nullptr) *out = nullptr;
    if (m == nullptr || data == nullptr || out == nullptr || size == 0 || size > INT32_MAX) return GK_EFK_INVALID_ARGUMENT;
    std::u16string base;
    if (base_path != nullptr) base = to_utf16(base_path);
    gk_efk_effect* e = nullptr;
    m->file->current = loader;
    try {
        EffectRef effect = Effect::Create(m->manager, data, static_cast<int32_t>(size), magnification,
                                          base_path != nullptr ? base.c_str() : nullptr);
        m->file->current = nullptr;
        if (effect == nullptr) return GK_EFK_BAD_EFFECT;
        e = new gk_efk_effect{std::move(effect), 0, {}, m};
        e->unsupported = find_unsupported(e->effect.Get(), m->gpu_particles);
        e->name = to_utf8(e->effect->GetName());
    } catch (const std::bad_alloc&) {
        m->file->current = nullptr;
        return GK_EFK_OUT_OF_MEMORY;
    } catch (...) {
        m->file->current = nullptr;
        return GK_EFK_BAD_EFFECT;
    }
    retain_allocator();
    *out = e;
    return GK_EFK_OK;
}

gk_efk_status gk_efk_effect_reload(gk_efk_manager* m, gk_efk_effect* e, const void* data, size_t size,
                                   const gk_efk_file_loader* loader) GK_EFK_NOEXCEPT {
    if (m == nullptr || e == nullptr || data == nullptr || size == 0 || size > INT32_MAX) return GK_EFK_INVALID_ARGUMENT;
    try {
        // Parse once without dependent files so a half-written or broken blob cannot wipe the live effect.
        m->file->current = nullptr;
        if (Effect::Create(m->manager, data, static_cast<int32_t>(size)) == nullptr) return GK_EFK_BAD_EFFECT;
        m->file->current = loader;
        ManagerRef managers[1] = {m->manager};
        const bool ok = e->effect->Reload(managers, 1, data, static_cast<int32_t>(size));
        m->file->current = nullptr;
        if (!ok) return GK_EFK_BAD_EFFECT;
        if (e->soft_set) apply_soft_distance(e->effect.Get(), e->soft);
        e->unsupported = find_unsupported(e->effect.Get(), m->gpu_particles);
        e->name = to_utf8(e->effect->GetName());
        return GK_EFK_OK;
    } catch (const std::bad_alloc&) {
        m->file->current = nullptr;
        return GK_EFK_OUT_OF_MEMORY;
    } catch (...) {
        m->file->current = nullptr;
        return GK_EFK_BAD_EFFECT;
    }
}

uint32_t gk_efk_effect_unsupported(const gk_efk_effect* e) GK_EFK_NOEXCEPT { return e->unsupported; }

void gk_efk_effect_set_soft_distance(gk_efk_effect* e, float far_distance, float near_distance, float near_offset) GK_EFK_NOEXCEPT {
    e->soft_set = true;
    e->soft[0] = far_distance;
    e->soft[1] = near_distance;
    e->soft[2] = near_offset;
    apply_soft_distance(e->effect.Get(), e->soft);
    // The flag follows the distances (the manager's gpu_particles setting does not matter for it).
    e->unsupported = (e->unsupported & ~GK_EFK_UNSUPPORTED_SOFT_PARTICLES) | (find_unsupported(e->effect.Get(), true) & GK_EFK_UNSUPPORTED_SOFT_PARTICLES);
}
const char* gk_efk_effect_name(const gk_efk_effect* e) GK_EFK_NOEXCEPT { return e->name.c_str(); }

void gk_efk_effect_release(gk_efk_effect* e) GK_EFK_NOEXCEPT {
    if (e == nullptr) return;
    delete e;
    release_allocator();
}

gk_efk_handle gk_efk_play(gk_efk_manager* m, gk_efk_effect* e, float x, float y, float z) GK_EFK_NOEXCEPT {
    if (m == nullptr || e == nullptr) return GK_EFK_INVALID_HANDLE;
    assert(e->owner == m && "effect played on a manager it was not loaded from");
    try {
        return m->manager->Play(e->effect, x, y, z);
    } catch (const std::bad_alloc&) {
        return GK_EFK_INVALID_HANDLE;
    }
}

void gk_efk_stop(gk_efk_manager* m, gk_efk_handle h) GK_EFK_NOEXCEPT { m->manager->StopEffect(h); }
void gk_efk_stop_all(gk_efk_manager* m) GK_EFK_NOEXCEPT { m->manager->StopAllEffects(); }
bool gk_efk_exists(gk_efk_manager* m, gk_efk_handle h) GK_EFK_NOEXCEPT { return m->manager->Exists(h); }

void gk_efk_set_location(gk_efk_manager* m, gk_efk_handle h, float x, float y, float z) GK_EFK_NOEXCEPT {
    m->manager->SetLocation(h, x, y, z);
}
void gk_efk_set_rotation(gk_efk_manager* m, gk_efk_handle h, float x, float y, float z) GK_EFK_NOEXCEPT {
    m->manager->SetRotation(h, x, y, z);
}
void gk_efk_set_scale(gk_efk_manager* m, gk_efk_handle h, float x, float y, float z) GK_EFK_NOEXCEPT {
    m->manager->SetScale(h, x, y, z);
}
void gk_efk_set_speed(gk_efk_manager* m, gk_efk_handle h, float speed) GK_EFK_NOEXCEPT { m->manager->SetSpeed(h, speed); }
void gk_efk_set_paused(gk_efk_manager* m, gk_efk_handle h, bool paused) GK_EFK_NOEXCEPT { m->manager->SetPaused(h, paused); }
void gk_efk_set_layer(gk_efk_manager* m, gk_efk_handle h, int32_t layer) GK_EFK_NOEXCEPT { m->manager->SetLayer(h, layer); }
void gk_efk_set_shown(gk_efk_manager* m, gk_efk_handle h, bool shown) GK_EFK_NOEXCEPT { m->manager->SetShown(h, shown); }

void gk_efk_set_camera(gk_efk_manager* m, const float view[16], const float projection[16]) GK_EFK_NOEXCEPT {
    std::memcpy(m->view.Values, view, sizeof(m->view.Values));
    std::memcpy(m->projection.Values, projection, sizeof(m->projection.Values));
    m->soft_particles = false;
}

void gk_efk_set_soft_particles(gk_efk_manager* m, bool enabled) GK_EFK_NOEXCEPT { m->soft_particles = enabled; }

void gk_efk_matrix_orthographic_rh(float width, float height, float near_z, float far_z, float out[16]) GK_EFK_NOEXCEPT {
    Matrix44 m;
    m.OrthographicRH(width, height, near_z, far_z);
    std::memcpy(out, m.Values, sizeof(m.Values));
}

void gk_efk_matrix_look_at_rh(const float eye[3], const float at[3], const float up[3], float out[16]) GK_EFK_NOEXCEPT {
    Matrix44 m;
    m.LookAtRH(Vector3D(eye[0], eye[1], eye[2]), Vector3D(at[0], at[1], at[2]), Vector3D(up[0], up[1], up[2]));
    std::memcpy(out, m.Values, sizeof(m.Values));
}

void gk_efk_update(gk_efk_manager* m, float delta_seconds) GK_EFK_NOEXCEPT {
    m->manager->Update(static_cast<float>(static_cast<double>(delta_seconds) * 60.0));
    if (m->gpu_particles && m->compute_pending < 4) ++m->compute_pending;
}

int32_t gk_efk_instance_count(gk_efk_manager* m, gk_efk_handle h) GK_EFK_NOEXCEPT { return m->manager->GetInstanceCount(h); }
int32_t gk_efk_total_instance_count(gk_efk_manager* m) GK_EFK_NOEXCEPT { return m->manager->GetTotalInstanceCount(); }

void gk_efk_set_light(gk_efk_manager* m, const float direction[3], uint32_t color_rgba, uint32_t ambient_rgba) GK_EFK_NOEXCEPT {
    if (m->renderer == nullptr) return;
    auto color = [](uint32_t rgba) {
        return Color(static_cast<uint8_t>(rgba >> 24), static_cast<uint8_t>(rgba >> 16), static_cast<uint8_t>(rgba >> 8), static_cast<uint8_t>(rgba));
    };
    gk_efk::renderer_set_light(m->renderer, Vector3D(direction[0], direction[1], direction[2]), color(color_rgba), color(ambient_rgba));
}

gk_efk_status gk_efk_record(gk_efk_manager* m, uint32_t layer_mask, gk_efk_handle only, gk_efk_frame* out) GK_EFK_NOEXCEPT {
    if (out == nullptr) return GK_EFK_INVALID_ARGUMENT;
    if (m->renderer == nullptr) return GK_EFK_NO_RENDERER;
    try {
        return gk_efk::renderer_record(m->renderer, m->manager.Get(), m->view, m->projection, layer_mask, only, m->soft_particles, out);
    } catch (const std::bad_alloc&) {
        return GK_EFK_OUT_OF_MEMORY;
    } catch (...) { // nothing may cross extern "C"
        return GK_EFK_INTERNAL;
    }
}

gk_efk_status gk_efk_record_compute(gk_efk_manager* m, gk_efk_compute_frame* out) GK_EFK_NOEXCEPT {
    if (out == nullptr) return GK_EFK_INVALID_ARGUMENT;
    if (m->renderer == nullptr) return GK_EFK_NO_RENDERER;
    *out = {};
    if (!m->gpu_particles) return GK_EFK_OK;
    const int passes = m->compute_pending;
    m->compute_pending = 0;
    try {
        return gk_efk::renderer_record_compute(m->renderer, m->manager.Get(), passes, out);
    } catch (const std::bad_alloc&) {
        return GK_EFK_OUT_OF_MEMORY;
    } catch (...) { // nothing may cross extern "C"
        return GK_EFK_INTERNAL;
    }
}

uint32_t gk_efk_gpu_emitters(gk_efk_manager* m) GK_EFK_NOEXCEPT { return m->gpu_particles ? gk_efk::renderer_gpu_emitters(m->renderer) : 0; }
int32_t gk_efk_gpu_particles(gk_efk_manager* m) GK_EFK_NOEXCEPT { return m->gpu_particles ? gk_efk::renderer_gpu_particles(m->renderer) : 0; }

int32_t gk_efk_effect_version(const gk_efk_effect* e) GK_EFK_NOEXCEPT { return e->effect->GetVersion(); }

uint32_t gk_efk_effect_gpu_blends(const gk_efk_effect* e) GK_EFK_NOEXCEPT {
    uint32_t blends = 0;
    auto* root = static_cast<EffectNodeImplemented*>(e->effect->GetRoot());
    if (root != nullptr) {
        root->Traverse([&](EffectNodeImplemented* node) {
            if (node->IsRendered && node->GpuParticlesResource != nullptr)
                blends |= 1u << static_cast<uint32_t>(node->GpuParticlesResource->GetParamSet().RenderBasic.BlendType);
            return true;
        });
    }
    return blends;
}

uint32_t gk_efk_rand_state(gk_efk_manager* m) GK_EFK_NOEXCEPT { return m->rand_state; }
void gk_efk_set_rand_state(gk_efk_manager* m, uint32_t state) GK_EFK_NOEXCEPT { m->rand_state = state; }

void gk_efk_update_handle(gk_efk_manager* m, gk_efk_handle h, float frames) GK_EFK_NOEXCEPT {
    m->manager->UpdateHandle(h, frames);
    m->manager->Flip(); // DrawHandle reads the rendering copy, which only Update or Flip refreshes
}

uint32_t gk_efk_take_released(gk_efk_manager* m, uint64_t* out, uint32_t capacity) GK_EFK_NOEXCEPT {
    return m->renderer == nullptr ? 0 : gk_efk::renderer_take_released(m->renderer, out, capacity);
}

} // extern "C"
