#include "renderer.h"

#include <Effekseer/Effekseer.InstanceGlobal.h>
#include <EffekseerRendererCommon/EffekseerRenderer.GpuParticles.h>
#include <EffekseerRendererCommon/EffekseerRenderer.ModelRendererBase.h>
#include <EffekseerRendererCommon/GraphicsDeviceCPU.h>
#include <EffekseerRendererCommon/EffekseerRenderer.RenderStateBase.h>
#include <EffekseerRendererCommon/EffekseerRenderer.Renderer.h>
#include <EffekseerRendererCommon/EffekseerRenderer.RibbonRendererBase.h>
#include <EffekseerRendererCommon/EffekseerRenderer.RingRendererBase.h>
#include <EffekseerRendererCommon/EffekseerRenderer.SpriteRendererBase.h>
#include <EffekseerRendererCommon/EffekseerRenderer.StandardRenderer.h>
#include <EffekseerRendererCommon/EffekseerRenderer.TrackRendererBase.h>

#include <algorithm>
#include <cstring>
#include <memory>
#include <vector>

// The host's vertex layouts (src/efk/render.zig) assume these sizes.
static_assert(sizeof(EffekseerRenderer::SimpleVertex) == 24);
static_assert(sizeof(EffekseerRenderer::LightingVertex) == 40);
static_assert(sizeof(EffekseerRenderer::AdvancedSimpleVertex) == 72);
static_assert(sizeof(EffekseerRenderer::AdvancedLightingVertex) == 88);
static_assert(sizeof(Effekseer::Model::Vertex) == 68);

namespace gk_efk {

uint64_t next_resource_id() {
    static uint64_t counter = 0;
    return ++counter;
}

void log_once(const gk_efk_gpu& gpu, bool& flag, const char* message) {
    if (flag) return;
    flag = true;
    if (gpu.log != nullptr) gpu.log(gpu.log_user, message);
}

namespace {

namespace efk = Effekseer;

constexpr int32_t kSquareMax = GK_EFK_SQUARE_MAX;
// The model shaders index mModel_Inst[18]. SDL's Vulkan backend binds every uniform block with a 4096 byte range, and
// the advanced model block holds 192 + 16 bytes per instance on top of 160 fixed, so 18 is the most that fits (Effekseer's
// own 40 needs 8480 bytes). The shaders' array sizes were changed to match (scripts/efk-shaders.py); the model renderer
// splits a draw into batches of this many instances.
constexpr int kModelInstances = 18;
constexpr size_t kMaxUniformBlock = 4096;
static_assert(sizeof(EffekseerRenderer::ModelRendererVertexConstantBuffer<kModelInstances>) <= kMaxUniformBlock);
static_assert(sizeof(EffekseerRenderer::ModelRendererAdvancedVertexConstantBuffer<kModelInstances>) <= kMaxUniformBlock);
static_assert(sizeof(EffekseerRenderer::StandardRendererVertexBuffer) <= kMaxUniformBlock);
static_assert(sizeof(EffekseerRenderer::PixelConstantBuffer) <= kMaxUniformBlock);
static_assert(sizeof(EffekseerRenderer::PixelConstantBufferDistortion) <= kMaxUniformBlock);

// Determinant of a row-major 4x4 matrix.
float determinant(const float m[4][4]) {
    auto minor3 = [&](int skip) {
        int c[3], n = 0;
        for (int i = 0; i < 4; ++i)
            if (i != skip) c[n++] = i;
        return m[1][c[0]] * (m[2][c[1]] * m[3][c[2]] - m[2][c[2]] * m[3][c[1]]) -
               m[1][c[1]] * (m[2][c[0]] * m[3][c[2]] - m[2][c[2]] * m[3][c[0]]) +
               m[1][c[2]] * (m[2][c[0]] * m[3][c[1]] - m[2][c[1]] * m[3][c[0]]);
    };
    return m[0][0] * minor3(0) - m[0][1] * minor3(1) + m[0][2] * minor3(2) - m[0][3] * minor3(3);
}

uint64_t next_id() { return next_resource_id(); }

class VertexBuffer final : public EffekseerRendererCPU::Backend::VertexBuffer {
public:
    VertexBuffer(int32_t size, const void* data, bool dynamic, std::shared_ptr<ReleaseQueue> queue)
        : EffekseerRendererCPU::Backend::VertexBuffer(size, data, dynamic), id(dynamic ? 0 : next_id()), queue_(std::move(queue)) {}
    ~VertexBuffer() override {
        if (id != 0) queue_->ids.push_back(id);
    }
    const uint64_t id;

private:
    std::shared_ptr<ReleaseQueue> queue_;
};

class IndexBuffer final : public efk::Backend::IndexBuffer {
public:
    IndexBuffer(int32_t count, const void* data, efk::Backend::IndexBufferStrideType stride, std::shared_ptr<ReleaseQueue> queue)
        : id(next_id()), queue_(std::move(queue)) {
        elementCount_ = count;
        strideType_ = stride;
        bytes.resize(static_cast<size_t>(count) * (stride == efk::Backend::IndexBufferStrideType::Stride4 ? 4 : 2));
        if (data != nullptr) std::memcpy(bytes.data(), data, bytes.size());
    }
    ~IndexBuffer() override { queue_->ids.push_back(id); }
    void UpdateData(const void* src, int32_t size, int32_t offset) override { std::memcpy(bytes.data() + offset, src, size); }
    const uint64_t id;
    std::vector<uint8_t> bytes;

private:
    std::shared_ptr<ReleaseQueue> queue_;
};

class UniformBuffer final : public efk::Backend::UniformBuffer {
public:
    std::vector<uint8_t> bytes;
};

class StorageBuffer final : public efk::Backend::StorageBuffer {
public:
    StorageBuffer(uint32_t size, bool read_write, const void* initial, std::shared_ptr<ReleaseQueue> queue)
        : id(next_id()), bytes(size), rw(read_write), queue_(std::move(queue)) {
        if (initial != nullptr) data.assign(static_cast<const uint8_t*>(initial), static_cast<const uint8_t*>(initial) + size);
    }
    ~StorageBuffer() override { queue_->ids.push_back(id); }
    const uint64_t id;
    const uint32_t bytes;
    const bool rw;
    std::vector<uint8_t> data;

private:
    std::shared_ptr<ReleaseQueue> queue_;
};

// Which GPU particle shader a pipeline runs: a compute shader (gk_efk_compute_shader) or, as kRenderShader, the draw.
constexpr int kRenderShader = GK_EFK_COMPUTE_SHADER_COUNT;

class GpuShader final : public efk::Backend::Shader {
public:
    explicit GpuShader(int shader_kind) : kind(shader_kind) {}
    const int kind;
};

class Pipeline final : public efk::Backend::PipelineState {
public:
    efk::Backend::PipelineStateParameter params;
};

class VertexLayout final : public efk::Backend::VertexLayout {};

class Recorder;

class Device final : public efk::Backend::GraphicsDevice {
public:
    std::shared_ptr<ReleaseQueue> queue = std::make_shared<ReleaseQueue>();
    gk_efk_gpu gpu{};
    Recorder* recorder = nullptr;

    efk::Backend::UniformBufferRef CreateUniformBuffer(int32_t size, const void* data) override {
        auto buffer = efk::MakeRefPtr<UniformBuffer>();
        buffer->bytes.resize(static_cast<size_t>(size));
        if (data != nullptr) std::memcpy(buffer->bytes.data(), data, buffer->bytes.size());
        return buffer;
    }
    bool UpdateUniformBuffer(efk::Backend::UniformBufferRef& buffer, int32_t size, int32_t offset, const void* data) override {
        auto* uniform = static_cast<UniformBuffer*>(buffer.Get());
        if (uniform->bytes.size() < static_cast<size_t>(offset + size)) uniform->bytes.resize(static_cast<size_t>(offset + size));
        std::memcpy(uniform->bytes.data() + offset, data, static_cast<size_t>(size));
        return true;
    }
    efk::Backend::StorageBufferRef CreateStorageBuffer(int32_t count, int32_t element, const void* data,
                                                       efk::Backend::StorageBufferUsage usage) override {
        return efk::MakeRefPtr<StorageBuffer>(static_cast<uint32_t>(count) * static_cast<uint32_t>(element),
                                              usage == efk::Backend::StorageBufferUsage::ReadWrite, data, queue);
    }
    efk::Backend::TextureRef CreateTexture(const efk::Backend::TextureParameter& parameter, const efk::CustomVector<uint8_t>& data) override {
        return efk::MakeRefPtr<Texture>(gpu, parameter, data.data(), data.size(), queue);
    }
    efk::Backend::VertexLayoutRef CreateVertexLayout(const efk::Backend::VertexLayoutElement*, int32_t) override {
        return efk::MakeRefPtr<VertexLayout>();
    }
    efk::Backend::PipelineStateRef CreatePipelineState(const efk::Backend::PipelineStateParameter& parameter) override {
        auto pipeline = efk::MakeRefPtr<Pipeline>();
        pipeline->params = parameter;
        return pipeline;
    }
    void Dispatch(const efk::Backend::DispatchParameter& parameter) override;
    void Draw(const efk::Backend::DrawParameter& parameter) override;

    efk::Backend::VertexBufferRef CreateVertexBuffer(int32_t size, const void* data, bool dynamic) override {
        return efk::MakeRefPtr<VertexBuffer>(size, data, dynamic, queue);
    }
    efk::Backend::IndexBufferRef CreateIndexBuffer(int32_t count, const void* data, efk::Backend::IndexBufferStrideType stride) override {
        return efk::MakeRefPtr<IndexBuffer>(count, data, stride, queue);
    }
};

bool is_distortion(gk_efk_shader id) {
    return id == GK_EFK_SHADER_SPRITE_DISTORTION || id == GK_EFK_SHADER_AD_SPRITE_DISTORTION ||
           id == GK_EFK_SHADER_MODEL_DISTORTION || id == GK_EFK_SHADER_AD_MODEL_DISTORTION;
}

// Holds the uniform blocks Effekseer fills before each draw; they are copied into the frame when the draw is recorded.
class Shader final : public EffekseerRenderer::ShaderBase {
public:
    explicit Shader(gk_efk_shader shader_id) : id(shader_id) {}
    const gk_efk_shader id;
    std::vector<uint8_t> vs, ps;

    void SetVertexConstantBufferSize(int32_t size) override { vs.assign(static_cast<size_t>(size), 0); }
    void SetPixelConstantBufferSize(int32_t size) override { ps.assign(static_cast<size_t>(size), 0); }
    void* GetVertexConstantBuffer() override { return vs.data(); }
    void* GetPixelConstantBuffer() override { return ps.data(); }
    void SetConstantBuffer() override {}
};

class RenderState final : public EffekseerRenderer::RenderStateBase {
public:
    void Update(bool) override { active_ = next_; }
};

// Distortion would need a copy of the target behind the effect. Effekseer skips the node when this returns false.
class Distorting final : public EffekseerRenderer::DistortingCallback {
public:
    explicit Distorting(const gk_efk_gpu& gpu) : gpu_(gpu) {}
    bool OnDistorting(EffekseerRenderer::Renderer*) override {
        log_once(gpu_, logged_, "Effekseer: distortion and refraction are not supported; those nodes are skipped");
        return false;
    }

private:
    gk_efk_gpu gpu_;
    bool logged_ = false;
};

class MaterialLoader final : public efk::MaterialLoader {
public:
    explicit MaterialLoader(const gk_efk_gpu& gpu) : gpu_(gpu) {}
    efk::MaterialRef Load(const char16_t*) override { return unsupported(); }
    efk::MaterialRef Load(const void*, int32_t, efk::MaterialFileType) override { return unsupported(); }

private:
    efk::MaterialRef unsupported() {
        log_once(gpu_, logged_, "Effekseer: custom materials (.efkmat) are not supported; those nodes are skipped");
        return nullptr;
    }
    gk_efk_gpu gpu_;
    bool logged_ = false;
};

class Recorder;

// Effekseer's own GPU particle system on the recording device: its compute and draw calls land in the recorder. Draws
// belong to the layer of their emitter's effect, which the stock RenderFrame ignores, so it is called once per layer
// with the other layers' emitters hidden.
class GpuSystem final : public EffekseerRenderer::GpuParticleSystem {
public:
    explicit GpuSystem(EffekseerRenderer::Renderer* renderer) : EffekseerRenderer::GpuParticleSystem(renderer) {
        hidden_.reserve(64);
    }

    bool InitSystem(const Settings& settings) override {
        if (!EffekseerRenderer::GpuParticleSystem::InitSystem(settings)) return false;
        Shaders shaders;
        shaders.CsParticleClear = efk::MakeRefPtr<GpuShader>(GK_EFK_COMPUTE_CLEAR);
        shaders.CsParticleSpawn = efk::MakeRefPtr<GpuShader>(GK_EFK_COMPUTE_SPAWN);
        shaders.CsParticleUpdate = efk::MakeRefPtr<GpuShader>(GK_EFK_COMPUTE_UPDATE);
        shaders.RsParticleRender = efk::MakeRefPtr<GpuShader>(kRenderShader);
        return SetShaders(shaders);
    }

    // A new emitter is cleared by the next compute step. One that was freed before that step (an effect played aside by a warm-up and stopped, whose
    // set the next update removed, when no live effect reused its slot) has nothing to clear: Effekseer would dereference its resource. Dropping the
    // stale id is exactly what the step would have done had the emitter never existed.
    void ComputeFrame(const Context& context) override {
        newEmitterIds_.erase(std::remove_if(newEmitterIds_.begin(), newEmitterIds_.end(), [this](EmitterID id) { return !emitters_[id].IsAlive(); }),
                             newEmitterIds_.end());
        EffekseerRenderer::GpuParticleSystem::ComputeFrame(context);
    }

    void RenderFrame(const Context& context) override {
        hidden_.clear();
        for (auto& emitter : emitters_) {
            if (emitter.IsAlive() && emitter.InstanceGlobal != nullptr &&
                (static_cast<uint32_t>(emitter.InstanceGlobal->GetLayerBits()) & layer_mask) == 0) {
                hidden_.push_back({&emitter, emitter.Data.FlagBits});
                emitter.Data.FlagBits = 0;
            }
        }
        EffekseerRenderer::GpuParticleSystem::RenderFrame(context);
        for (const auto& hidden : hidden_) hidden.emitter->Data.FlagBits = hidden.flags;
    }

    uint32_t emitter_count() const {
        uint32_t count = 0;
        for (const auto& emitter : emitters_) count += emitter.IsAlive() ? 1 : 0;
        return count;
    }

    int32_t particle_count() {
        int32_t count = 0;
        for (size_t i = 0; i < emitters_.size(); ++i) {
            const auto& emitter = emitters_[i];
            if (!emitter.IsAlive()) continue;
            bool first = true; // count each effect instance once
            for (size_t j = 0; j < i; ++j) first &= !(emitters_[j].IsAlive() && emitters_[j].InstanceGlobal == emitter.InstanceGlobal);
            if (first) count += GetParticleCount(emitter.InstanceGlobal);
        }
        return count;
    }

    uint32_t layer_mask = 0xffffffffu;

private:
    struct Hidden {
        Emitter* emitter;
        uint32_t flags;
    };
    std::vector<Hidden> hidden_;
};

class ModelRenderer final : public EffekseerRenderer::ModelRendererBase {
public:
    explicit ModelRenderer(Recorder* renderer);

    void BeginRendering(const efk::ModelRenderer::NodeParameter& parameter, int32_t count, void* userData) override;
    void Rendering(const efk::ModelRenderer::NodeParameter& parameter, const efk::ModelRenderer::InstanceParameter& instance, void* userData) override;
    void EndRendering(const efk::ModelRenderer::NodeParameter& parameter, void* userData) override;

private:
    Recorder* renderer_;
    std::unique_ptr<Shader> ad_lit_, ad_unlit_, ad_distortion_, lit_, unlit_, distortion_;
};

class Recorder final : public EffekseerRenderer::Renderer, public efk::ReferenceObject {
public:
    explicit Recorder(const gk_efk_gpu& gpu) : gpu_(gpu) {}
    ~Recorder() override {
        delete standard_;
        delete render_state_;
    }

    bool Initialize() {
        device_ = efk::MakeRefPtr<Device>();
        device_->gpu = gpu_;
        device_->recorder = this;
        render_state_ = new RenderState();
        GetImpl()->InternalVertexBuffer = std::make_shared<EffekseerRenderer::VertexBufferRing>(
            device_, EffekseerRenderer::GetMaximumVertexSizeInAllTypes() * kSquareMax * 4, 1);
        if (!GetImpl()->InternalVertexBuffer->GetIsValid()) return false;

        auto make = [](gk_efk_shader id, size_t vs, size_t ps) {
            auto shader = std::make_unique<Shader>(id);
            shader->SetVertexConstantBufferSize(static_cast<int32_t>(vs));
            shader->SetPixelConstantBufferSize(static_cast<int32_t>(ps));
            return shader;
        };
        using Vcb = EffekseerRenderer::StandardRendererVertexBuffer;
        using Pcb = EffekseerRenderer::PixelConstantBuffer;
        using Dcb = EffekseerRenderer::PixelConstantBufferDistortion;
        auto* impl = GetImpl();
        impl->ShaderUnlit = make(GK_EFK_SHADER_SPRITE_UNLIT, sizeof(Vcb), sizeof(Pcb));
        impl->ShaderLit = make(GK_EFK_SHADER_SPRITE_LIT, sizeof(Vcb), sizeof(Pcb));
        impl->ShaderDistortion = make(GK_EFK_SHADER_SPRITE_DISTORTION, sizeof(Vcb), sizeof(Dcb));
        impl->ShaderAdUnlit = make(GK_EFK_SHADER_AD_SPRITE_UNLIT, sizeof(Vcb), sizeof(Pcb));
        impl->ShaderAdLit = make(GK_EFK_SHADER_AD_SPRITE_LIT, sizeof(Vcb), sizeof(Pcb));
        impl->ShaderAdDistortion = make(GK_EFK_SHADER_AD_SPRITE_DISTORTION, sizeof(Vcb), sizeof(Dcb));

        standard_ = new EffekseerRenderer::StandardRenderer<Recorder, Shader>(this);
        distorting_ = std::make_unique<Distorting>(gpu_);
        impl->CreateProxyTextures(this);
        draws_.reserve(512);
        dispatches_.reserve(256);
        compute_uniforms_.reserve(1 << 16);
        vertices_.reserve(1 << 20);
        uniforms_.reserve(1 << 18);
        return true;
    }

    gk_efk_status record(efk::Manager* manager, const efk::Matrix44& view, const efk::Matrix44& projection, uint32_t layer_mask,
                         efk::Handle only, bool soft_particles, gk_efk_frame* out) {
        const size_t capacity_before = capacity();
        draws_.clear();
        vertices_.clear();
        uniforms_.clear();
        SetCameraMatrix(view);
        SetProjectionMatrix(projection);
        soft_ = soft_particles;
        set_depth(projection);
        efk::Manager::DrawParameter parameter;
        efk::Matrix44::Mul(parameter.ViewProjectionMatrix, view, projection);
        // A camera whose view * projection has a positive determinant (the pixel camera: its negative projection height)
        // mirrors the picture, so the winding Effekseer's culling assumes is reversed.
        mirrored_ = determinant(parameter.ViewProjectionMatrix.Values) > 0.0f ? 1 : 0;
        parameter.CameraPosition = GetCameraPosition();
        parameter.CameraFrontDirection = GetCameraFrontDirection();
        parameter.ZNear = 0.0f;
        parameter.ZFar = 1.0f;
        for (uint32_t layer = 0; layer < 32; ++layer) {
            if ((layer_mask & (1u << layer)) == 0) continue;
            layer_ = only >= 0 ? 0 : layer;
            if (gpu_system_ != nullptr) gpu_system_->layer_mask = 1u << layer;
            parameter.CameraCullingMask = only >= 0 ? -1 : static_cast<int32_t>(1u << layer);
            BeginRendering();
            if (only >= 0) {
                manager->DrawHandle(only, parameter);
            } else {
                manager->Draw(parameter);
            }
            EndRendering();
            if (only >= 0) break;
        }
        if (capacity() != capacity_before) ++growths_;
        out->draws = draws_.data();
        out->draw_count = static_cast<uint32_t>(draws_.size());
        out->vertices = vertices_.data();
        out->vertex_bytes = static_cast<uint32_t>(vertices_.size());
        out->uniforms = uniforms_.data();
        out->uniform_bytes = static_cast<uint32_t>(uniforms_.size());
        out->growths = growths_;
        return GK_EFK_OK;
    }

    // Installs Effekseer's GPU particle system and factory on `manager`. False leaves the stub factory in place.
    bool install_gpu_particles(efk::Manager* manager) {
        Effekseer::GpuParticleSystem::Settings settings;
        settings.EmitterMaxCount = 64;
        settings.ParticleMaxCount = gpu_.particle_capacity != 0 ? gpu_.particle_capacity : 64 * 1024;
        settings.TrailMaxCount = settings.ParticleMaxCount * 4;
        auto system = efk::MakeRefPtr<GpuSystem>(this);
        if (!system->InitSystem(settings)) return false;
        gpu_system_ = system.Get();
        manager->SetGpuParticleSystem(system);
        manager->GetSetting()->SetGpuParticleFactory(efk::MakeRefPtr<EffekseerRenderer::GpuParticleFactory>(device_));
        return true;
    }

    gk_efk_status record_compute(efk::Manager* manager, int passes, gk_efk_compute_frame* out) {
        const size_t capacity_before = capacity();
        dispatches_.clear();
        compute_uniforms_.clear();
        for (int i = 0; i < passes; ++i) manager->Compute();
        if (capacity() != capacity_before) ++growths_;
        out->ops = dispatches_.data();
        out->count = static_cast<uint32_t>(dispatches_.size());
        out->uniforms = compute_uniforms_.data();
        out->uniform_bytes = static_cast<uint32_t>(compute_uniforms_.size());
        out->growths = growths_;
        return GK_EFK_OK;
    }

    bool has_gpu_particles() const { return gpu_system_ != nullptr; }
    uint32_t gpu_emitters() const { return gpu_system_ != nullptr ? gpu_system_->emitter_count() : 0; }
    int32_t gpu_particles() { return gpu_system_ != nullptr ? gpu_system_->particle_count() : 0; }

    void record_dispatch(const efk::Backend::DispatchParameter& parameter) {
        const auto* pipeline = static_cast<const Pipeline*>(parameter.PipelineStatePtr.Get());
        const auto* shader = static_cast<const GpuShader*>(pipeline->params.ShaderPtr.Get());
        if (shader->kind >= GK_EFK_COMPUTE_SHADER_COUNT) return;
        gk_efk_dispatch op{};
        op.shader = static_cast<uint32_t>(shader->kind);
        for (int i = 0; i < 3; ++i) op.groups[i] = static_cast<uint32_t>(parameter.GroupCount[i]);
        for (int slot = 0; slot < 3; ++slot) {
            const auto* uniform = static_cast<const UniformBuffer*>(parameter.UniformBufferPtrs[slot].Get());
            if (uniform == nullptr) continue;
            op.uniform_size[slot] = static_cast<uint32_t>(uniform->bytes.size());
            op.uniform_offset[slot] = append(compute_uniforms_, uniform->bytes.data(), uniform->bytes.size());
        }
        for (int slot = 0; slot < 2; ++slot) op.storage[slot] = storage_ref(parameter.ResourceBinders[slot]);
        for (int slot = 0; slot < 5; ++slot) op.textures[slot] = texture_ref(parameter.ResourceBinders[slot]);
        dispatches_.push_back(op);
    }

    void record_gpu_draw(const efk::Backend::DrawParameter& parameter) {
        const auto* pipeline = static_cast<const Pipeline*>(parameter.PipelineStatePtr.Get());
        const auto* shader = static_cast<const GpuShader*>(pipeline->params.ShaderPtr.Get());
        if (shader->kind != kRenderShader || parameter.InstanceCount <= 0) return;
        const auto& p = pipeline->params;
        gk_efk_draw draw{};
        draw.layer = layer_;
        draw.shader = GK_EFK_SHADER_GPU_PARTICLES;
        // The system builds its blend from AlphaBlendType; read the type back.
        draw.blend = !p.IsBlendEnabled ? 0
                     : p.BlendEquationRGB == efk::Backend::BlendEquationType::ReverseSub ? 3
                     : p.BlendDstFunc == efk::Backend::BlendFuncType::SrcColor ? 4
                     : p.BlendDstFunc == efk::Backend::BlendFuncType::One ? 2
                                                                           : 1;
        draw.cull = 2;
        const auto* vertices = parameter.VertexBufferPtr.DownCast<VertexBuffer>().Get();
        const auto* indices = parameter.IndexBufferPtr.DownCast<IndexBuffer>().Get();
        draw.model = 1;
        draw.vertex_stride = static_cast<uint32_t>(parameter.VertexStride);
        draw.vertex_id = vertices->id;
        draw.vertex_data = vertices->GetBuffer().data();
        draw.vertex_bytes = static_cast<uint32_t>(vertices->GetBuffer().size());
        draw.index_id = indices->id;
        draw.index_data = indices->bytes.data();
        draw.index_bytes = static_cast<uint32_t>(indices->bytes.size());
        draw.index_count = static_cast<uint32_t>(parameter.PrimitiveCount) * 3;
        draw.instance_count = static_cast<uint32_t>(parameter.InstanceCount);
        const efk::Backend::UniformBufferRef* uniforms[5] = {&parameter.VertexUniformBufferPtrs[0], &parameter.VertexUniformBufferPtrs[1],
                                                              &parameter.VertexUniformBufferPtrs[2], &parameter.PixelUniformBufferPtrs[0],
                                                              &parameter.PixelUniformBufferPtrs[1]};
        for (int i = 0; i < 5; ++i) {
            const auto* uniform = static_cast<const UniformBuffer*>(uniforms[i]->Get());
            if (uniform == nullptr) continue;
            draw.gpu_size[i] = static_cast<uint32_t>(uniform->bytes.size());
            draw.gpu_offset[i] = append(uniforms_, uniform->bytes.data(), uniform->bytes.size());
        }
        for (int slot = 0; slot < 2; ++slot) draw.storage[slot] = storage_ref(parameter.ResourceBinders[slot]);
        draw.texture_count = 4;
        for (int slot = 2; slot < 4; ++slot) {
            const auto ref = texture_ref(parameter.ResourceBinders[slot]);
            draw.texture_kind[slot] = ref.kind;
            draw.filter[slot] = ref.filter;
            draw.wrap[slot] = ref.wrap;
            draw.texture[slot] = ref.texture;
            // The system's 1x1 dummies are plain white and flat normal.
            if (ref.kind == GK_EFK_TEXTURE_DATA) {
                const auto* bytes = static_cast<const uint8_t*>(ref.data);
                draw.texture_kind[slot] = ref.width == 1 && ref.height == 1 && bytes != nullptr && bytes[0] == 127 ? GK_EFK_TEXTURE_NORMAL : GK_EFK_TEXTURE_WHITE;
            }
        }
        draws_.push_back(draw);
    }

    uint32_t take_released(uint64_t* out, uint32_t capacity) {
        auto& ids = device_->queue->ids;
        const uint32_t count = static_cast<uint32_t>(std::min<size_t>(ids.size(), capacity));
        if (count == 0) return 0;
        std::memcpy(out, ids.data(), count * sizeof(uint64_t));
        ids.erase(ids.begin(), ids.begin() + count);
        return count;
    }

    efk::Backend::GraphicsDevice* device() { return device_.Get(); }
    const gk_efk_gpu& gpu() const { return gpu_; }

    // EffekseerRenderer::Renderer
    void OnLostDevice() override {}
    void OnResetDevice() override {}
    void SetRestorationOfStatesFlag(bool) override {}
    bool BeginRendering() override {
        GetImpl()->CalculateCameraProjectionMatrix();
        standard_->ResetAndRenderingIfRequired();
        return true;
    }
    bool EndRendering() override {
        standard_->ResetAndRenderingIfRequired();
        return true;
    }
    int32_t GetSquareMaxCount() const override { return kSquareMax; }
    efk::SpriteRendererRef CreateSpriteRenderer() override {
        return efk::MakeRefPtr<EffekseerRenderer::SpriteRendererBase<Recorder, false>>(this);
    }
    efk::RibbonRendererRef CreateRibbonRenderer() override {
        return efk::MakeRefPtr<EffekseerRenderer::RibbonRendererBase<Recorder, false>>(this);
    }
    efk::RingRendererRef CreateRingRenderer() override {
        return efk::MakeRefPtr<EffekseerRenderer::RingRendererBase<Recorder, false>>(this);
    }
    efk::ModelRendererRef CreateModelRenderer() override { return efk::MakeRefPtr<ModelRenderer>(this); }
    efk::TrackRendererRef CreateTrackRenderer() override {
        return efk::MakeRefPtr<EffekseerRenderer::TrackRendererBase<Recorder, false>>(this);
    }
    efk::TextureLoaderRef CreateTextureLoader(efk::FileInterfaceRef = nullptr) override { return nullptr; }
    efk::ModelLoaderRef CreateModelLoader(efk::FileInterfaceRef = nullptr) override { return nullptr; }
    efk::MaterialLoaderRef CreateMaterialLoader(efk::FileInterfaceRef = nullptr) override { return efk::MakeRefPtr<MaterialLoader>(gpu_); }
    void ResetRenderState() override {}
    EffekseerRenderer::DistortingCallback* GetDistortingCallback() override { return distorting_.get(); }
    void SetDistortingCallback(EffekseerRenderer::DistortingCallback*) override {}
    efk::Backend::GraphicsDeviceRef GetGraphicsDevice() const override { return device_; }
    efk::Backend::TextureRef CreateProxyTexture(EffekseerRenderer::ProxyTextureType type) override {
        const auto kind = type == EffekseerRenderer::ProxyTextureType::White ? GK_EFK_TEXTURE_WHITE : GK_EFK_TEXTURE_NORMAL;
        return efk::MakeRefPtr<Texture>(kind, gpu_, nullptr, 1, 1, false);
    }
    void DeleteProxyTexture(efk::Backend::TextureRef& texture) override { texture.Reset(); }

    int GetRef() override { return efk::ReferenceObject::GetRef(); }
    int AddRef() override { return efk::ReferenceObject::AddRef(); }
    int Release() override { return efk::ReferenceObject::Release(); }

    // The interface StandardRenderer and the model renderer call.
    EffekseerRenderer::StandardRenderer<Recorder, Shader>* GetStandardRenderer() { return standard_; }
    EffekseerRenderer::RenderStateBase* GetRenderState() { return render_state_; }
    efk::Backend::IndexBufferRef GetIndexBuffer() { return nullptr; }
    void BeginShader(Shader* shader) { current_shader_ = shader; }
    void EndShader(Shader*) { current_shader_ = nullptr; }
    void SetVertexBuffer(const efk::Backend::VertexBufferRef& buffer, int32_t stride) {
        vertex_buffer_ = buffer;
        stride_ = stride;
    }
    void SetIndexBuffer(const efk::Backend::IndexBufferRef& buffer) { index_buffer_ = buffer; }
    void SetLayout(Shader*) {}
    void SetVertexBufferToShader(const void* data, int32_t size, int32_t offset) {
        std::memcpy(current_shader_->vs.data() + offset, data, static_cast<size_t>(size));
    }
    void SetPixelBufferToShader(const void* data, int32_t size, int32_t offset) {
        std::memcpy(current_shader_->ps.data() + offset, data, static_cast<size_t>(size));
    }
    void SetTextures(Shader*, efk::Backend::TextureRef* textures, int32_t count) {
        texture_count_ = std::min(count, GK_EFK_TEXTURE_SLOTS);
        for (int32_t i = 0; i < texture_count_; ++i) textures_[i] = static_cast<const Texture*>(textures[i].Get());
    }

    void DrawSprites(int32_t sprite_count, int32_t vertex_offset) {
        gk_efk_draw draw = begin_draw();
        const auto* source = vertex_buffer_.DownCast<VertexBuffer>().Get()->GetBuffer().data() + static_cast<size_t>(vertex_offset) * stride_;
        const size_t bytes = static_cast<size_t>(sprite_count) * 4 * stride_;
        draw.vertex_stride = static_cast<uint32_t>(stride_);
        draw.vertex_offset = append(vertices_, source, bytes);
        draw.index_count = static_cast<uint32_t>(sprite_count) * 6;
        end_draw(draw);
    }

    void DrawPolygon(int32_t vertex_count, int32_t index_count) { DrawPolygonInstanced(vertex_count, index_count, 1); }

    void DrawPolygonInstanced(int32_t, int32_t index_count, int32_t instance_count) {
        gk_efk_draw draw = begin_draw();
        const auto* vertices = vertex_buffer_.DownCast<VertexBuffer>().Get();
        const auto* indices = index_buffer_.DownCast<IndexBuffer>().Get();
        draw.model = 1;
        draw.vertex_stride = static_cast<uint32_t>(stride_);
        draw.vertex_id = vertices->id;
        draw.vertex_data = vertices->GetBuffer().data();
        draw.vertex_bytes = static_cast<uint32_t>(vertices->GetBuffer().size());
        draw.index_id = indices->id;
        draw.index_data = indices->bytes.data();
        draw.index_bytes = static_cast<uint32_t>(indices->bytes.size());
        draw.index_count = static_cast<uint32_t>(index_count);
        draw.instance_count = static_cast<uint32_t>(instance_count);
        end_draw(draw);
    }

private:
    gk_efk_draw begin_draw() {
        gk_efk_draw draw{};
        const auto& state = render_state_->GetActiveState();
        draw.layer = layer_;
        draw.shader = current_shader_->id;
        // Effekseer can hand over values outside the enums (a CPU sprite of a GPU particle node records -1 for AlphaBlend).
        const int blend = static_cast<int>(state.AlphaBlend);
        const int cull = static_cast<int>(state.CullingType);
        draw.blend = blend >= 0 && blend <= 4 ? static_cast<uint32_t>(blend) : 1;
        draw.cull = cull >= 0 && cull <= 2 ? static_cast<uint32_t>(cull) : 2;
        draw.mirrored = mirrored_;
        draw.instance_count = 1;
        draw.texture_count = static_cast<uint32_t>(texture_count_);
        for (int32_t i = 0; i < texture_count_; ++i) {
            const Texture* texture = textures_[i];
            draw.texture_kind[i] = texture != nullptr ? texture->kind() : GK_EFK_TEXTURE_WHITE;
            draw.texture[i] = texture != nullptr ? texture->handle() : nullptr;
            draw.filter[i] = state.TextureFilterTypes[i] == efk::TextureFilterType::Linear ? 1 : 0;
            draw.wrap[i] = state.TextureWrapTypes[i] == efk::TextureWrapType::Clamp ? 0 : state.TextureWrapTypes[i] == efk::TextureWrapType::Repeat ? 1 : 2;
        }
        return draw;
    }

    // Effekseer's own soft particle path: with a depth texture set the standard renderer hands it to every draw that fades, and
    // the pixel shader reconstructs both depths from the same projection the host's scene used (reversed-Z, so no rescale).
    // The host binds the scene's depth for GK_EFK_TEXTURE_DEPTH.
    void set_depth(const efk::Matrix44& projection) {
        auto* impl = GetImpl();
        impl->isSoftParticleEnabled = soft_;
        // The camera is the Vulkan-clip one (see Manager.setSceneCamera), so the pixel shader's screen position runs upside down
        // against the depth texture: the background UV style flips the lookup back.
        SetBackgroundTextureUVStyle(soft_ ? EffekseerRenderer::UVStyle::VerticalFlipped : EffekseerRenderer::UVStyle::Normal);
        if (!soft_) {
            impl->SetDepth(nullptr, EffekseerRenderer::DepthReconstructionParameter{});
            return;
        }
        if (depth_ == nullptr) depth_ = efk::MakeRefPtr<Texture>(GK_EFK_TEXTURE_DEPTH, gpu_, nullptr, 1, 1, false);
        EffekseerRenderer::DepthReconstructionParameter param;
        param.DepthBufferScale = 1.0f;
        param.DepthBufferOffset = 0.0f;
        param.ProjectionMatrix33 = projection.Values[2][2];
        param.ProjectionMatrix34 = projection.Values[3][2];
        param.ProjectionMatrix43 = projection.Values[2][3];
        param.ProjectionMatrix44 = projection.Values[3][3];
        impl->SetDepth(depth_, param);
    }

    void end_draw(gk_efk_draw& draw) {
        Shader& shader = *current_shader_;
        draw.vs_size = static_cast<uint32_t>(shader.vs.size());
        draw.vs_offset = append(uniforms_, shader.vs.data(), shader.vs.size());
        draw.ps_size = static_cast<uint32_t>(shader.ps.size());
        draw.ps_offset = append(uniforms_, shader.ps.data(), shader.ps.size());
        if (!is_distortion(shader.id)) {
            // The fade's weight: without a depth texture (soft particles off) a zero makes the pixel shader skip it; with one the draw
            // tells the host where it is, to zero it when the frame has no scene depth.
            EffekseerRenderer::PixelConstantBuffer probe;
            const size_t weight = reinterpret_cast<const uint8_t*>(&probe.SoftParticleParam.softParticleParams[3]) - reinterpret_cast<const uint8_t*>(&probe);
            float value = 0.0f;
            std::memcpy(&value, uniforms_.data() + draw.ps_offset + weight, sizeof(value));
            if (soft_ && value != 0.0f) {
                draw.soft_offset = static_cast<uint32_t>(weight);
            } else {
                const float zero = 0.0f;
                std::memcpy(uniforms_.data() + draw.ps_offset + weight, &zero, sizeof(zero));
            }
        }
        draws_.push_back(draw);
    }

    static gk_efk_buffer storage_ref(const efk::Backend::ResourceBinder& binder) {
        gk_efk_buffer ref{};
        const auto* storage = std::get_if<efk::Backend::StorageBufferBinder>(&binder);
        if (storage == nullptr || storage->StorageBuffer == nullptr) return ref;
        const auto* buffer = static_cast<const StorageBuffer*>(storage->StorageBuffer.Get());
        ref.id = buffer->id;
        ref.bytes = buffer->bytes;
        ref.read_write = buffer->rw ? 1 : 0;
        ref.data = buffer->data.empty() ? nullptr : buffer->data.data();
        return ref;
    }

    static gk_efk_texref texture_ref(const efk::Backend::ResourceBinder& binder) {
        gk_efk_texref ref{};
        const auto* texture = std::get_if<efk::Backend::TextureBinder>(&binder);
        if (texture == nullptr || texture->Texture == nullptr) return ref;
        const auto* source = static_cast<const Texture*>(texture->Texture.Get());
        ref.kind = source->kind();
        ref.filter = texture->SamplingType == efk::Backend::TextureSamplingType::Linear ? 1 : 0;
        ref.wrap = texture->WrapType == efk::Backend::TextureWrapType::Clamp ? 0 : texture->WrapType == efk::Backend::TextureWrapType::Repeat ? 1 : 2;
        ref.texture = source->handle();
        if (source->kind() == GK_EFK_TEXTURE_DATA) {
            const auto size = source->GetParameter().Size;
            ref.id = source->id();
            ref.data = source->pixels().empty() ? nullptr : source->pixels().data();
            ref.dimension = static_cast<uint8_t>(source->GetParameter().Dimension);
            ref.width = static_cast<uint32_t>(size[0]);
            ref.height = static_cast<uint32_t>(size[1]);
            ref.depth = static_cast<uint32_t>(size[2]);
        }
        return ref;
    }

    size_t capacity() const {
        return draws_.capacity() + vertices_.capacity() + uniforms_.capacity() + dispatches_.capacity() + compute_uniforms_.capacity();
    }

    // Appends 16-byte aligned and returns the offset.
    static uint32_t append(std::vector<uint8_t>& stream, const void* data, size_t bytes) {
        const size_t offset = (stream.size() + 15) & ~static_cast<size_t>(15);
        stream.resize(offset + bytes);
        if (bytes != 0) std::memcpy(stream.data() + offset, data, bytes);
        return static_cast<uint32_t>(offset);
    }

    gk_efk_gpu gpu_;
    efk::RefPtr<Device> device_;
    RenderState* render_state_ = nullptr;
    EffekseerRenderer::StandardRenderer<Recorder, Shader>* standard_ = nullptr;
    std::unique_ptr<Distorting> distorting_;
    Shader* current_shader_ = nullptr;
    efk::Backend::VertexBufferRef vertex_buffer_;
    efk::Backend::IndexBufferRef index_buffer_;
    int32_t stride_ = 0;
    std::array<const Texture*, GK_EFK_TEXTURE_SLOTS> textures_{};
    int32_t texture_count_ = 0;
    uint32_t layer_ = 0;
    uint32_t mirrored_ = 0;
    bool soft_ = false;
    efk::RefPtr<Texture> depth_;
    uint32_t growths_ = 0;
public:
    bool gpu_log_flag = false;
private:
    GpuSystem* gpu_system_ = nullptr;
    std::vector<gk_efk_draw> draws_;
    std::vector<uint8_t> vertices_, uniforms_;
    std::vector<gk_efk_dispatch> dispatches_;
    std::vector<uint8_t> compute_uniforms_;
};

void Device::Dispatch(const efk::Backend::DispatchParameter& parameter) { recorder->record_dispatch(parameter); }
void Device::Draw(const efk::Backend::DrawParameter& parameter) { recorder->record_gpu_draw(parameter); }

ModelRenderer::ModelRenderer(Recorder* renderer) : renderer_(renderer) {
    using Model = EffekseerRenderer::ModelRendererVertexConstantBuffer<kModelInstances>;
    using AdModel = EffekseerRenderer::ModelRendererAdvancedVertexConstantBuffer<kModelInstances>;
    using Pcb = EffekseerRenderer::PixelConstantBuffer;
    using Dcb = EffekseerRenderer::PixelConstantBufferDistortion;
    auto make = [](gk_efk_shader id, size_t vs, size_t ps) {
        auto shader = std::make_unique<Shader>(id);
        shader->SetVertexConstantBufferSize(static_cast<int32_t>(vs));
        shader->SetPixelConstantBufferSize(static_cast<int32_t>(ps));
        return shader;
    };
    ad_lit_ = make(GK_EFK_SHADER_AD_MODEL_LIT, sizeof(AdModel), sizeof(Pcb));
    ad_unlit_ = make(GK_EFK_SHADER_AD_MODEL_UNLIT, sizeof(AdModel), sizeof(Pcb));
    ad_distortion_ = make(GK_EFK_SHADER_AD_MODEL_DISTORTION, sizeof(AdModel), sizeof(Dcb));
    lit_ = make(GK_EFK_SHADER_MODEL_LIT, sizeof(Model), sizeof(Pcb));
    unlit_ = make(GK_EFK_SHADER_MODEL_UNLIT, sizeof(Model), sizeof(Pcb));
    distortion_ = make(GK_EFK_SHADER_MODEL_DISTORTION, sizeof(Model), sizeof(Dcb));
    VertexType = EffekseerRenderer::ModelRendererVertexType::Instancing;
}

void ModelRenderer::BeginRendering(const efk::ModelRenderer::NodeParameter& parameter, int32_t count, void* userData) {
    BeginRendering_(renderer_, parameter, count, userData);
}

void ModelRenderer::Rendering(const efk::ModelRenderer::NodeParameter& parameter, const efk::ModelRenderer::InstanceParameter& instance, void* userData) {
    Rendering_<Recorder>(renderer_, parameter, instance, userData);
}

void ModelRenderer::EndRendering(const efk::ModelRenderer::NodeParameter& parameter, void* userData) {
    if (!parameter.IsExternalMode && parameter.ModelIndex < 0) return;
    efk::ModelRef model;
    if (parameter.IsExternalMode) {
        model = parameter.ExternalModel;
    } else if (parameter.IsProceduralMode) {
        model = parameter.EffectPointer->GetProceduralModel(parameter.ModelIndex);
    } else {
        model = parameter.EffectPointer->GetModel(parameter.ModelIndex);
    }
    if (model == nullptr) return;
    model->StoreBufferToGPU(renderer_->device());
    if (!model->GetIsBufferStoredOnGPU()) return;
    EndRendering_<Recorder, Shader, efk::Model, true, kModelInstances>(
        renderer_, ad_lit_.get(), ad_unlit_.get(), ad_distortion_.get(), lit_.get(), unlit_.get(), distortion_.get(), parameter, userData);
}

} // namespace

struct Renderer {
    efk::RefPtr<Recorder> recorder;
};

Renderer* renderer_create(efk::Manager* manager, const gk_efk_gpu& gpu) {
    auto recorder = efk::MakeRefPtr<Recorder>(gpu);
    if (!recorder->Initialize()) return nullptr;
    manager->SetSpriteRenderer(recorder->CreateSpriteRenderer());
    manager->SetRibbonRenderer(recorder->CreateRibbonRenderer());
    manager->SetRingRenderer(recorder->CreateRingRenderer());
    manager->SetModelRenderer(recorder->CreateModelRenderer());
    manager->SetTrackRenderer(recorder->CreateTrackRenderer());
    manager->SetMaterialLoader(recorder->CreateMaterialLoader());
    if (gpu.gpu_particles && !recorder->install_gpu_particles(manager)) log_once(gpu, recorder->gpu_log_flag, "Effekseer: GPU particles could not start");
    return new Renderer{std::move(recorder)};
}

void renderer_destroy(Renderer* renderer) { delete renderer; }

void renderer_set_light(Renderer* renderer, const efk::Vector3D& direction, efk::Color color, efk::Color ambient) {
    renderer->recorder->SetLightDirection(direction);
    renderer->recorder->SetLightColor(color);
    renderer->recorder->SetLightAmbientColor(ambient);
}

gk_efk_status renderer_record(Renderer* renderer, efk::Manager* manager, const efk::Matrix44& view, const efk::Matrix44& projection,
                              uint32_t layer_mask, efk::Handle only, bool soft_particles, gk_efk_frame* out) {
    return renderer->recorder->record(manager, view, projection, layer_mask, only, soft_particles, out);
}

bool renderer_has_gpu_particles(const Renderer* renderer) { return renderer->recorder->has_gpu_particles(); }

gk_efk_status renderer_record_compute(Renderer* renderer, efk::Manager* manager, int passes, gk_efk_compute_frame* out) {
    return renderer->recorder->record_compute(manager, passes, out);
}

uint32_t renderer_gpu_emitters(Renderer* renderer) { return renderer->recorder->gpu_emitters(); }
int32_t renderer_gpu_particles(Renderer* renderer) { return renderer->recorder->gpu_particles(); }

uint32_t renderer_take_released(Renderer* renderer, uint64_t* out, uint32_t capacity) {
    return renderer->recorder->take_released(out, capacity);
}

} // namespace gk_efk
