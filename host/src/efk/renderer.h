// GabKit's Effekseer renderer. It draws nothing: Effekseer's sprite, ribbon, ring, track and model renderers run
// against it, and it appends their vertices, uniform blocks and draw state to CPU buffers (gk_efk_frame). The host
// uploads the vertices once in a copy pass and replays the commands inside its render pass. See docs/host.md.
#ifndef GK_EFK_RENDERER_H
#define GK_EFK_RENDERER_H

#include "gk_efk.h"

#include <Effekseer.h>

#include <memory>
#include <vector>

namespace gk_efk {

// Ids of resources the host created copies of (model buffers, particle pools, data textures) that are gone now.
struct ReleaseQueue {
    std::vector<uint64_t> ids;
};

uint64_t next_resource_id();

// A host texture, or one of the two 1x1 dummies. The host handle is destroyed with the last reference.
class Texture final : public Effekseer::Backend::Texture {
public:
    Texture(gk_efk_texture_kind kind, const gk_efk_gpu& gpu, void* handle, int32_t width, int32_t height, bool mipmaps)
        : kind_(kind), gpu_(gpu), handle_(handle) {
        param_.Size = {width, height, 1};
        param_.MipLevelCount = mipmaps ? 2 : 1; // only "has mips" is meaningful to Effekseer
    }
    ~Texture() override {
        if (handle_ != nullptr && gpu_.texture_destroy != nullptr) gpu_.texture_destroy(gpu_.destroy_user, handle_);
        if (id_ != 0 && queue_ != nullptr) queue_->ids.push_back(id_);
    }
    // Pixels the renderer made itself (the noise and gradient textures of GPU particles, and their 1x1 dummies). The host
    // creates the texture from `data` the first time it sees `id`.
    Texture(const gk_efk_gpu& gpu, const Effekseer::Backend::TextureParameter& parameter, const void* data, size_t bytes,
            std::shared_ptr<ReleaseQueue> queue)
        : kind_(GK_EFK_TEXTURE_DATA), gpu_(gpu), handle_(nullptr), id_(next_resource_id()), queue_(std::move(queue)) {
        param_ = parameter;
        if (data != nullptr && bytes != 0) pixels_.assign(static_cast<const uint8_t*>(data), static_cast<const uint8_t*>(data) + bytes);
    }
    gk_efk_texture_kind kind() const { return kind_; }
    void* handle() const { return handle_; }
    uint64_t id() const { return id_; }
    const std::vector<uint8_t>& pixels() const { return pixels_; }

private:
    gk_efk_texture_kind kind_;
    gk_efk_gpu gpu_;
    void* handle_;
    uint64_t id_ = 0;
    std::vector<uint8_t> pixels_;
    std::shared_ptr<ReleaseQueue> queue_;
};

struct Renderer;

// Creates the renderer and installs its sprite, ribbon, ring, model and track renderers on `manager`.
Renderer* renderer_create(Effekseer::Manager* manager, const gk_efk_gpu& gpu);
void renderer_destroy(Renderer* renderer);
void renderer_set_light(Renderer* renderer, const Effekseer::Vector3D& direction, Effekseer::Color color, Effekseer::Color ambient);
gk_efk_status renderer_record(Renderer* renderer, Effekseer::Manager* manager, const Effekseer::Matrix44& view,
                              const Effekseer::Matrix44& projection, uint32_t layer_mask, Effekseer::Handle only, bool soft_particles,
                              gk_efk_frame* out);
uint32_t renderer_take_released(Renderer* renderer, uint64_t* out, uint32_t capacity);
bool renderer_has_gpu_particles(const Renderer* renderer);
// Runs Effekseer's compute step `passes` times and records the dispatches.
gk_efk_status renderer_record_compute(Renderer* renderer, Effekseer::Manager* manager, int passes, gk_efk_compute_frame* out);
uint32_t renderer_gpu_emitters(Renderer* renderer);
int32_t renderer_gpu_particles(Renderer* renderer);
void log_once(const gk_efk_gpu& gpu, bool& flag, const char* message);

} // namespace gk_efk

#endif
