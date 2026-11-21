#include "renderer.h"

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

void log_once(const gk_efk_gpu& gpu, bool& flag, const char* message) {
    if (flag) return;
    flag = true;
    if (gpu.log != nullptr) gpu.log(gpu.log_user, message);
}

namespace {

namespace efk = Effekseer;

constexpr int32_t kSquareMax = GK_EFK_SQUARE_MAX;
constexpr int kModelInstances = 40; // the model shaders index mModel_Inst[40]

struct ReleaseQueue {
    std::vector<uint64_t> ids;
};

uint64_t next_id() {
    static uint64_t counter = 0;
    return ++counter;
}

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

class Device final : public efk::Backend::GraphicsDevice {
public:
    std::shared_ptr<ReleaseQueue> queue = std::make_shared<ReleaseQueue>();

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
        impl->isSoftParticleEnabled = false;
        draws_.reserve(512);
        vertices_.reserve(1 << 20);
        uniforms_.reserve(1 << 18);
        return true;
    }

    gk_efk_status record(efk::Manager* manager, const efk::Matrix44& view, const efk::Matrix44& projection, uint32_t layer_mask,
                         efk::Handle only, gk_efk_frame* out) {
        const size_t capacity_before = draws_.capacity() + vertices_.capacity() + uniforms_.capacity();
        draws_.clear();
        vertices_.clear();
        uniforms_.clear();
        SetCameraMatrix(view);
        SetProjectionMatrix(projection);
        efk::Manager::DrawParameter parameter;
        efk::Matrix44::Mul(parameter.ViewProjectionMatrix, view, projection);
        parameter.CameraPosition = GetCameraPosition();
        parameter.CameraFrontDirection = GetCameraFrontDirection();
        parameter.ZNear = 0.0f;
        parameter.ZFar = 1.0f;
        for (uint32_t layer = 0; layer < 32; ++layer) {
            if ((layer_mask & (1u << layer)) == 0) continue;
            layer_ = only >= 0 ? 0 : layer;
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
        if (draws_.capacity() + vertices_.capacity() + uniforms_.capacity() != capacity_before) ++growths_;
        out->draws = draws_.data();
        out->draw_count = static_cast<uint32_t>(draws_.size());
        out->vertices = vertices_.data();
        out->vertex_bytes = static_cast<uint32_t>(vertices_.size());
        out->uniforms = uniforms_.data();
        out->uniform_bytes = static_cast<uint32_t>(uniforms_.size());
        out->growths = growths_;
        return GK_EFK_OK;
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
        draw.blend = static_cast<uint32_t>(state.AlphaBlend);
        draw.cull = static_cast<uint32_t>(state.CullingType);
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

    void end_draw(gk_efk_draw& draw) {
        Shader& shader = *current_shader_;
        draw.vs_size = static_cast<uint32_t>(shader.vs.size());
        draw.vs_offset = append(uniforms_, shader.vs.data(), shader.vs.size());
        draw.ps_size = static_cast<uint32_t>(shader.ps.size());
        draw.ps_offset = append(uniforms_, shader.ps.data(), shader.ps.size());
        if (!is_distortion(shader.id)) {
            // No depth texture: a zero weight makes the pixel shader skip its soft particle fade.
            EffekseerRenderer::PixelConstantBuffer probe;
            const size_t weight = reinterpret_cast<const uint8_t*>(&probe.SoftParticleParam.softParticleParams[3]) - reinterpret_cast<const uint8_t*>(&probe);
            const float zero = 0.0f;
            std::memcpy(uniforms_.data() + draw.ps_offset + weight, &zero, sizeof(zero));
        }
        draws_.push_back(draw);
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
    uint32_t growths_ = 0;
    std::vector<gk_efk_draw> draws_;
    std::vector<uint8_t> vertices_, uniforms_;
};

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
    return new Renderer{std::move(recorder)};
}

void renderer_destroy(Renderer* renderer) { delete renderer; }

void renderer_set_light(Renderer* renderer, const efk::Vector3D& direction, efk::Color color, efk::Color ambient) {
    renderer->recorder->SetLightDirection(direction);
    renderer->recorder->SetLightColor(color);
    renderer->recorder->SetLightAmbientColor(ambient);
}

gk_efk_status renderer_record(Renderer* renderer, efk::Manager* manager, const efk::Matrix44& view, const efk::Matrix44& projection,
                              uint32_t layer_mask, efk::Handle only, gk_efk_frame* out) {
    return renderer->recorder->record(manager, view, projection, layer_mask, only, out);
}

uint32_t renderer_take_released(Renderer* renderer, uint64_t* out, uint32_t capacity) {
    return renderer->recorder->take_released(out, capacity);
}

} // namespace gk_efk
