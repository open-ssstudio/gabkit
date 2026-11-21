// GabKit's Effekseer renderer. It draws nothing: Effekseer's sprite, ribbon, ring, track and model renderers run
// against it, and it appends their vertices, uniform blocks and draw state to CPU buffers (gk_efk_frame). The host
// uploads the vertices once in a copy pass and replays the commands inside its render pass. See docs/host.md.
#ifndef GK_EFK_RENDERER_H
#define GK_EFK_RENDERER_H

#include "gk_efk.h"

#include <Effekseer.h>

namespace gk_efk {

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
    }
    gk_efk_texture_kind kind() const { return kind_; }
    void* handle() const { return handle_; }

private:
    gk_efk_texture_kind kind_;
    gk_efk_gpu gpu_;
    void* handle_;
};

struct Renderer;

// Creates the renderer and installs its sprite, ribbon, ring, model and track renderers on `manager`.
Renderer* renderer_create(Effekseer::Manager* manager, const gk_efk_gpu& gpu);
void renderer_destroy(Renderer* renderer);
void renderer_set_light(Renderer* renderer, const Effekseer::Vector3D& direction, Effekseer::Color color, Effekseer::Color ambient);
gk_efk_status renderer_record(Renderer* renderer, Effekseer::Manager* manager, const Effekseer::Matrix44& view,
                              const Effekseer::Matrix44& projection, uint32_t layer_mask, Effekseer::Handle only, gk_efk_frame* out);
uint32_t renderer_take_released(Renderer* renderer, uint64_t* out, uint32_t capacity);
void log_once(const gk_efk_gpu& gpu, bool& flag, const char* message);

} // namespace gk_efk

#endif
