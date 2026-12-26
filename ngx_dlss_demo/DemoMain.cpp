//----------------------------------------------------------------------------------
// File:        DemoMain.cpp
// SDK Version: 1.1
// Email:       DLSS_support@nvidia.com
// Site:        http://developer.nvidia.com/
//
// Copyright (c) 2019, NVIDIA CORPORATION. All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
//  * Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
//  * Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//  * Neither the name of NVIDIA CORPORATION nor the names of its
//    contributors may be used to endorse or promote products derived
//    from this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS ``AS IS'' AND ANY
// EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE COPYRIGHT OWNER OR
// CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
// EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
// PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
// PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
// OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//
//----------------------------------------------------------------------------------

#include <fstream>
#include <string>
#include <vector>
#include <memory>
#include <sstream>
#include <iomanip>
#include <random>
#include <chrono>
#include <array>
#include <unordered_map>

#if !__linux__
#include <nvapi.h>
#if defined(_WIN32) && USE_DX11
#define GLFW_EXPOSE_NATIVE_WIN32
#include <GLFW/glfw3.h>
#include <GLFW/glfw3native.h>
#include "DebugLayers.h"
#endif
#endif

#if defined(_WIN32) && USE_DX11
#include <dxgi1_2.h>
#include <wrl/client.h>
#endif

#if __linux__
#define ExitProcess exit
#endif

#include <donut/core/vfs/VFS.h>
#include <donut/core/log.h>
#include <donut/engine/CommonRenderPasses.h>
#include <donut/engine/FramebufferFactory.h>
#include <donut/engine/ObjectFile.h>
#include <donut/engine/Scene.h>
#include <donut/engine/ShaderFactory.h>
#include <donut/engine/TextureCache.h>
#include <donut/render/BloomPass.h>
#include <donut/render/CascadedShadowMap.h>
#include <donut/render/DeferredLightingPass.h>
#include <donut/render/DepthPass.h>
#include <donut/render/DrawStrategy.h>
#include <donut/render/EnvironmentMapPass.h>
#include <donut/render/ForwardShadingPass.h>
#include <donut/render/GBufferFillPass.h>
#include <donut/render/LightProbeProcessingPass.h>
#include <donut/render/PixelReadbackPass.h>
#include <donut/render/SkyPass.h>
#include <donut/render/SsaoPass.h>
#include <donut/render/TemporalAntiAliasingPass.h>
#include <donut/render/ToneMappingPasses.h>
#include <donut/app/ApplicationBase.h>
#include <donut/app/Camera.h>
#include <donut/app/DeviceManager.h>
#include <nvrhi/utils.h>
#ifdef DONUT_WITH_HBAO_PLUS
#include <donut/render/plugins/HbaoPlusPass.h>
#endif

using namespace donut;
using namespace donut::math;
using namespace donut::app;
using namespace donut::vfs;
using namespace donut::engine;
using namespace donut::render;

#include <donut/shaders/material_cb.h>

#ifndef DONUT_WITH_NGX
#error This sample is to demonstrate NGX DLSS.  Please configure donut via Cmake to use NGX by setting DONUT_WITH_NGX option to ON
#endif

#include <NGXWrapper.h>
#include "FramePacer.h"
#include "TemporalDiagnostics.h"
#if USE_DX11
#include "ReferenceImage.h"
#include "SceneBench.h"
#endif

#if USE_VK
#include <vulkan/vulkan.h>
#include <nvsdk_ngx_vk.h>
#include <nvrhi/vulkan.h>
#include <nvsdk_ngx_helpers_vk.h>
#endif


// All render target resources are created in here.  Check here for formats.
#include "glue/RenderTargets.hpp"

constexpr float OPTIMAL_RATIO  = -1.0f; // Use the scaling ratio that the NGX Snippet recommends
constexpr float VARIABLE_RATIO = -2.0f; // Use a random variable scaling ratio (between MIN and MAX that the snippet recommends)

constexpr size_t NUM_OFFSET_SEQUENCES = 64; // Use a large number of Halton sequence offsets to accomodate large scaling ratios.

class ObservableGBufferPass : public GBufferFillPass
{
public:
    using GBufferFillPass::GBufferFillPass;
    nvrhi::IBuffer* GetViewBuffer() const { return m_GBufferCB; }
};

#if USE_DX11
class DiagnosticNoMapPass : public GBufferFillPass
{
public:
    enum class Map { Normal, Diffuse, Specular };
private:
    nvrhi::ICommandList* m_Commands;
    std::unordered_map<const Material*, std::unique_ptr<Material>> m_Materials;
    Map m_Map;
    unsigned m_MapCount = 0;
public:
    DiagnosticNoMapPass(nvrhi::IDevice* device, std::shared_ptr<CommonRenderPasses> common,
                        nvrhi::ICommandList* commands, Map map)
        : GBufferFillPass(device, common), m_Commands(commands), m_Map(map) {}

    bool SetupMaterial(const Material* material, nvrhi::GraphicsState& state) override
    {
        auto& copy = m_Materials[material];
        if (!copy)
        {
            copy = std::make_unique<Material>(*material);
            if (m_Map == Map::Normal)
            {
                if (copy->normalsTexture && copy->normalsTexture->texture) ++m_MapCount;
                copy->normalsTexture.reset();
            }
            else if (m_Map == Map::Diffuse)
            {
                if (copy->diffuseTexture && copy->diffuseTexture->texture) ++m_MapCount;
                copy->diffuseTexture.reset();
            }
            else
            {
                if (copy->specularTexture && copy->specularTexture->texture && copy->specularTextureType) ++m_MapCount;
                copy->specularTexture.reset();
                copy->specularTextureType = 0;
            }
            copy->materialConstants = m_Device->createBuffer(
                nvrhi::utils::CreateConstantBufferDesc(sizeof(MaterialConstants), "DiagnosticMaterialConstants"));
            if (!copy->materialConstants)
            {
                temporal_diagnostics::fail_scene_normals("create_material_buffer");
                copy.reset();
                return false;
            }
            UpdateMaterialConstantBuffer(m_Commands, copy.get(), copy->materialConstants);
        }
        return GBufferFillPass::SetupMaterial(copy.get(), state);
    }

    unsigned MapCount() const { return m_MapCount; }
};

class DiagnosticMaterialIdPass : public MaterialIDPass
{
    nvrhi::ICommandList* m_Commands;
    std::unordered_map<const Material*, std::unique_ptr<Material>> m_Materials;
protected:
    nvrhi::GraphicsPipelineHandle CreateGraphicsPipeline(MaterialDomain domain, const IView* view,
        nvrhi::IFramebuffer* framebuffer, const CreateParameters& params) override
    {
        auto base = GBufferFillPass::CreateGraphicsPipeline(domain, view, framebuffer, params);
        if (!base) return nullptr;
        auto desc = base->GetDesc();
        if (domain == MD_ALPHA_TESTED)
            desc.renderState.blendState.alphaToCoverage = true;
        return m_Device->createGraphicsPipeline(desc, framebuffer);
    }
    nvrhi::ShaderHandle CreatePixelShader(ShaderFactory& shaders, const IView*, const CreateParameters&,
                                           MaterialDomain) override
    {
        return shaders.CreateShader(ShaderLocation::FRAMEWORK, "passes/material_id_diagnostic_ps.hlsl", "main",
                                    nullptr, nvrhi::ShaderType::SHADER_PIXEL);
    }
public:
    DiagnosticMaterialIdPass(nvrhi::IDevice* device, std::shared_ptr<CommonRenderPasses> common,
                             nvrhi::ICommandList* commands)
        : MaterialIDPass(device, common), m_Commands(commands) {}

    bool SetupMaterial(const Material* material, nvrhi::GraphicsState& state) override
    {
        auto& copy = m_Materials[material];
        if (!copy)
        {
            copy = std::make_unique<Material>(*material);
            copy->materialConstants = m_Device->createBuffer(
                nvrhi::utils::CreateConstantBufferDesc(sizeof(MaterialConstants), "DiagnosticMaterialIdConstants"));
            if (!copy->materialConstants)
            {
                temporal_diagnostics::fail_scene_subpixel("create_material_buffer");
                copy.reset();
                return false;
            }
            UpdateMaterialConstantBuffer(m_Commands, copy.get(), copy->materialConstants);
        }
        return MaterialIDPass::SetupMaterial(copy.get(), state);
    }
};

class DiagnosticMaterialReferencePass : public DiagnosticMaterialIdPass
{
protected:
    nvrhi::ShaderHandle CreatePixelShader(ShaderFactory& shaders, const IView*, const CreateParameters&,
                                           MaterialDomain) override
    {
        return shaders.CreateShader(ShaderLocation::FRAMEWORK, "passes/material_reference_ps.hlsl", "main",
                                    nullptr, nvrhi::ShaderType::SHADER_PIXEL);
    }
public:
    using DiagnosticMaterialIdPass::DiagnosticMaterialIdPass;
};

class DiagnosticNoAlphaCoveragePass : public DiagnosticMaterialIdPass
{
protected:
    nvrhi::GraphicsPipelineHandle CreateGraphicsPipeline(MaterialDomain domain, const IView* view,
        nvrhi::IFramebuffer* framebuffer, const CreateParameters& params) override
    {
        return GBufferFillPass::CreateGraphicsPipeline(domain, view, framebuffer, params);
    }
public:
    using DiagnosticMaterialIdPass::DiagnosticMaterialIdPass;
};

// E1.5: depth of the opaque (non-alpha-tested) geometry only; the ceiling for the visible-limit count.
class DiagnosticOpaqueDepthPass : public DiagnosticNoAlphaCoveragePass
{
public:
    using DiagnosticNoAlphaCoveragePass::DiagnosticNoAlphaCoveragePass;
    bool SetupMaterial(const Material* material, nvrhi::GraphicsState& state) override
    {
        return material && material->domain != MD_ALPHA_TESTED &&
            DiagnosticNoAlphaCoveragePass::SetupMaterial(material, state);
    }
};

class DiagnosticFrontAlphaPass : public DiagnosticMaterialIdPass, public IGeometryDrawObserver
{
public:
    // Capture: the existing candidate/peel passes. Tie / Deeper / DeeperVisible: depth-test-free additive counting passes.
    enum class Mode { Capture, Tie, Deeper, DeeperVisible };
private:
    Mode m_Mode = Mode::Capture;
    nvrhi::TextureHandle m_PreviousIdentity[3];
    nvrhi::TextureHandle m_PreviousDepth;
    nvrhi::TextureHandle m_OpaqueDepth;
    nvrhi::BufferHandle m_DrawIdBuffer;
    std::unordered_map<const BufferGroup*, uint32_t> m_BufferGroups;
    std::vector<const BufferGroup*> m_GroupList;
    std::vector<temporal_diagnostics::SceneAlphaDraw> m_Draws;
    bool m_ValidDraws = true;
protected:
    nvrhi::GraphicsPipelineHandle CreateGraphicsPipeline(MaterialDomain domain, const IView* view,
        nvrhi::IFramebuffer* framebuffer, const CreateParameters& params) override
    {
        auto pipeline = GBufferFillPass::CreateGraphicsPipeline(domain, view, framebuffer, params);
        if (!pipeline || pipeline->GetDesc().primType != nvrhi::PrimitiveType::TRIANGLE_LIST ||
            pipeline->GetDesc().GS)
        {
            temporal_diagnostics::fail_scene_subpixel("alpha_primitive_topology");
            return nullptr;
        }
        if (m_Mode == Mode::Capture)
            return pipeline;
        auto desc = pipeline->GetDesc();
        desc.renderState.depthStencilState.depthEnable = false;
        desc.renderState.depthStencilState.depthWriteMask = nvrhi::DepthStencilState::DEPTH_WRITE_MASK_ZERO;
        desc.renderState.blendState.alphaToCoverage = false;
        desc.renderState.blendState.blendEnable[0] = true;
        desc.renderState.blendState.srcBlend[0] = nvrhi::BlendState::BLEND_ONE;
        desc.renderState.blendState.destBlend[0] = nvrhi::BlendState::BLEND_ONE;
        desc.renderState.blendState.blendOp[0] = nvrhi::BlendState::BLEND_OP_ADD;
        desc.renderState.blendState.srcBlendAlpha[0] = nvrhi::BlendState::BLEND_ONE;
        desc.renderState.blendState.destBlendAlpha[0] = nvrhi::BlendState::BLEND_ONE;
        desc.renderState.blendState.blendOpAlpha[0] = nvrhi::BlendState::BLEND_OP_ADD;
        return m_Device->createGraphicsPipeline(desc, framebuffer);
    }
    nvrhi::ShaderHandle CreatePixelShader(ShaderFactory& shaders, const IView*, const CreateParameters&,
                                           MaterialDomain) override
    {
        const char* entry = m_Mode == Mode::Tie ? "main_tie" : m_Mode == Mode::Deeper ? "main_deeper" :
                            m_Mode == Mode::DeeperVisible ? "main_deeper_visible" :
                            m_PreviousDepth ? "main_peel" : "main";
        return shaders.CreateShader(ShaderLocation::FRAMEWORK, "passes/material_front_alpha_ps.hlsl",
                                    entry, nullptr, nvrhi::ShaderType::SHADER_PIXEL);
    }
    void CreateViewBindings(nvrhi::BindingLayoutHandle& layout, nvrhi::BindingSetHandle& set,
                            const CreateParameters& params) override
    {
        nvrhi::BindingSetDesc bindings;
        bindings.VS = { nvrhi::BindingSetItem::ConstantBuffer(0, m_GBufferCB) };
        bindings.PS = { nvrhi::BindingSetItem::ConstantBuffer(1, m_GBufferCB),
                        nvrhi::BindingSetItem::ConstantBuffer(2, m_DrawIdBuffer) };
        if (m_PreviousDepth) bindings.PS.push_back(nvrhi::BindingSetItem::Texture_SRV(4, m_PreviousDepth));
        if (m_Mode == Mode::Tie)
            for (uint32_t i = 0; i < 3; ++i)
                bindings.PS.push_back(nvrhi::BindingSetItem::Texture_SRV(5 + i, m_PreviousIdentity[i]));
        if (m_Mode == Mode::DeeperVisible && m_OpaqueDepth)
            bindings.PS.push_back(nvrhi::BindingSetItem::Texture_SRV(8, m_OpaqueDepth));
        bindings.trackLiveness = params.trackLiveness;
        nvrhi::utils::CreateBindingSetAndLayout(m_Device, bindings, layout, set);
    }
public:
    using DiagnosticMaterialIdPass::DiagnosticMaterialIdPass;
    void SetPreviousDepth(nvrhi::ITexture* depth) { m_PreviousDepth = depth; }
    void SetOpaqueDepth(nvrhi::ITexture* depth) { m_OpaqueDepth = depth; }
    void SetMode(Mode mode) { m_Mode = mode; }
    void SetPreviousIdentity(nvrhi::ITexture* material, nvrhi::ITexture* positionPrimitive, nvrhi::ITexture* draw)
    {
        m_PreviousIdentity[0] = material;
        m_PreviousIdentity[1] = positionPrimitive;
        m_PreviousIdentity[2] = draw;
    }
    bool PrepareDrawIdentity(const std::vector<MeshInfo*>& meshes)
    {
        m_DrawIdBuffer = m_Device->createBuffer(
            nvrhi::utils::CreateConstantBufferDesc(16, "DiagnosticAlphaDrawId"));
        if (!m_DrawIdBuffer)
            return false;
        for (const auto* mesh : meshes)
        {
            if (!mesh || !mesh->buffers)
                return false;
            if (m_BufferGroups.find(mesh->buffers) == m_BufferGroups.end())
            {
                m_BufferGroups.emplace(mesh->buffers, static_cast<uint32_t>(m_BufferGroups.size() + 1));
                m_GroupList.push_back(mesh->buffers);
            }
        }
        return true;
    }
    void BeforeDraw(nvrhi::ICommandList* commands, const Material* material, const BufferGroup* buffers,
                    const nvrhi::DrawArguments& args) override
    {
        const auto group = m_BufferGroups.find(buffers);
        if (!commands || !material || material->materialID <= 0 || group == m_BufferGroups.end() ||
            args.instanceCount != 1 || m_Draws.size() >= 16777216)
        {
            m_ValidDraws = false;
            return;
        }
        m_Draws.push_back({ static_cast<uint32_t>(material->materialID), group->second,
                            args.startIndexLocation, args.startVertexLocation, args.startInstanceLocation,
                            args.vertexCount, args.instanceCount });
        const uint32_t constants[4] = { static_cast<uint32_t>(m_Draws.size()), 0, 0, 0 };
        commands->writeBuffer(m_DrawIdBuffer, constants, sizeof(constants));
    }
    bool ValidDraws() const { return m_ValidDraws && !m_Draws.empty(); }
    const std::vector<temporal_diagnostics::SceneAlphaDraw>& Draws() const { return m_Draws; }
    const std::vector<const BufferGroup*>& Groups() const { return m_GroupList; }
    bool SetupMaterial(const Material* material, nvrhi::GraphicsState& state) override
    {
        return material && material->domain == MD_ALPHA_TESTED &&
            DiagnosticMaterialIdPass::SetupMaterial(material, state);
    }
};

// E1.6: identity of the ORIGINAL G-buffer pass. Same geometry, view and vertex shader as GBufferFillPass, but the original
// depth is bound read-only with depth func EQUAL: only the fragments that produced the kept depth pass. The pixel shader
// replicates the original clip; alpha-to-coverage is replicated for alpha-tested materials (SV_Target0.a = opacity, like the
// original diffuse channel). Mode::Identity writes (materialID, SV_PrimitiveID, draw ordinal, 1) to an RGBA32_UINT target
// (last passing fragment wins); Mode::Count adds 1 per passing fragment to an RGBA32F target (count > 1 = ambiguous).
// Known differences from the original pass: draws are not batched (the observer disables batching, so instanced runs become
// single draws; rasterization is identical), and SV_Target0 is a separate texture of the slot-0 format, so the original
// G-buffer is never bound or written.
class DiagnosticGBufferIdentityPass : public DiagnosticMaterialIdPass, public IGeometryDrawObserver
{
public:
    enum class Mode { Identity, Count };
private:
    Mode m_Mode = Mode::Identity;
    nvrhi::BufferHandle m_DrawIdBuffer;
    std::unordered_map<const BufferGroup*, uint32_t> m_BufferGroups;
    std::vector<const BufferGroup*> m_GroupList;
    std::vector<temporal_diagnostics::SceneAlphaDraw> m_Draws;
    bool m_ValidDraws = true;
protected:
    nvrhi::GraphicsPipelineHandle CreateGraphicsPipeline(MaterialDomain domain, const IView* view,
        nvrhi::IFramebuffer* framebuffer, const CreateParameters& params) override
    {
        auto pipeline = GBufferFillPass::CreateGraphicsPipeline(domain, view, framebuffer, params);
        if (!pipeline || pipeline->GetDesc().primType != nvrhi::PrimitiveType::TRIANGLE_LIST ||
            pipeline->GetDesc().GS)
        {
            temporal_diagnostics::fail_scene_subpixel("identity_primitive_topology");
            return nullptr;
        }
        auto desc = pipeline->GetDesc();
        auto& depthState = desc.renderState.depthStencilState;
        depthState.depthFunc = nvrhi::DepthStencilState::COMPARISON_EQUAL;
        depthState.depthWriteMask = nvrhi::DepthStencilState::DEPTH_WRITE_MASK_ZERO;
        depthState.stencilEnable = false;
        desc.renderState.blendState.alphaToCoverage = domain == MD_ALPHA_TESTED;
        if (m_Mode == Mode::Count)
        {
            auto& blend = desc.renderState.blendState;
            blend.blendEnable[1] = true;
            blend.srcBlend[1] = nvrhi::BlendState::BLEND_ONE;
            blend.destBlend[1] = nvrhi::BlendState::BLEND_ONE;
            blend.blendOp[1] = nvrhi::BlendState::BLEND_OP_ADD;
            blend.srcBlendAlpha[1] = nvrhi::BlendState::BLEND_ONE;
            blend.destBlendAlpha[1] = nvrhi::BlendState::BLEND_ONE;
            blend.blendOpAlpha[1] = nvrhi::BlendState::BLEND_OP_ADD;
        }
        return m_Device->createGraphicsPipeline(desc, framebuffer);
    }
    nvrhi::ShaderHandle CreatePixelShader(ShaderFactory& shaders, const IView*, const CreateParameters&,
                                           MaterialDomain) override
    {
        return shaders.CreateShader(ShaderLocation::FRAMEWORK, "passes/gbuffer_identity_ps.hlsl",
                                    m_Mode == Mode::Count ? "main_count" : "main_identity", nullptr,
                                    nvrhi::ShaderType::SHADER_PIXEL);
    }
    void CreateViewBindings(nvrhi::BindingLayoutHandle& layout, nvrhi::BindingSetHandle& set,
                            const CreateParameters& params) override
    {
        nvrhi::BindingSetDesc bindings;
        bindings.VS = { nvrhi::BindingSetItem::ConstantBuffer(0, m_GBufferCB) };
        bindings.PS = { nvrhi::BindingSetItem::ConstantBuffer(2, m_DrawIdBuffer) };
        bindings.trackLiveness = params.trackLiveness;
        nvrhi::utils::CreateBindingSetAndLayout(m_Device, bindings, layout, set);
    }
public:
    using DiagnosticMaterialIdPass::DiagnosticMaterialIdPass;
    void SetMode(Mode mode) { m_Mode = mode; }
    bool PrepareDrawIdentity(const std::vector<MeshInfo*>& meshes)
    {
        m_DrawIdBuffer = m_Device->createBuffer(
            nvrhi::utils::CreateConstantBufferDesc(16, "DiagnosticGBufferIdentityDrawId"));
        if (!m_DrawIdBuffer)
            return false;
        for (const auto* mesh : meshes)
        {
            if (!mesh || !mesh->buffers)
                return false;
            if (m_BufferGroups.find(mesh->buffers) == m_BufferGroups.end())
            {
                m_BufferGroups.emplace(mesh->buffers, static_cast<uint32_t>(m_BufferGroups.size() + 1));
                m_GroupList.push_back(mesh->buffers);
            }
        }
        return true;
    }
    void BeforeDraw(nvrhi::ICommandList* commands, const Material* material, const BufferGroup* buffers,
                    const nvrhi::DrawArguments& args) override
    {
        const auto group = m_BufferGroups.find(buffers);
        if (!commands || !material || material->materialID <= 0 || group == m_BufferGroups.end() ||
            args.instanceCount != 1 || m_Draws.size() >= 16777216)
        {
            m_ValidDraws = false;
            return;
        }
        m_Draws.push_back({ static_cast<uint32_t>(material->materialID), group->second,
                            args.startIndexLocation, args.startVertexLocation, args.startInstanceLocation,
                            args.vertexCount, args.instanceCount });
        const uint32_t constants[4] = { static_cast<uint32_t>(m_Draws.size()), 0, 0, 0 };
        commands->writeBuffer(m_DrawIdBuffer, constants, sizeof(constants));
    }
    bool ValidDraws() const { return m_ValidDraws && !m_Draws.empty(); }
    const std::vector<temporal_diagnostics::SceneAlphaDraw>& Draws() const { return m_Draws; }
    const std::vector<const BufferGroup*>& Groups() const { return m_GroupList; }
};

class DiagnosticObjectIdPass : public GBufferFillPass
{
protected:
    nvrhi::GraphicsPipelineHandle CreateGraphicsPipeline(MaterialDomain domain, const IView* view,
        nvrhi::IFramebuffer* framebuffer, const CreateParameters& params) override
    {
        auto base = GBufferFillPass::CreateGraphicsPipeline(domain, view, framebuffer, params);
        if (!base)
            return nullptr;
        auto desc = base->GetDesc();
        desc.renderState.depthStencilState.depthFunc = nvrhi::DepthStencilState::COMPARISON_EQUAL;
        for (auto& mask : desc.renderState.blendState.colorWriteEnable)
            mask = static_cast<nvrhi::BlendState::ColorMask>(0);
        return m_Device->createGraphicsPipeline(desc, framebuffer);
    }

public:
    using GBufferFillPass::GBufferFillPass;
};
#endif

struct PERF_QUALITY_ITEM
{
    NVSDK_NGX_PerfQuality_Value PerfQuality;
    const char *                PerfQualityText;
    bool                        PerfQualityAllowed;
    bool                        PerfQualityDynamicAllowed;
};

struct UIData
{
    enum class                            AntiAliasingMode {NONE,TEMPORAL,DLSS,};
    static constexpr float                ScaleRatios[] = {OPTIMAL_RATIO, VARIABLE_RATIO, 1.f/3.f, 1.f/2.f, 1.75f/3.f, 2.f/3.f, 1.f};
    bool                                  ShowUI = true;
    bool                                  EnableSsao = true;
    struct SsaoParameters                 SsaoParameters;
    struct ToneMappingParameters          ToneMappingParams;
    struct TemporalAntiAliasingParameters TemporalAntiAliasingParams;
    enum AntiAliasingMode                 AntiAliasingMode = AntiAliasingMode::DLSS;
    float                                 ScaleRatio = ScaleRatios[0];
    bool                                  PreTonemapping = true;
    bool                                  OverrideLodBias = false;
    float                                 DefaultLodBias = 0.0f;
    float                                 ForcedLodBias = 0.0f;
    bool                                  ForceReset     = false;
    bool                                  EnableVsync = false;
    unsigned                              FrameLimit = 240;
    bool                                  DiagnosticCameraMotion = false;
    bool                                  DiagnosticModeCycle = false;
    bool                                  DiagnosticTimedCycle = false;
    bool                                  DiagnosticSceneInventory = false;
    bool                                  DiagnosticObjects = false;
    bool                                  DiagnosticObjectIds = false;
    bool                                  DiagnosticOverlapSelftest = false;
    bool                                  DiagnosticClearStencil = false;
    bool                                  DiagnosticHistoryResets = false;
    bool                                  DiagnosticResize = false;
    bool                                  DiagnosticHud = false;
    bool                                  DiagnosticNoMvClear = false; // E1.3: skip the frame-1 MV clear (diagnostic only)
    bool                                  ShaderReloadRequested = false;
    bool                                  EnableProceduralSky = true;
    bool                                  EnableBloom = true;
    float                                 BloomSigma = 32.f;
    bool                                  EnableTranslucency = true;
    bool                                  EnableMaterialEvents = false;
    bool                                  EnableShadows = true;
    float                                 AmbientIntensity = 0.2f;
    float                                 LightProbeDiffuseScale = 1.f;
    float                                 LightProbeSpecularScale = 1.f;
    float                                 CsmExponent = 4.f;
    bool                                  EnableAutoExposure = false;    
    NVSDK_NGX_DLSS_Hint_Render_Preset     RenderPresetSelected = NVSDK_NGX_DLSS_Hint_Render_Preset_Default;
    bool                                  RenderPresetSelectionHasChanged = false;
    std::map<NVSDK_NGX_DLSS_Hint_Render_Preset , const char*> RENDER_PRESET_MAP =
        {
            {NVSDK_NGX_DLSS_Hint_Render_Preset_Default, "Default"},
            {NVSDK_NGX_DLSS_Hint_Render_Preset_E,       "Render Preset E"},
            {NVSDK_NGX_DLSS_Hint_Render_Preset_F,       "Render Preset F"},
            {NVSDK_NGX_DLSS_Hint_Render_Preset_J,       "Render Preset J"},
            {NVSDK_NGX_DLSS_Hint_Render_Preset_K,       "Render Preset K"},
            {NVSDK_NGX_DLSS_Hint_Render_Preset_L,       "Render Preset L"},
            {NVSDK_NGX_DLSS_Hint_Render_Preset_M,       "Render Preset M"}
    };

    int                                   PerfModeListIdx = 0;
    std::vector<PERF_QUALITY_ITEM>        PERF_QUALITY_LIST =
        {   
            {NVSDK_NGX_PerfQuality_Value_MaxPerf,          "Performance", false, false},
            {NVSDK_NGX_PerfQuality_Value_Balanced,         "Balanced"   , false, false},
            {NVSDK_NGX_PerfQuality_Value_MaxQuality,       "Quality"    , false, false},
            {NVSDK_NGX_PerfQuality_Value_UltraPerformance, "UltraPerf"  , false, false},
            {NVSDK_NGX_PerfQuality_Value_DLAA,             "DLAA"       , false, false},
        };

    std::string                           ScreenshotFileName = "";

};

class FeatureDemo : public ApplicationBase
{
private:
    typedef ApplicationBase Super;

    std::unique_ptr<MediaFolder>        m_MediaFolder;
    std::string                         m_CurrentSceneName;
    std::shared_ptr<Scene>              m_Scene;
    std::shared_ptr<ShaderFactory>      m_ShaderFactory;
    std::shared_ptr<DirectionalLight>   m_SunLight;
    std::shared_ptr<CascadedShadowMap>  m_ShadowMap;
    std::shared_ptr<FramebufferFactory> m_ShadowFramebuffer;
    std::shared_ptr<DepthPass>          m_ShadowDepthPass;
    std::shared_ptr<InstancedOpaqueDrawStrategy> m_OpaqueDrawStrategy;
    std::shared_ptr<TransparentDrawStrategy> m_TransparentDrawStrategy;
    std::unique_ptr<RenderTargets>      m_RenderTargets;
    std::shared_ptr<ForwardShadingPass> m_ForwardPass;
    std::unique_ptr<ObservableGBufferPass> m_GBufferPass;
    std::unique_ptr<DeferredLightingPass> m_DeferredLightingPass;
    std::unique_ptr<SkyPass>            m_SkyPass;
    std::unique_ptr<EnvironmentMapPass> m_EnvironmentMapPass;
    std::unique_ptr<TemporalAntiAliasingPass> m_TemporalAntiAliasingPass;
    std::unique_ptr<BloomPass>          m_BloomPass;
    std::unique_ptr<ToneMappingPass>    m_ToneMappingPass;
    std::unique_ptr<SsaoPass>           m_SsaoPass;
    std::shared_ptr<LightProbeProcessingPass> m_LightProbePass;
#ifdef DONUT_WITH_HBAO_PLUS
    std::unique_ptr<HbaoPlusPass>       m_HbaoPlusPass;
#endif

    std::unique_ptr<NGXWrapper>         m_NGXWrapper;
    std::shared_ptr<IView>              m_View;
    std::shared_ptr<IView>              m_ViewPrevious;
    std::shared_ptr<IView>              m_TonemappingView;

    std::unordered_map<nvrhi::ITexture*, nvrhi::BindingSetHandle> m_GBufferBindingSets;

    nvrhi::CommandListHandle            m_CommandList;
    bool                                m_PreviousViewsValid = false;
    FPSCamera                           m_Camera;
    dm::affine3                         m_CameraPreviousMatrix = dm::affine3::identity(); // E1.3: was uninitialized (affine() {}), read before the first AdvanceFrame
    degrees_f                           m_CameraVerticalFov = 60.f;
    float3                              m_AmbientTop = 0.f;
    float3                              m_AmbientBottom = 0.f;
    bool                                m_SharpeningOn = false;
    bool                                m_AutoExposureOn = false;
    int                                 m_FrameIndex = 0;
#if USE_DX11
    uint64_t                            m_DiagnosticFrame = 0;
    bool                                m_DiagnosticAaFallbackLogged = false;
    int64_t                             m_DiagnosticFrameIntervalNs = 0;
    float                               m_DiagnosticAnimationDeltaSeconds = 0.f;
    unsigned                            m_DiagnosticResizeStep = 0;
    int                                 m_DiagnosticOriginalWidth = 0, m_DiagnosticOriginalHeight = 0;
    uint64_t                            m_DiagnosticCycleFrame = 0;
    std::chrono::steady_clock::time_point m_DiagnosticCycleStart {};
    int                                 m_DiagnosticTimedStep = -1;
    int64_t                             m_DiagnosticElapsedMs = -1;
    struct DiagnosticObject
    {
        MeshInstance* instance = nullptr;
        dm::affine3 baseTransform;
        float3 delta = float3(0.f);
    };
    std::array<DiagnosticObject, 2>     m_DiagnosticObjects {};
    std::array<std::unique_ptr<DiagnosticObjectIdPass>, 2> m_DiagnosticObjectIdPasses {};
    uint64_t                            m_DiagnosticObjectFrame = 0;
    // E1.14f scene bench: null unless OPTISCALER_DEMO_SCENE_BENCH is set.
    std::unique_ptr<scene_bench::Bench> m_Bench;
    // E1.14f comparison: set by quality= of OPTISCALER_DEMO_SR_TEST; the last sr_render line printed.
    bool                                m_SrReportQuality = false;
    std::string                         m_SrLastRender;
    uint64_t                            m_DiagnosticResetFrame = 0;
    std::mt19937                        m_DiagnosticRandom { 0x5EEDu };
    float2                              m_DiagnosticRandomStart = float2(0.f);
    float2                              m_DiagnosticRandomTarget = float2(0.f);
#endif
    float                               m_PreviousLodBias = 0.f;
    dm::int2                            m_PreviousCreationTimeSize = {~0, ~0, };
    int                                 m_PreviousAAMode = static_cast<int>(UIData::AntiAliasingMode::DLSS);
    int                                 m_PreviousDlssQuality = -1;

    std::shared_ptr<LoadedTexture>      m_EnvironmentMap;

    UIData&                             m_ui;
    FramePacer m_FramePacer { [](const char* operation, unsigned long error) {
        log::warning("Frame pacing: %s failed (%lu); using standard sleep", operation, error);
    } };

    std::map<NVSDK_NGX_PerfQuality_Value, DlssRecommendedSettings> m_RecommendedSettingsMap;
    dm::int2                            m_recommendedSettingsLastSize = {~0, ~0, }; // in case we need to refresh the recommended settings map

    bool m_bUseNgxSdkExtApi;
    std::default_random_engine          m_Generator;
    bool m_WindowedBoundsInitialized = false;
    int m_WindowedX = 0;
    int m_WindowedY = 0;
    int m_WindowedWidth = 0;
    int m_WindowedHeight = 0;

    void InitializeWindowedBounds(const DeviceCreationParameters& deviceParams)
    {
        if (m_WindowedBoundsInitialized)
            return;

        m_WindowedX = (deviceParams.windowPosX != -1) ? deviceParams.windowPosX : 50;
        m_WindowedY = (deviceParams.windowPosY != -1) ? deviceParams.windowPosY : 50;
        m_WindowedWidth = static_cast<int>(deviceParams.backBufferWidth);
        m_WindowedHeight = static_cast<int>(deviceParams.backBufferHeight);
        m_WindowedBoundsInitialized = true;
    }

    void CaptureWindowedBounds(GLFWwindow* window)
    {
        glfwGetWindowPos(window, &m_WindowedX, &m_WindowedY);
        glfwGetWindowSize(window, &m_WindowedWidth, &m_WindowedHeight);
        m_WindowedBoundsInitialized = true;
    }

    void ToggleVulkanFullscreen()
    {
        DeviceManager* deviceManager = GetDeviceManager();
        if (!deviceManager || deviceManager->GetGraphicsAPI() != nvrhi::GraphicsAPI::VULKAN)
            return;

        GLFWwindow* window = deviceManager->GetWindow();
        if (!window)
            return;

        GLFWmonitor* monitor = glfwGetWindowMonitor(window);
        if (!monitor)
        {
            GLFWmonitor* primaryMonitor = glfwGetPrimaryMonitor();
            const GLFWvidmode* mode = primaryMonitor ? glfwGetVideoMode(primaryMonitor) : nullptr;
            if (!mode)
                return;

            CaptureWindowedBounds(window);
            glfwSetWindowMonitor(window, primaryMonitor, 0, 0, m_WindowedWidth, m_WindowedHeight, mode->refreshRate);
        }
        else
        {
            glfwSetWindowMonitor(window, nullptr, m_WindowedX, m_WindowedY, m_WindowedWidth, m_WindowedHeight, GLFW_DONT_CARE);
        }
    }

public:

    FeatureDemo(DeviceManager* deviceManager, UIData& ui, bool useNgxSdkExtApi, const DeviceCreationParameters& deviceParams)
        : Super(deviceManager)
        , m_ui(ui)
        , m_bUseNgxSdkExtApi(useNgxSdkExtApi)
    {
        InitializeWindowedBounds(deviceParams);

        std::shared_ptr<NativeFileSystem> nativeFS = std::make_shared<NativeFileSystem>();

        std::filesystem::path mediaPath = FindMediaFolder("media/sponza.json");
        std::filesystem::path frameworkShaderPath = FindDirectoryWithShaderBin(GetDevice()->getGraphicsAPI(), *nativeFS, GetDirectoryWithExecutable(), "donut/shaders", "blit_ps");

        std::shared_ptr<RootFileSystem> rootFS = std::make_shared<RootFileSystem>();
        rootFS->mount("/media", mediaPath);
        rootFS->mount("/shaders/framework", frameworkShaderPath);

        m_MediaFolder = std::make_unique<MediaFolder>(rootFS, "/media");
        if (m_MediaFolder->GetAvailableScenes().empty())
            ExitProcess(1);

        m_TextureCache = std::make_shared<TextureCache>(GetDevice(), rootFS);

        m_ShaderFactory = std::make_shared<ShaderFactory>(GetDevice(), rootFS, "/shaders/framework", "");
        m_CommonPasses = std::make_shared<CommonRenderPasses>(GetDevice(), m_ShaderFactory);

        m_ShadowMap = std::make_shared<CascadedShadowMap>(GetDevice(), 2048, 4, 0, nvrhi::Format::D24S8);

        m_ShadowFramebuffer = std::make_shared<FramebufferFactory>(GetDevice());
        m_ShadowFramebuffer->DepthTarget = m_ShadowMap->GetTexture();

        DepthPass::CreateParameters shadowDepthParams;
        shadowDepthParams.rasterState.slopeScaledDepthBias = 4.f;
        shadowDepthParams.rasterState.depthBias = 100;
        m_ShadowDepthPass = std::make_shared<DepthPass>(GetDevice(), m_CommonPasses);
        m_ShadowDepthPass->Init(*m_ShaderFactory, *m_ShadowFramebuffer, m_ShadowMap->GetView(), shadowDepthParams);

#ifdef DONUT_WITH_HBAO_PLUS
        m_HbaoPlusPass = std::make_unique<HbaoPlusPass>(GetDevice());
#endif

        // Create and initialize NGX library
        m_NGXWrapper.reset();
        m_NGXWrapper = std::make_unique<NGXWrapper>(GetDevice());


        m_CommandList = GetDevice()->createCommandList();

        m_Camera.SetMoveSpeed(3.0f);

        // E1.14f comparison: OPTISCALER_DEMO_SR_TEST quality=performance|balanced|quality|ultraperformance picks the DLSS mode
        // from outside and makes the demo print what it really renders (sr_render lines). An unknown name ends the program.
        {
            wchar_t value[256] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_SR_TEST", value, 256);
            const std::wstring text = size != 0 && size < 256 ? L";" + std::wstring(value) + L";" : std::wstring();
            const size_t at = text.find(L";quality=");
            if (at != std::wstring::npos)
            {
                const std::wstring name = text.substr(at + 9, text.find(L';', at + 1) - at - 9);
                // The order of PERF_QUALITY_LIST.
                static const wchar_t* const names[] = { L"performance", L"balanced", L"quality", L"ultraperformance" };
                int index = -1;
                for (int i = 0; i < 4; ++i)
                    if (name == names[i])
                        index = i;
                if (index < 0)
                {
                    printf("sr_error quality=%ls\n", name.c_str());
                    fflush(stdout);
                    ExitProcess(3);
                }
                m_ui.PerfModeListIdx = index;
                m_SrReportQuality = true;
            }
        }

#if USE_DX11
        m_Bench = scene_bench::Bench::FromEnvironment(GetDevice(), m_CommonPasses, m_ShaderFactory);
        if (m_Bench)
        {
            // The bench drives the meshes and the camera itself.
            m_ui.ShowUI = false;
            m_ui.DiagnosticObjects = false;
            m_ui.DiagnosticCameraMotion = false;
        }
#endif

        SetAsynchronousLoadingEnabled(true);
        SetCurrentSceneName("sponza.json");

        // Load the environment map
        m_EnvironmentMap = m_TextureCache->LoadTextureFromFileDeferred(m_MediaFolder->GetPath() / "EnvironmentMap.dds", true);

    }

    std::string GetCurrentSceneName() const
    {
        return m_CurrentSceneName;
    }

    void SetCurrentSceneName(const std::string& sceneName)
    {
        if (m_CurrentSceneName == sceneName)
            return;

        m_CurrentSceneName = sceneName;

        BeginLoadingScene(m_MediaFolder->GetFileSystem(), m_MediaFolder->GetPath() / m_CurrentSceneName);
    }

    MediaFolder& GetMediaFolder() const
    {
        return *m_MediaFolder;
    }

    // E1.14e1b, OPTISCALER_DEMO_MENU_TEST: input=<file> records every key and mouse event the game receives (the evidence
    // that an add-on menu keeps them from the game), cursor=hidden|disabled is a game that hides or captures the mouse.
    double m_SrMouseX = 0.0, m_SrMouseY = 0.0;

    static std::wstring MenuTestValue(const wchar_t* key)
    {
        wchar_t value[512] = {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_MENU_TEST", value, 512);
        if (size == 0 || size >= 512)
            return std::wstring();
        const std::wstring text(value);
        const size_t at = text.find(key);
        if (at == std::wstring::npos)
            return std::wstring();
        const size_t from = at + wcslen(key);
        return text.substr(from, text.find(L';', from) == std::wstring::npos ? std::wstring::npos : text.find(L';', from) - from);
    }

    void LogGameInput(const char* kind, int a, int b)
    {
        static const std::wstring path = MenuTestValue(L"input=");
        if (path.empty())
            return;
        std::ofstream file(path, std::ios::app);
        file << kind << ' ' << a << ' ' << b << '\n';
    }

    virtual bool KeyboardUpdate(int key, int scancode, int action, int mods) override
    {
        LogGameInput("key", key, action);
        if (key == GLFW_KEY_ENTER && action == GLFW_PRESS && (mods & GLFW_MOD_ALT))
        {
            DeviceManager* deviceManager = GetDeviceManager();
            if (deviceManager && deviceManager->GetGraphicsAPI() == nvrhi::GraphicsAPI::VULKAN)
            {
                ToggleVulkanFullscreen();
                return true;
            }
            return false;
        }

        if (key == GLFW_KEY_GRAVE_ACCENT && action == GLFW_PRESS)
        {
            m_ui.ShowUI = !m_ui.ShowUI;
            return true;
        }

        m_Camera.KeyboardUpdate(key, scancode, action, mods);
        return true;
    }

    virtual bool MousePosUpdate(double xpos, double ypos) override
    {
        LogGameInput("move", static_cast<int>(xpos), static_cast<int>(ypos));
        m_SrMouseX = xpos;
        m_SrMouseY = ypos;
        m_Camera.MousePosUpdate(xpos, ypos);
        return true;
    }

    virtual bool MouseScrollUpdate(double xoffset, double yoffset) override
    {
        LogGameInput("wheel", static_cast<int>(xoffset), static_cast<int>(yoffset));
        return false;
    }

    virtual bool KeyboardCharInput(unsigned int unicode, int mods) override
    {
        LogGameInput("char", static_cast<int>(unicode), mods);
        return false;
    }

    virtual bool MouseButtonUpdate(int button, int action, int mods) override
    {
        LogGameInput("button", button, action);
        static const std::wstring srTest = [] { wchar_t value[256] = {}; const DWORD size = GetEnvironmentVariableW(
            L"OPTISCALER_DEMO_SR_TEST", value, 256); return size != 0 && size < 256 ? std::wstring(value) : std::wstring(); }();
        if (!srTest.empty() && action == GLFW_PRESS)
        {
            // E1.14f1: which pixel of the game's image got the click, as a game would compute it: from the cursor it polls
            // and from the position in the window messages, over the client size it sees.
            HWND window = glfwGetWin32Window(GetDeviceManager()->GetWindow());
            POINT poll = {};
            RECT client = {};
            GetCursorPos(&poll);
            const POINT screen = poll;
            ScreenToClient(window, &poll);
            GetClientRect(window, &client);
            int width = 0, height = 0;
            GetDeviceManager()->GetWindowDimensions(width, height);
            if (client.right > 0 && client.bottom > 0)
            {
                // The two other ways a program asks where the cursor is.
                CURSORINFO info = { sizeof(info) };
                GetCursorInfo(&info);
                POINT other = info.ptScreenPos;
                const DWORD packed = GetMessagePos();
                POINT queued = { static_cast<short>(LOWORD(packed)), static_cast<short>(HIWORD(packed)) };
                ScreenToClient(window, &other);
                ScreenToClient(window, &queued);
                printf("sr_click_other pixel_info=%d,%d pixel_msgpos=%d,%d\n",
                       static_cast<int>(static_cast<double>(other.x) * width / client.right),
                       static_cast<int>(static_cast<double>(other.y) * height / client.bottom),
                       static_cast<int>(static_cast<double>(queued.x) * width / client.right),
                       static_cast<int>(static_cast<double>(queued.y) * height / client.bottom));
                printf("sr_click msg=%.0f,%.0f poll=%ld,%ld screen=%ld,%ld client=%ldx%ld bb=%dx%d pixel_msg=%d,%d pixel_poll=%d,%d\n",
                       m_SrMouseX, m_SrMouseY, poll.x, poll.y, screen.x, screen.y, client.right, client.bottom, width, height,
                       static_cast<int>(m_SrMouseX * width / client.right), static_cast<int>(m_SrMouseY * height / client.bottom),
                       static_cast<int>(static_cast<double>(poll.x) * width / client.right),
                       static_cast<int>(static_cast<double>(poll.y) * height / client.bottom));
            }
            fflush(stdout);
        }
        m_Camera.MouseButtonUpdate(button, action, mods);
        return true;
    }

    virtual void Animate(float fElapsedTimeSeconds) override
    {
        // E1.14b2, OPTISCALER_DEMO_FG_TEST: fps=N caps the base rate, hold=N moves the camera only every Nth frame (repeated
        // images, the control of the distinct-frame meter), strafe=X moves it X units per frame sideways.
        static const auto fgTest = [] { wchar_t value[256] = {}; const DWORD size = GetEnvironmentVariableW(
            L"OPTISCALER_DEMO_FG_TEST", value, 256); return size != 0 && size < 256 ? std::wstring(value) : std::wstring(); }();
        static const auto fgValue = [](const std::wstring& text, const wchar_t* key)
        { const size_t at = text.find(key); return at == std::wstring::npos ? 0.f : float(_wtof(text.c_str() + at + wcslen(key))); };
        static const float fgFps = fgValue(fgTest, L"fps="), fgHold = fgValue(fgTest, L"hold="), fgStrafe = fgValue(fgTest, L"strafe=");
        const auto frameIntervalNs = m_FramePacer.wait(fgFps >= 1.f ? static_cast<unsigned>(fgFps) : m_ui.FrameLimit);
#if USE_DX11
        m_DiagnosticFrameIntervalNs = frameIntervalNs;
        m_DiagnosticAnimationDeltaSeconds = fElapsedTimeSeconds;
        if (frameIntervalNs != 0 && temporal_diagnostics::enabled(GetDevice()))
            temporal_diagnostics::log_frame_pacing(m_ui.FrameLimit, frameIntervalNs);
        if (m_ui.DiagnosticResize && temporal_diagnostics::enabled(GetDevice()))
        {
            GLFWwindow* window = GetDeviceManager()->GetWindow();
            if (m_DiagnosticResizeStep == 0 && m_DiagnosticFrame >= 120)
            {
                glfwGetWindowSize(window, &m_DiagnosticOriginalWidth, &m_DiagnosticOriginalHeight);
                const int width = m_DiagnosticOriginalWidth + 160;
                const int height = m_DiagnosticOriginalHeight + 90;
                temporal_diagnostics::log_resize_request(1, width, height);
                glfwSetWindowSize(window, width, height);
                ++m_DiagnosticResizeStep;
            }
            else if (m_DiagnosticResizeStep == 1 && m_DiagnosticFrame >= 240)
            {
                temporal_diagnostics::log_resize_request(2, m_DiagnosticOriginalWidth, m_DiagnosticOriginalHeight);
                glfwSetWindowSize(window, m_DiagnosticOriginalWidth, m_DiagnosticOriginalHeight);
                ++m_DiagnosticResizeStep;
            }
        }
#endif
        m_Camera.Animate(fElapsedTimeSeconds);
        static unsigned fgFrame = 0;
        ++fgFrame;
        static const bool srNoUi = [] { wchar_t value[256] = {}; const DWORD size = GetEnvironmentVariableW(
            L"OPTISCALER_DEMO_SR_TEST", value, 256); return size != 0 && size < 256 && wcsstr(value, L"ui=0") != nullptr; }();
        if (fgFrame == 2 && srNoUi)
            m_ui.ShowUI = false;
        static const std::wstring menuCursor = MenuTestValue(L"cursor=");
        if (fgFrame == 2 && !menuCursor.empty())
            glfwSetInputMode(GetDeviceManager()->GetWindow(), GLFW_CURSOR,
                             menuCursor == L"disabled" ? GLFW_CURSOR_DISABLED : GLFW_CURSOR_HIDDEN);
        // E1.14f1: aaoff@N switches the program's own upscaler off at frame N.
        static const float srAaOff = fgValue(fgTest, L"aaoff@");
        if (srAaOff >= 1.f && fgFrame == static_cast<unsigned>(srAaOff))
        {
            m_ui.AntiAliasingMode = UIData::AntiAliasingMode::NONE;
            printf("sr_aaoff frame=%u\n", fgFrame);
            fflush(stdout);
        }
        // dlss=N: DLSS is switched on at frame N (an add-on menu already open when the first DLSS call arrives).
        static const int menuDlssAt = _wtoi(MenuTestValue(L"dlss=").c_str());
        if (menuDlssAt > 0 && static_cast<int>(fgFrame) == menuDlssAt)
            m_ui.AntiAliasingMode = UIData::AntiAliasingMode::DLSS;
        // E1.14f1, stops=A/B/C: the moving scene is held at those scene frames (same picture in every run), and the camera
        // steps once per scene frame instead of once per call, so loading time does not move it.
        unsigned srSteps = 1;
#if USE_DX11
        if (fgTest.find(L"stops=") != std::wstring::npos)
        {
            static uint64_t stepped = 0;
            srSteps = static_cast<unsigned>(m_DiagnosticObjectFrame - stepped);
            stepped = m_DiagnosticObjectFrame;
        }
#endif
        if (m_ui.DiagnosticCameraMotion && srSteps != 0 && (fgHold < 2.f || fgFrame % static_cast<unsigned>(fgHold) == 0))
        {
            const float3 direction = m_Camera.GetDir();
            const float3 up = m_Camera.GetUp();
            const float3 position = m_Camera.GetPosition() +
                (fgStrafe != 0.f ? normalize(cross(direction, up)) * fgStrafe : float3(0.01f, 0.f, 0.f)) * float(srSteps);
            m_Camera.LookAt(position, position + direction, up);
        }
        if(m_ToneMappingPass)
            m_ToneMappingPass->AdvanceFrame(fElapsedTimeSeconds);
    }


    virtual void SceneUnloading() override
    {
#if USE_DX11
        reference_image::Reset();
        if (m_Bench)
            m_Bench->SceneUnloading();
        m_DiagnosticObjects = {};
        m_DiagnosticObjectFrame = 0;
        m_DiagnosticResetFrame = 0;
        m_DiagnosticRandom.seed(0x5EEDu);
        m_DiagnosticRandomStart = float2(0.f);
        m_DiagnosticRandomTarget = float2(0.f);
#endif
        if (m_ForwardPass) m_ForwardPass->ResetBindingCache();
        if (m_DeferredLightingPass) m_DeferredLightingPass->ResetBindingCache();
        if (m_GBufferPass) m_GBufferPass->ResetBindingCache();
#if USE_DX11
        for (auto& pass : m_DiagnosticObjectIdPasses)
            if (pass) pass->ResetBindingCache();
#endif
        if (m_LightProbePass) m_LightProbePass->ResetCaches();
        if (m_ShadowDepthPass) m_ShadowDepthPass->ResetBindingCache();
        m_SunLight.reset();
    }

    virtual bool LoadScene(std::shared_ptr<IFileSystem> fs, const std::filesystem::path& fileName) override
    {
        Scene* scene = new Scene(fs);

        if (scene->Load(fileName, VertexAttribute::ALL, *m_TextureCache))
        {
            m_Scene = std::unique_ptr<Scene>(scene);
            return true;
        }

        return false;
    }

    virtual void SceneLoaded() override
    {
        Super::SceneLoaded();

        m_Scene->CreateRenderingResources(GetDevice());

#if USE_DX11
        if (m_ui.DiagnosticClearStencil && !temporal_diagnostics::enabled(GetDevice()))
        {
            log::error("Diagnostic stencil clearing requires DX11 and OPTISCALER_DEMO_TRACE=1");
            m_ui.DiagnosticClearStencil = false;
        }
        if (m_ui.DiagnosticObjects && GetDevice()->getGraphicsAPI() != nvrhi::GraphicsAPI::D3D11)
        {
            log::error("Diagnostic object motion requires DX11");
            m_ui.DiagnosticObjects = false;
        }
        if (m_ui.DiagnosticObjects)
        {
            const char* names[] = { "sponza_11", "sponza_15" };
            for (size_t i = 0; i < m_DiagnosticObjects.size(); ++i)
            {
                for (auto* instance : m_Scene->GetMeshInstances())
                {
                    if (instance->name == names[i])
                    {
                        if (m_DiagnosticObjects[i].instance != nullptr)
                        {
                            log::error("Diagnostic object name is not unique: %s", names[i]);
                            m_ui.DiagnosticObjects = false;
                            break;
                        }
                        m_DiagnosticObjects[i].instance = instance;
                    }
                }
                if (!m_DiagnosticObjects[i].instance)
                {
                    log::error("Diagnostic object not found: %s", names[i]);
                    m_ui.DiagnosticObjects = false;
                }
                else
                {
                    m_DiagnosticObjects[i].baseTransform = m_DiagnosticObjects[i].instance->localTransform;
                }
            }
            if (m_ui.DiagnosticObjectIds &&
                (!m_ui.DiagnosticObjects || m_ui.DiagnosticClearStencil || !temporal_diagnostics::enabled(GetDevice())))
            {
                log::error("Object IDs require diagnostic objects, DX11 trace, and no diagnostic stencil clear");
                m_ui.DiagnosticObjectIds = false;
            }
            if (m_ui.DiagnosticOverlapSelftest && !m_ui.DiagnosticObjectIds)
            {
                log::error("Diagnostic overlap self-test requires object ID mode");
                m_ui.DiagnosticOverlapSelftest = false;
            }
        }
        if (m_ui.DiagnosticSceneInventory && temporal_diagnostics::enabled(GetDevice()))
        {
            unsigned index = 0;
            for (const auto* instance : m_Scene->GetMeshInstances())
            {
                const float3 center = instance->transformedBounds.center();
                const float3 size = instance->transformedBounds.diagonal();
                temporal_diagnostics::log_scene_instance(instance->name.c_str(), index++, center.x, center.y, center.z,
                                                         size.x, size.y, size.z);
            }
        }
#endif
        m_OpaqueDrawStrategy = m_Bench ? std::make_shared<scene_bench::SceneOrderDrawStrategy>(*m_Scene)
                                         : std::make_shared<InstancedOpaqueDrawStrategy>(*m_Scene);
        m_TransparentDrawStrategy = std::make_shared<TransparentDrawStrategy>(*m_Scene);
        m_PreviousViewsValid = false;

        for (auto light : m_Scene->Lights)
        {
            if (light->GetLightType() == LightType::DIRECTIONAL)
            {
                m_SunLight = std::static_pointer_cast<DirectionalLight>(light);
                break;
            }
        }

        if (!m_SunLight)
        {
            m_SunLight = std::make_shared<DirectionalLight>();
            m_SunLight->direction = normalize(float3(-0.05, -1, 0.1));
            m_SunLight->angularSize = 0.53f;
            m_SunLight->irradiance = 1.f;
            m_SunLight->name = "Sun";
            m_Scene->Lights.push_back(m_SunLight);
        }
#if USE_DX11
        if (m_Bench)
            m_Bench->SceneLoaded(*m_Scene, m_SunLight);
#endif

        if (m_Scene->DefaultCamera)
        {
            m_Camera.LookAt(m_Scene->DefaultCamera->position, m_Scene->DefaultCamera->lookAt, m_Scene->DefaultCamera->up);
            m_CameraVerticalFov = m_Scene->DefaultCamera->verticalFov;
        }
        else
        {
            m_Camera.LookAt(float3(0.f, 1.8f, 0.f),float3(1.f, 1.8f, 0.f));
            m_CameraVerticalFov = 60.f;
        }
        // E1.5: OPTISCALER_DEMO_SCENE_REVERSE_VIEW=1 looks the opposite way from the same position (diagnostic only).
        if (temporal_diagnostics::scene_reverse_view_enabled())
        {
            const float3 position = m_Camera.GetPosition();
            m_Camera.LookAt(position, position - m_Camera.GetDir(), m_Camera.GetUp());
            log::info("E1.5: reverse scene view enabled");
        }
    }

    std::shared_ptr<TextureCache> GetTextureCache()
    {
        return m_TextureCache;
    }

    std::shared_ptr<Scene> GetScene()
    {
        return m_Scene;
    }

    bool SetupView(donut::math::int2 renderSize, donut::math::int2 renderOffset, bool preTonemapping)
    {
        const float zNear = 0.1f;
        const float zFar = 200.f;
        bool topologyChanged = false;

        float2 displaySize = float2(m_RenderTargets->m_DisplaySize);

        // Always use the display aspect ratio
        // because we may render to a different rendering resolution than the display resolution
        // we still want geometry to appear similar once it is scaled up to the whole window/screen
        float aspectRatio = displaySize.x / displaySize.y;

        donut::math::float2 renderTargetSize = m_RenderTargets->m_MaximumRenderSize;
        float2 pixelOffset = (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::TEMPORAL ||
                              m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS) &&
                              !m_ui.ForceReset
            ? GetCurrentPixelOffset()
            : float2(0.f);

        nvrhi::Viewport renderViewport = nvrhi::Viewport(float(renderOffset.x), float(renderOffset.x + renderSize.x), float(renderOffset.y), float(renderOffset.y + renderSize.y), 0.0f, 1.0f);;

        {
            std::shared_ptr<PlanarView> renderPlanarView = std::dynamic_pointer_cast<PlanarView, IView>(m_View);

            if (!renderPlanarView)
            {
                m_View = renderPlanarView = std::make_shared<PlanarView>();
                m_ViewPrevious = std::make_shared<PlanarView>();
                topologyChanged = true;
            }

            std::shared_ptr<PlanarView> renderPlanarViewPrevious = std::dynamic_pointer_cast<PlanarView, IView>(m_ViewPrevious);

            float4x4 projection = perspProjD3DStyle(dm::radians(m_CameraVerticalFov), aspectRatio, zNear, zFar);

            renderPlanarView->SetViewport(renderViewport);
            renderPlanarView->SetPixelOffset(pixelOffset);

            // Also correct the ViewPrevious so that the motion vector rendering does not
            // account for the change in viewport and pixel offsets !
            renderPlanarViewPrevious->SetViewport(renderViewport);
            renderPlanarViewPrevious->SetPixelOffset(pixelOffset);
            // E1.3: with no valid previous frame (first frame, resets) the previous view is the current one, so the G-buffer
            // motion vectors are defined (zero) instead of depending on an unset/stale matrix.
            renderPlanarViewPrevious->SetMatrices(m_PreviousViewsValid ? m_CameraPreviousMatrix : m_Camera.GetWorldToViewMatrix(), projection);

            renderPlanarView->SetMatrices(m_Camera.GetWorldToViewMatrix(), projection);
        }
        {
            std::shared_ptr<PlanarView> tonemappingPlanarView = std::dynamic_pointer_cast<PlanarView, IView>(m_TonemappingView);

            if (!tonemappingPlanarView)
            {
                m_TonemappingView = tonemappingPlanarView = std::make_shared<PlanarView>();
                topologyChanged = true;
            }

            float4x4 projection = perspProjD3DStyle(dm::radians(m_CameraVerticalFov), aspectRatio, zNear, zFar);
            float2 vpSize = preTonemapping ? displaySize : renderTargetSize;

            tonemappingPlanarView->SetViewport(nvrhi::Viewport(vpSize.x, vpSize.y));
            tonemappingPlanarView->SetMatrices(m_Camera.GetWorldToViewMatrix(), projection);
        }

        return topologyChanged;
    }

    void CreateRenderPasses(donut::math::int2 creationTimeRenderSize, float lodBias, bool& exposureResetRequired, donut::math::int2 windowDisplaySize)
    {
        uint32_t motionVectorStencilMask = 0x01;

        nvrhi::SamplerDesc samplerdescPoint      = m_CommonPasses->m_PointClampSampler->GetDesc();
        nvrhi::SamplerDesc samplerdescLinear     = m_CommonPasses->m_LinearClampSampler->GetDesc();
        nvrhi::SamplerDesc samplerdescLinearWrap = m_CommonPasses->m_LinearWrapSampler->GetDesc();
        nvrhi::SamplerDesc samplerdescAniso      = m_CommonPasses->m_AnisotropicWrapSampler->GetDesc();

        samplerdescPoint.mipBias      = lodBias;
        samplerdescLinear.mipBias     = lodBias;
        samplerdescLinearWrap.mipBias = lodBias;
        samplerdescAniso.mipBias      = lodBias;

        m_CommonPasses->m_PointClampSampler      = GetDevice()->createSampler(samplerdescPoint);
        m_CommonPasses->m_LinearClampSampler     = GetDevice()->createSampler(samplerdescLinear);
        m_CommonPasses->m_LinearWrapSampler      = GetDevice()->createSampler(samplerdescLinearWrap);
        m_CommonPasses->m_AnisotropicWrapSampler = GetDevice()->createSampler(samplerdescAniso);

        m_ForwardPass = std::make_unique<ForwardShadingPass>(GetDevice(), m_CommonPasses);
        m_ForwardPass->Init(*m_ShaderFactory, *m_RenderTargets->m_ForwardFramebuffer, *m_View, ForwardShadingPass::CreateParameters());

        GBufferFillPass::CreateParameters GBufferParams;
        GBufferParams.enableMotionVectors = true;
        GBufferParams.stencilWriteMask = motionVectorStencilMask;
        m_GBufferPass = std::make_unique<ObservableGBufferPass>(GetDevice(), m_CommonPasses);
        m_GBufferPass->Init(*m_ShaderFactory, *m_RenderTargets->m_GBufferFramebuffer, *m_View, GBufferParams);
        m_GBufferBindingSets.clear();
#if USE_DX11
        for (size_t i = 0; i < m_DiagnosticObjectIdPasses.size(); ++i)
        {
            m_DiagnosticObjectIdPasses[i].reset();
            if (m_ui.DiagnosticObjectIds)
            {
                auto params = GBufferParams;
                params.enableDepthWrite = false;
                params.stencilWriteMask = 2u << i;
                m_DiagnosticObjectIdPasses[i] = std::make_unique<DiagnosticObjectIdPass>(GetDevice(), m_CommonPasses);
                m_DiagnosticObjectIdPasses[i]->Init(*m_ShaderFactory, *m_RenderTargets->m_GBufferFramebuffer, *m_View, params);
            }
        }
#endif

        m_DeferredLightingPass = std::make_unique<DeferredLightingPass>(GetDevice(), m_CommonPasses);
        m_DeferredLightingPass->Init(*m_ShaderFactory, *m_RenderTargets->m_HdrFramebuffer, *m_View);

        m_SkyPass = std::make_unique<SkyPass>(GetDevice(), m_ShaderFactory, m_CommonPasses, m_RenderTargets->m_ForwardFramebuffer, *m_View);

        if (m_EnvironmentMap->texture)
        {
            m_EnvironmentMapPass = std::make_unique<EnvironmentMapPass>(GetDevice(), m_ShaderFactory, m_CommonPasses, m_RenderTargets->m_ForwardFramebuffer, *m_View, m_EnvironmentMap->texture);
        }

        m_TemporalAntiAliasingPass = std::make_unique<TemporalAntiAliasingPass>(GetDevice(), m_ShaderFactory, m_CommonPasses, *m_View,
            m_RenderTargets->m_Depth,
            m_RenderTargets->m_MotionVectors,
            m_RenderTargets->m_HdrColor,
            m_RenderTargets->m_ResolvedColor,
            m_RenderTargets->m_TemporalFeedback1,
            m_RenderTargets->m_TemporalFeedback2,
            motionVectorStencilMask,
            true);

        // NGX Feature Initialization
        assert(m_NGXWrapper);
        if (m_NGXWrapper && m_NGXWrapper->IsNGXInitialized())
        {
            if (m_NGXWrapper->IsDLSSInitialized())
                m_NGXWrapper->ReleaseDLSSFeatures();


            if (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS)
            {
                if (m_NGXWrapper->IsDLSSAvailable())
                {
                    bool isContentHDR = m_ui.PreTonemapping;
                    bool depthInverted = m_View->IsReverseDepth();
                    float depthScale = 1.0f;

                    m_NGXWrapper->InitializeDLSSFeatures(creationTimeRenderSize,
                                                         m_RenderTargets->m_DisplaySize,
                                                         isContentHDR, depthInverted,
                                                         depthScale, m_SharpeningOn,
                                                         m_AutoExposureOn, m_ui.PERF_QUALITY_LIST[m_ui.PerfModeListIdx].PerfQuality,
                                                         m_ui.RenderPresetSelected);
                }
                else
                {
                    log::warning("DLSS is not available. Skipping DLSS feature initialization.");
                }
            }
        }

        m_SsaoPass = std::make_unique<SsaoPass>(GetDevice(), m_ShaderFactory, m_CommonPasses, m_RenderTargets->m_HdrFramebuffer, m_RenderTargets->m_Depth, m_RenderTargets->m_GBufferNormals, *m_View, true);

        m_LightProbePass = std::make_shared<LightProbeProcessingPass>(GetDevice(), m_ShaderFactory, m_CommonPasses);

        nvrhi::TextureHandle exposureTexture = nullptr;
        if (m_ToneMappingPass)
            exposureTexture = m_ToneMappingPass->GetExposureTexture();
        else
            exposureResetRequired = true;

        m_ToneMappingPass = std::make_unique<ToneMappingPass>(GetDevice(), m_ShaderFactory, m_CommonPasses, m_RenderTargets->m_LdrFramebuffer, *m_TonemappingView, 256, false, exposureTexture);

        m_BloomPass = std::make_unique<BloomPass>(GetDevice(), m_ShaderFactory, m_CommonPasses, m_RenderTargets->m_HdrFramebuffer, *m_View);

        m_PreviousViewsValid = false;
    }

    virtual void RenderSplashScreen(nvrhi::IFramebuffer* framebuffer) override
    {
        nvrhi::ITexture* framebufferTexture = framebuffer->GetDesc().colorAttachments[0].texture;
        m_CommandList->open();
        m_CommandList->clearTextureFloat(framebufferTexture, nvrhi::AllSubresources, nvrhi::Color(0.f));
        m_CommandList->close();
        GetDevice()->executeCommandList(m_CommandList);
        GetDeviceManager()->SetVsyncEnabled(true);
    }

    nvrhi::IBindingSet* GetGBufferBindingSet(nvrhi::ITexture* indirectDiffuse)
    {
        nvrhi::BindingSetHandle& bindingSet = m_GBufferBindingSets[indirectDiffuse];

        if (!bindingSet)
        {
            bindingSet = m_DeferredLightingPass->CreateGBufferBindingSet(
                nvrhi::AllSubresources,
                m_RenderTargets->m_Depth,
                m_RenderTargets->m_GBufferDiffuse,
                m_RenderTargets->m_GBufferSpecular,
                m_RenderTargets->m_GBufferNormals,
                indirectDiffuse
            );
        }

        return bindingSet;
    }

    void FillRecommendedSettings(int2 inDisplaySize)
    {
        if (all(m_recommendedSettingsLastSize == inDisplaySize))
        {
            return; // no need to refresh recommended Settings as the display resolution hasn't changed
        }
        for (PERF_QUALITY_ITEM &item : m_ui.PERF_QUALITY_LIST)
        {
            m_NGXWrapper->QueryOptimalSettings(inDisplaySize, item.PerfQuality, &m_RecommendedSettingsMap[item.PerfQuality]);
            if (m_RecommendedSettingsMap[item.PerfQuality].m_ngxRecommendedOptimalRenderSize.x == 0 ||
                m_RecommendedSettingsMap[item.PerfQuality].m_ngxRecommendedOptimalRenderSize.y == 0)
            {
                item.PerfQualityAllowed = false;
            }
            else
            {
                item.PerfQualityAllowed = true;
            }
            if (all(m_RecommendedSettingsMap[item.PerfQuality].m_ngxDynamicMaximumRenderSize ==
                    m_RecommendedSettingsMap[item.PerfQuality].m_ngxDynamicMinimumRenderSize))
            {
                item.PerfQualityDynamicAllowed = false;
            }
            else
            {
                item.PerfQualityDynamicAllowed = true;
            }
        }
        m_recommendedSettingsLastSize = inDisplaySize;
    }

    void AdvanceFrame()
    {
        m_FrameIndex = (m_FrameIndex + 1) % NUM_OFFSET_SEQUENCES;

        m_CameraPreviousMatrix = m_Camera.GetWorldToViewMatrix();
    }

    dm::float2 GetCurrentPixelOffset()
    {
        // Halton jitter
        float2 Result(0.0f, 0.0f);

        constexpr int BaseX = 2;
        int Index = m_FrameIndex + 1;
        float InvBase = 1.0f / BaseX;
        float Fraction = InvBase;
        while (Index > 0)
        {
            Result.x += (Index % BaseX) * Fraction;
            Index /= BaseX;
            Fraction *= InvBase;
        }

        constexpr int BaseY = 3;
        Index = m_FrameIndex + 1;
        InvBase = 1.0f / BaseY;
        Fraction = InvBase;
        while (Index > 0)
        {
            Result.y += (Index % BaseY) * Fraction;
            Index /= BaseY;
            Fraction *= InvBase;
        }

        Result.x -= 0.5f;
        Result.y -= 0.5f;
        return Result;
    }

    virtual void RenderScene(nvrhi::IFramebuffer* framebuffer) override
    {
#if USE_DX11
        bool diagnosticReset = false;
        bool diagnosticCut = false;
        bool diagnosticRecovery = false;
        if (m_ui.DiagnosticHistoryResets)
        {
            ++m_DiagnosticResetFrame;
            diagnosticReset = m_DiagnosticResetFrame == 120 || m_DiagnosticResetFrame == 240;
            diagnosticCut = m_DiagnosticResetFrame == 240;
            diagnosticRecovery = m_DiagnosticResetFrame == 121 || m_DiagnosticResetFrame == 241;
            if (diagnosticReset)
                m_PreviousViewsValid = false;
            if (diagnosticCut)
            {
                const float3 position = m_Camera.GetPosition() + float3(0.f, 0.f, 0.3f);
                m_Camera.LookAt(position, position + m_Camera.GetDir(), m_Camera.GetUp());
            }
        }
        if (m_ui.DiagnosticModeCycle)
        {
            ++m_DiagnosticCycleFrame;
            if (m_DiagnosticCycleFrame == 1 || m_DiagnosticCycleFrame == 361)
                m_ui.AntiAliasingMode = UIData::AntiAliasingMode::DLSS;
            else if (m_DiagnosticCycleFrame == 121)
                m_ui.AntiAliasingMode = UIData::AntiAliasingMode::TEMPORAL;
            else if (m_DiagnosticCycleFrame == 241)
                m_ui.AntiAliasingMode = UIData::AntiAliasingMode::NONE;
        }
        if (m_ui.DiagnosticTimedCycle)
        {
            const auto now = std::chrono::steady_clock::now();
            if (m_DiagnosticTimedStep < 0)
                m_DiagnosticCycleStart = now;
            m_DiagnosticElapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(now - m_DiagnosticCycleStart).count();
            m_DiagnosticTimedStep = static_cast<int>((std::min)(int64_t(6), m_DiagnosticElapsedMs / 30000));
            const int step = m_DiagnosticTimedStep;
            m_ui.AntiAliasingMode = step == 2 ? UIData::AntiAliasingMode::TEMPORAL :
                                    step == 3 ? UIData::AntiAliasingMode::NONE : UIData::AntiAliasingMode::DLSS;
            m_ui.PerfModeListIdx = (step == 0 || step >= 5) ? 0 : 2;
            m_ui.ScaleRatio = OPTIMAL_RATIO;
        }
#endif
        int windowWidth, windowHeight;
        GetDeviceManager()->GetWindowDimensions(windowWidth, windowHeight);
        nvrhi::Viewport windowViewport = nvrhi::Viewport(float(windowWidth), float(windowHeight));

        bool exposureResetRequired = true;

        bool needNewPasses = false;
        int2 displaySize = int2(windowWidth, windowHeight);
        int2 requiredRendertargetSize = displaySize;
        int2 renderSize               = displaySize;
        int2 dlssCreationTimeRenderSize = displaySize;
        int2 renderOffset             = {0, 0};
        auto PerfQualityMode          = m_ui.PERF_QUALITY_LIST[m_ui.PerfModeListIdx].PerfQuality;
        float lodBias                 = 0.f;
        bool preTonemapping           = true;

        // E1.2: DLSS requested but unavailable -> traced once as event=aa_fallback (V2 fails any case that has it).
        // OPTISCALER_DEMO_HIDE_DLSS=1 (V2 -DiagnosticHideDlss) forces this path as a negative control.
        bool diagnosticAaFallback = false;
        static const bool diagnosticHideDlss = [] {
            wchar_t value[8] {};
            return GetEnvironmentVariableW(L"OPTISCALER_DEMO_HIDE_DLSS", value, 8) == 1 && value[0] == L'1';
        }();
        if ((m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS) &&
            (diagnosticHideDlss || !m_NGXWrapper || !m_NGXWrapper->IsDLSSAvailable()))
        {
            log::warning("DLSS is not available. Falling back to TemporalAA.");
            m_ui.AntiAliasingMode = UIData::AntiAliasingMode::TEMPORAL;
            diagnosticAaFallback = true;
        }

        // DLSS INTEGRATION POINT
        // Pick an appropriate rendering resolution.  For DLSS inference, ask NGX based on display
        if (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS)
        {
            FillRecommendedSettings(displaySize);

            requiredRendertargetSize = m_RecommendedSettingsMap[PerfQualityMode].m_ngxDynamicMaximumRenderSize;

            float texLodXDimension;

            if (m_ui.ScaleRatio == OPTIMAL_RATIO)
            {
                dlssCreationTimeRenderSize = m_RecommendedSettingsMap[PerfQualityMode].m_ngxRecommendedOptimalRenderSize;
                renderSize = dlssCreationTimeRenderSize;
                texLodXDimension = renderSize.x;
            }
            else if (m_ui.ScaleRatio == VARIABLE_RATIO)
            {
                dlssCreationTimeRenderSize = m_RecommendedSettingsMap[PerfQualityMode].m_ngxRecommendedOptimalRenderSize;
                // in variable ratio mode, pick a random ratio between min and max rendering resolution
                int2 maxSize = m_RecommendedSettingsMap[PerfQualityMode].m_ngxDynamicMaximumRenderSize;
                int2 minSize = m_RecommendedSettingsMap[PerfQualityMode].m_ngxDynamicMinimumRenderSize;
                std::uniform_int_distribution<int> distributionWidth(minSize.x, maxSize.x);
                std::uniform_int_distribution<int> distributionHeight(minSize.y, maxSize.y);
                renderSize = { distributionWidth(m_Generator), distributionHeight(m_Generator) };
                assert(all(renderSize <= requiredRendertargetSize));
                // if maxSize is the same as minSize then dynamic resolution is not supported. Also subrectangle support may be off with an older DLSS dll.
                if (all(maxSize == minSize))
                {
                    // Offset should be between 0 and resource size
                    std::uniform_int_distribution<int> distributionX(0, requiredRendertargetSize.x - renderSize.x);
                    std::uniform_int_distribution<int> distributionY(0, requiredRendertargetSize.y - renderSize.y);
                    renderOffset = { distributionX(m_Generator), distributionY(m_Generator) };
                }
                // For Variable ratio, we want to choose the minimum rendering size
                // to select a Texture LOD that will preserve its sharpness over a large range of rendering resolution.
                // Ideally, the texture LOD would be allowed to be variable as well based on the dynamic scale
                // but we don't support that here yet.
                texLodXDimension = minSize.x;
            }
            else
            {
                dlssCreationTimeRenderSize = int2((int)(displaySize.x * m_ui.ScaleRatio), (int)(displaySize.y * m_ui.ScaleRatio));
                // Make sure the rendertarget is large enough to accommodate a forced ratio
                requiredRendertargetSize = int2(max(requiredRendertargetSize.x, dlssCreationTimeRenderSize.x), max(requiredRendertargetSize.y, dlssCreationTimeRenderSize.y));
                renderSize = dlssCreationTimeRenderSize;
                texLodXDimension = renderSize.x;
            }

            // Use the formula of the DLSS programming guide for the Texture LOD Bias...
            lodBias = std::log2f(texLodXDimension / displaySize.x) - 1.0f;
            m_ui.DefaultLodBias = lodBias;
            // ... but leave the opportunity to override it in the UI
            if (m_ui.OverrideLodBias)
            {
                lodBias = m_ui.ForcedLodBias;
            }

            preTonemapping = m_ui.PreTonemapping;
        }
#if USE_DX11
        else
        {
            // E1.7a-fix: optional DLSS-equivalent sampler LOD bias for the TAA RenderDoc capture (inert without the flag).
            float likeDlssBias = 0.f;
            if (temporal_diagnostics::diagnostic_lod_bias_like_dlss(renderSize.x, likeDlssBias))
            {
                lodBias = likeDlssBias;
                m_ui.DefaultLodBias = lodBias;
            }
        }
#endif

        if (!m_RenderTargets || m_RenderTargets->IsUpdateRequired(requiredRendertargetSize, displaySize, preTonemapping
            ))
        {
            // Whenever we reallocate rendertargets, start with rendersize and offset at their default values.
            renderOffset             = {0, 0};
            if (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS)
            {
                renderSize = dlssCreationTimeRenderSize;
            }
            else
            {
                renderSize = displaySize;
            }
            // Wait for any in-flight GPU work referencing the old render targets to
            // finish before we destroy them. Textures handed to NGX via getNativeObject
            // bypass nvrhi's per-CL reference tracking, so without this wait the
            // textures can be final-released while still referenced on the GPU
            // (debug layer error #921 OBJECT_DELETED_WHILE_STILL_IN_USE), which can
            // lead to device removal. Mirrors DeviceManager_DX12::ReleaseRenderTargets.
            if (m_RenderTargets)
            {
                GetDevice()->waitForIdle();
            }
            m_RenderTargets = nullptr;
            m_CommonPasses->ResetBindingCache();
            m_RenderTargets = std::make_unique<RenderTargets>(GetDevice(), requiredRendertargetSize, displaySize, preTonemapping
                );

            needNewPasses = true;
        }

        // Render scene, change bias
        if (m_PreviousLodBias != lodBias)
        {
            needNewPasses = true;
            m_PreviousLodBias = lodBias;
        }

#if USE_DX11
        if (m_Bench)
        {
            // The bench's "game" keeps a previous view also without temporal AA, except on the first frame and at a cut.
            m_Bench->Advance(m_Camera);
            if (int width = 0, height = 0; m_Bench->TakeResize(width, height))
                glfwSetWindowSize(GetDeviceManager()->GetWindow(), width, height);
            if (!m_Bench->HistoryValid())
                m_PreviousViewsValid = false;
            else if (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::NONE)
                m_PreviousViewsValid = true;
        }
#endif

        if (SetupView(renderSize, renderOffset, preTonemapping))
        {
            needNewPasses = true;
        }

        if (m_ui.ShaderReloadRequested)
        {
            m_ShaderFactory->ClearCache();
            needNewPasses = true;
        }

        if (m_ui.EnableAutoExposure != m_AutoExposureOn)
        {
            m_AutoExposureOn = m_ui.EnableAutoExposure;
            needNewPasses = true;
        }

        if (any(m_PreviousCreationTimeSize != dlssCreationTimeRenderSize))
        {
            m_PreviousCreationTimeSize = dlssCreationTimeRenderSize;
            needNewPasses = true;
        }

        if (m_ui.RenderPresetSelectionHasChanged)
        {
            m_ui.RenderPresetSelectionHasChanged = false;
            needNewPasses = true;
        }

        if (static_cast<int>(m_ui.AntiAliasingMode) != m_PreviousAAMode)
        {
            m_PreviousAAMode = static_cast<int>(m_ui.AntiAliasingMode);
            needNewPasses = true;
        }

        if (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS &&
            m_PreviousDlssQuality != static_cast<int>(PerfQualityMode))
        {
            m_PreviousDlssQuality = static_cast<int>(PerfQualityMode);
            needNewPasses = true;
        }

        if(needNewPasses)
        {
            CreateRenderPasses(dlssCreationTimeRenderSize, lodBias, exposureResetRequired, displaySize);
        }

        m_ui.ShaderReloadRequested = false;

#if USE_DX11
        // E1.7a: in-process RenderDoc capture of frame N (inert unless -diagnostic-renderdoc-capture-frame is given).
        temporal_diagnostics::renderdoc_frame_begin(m_DiagnosticFrame + 1);
#endif
        m_CommandList->open();
#if USE_DX11
        // E1.14f1, stops=A/B/C: 300 rendered frames without advancing after scene frame A, B, C.
        static const std::wstring srStops = [] {
            wchar_t value[256] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_FG_TEST", value, 256);
            const std::wstring text = size != 0 && size < 256 ? L"," + std::wstring(value) + L"," : std::wstring();
            const size_t at = text.find(L",stops=");
            return at == std::wstring::npos ? std::wstring()
                                            : L"/" + text.substr(at + 7, text.find(L',', at + 1) - at - 7) + L"/";
        }();
        static unsigned srHeld = 0;
        if (srHeld > 0)
            --srHeld;
        else if (m_ui.DiagnosticObjects)
        {
            const uint64_t objectFrame = m_DiagnosticObjectFrame++;
            if (srStops.find(L"/" + std::to_wstring(objectFrame + 1) + L"/") != std::wstring::npos)
            {
                srHeld = 300;
                printf("sr_hold frame=%llu\n", static_cast<unsigned long long>(objectFrame + 1));
                fflush(stdout);
            }
            const float t = static_cast<float>(objectFrame) / 60.f;
            if (objectFrame % 90 == 0)
            {
                m_DiagnosticRandomStart = m_DiagnosticRandomTarget;
                std::uniform_real_distribution<float> randomOffset(-0.45f, 0.45f);
                m_DiagnosticRandomTarget = float2(randomOffset(m_DiagnosticRandom), randomOffset(m_DiagnosticRandom));
            }
            const float phase = static_cast<float>(objectFrame % 90) / 90.f;
            const float blend = phase * phase * (3.f - 2.f * phase);
            const float2 randomOffset = m_DiagnosticRandomStart +
                (m_DiagnosticRandomTarget - m_DiagnosticRandomStart) * blend;
            const float3 offsets[] = {
                float3(3.f, 0.f, -1.65f + 0.65f * std::sin(t * 1.7f)),
                float3(4.f, randomOffset.x, 1.8f + randomOffset.y)
            };
            for (size_t i = 0; i < m_DiagnosticObjects.size(); ++i)
            {
                auto& object = m_DiagnosticObjects[i];
                const auto next = object.baseTransform * dm::translation(offsets[i]);
                object.instance->previousTransform = m_DiagnosticObjectFrame == 1 ? next : object.instance->localTransform;
                object.instance->localTransform = next;
                object.delta = next.m_translation - object.instance->previousTransform.m_translation;
            }
            m_Scene->UpdateMeshBounds();
            m_Scene->UpdateTransformBuffers(m_CommandList);
        }
        if (m_Bench)
            m_Bench->Apply(m_CommandList, *m_Scene);
#endif
        m_ToneMappingPass->BeginTrackingState(m_CommandList);

        nvrhi::ITexture* framebufferTexture = framebuffer->GetDesc().colorAttachments[0].texture;
        m_CommandList->clearTextureFloat(framebufferTexture, nvrhi::AllSubresources, nvrhi::Color(0.f));

        DaylightInformation daylight = CalculateDaylightInformation(-m_SunLight->direction);
        m_AmbientTop = daylight.AmbientColor * m_ui.AmbientIntensity * m_SunLight->irradiance;
        m_AmbientBottom = m_AmbientTop * float3(0.3f, 0.4f, 0.3f);
        m_SunLight->color = daylight.SunColor;
        if (m_ui.EnableShadows)
        {
            m_SunLight->shadowMap = m_ShadowMap;
            box3 sceneBounds = m_Scene->GetSceneBounds();

            frustum projectionFrustum = m_View->GetProjectionFrustum();
            projectionFrustum = projectionFrustum.grow(1.f); // to prevent volumetric light leaking
            const float maxShadowDistance = 100.f;

            dm::affine3 viewMatrixInv = m_View->GetChildView(ViewType::PLANAR, 0)->GetInverseViewMatrix();

            float zRange = length(sceneBounds.diagonal()) * 0.5f;
            m_ShadowMap->SetupForPlanarViewStable(*m_SunLight, projectionFrustum, viewMatrixInv, maxShadowDistance, zRange, zRange, m_ui.CsmExponent);

            m_ShadowMap->Clear(m_CommandList);

            RenderCompositeView(m_CommandList, 
                &m_ShadowMap->GetView(), nullptr, 
                *m_ShadowFramebuffer, 
                *m_OpaqueDrawStrategy, 
                *m_ShadowDepthPass, 
                "ShadowMap",
                m_ui.EnableMaterialEvents);
        }
        else
        {
            m_SunLight->shadowMap = nullptr;
        }

        std::vector<std::shared_ptr<LightProbe>> lightProbes; // no probes
        m_RenderTargets->Clear(m_CommandList);

        if (exposureResetRequired)
            m_ToneMappingPass->ResetExposure(m_CommandList, 8.f);

        if (m_ui.EnableTranslucency)
        {
            m_ForwardPass->PrepareLights(m_CommandList, m_Scene->Lights, m_AmbientTop, m_AmbientBottom, lightProbes);
        }

        RenderCompositeView(m_CommandList, 
            m_View.get(), m_ViewPrevious.get(), 
            *m_RenderTargets->m_GBufferFramebuffer, 
            *m_OpaqueDrawStrategy, 
            *m_GBufferPass, 
            "GBufferFill",
            m_ui.EnableMaterialEvents);

#if USE_DX11
        if (m_Bench)
        {
            const auto* view = m_View->GetChildView(ViewType::PLANAR, 0);
            m_Bench->DrawOpaque(m_CommandList, *view, *m_ViewPrevious->GetChildView(ViewType::PLANAR, 0),
                                m_RenderTargets->m_GBufferFramebuffer->GetFramebuffer(*view));
        }
        if (temporal_diagnostics::enabled(GetDevice()))
        {
            temporal_diagnostics::capture_gbuffer_jitter(GetDevice(), m_GBufferPass->GetViewBuffer(),
                m_RenderTargets->m_GBufferDiffuse, m_ShaderFactory.get(), m_DiagnosticFrame + 1);
            if (temporal_diagnostics::scene_jitter_test_enabled(m_DiagnosticFrame + 1))
            {
                auto* sourceView = dynamic_cast<PlanarView*>(m_View.get());
                if (!sourceView || m_ui.DiagnosticCameraMotion || m_ui.DiagnosticObjects)
                    temporal_diagnostics::fail_scene_jitter("expected_static_planar_scene");
                else if (temporal_diagnostics::capture_scene_jitter(GetDevice(), m_RenderTargets->m_GBufferDiffuse, 0,
                             renderSize.x, renderSize.y, renderOffset.x, renderOffset.y))
                {
                    const bool testSceneNormals = m_DiagnosticFrame + 1 == 120 &&
                        !temporal_diagnostics::scene_phase_sweep_enabled(m_DiagnosticFrame + 1);
                    unsigned normalMapCount = 0;
                    if (testSceneNormals)
                        temporal_diagnostics::capture_scene_normals(GetDevice(), m_RenderTargets->m_GBufferNormals,
                            m_RenderTargets->m_GBufferDiffuse, 0, renderSize.x, renderSize.y, renderOffset.x, renderOffset.y,
                            m_RenderTargets->m_GBufferSpecular, m_RenderTargets->m_MotionVectors, m_RenderTargets->m_Depth);
                    nvrhi::ITexture* sources[] = { m_RenderTargets->m_GBufferDiffuse, m_RenderTargets->m_GBufferSpecular,
                        m_RenderTargets->m_GBufferNormals, m_RenderTargets->m_MotionVectors, m_RenderTargets->m_Depth };
                    std::array<nvrhi::TextureHandle, 5> temporary;
                    bool valid = true;
                    for (size_t i = 0; i < temporary.size(); ++i)
                    {
                        auto desc = sources[i]->GetDesc();
                        desc.debugName = "SceneJitterDiagnostic";
                        temporary[i] = GetDevice()->createTexture(desc);
                        valid = valid && temporary[i] && temporary[i].Get() != sources[i];
                    }
                    if (!valid)
                        temporal_diagnostics::fail_scene_jitter("create_temporary_targets");
                    else
                    {
                        FramebufferFactory tempFramebuffer(GetDevice());
                        tempFramebuffer.RenderTargets = { temporary[0], temporary[1], temporary[2], temporary[3] };
                        tempFramebuffer.DepthTarget = temporary[4];
                        GBufferFillPass::CreateParameters params;
                        params.enableMotionVectors = true;
                        params.stencilWriteMask = 0x01;
                        GBufferFillPass pass(GetDevice(), m_CommonPasses);
                        pass.Init(*m_ShaderFactory, tempFramebuffer, *m_View, params);
                        const float2 originalJitter = sourceView->GetPixelOffset();
                        const float2 offsets[] = { originalJitter, originalJitter + float2(1.f, 0.f),
                            originalJitter + float2(0.f, 1.f), -originalJitter };
                        for (unsigned i = 0; i < std::size(offsets); ++i)
                        {
                            for (unsigned target = 0; target < 4; ++target)
                                m_CommandList->clearTextureFloat(temporary[target], nvrhi::AllSubresources, nvrhi::Color(0.f));
                            m_CommandList->clearTextureFloat(temporary[4], nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                            PlanarView testView = *sourceView;
                            testView.SetPixelOffset(offsets[i]);
                            testView.SetMatrices(sourceView->GetViewMatrix(), sourceView->GetProjectionMatrix(false));
                            RenderCompositeView(m_CommandList, &testView, m_ViewPrevious.get(), tempFramebuffer,
                                *m_OpaqueDrawStrategy, pass, "SceneJitterDiagnostic", false);
                            if (testSceneNormals && i == 0)
                                temporal_diagnostics::capture_scene_normals(GetDevice(), temporary[2], temporary[0], 1,
                                    renderSize.x, renderSize.y, renderOffset.x, renderOffset.y,
                                    m_RenderTargets->m_GBufferSpecular, m_RenderTargets->m_MotionVectors, temporary[4]);
                            if (!temporal_diagnostics::capture_scene_jitter(GetDevice(), temporary[0], i + 1,
                                    renderSize.x, renderSize.y, renderOffset.x, renderOffset.y))
                                break;
                        }
                        if (testSceneNormals)
                        {
                            for (unsigned target = 0; target < 4; ++target)
                                m_CommandList->clearTextureFloat(temporary[target], nvrhi::AllSubresources, nvrhi::Color(0.f));
                            m_CommandList->clearTextureFloat(temporary[4], nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                            DiagnosticNoMapPass noNormalPass(GetDevice(), m_CommonPasses, m_CommandList, DiagnosticNoMapPass::Map::Normal);
                            noNormalPass.Init(*m_ShaderFactory, tempFramebuffer, *m_View, params);
                            RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), tempFramebuffer,
                                *m_OpaqueDrawStrategy, noNormalPass, "SceneNormalMapDiagnostic", false);
                            temporal_diagnostics::capture_scene_normals(GetDevice(), temporary[2], temporary[0], 2,
                                renderSize.x, renderSize.y, renderOffset.x, renderOffset.y,
                                m_RenderTargets->m_GBufferSpecular, m_RenderTargets->m_MotionVectors, m_RenderTargets->m_Depth);
                            const DiagnosticNoMapPass::Map maps[] = { DiagnosticNoMapPass::Map::Diffuse, DiagnosticNoMapPass::Map::Specular };
                            for (unsigned map = 0; map < std::size(maps); ++map)
                            {
                                for (unsigned target = 0; target < 4; ++target)
                                    m_CommandList->clearTextureFloat(temporary[target], nvrhi::AllSubresources, nvrhi::Color(0.f));
                                m_CommandList->clearTextureFloat(temporary[4], nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                                DiagnosticNoMapPass noMapPass(GetDevice(), m_CommonPasses, m_CommandList, maps[map]);
                                noMapPass.Init(*m_ShaderFactory, tempFramebuffer, *m_View, params);
                                RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), tempFramebuffer,
                                    *m_OpaqueDrawStrategy, noMapPass, "SceneMaterialMapDiagnostic", false);
                                temporal_diagnostics::capture_scene_material_map(GetDevice(), temporary[map], map,
                                    renderSize.x, renderSize.y, renderOffset.x, renderOffset.y, noMapPass.MapCount());
                            }
                            normalMapCount = noNormalPass.MapCount();
                        }
                        constexpr unsigned idScale = 8;
                        temporal_diagnostics::begin_scene_subpixel();
                        for (unsigned index = 0; index < 2; ++index)
                        {
                            const unsigned scale = index == 0 ? 1 : idScale;
                            auto idDesc = sources[0]->GetDesc();
                            if (index != 0)
                            {
                                idDesc.width = renderSize.x * scale;
                                idDesc.height = renderSize.y * scale;
                            }
                            auto coverageDesc = idDesc;
                            coverageDesc.debugName = "SceneMaterialIdCoverage";
                            auto coverageTexture = GetDevice()->createTexture(coverageDesc);
                            idDesc.format = nvrhi::Format::R32_UINT;
                            idDesc.debugName = "SceneMaterialIdDiagnostic";
                            auto idTexture = GetDevice()->createTexture(idDesc);
                            auto depthDesc = sources[4]->GetDesc();
                            depthDesc.width = idDesc.width;
                            depthDesc.height = idDesc.height;
                            depthDesc.debugName = "SceneMaterialIdDepth";
                            auto idDepth = GetDevice()->createTexture(depthDesc);
                            if (!coverageTexture || !idTexture || !idDepth)
                            {
                                temporal_diagnostics::fail_scene_subpixel("create_targets");
                                break;
                            }
                            FramebufferFactory idFramebuffer(GetDevice());
                            idFramebuffer.RenderTargets = { coverageTexture, idTexture };
                            idFramebuffer.DepthTarget = idDepth;
                            PlanarView idView = *sourceView;
                            idView.SetViewport(nvrhi::Viewport(float(renderSize.x * scale), float(renderSize.y * scale)));
                            if (index != 0) idView.SetPixelOffset(float2(0.f, 0.f));
                            idView.SetMatrices(sourceView->GetViewMatrix(), sourceView->GetProjectionMatrix(false));
                            DiagnosticMaterialIdPass idPass(GetDevice(), m_CommonPasses, m_CommandList);
                            GBufferFillPass::CreateParameters idParams;
                            idParams.enableMotionVectors = true;
                            idPass.Init(*m_ShaderFactory, idFramebuffer, idView, idParams);
                            m_CommandList->clearTextureUInt(idTexture, nvrhi::AllSubresources, 0);
                            m_CommandList->clearTextureFloat(coverageTexture, nvrhi::AllSubresources, nvrhi::Color(0.f));
                            m_CommandList->clearTextureFloat(idDepth, nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                            RenderCompositeView(m_CommandList, &idView, m_ViewPrevious.get(), idFramebuffer,
                                *m_OpaqueDrawStrategy, idPass, "SceneMaterialIdDiagnostic", false);
                            if (!temporal_diagnostics::capture_scene_material_ids(GetDevice(), idTexture, index,
                                    renderSize.x, renderSize.y, scale, m_Scene->GetMaterials()))
                                break;
                            if (testSceneNormals && index == 0 &&
                                !temporal_diagnostics::capture_scene_material_id_depth(GetDevice(), idDepth, renderSize.x, renderSize.y))
                                break;
                        }
                        if (testSceneNormals)
                        {
                            std::array<nvrhi::TextureHandle, 8> materialReference;
                            std::array<nvrhi::ITexture*, 8> materialTextures {};
                            auto referenceDesc = sources[0]->GetDesc();
                            referenceDesc.format = nvrhi::Format::RGBA32_FLOAT;
                            referenceDesc.debugName = "SceneMaterialReference";
                            bool validReference = true;
                            for (size_t i = 0; i < materialReference.size(); ++i)
                            {
                                materialReference[i] = GetDevice()->createTexture(i == 0 ? sources[0]->GetDesc() : referenceDesc);
                                materialTextures[i] = materialReference[i];
                                validReference = validReference && materialTextures[i] != nullptr;
                            }
                            auto referenceDepthDesc = sources[4]->GetDesc();
                            referenceDepthDesc.debugName = "SceneMaterialReferenceDepth";
                            auto referenceDepth = GetDevice()->createTexture(referenceDepthDesc);
                            if (!validReference || !referenceDepth)
                                temporal_diagnostics::fail_scene_subpixel("create_material_reference_targets");
                            else
                            {
                                FramebufferFactory referenceFramebuffer(GetDevice());
                                referenceFramebuffer.RenderTargets.assign(materialReference.begin(), materialReference.end());
                                referenceFramebuffer.DepthTarget = referenceDepth;
                                DiagnosticMaterialReferencePass referencePass(GetDevice(), m_CommonPasses, m_CommandList);
                                GBufferFillPass::CreateParameters referenceParams;
                                referenceParams.enableMotionVectors = true;
                                referencePass.Init(*m_ShaderFactory, referenceFramebuffer, *m_View, referenceParams);
                                for (auto& target : materialReference)
                                    m_CommandList->clearTextureFloat(target, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                m_CommandList->clearTextureFloat(referenceDepth, nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                                RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), referenceFramebuffer,
                                    *m_OpaqueDrawStrategy, referencePass, "SceneMaterialReference", false);
                                temporal_diagnostics::capture_scene_material_reference(GetDevice(), materialTextures.data(), referenceDepth,
                                    renderSize.x, renderSize.y, m_Scene->GetMaterials());
                                if (temporal_diagnostics::scene_coverage_test_enabled())
                                {
                                    bool primitiveIdsRepresentable = true;
                                    for (const auto* mesh : m_Scene->GetMeshes())
                                        if (!mesh || mesh->numIndices > 16777216u)
                                            primitiveIdsRepresentable = false;
                                    // E1.6: identity of the original G-buffer pass. The original slot 0 and depth are hashed before
                                    // and after (the pass reads the depth with EQUAL and never binds slot 0).
                                    {
                                        const bool identityOn = temporal_diagnostics::gbuffer_identity_enabled();
                                        temporal_diagnostics::log_gbuffer_identity_hash(GetDevice(), sources[0], sources[4],
                                            renderSize.x, renderSize.y, "before", identityOn);
                                        if (identityOn)
                                        {
                                            auto driverDesc = sources[0]->GetDesc();
                                            driverDesc.debugName = "GBufferIdentityAlphaDriver";
                                            auto identityDesc = sources[0]->GetDesc();
                                            identityDesc.format = nvrhi::Format::RGBA32_UINT;
                                            identityDesc.debugName = "GBufferIdentity";
                                            auto identityCountDesc = sources[0]->GetDesc();
                                            identityCountDesc.format = nvrhi::Format::RGBA32_FLOAT;
                                            identityCountDesc.debugName = "GBufferIdentityCount";
                                            auto alphaDriver = GetDevice()->createTexture(driverDesc);
                                            auto identityTexture = GetDevice()->createTexture(identityDesc);
                                            auto identityCounts = GetDevice()->createTexture(identityCountDesc);
                                            if (!alphaDriver || !identityTexture || !identityCounts)
                                                temporal_diagnostics::fail_scene_subpixel("create_gbuffer_identity_targets");
                                            else
                                            {
                                                size_t identityDrawCount = 0;
                                                bool identityOk = true;
                                                std::vector<temporal_diagnostics::SceneAlphaDraw> identityDraws;
                                                std::vector<const BufferGroup*> identityGroups;
                                                for (int identityMode = 0; identityMode < 2 && identityOk; ++identityMode)
                                                {
                                                    FramebufferFactory identityFramebuffer(GetDevice());
                                                    identityFramebuffer.RenderTargets = { alphaDriver,
                                                        identityMode == 0 ? identityTexture : identityCounts };
                                                    identityFramebuffer.DepthTarget = m_RenderTargets->m_Depth;
                                                    DiagnosticGBufferIdentityPass identityPass(GetDevice(), m_CommonPasses, m_CommandList);
                                                    identityPass.SetMode(identityMode == 0 ? DiagnosticGBufferIdentityPass::Mode::Identity
                                                                                           : DiagnosticGBufferIdentityPass::Mode::Count);
                                                    if (!identityPass.PrepareDrawIdentity(m_Scene->GetMeshes()))
                                                    {
                                                        temporal_diagnostics::fail_scene_subpixel("prepare_gbuffer_identity");
                                                        identityOk = false;
                                                        break;
                                                    }
                                                    identityPass.Init(*m_ShaderFactory, identityFramebuffer, *m_View, referenceParams);
                                                    m_CommandList->clearTextureFloat(alphaDriver, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                                    if (identityMode == 0)
                                                        m_CommandList->clearTextureUInt(identityTexture, nvrhi::AllSubresources, 0);
                                                    else
                                                        m_CommandList->clearTextureFloat(identityCounts, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                                    RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), identityFramebuffer,
                                                        *m_OpaqueDrawStrategy, identityPass,
                                                        identityMode == 0 ? "GBufferIdentity" : "GBufferIdentityCount", false, &identityPass);
                                                    if (!identityPass.ValidDraws() ||
                                                        (identityMode == 1 && identityPass.Draws().size() != identityDrawCount))
                                                    {
                                                        temporal_diagnostics::fail_scene_subpixel("gbuffer_identity_draws");
                                                        identityOk = false;
                                                        break;
                                                    }
                                                    if (identityMode == 0)
                                                    {
                                                        identityDrawCount = identityPass.Draws().size();
                                                        identityDraws = identityPass.Draws();
                                                        identityGroups = identityPass.Groups();
                                                    }
                                                }
                                                if (identityOk)
                                                    temporal_diagnostics::capture_gbuffer_identity(GetDevice(), identityTexture, identityCounts,
                                                        m_RenderTargets->m_Depth, identityDraws, identityGroups, renderSize.x, renderSize.y,
                                                        m_Scene->GetMaterials());
                                            }
                                        }
                                        temporal_diagnostics::log_gbuffer_identity_hash(GetDevice(), sources[0], sources[4],
                                            renderSize.x, renderSize.y, "after", identityOn);
                                    }
                                    auto frontColorDesc = sources[0]->GetDesc();
                                    frontColorDesc.format = nvrhi::Format::RGBA32_FLOAT;
                                    frontColorDesc.debugName = "SceneFrontAlpha";
                                    auto frontDepthDesc = sources[4]->GetDesc();
                                    frontDepthDesc.debugName = "SceneFrontAlphaDepth";
                                    nvrhi::TextureHandle previousDepth;
                                    nvrhi::TextureHandle previousColor, previousPositionPrimitive, previousDrawId;
                                    size_t alphaDrawCount = 0;
                                    unsigned completedLayers = 0;
                                    // Draw-order hash of the capture pass of the current layer, and of the last counting pass run.
                                    uint64_t captureOrderHash = 0, lastCountHash = 0;
                                    unsigned hashLayer = 0;
                                    // E1.5: depth of the opaque geometry (ceiling for the visible-limit count); cleared to far.
                                    nvrhi::TextureHandle opaqueDepth;
                                    // Depth-test-free additive pass over the same draws: counts fragments tied with / deeper than previousDepth.
                                    auto runAlphaCount = [&](DiagnosticFrontAlphaPass::Mode mode, nvrhi::ITexture* depthIn,
                                                             nvrhi::ITexture* idMaterial, nvrhi::ITexture* idPosition,
                                                             nvrhi::ITexture* idDraw, const char* name,
                                                             bool logOrder = true) -> nvrhi::TextureHandle
                                    {
                                        auto countDesc = frontColorDesc;
                                        countDesc.debugName = name;
                                        auto counts = GetDevice()->createTexture(countDesc);
                                        if (!counts)
                                        {
                                            temporal_diagnostics::fail_scene_subpixel("create_alpha_count_targets");
                                            return nullptr;
                                        }
                                        FramebufferFactory countFramebuffer(GetDevice());
                                        countFramebuffer.RenderTargets = { counts };
                                        DiagnosticFrontAlphaPass countPass(GetDevice(), m_CommonPasses, m_CommandList);
                                        countPass.SetMode(mode);
                                        countPass.SetPreviousDepth(depthIn);
                                        countPass.SetPreviousIdentity(idMaterial, idPosition, idDraw);
                                        countPass.SetOpaqueDepth(opaqueDepth);
                                        if (!countPass.PrepareDrawIdentity(m_Scene->GetMeshes()))
                                        {
                                            temporal_diagnostics::fail_scene_subpixel("prepare_alpha_count_identity");
                                            return nullptr;
                                        }
                                        countPass.Init(*m_ShaderFactory, countFramebuffer, *m_View, referenceParams);
                                        m_CommandList->clearTextureFloat(counts, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                        RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), countFramebuffer,
                                            *m_OpaqueDrawStrategy, countPass, name, false, &countPass);
                                        if (!countPass.ValidDraws() || countPass.Draws().size() != alphaDrawCount)
                                        {
                                            temporal_diagnostics::fail_scene_subpixel("alpha_count_draw_identity");
                                            return nullptr;
                                        }
                                        if (logOrder)
                                            lastCountHash = temporal_diagnostics::log_scene_alpha_draw_order(name, hashLayer, countPass.Draws());
                                        return counts;
                                    };
                                    // Identity terms are material (t5.x), primitive (t6.w) and draw (t7.x). zeroIdentity has no valid
                                    // material or draw id (both are >= 1); minusOneIdentity puts -1 in every channel, so t6.w (a float
                                    // converted from an unsigned SV_PrimitiveID) can never match a real primitive.
                                    nvrhi::TextureHandle zeroIdentity, minusOneIdentity;
                                    // One control per identity term plus a positive control, all with the capture pass's draw order.
                                    auto runTieControls = [&](unsigned layer, nvrhi::ITexture* depthIn, nvrhi::ITexture* idMaterial,
                                                              nvrhi::ITexture* idPosition, nvrhi::ITexture* idDraw) -> bool
                                    {
                                        struct Control { const char* kind; const char* name; nvrhi::ITexture* m; nvrhi::ITexture* p; nvrhi::ITexture* d; };
                                        const Control controls[] = {
                                            { "material", "SceneAlphaTieControlMaterial", zeroIdentity, idPosition, idDraw },
                                            { "draw", "SceneAlphaTieControlDraw", idMaterial, idPosition, zeroIdentity },
                                            { "primitive", "SceneAlphaTieControlPrimitive", idMaterial, minusOneIdentity, idDraw },
                                            { "positive", "SceneAlphaTieControlPositive", idMaterial, idPosition, idDraw } };
                                        hashLayer = layer;
                                        for (const auto& control : controls)
                                        {
                                            auto counts = runAlphaCount(DiagnosticFrontAlphaPass::Mode::Tie, depthIn, control.m, control.p,
                                                control.d, control.name);
                                            if (!counts) return false;
                                            temporal_diagnostics::capture_scene_alpha_ties(GetDevice(), counts, renderSize.x, renderSize.y,
                                                layer, control.kind, captureOrderHash, lastCountHash);
                                        }
                                        return true;
                                    };
                                    {
                                        auto zeroDesc = frontColorDesc;
                                        zeroDesc.debugName = "SceneAlphaTieZeroIdentity";
                                        zeroIdentity = GetDevice()->createTexture(zeroDesc);
                                        zeroDesc.debugName = "SceneAlphaTieMinusOneIdentity";
                                        minusOneIdentity = GetDevice()->createTexture(zeroDesc);
                                        if (zeroIdentity && minusOneIdentity)
                                        {
                                            m_CommandList->clearTextureFloat(zeroIdentity, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                            m_CommandList->clearTextureFloat(minusOneIdentity, nvrhi::AllSubresources, nvrhi::Color(-1.f));
                                        }
                                    }
                                    // E1.5: opaque-only depth pre-pass. With OPTISCALER_DEMO_SCENE_OPAQUE_CEILING=0 (control) nothing is drawn
                                    // and the depth stays at far, so the visible count must equal the plain limit count.
                                    const bool opaqueCeiling = temporal_diagnostics::scene_opaque_ceiling_enabled();
                                    {
                                        auto opaqueColorDesc = sources[0]->GetDesc();
                                        opaqueColorDesc.debugName = "SceneOpaqueCeilingColor";
                                        auto opaqueIdDesc = sources[0]->GetDesc();
                                        opaqueIdDesc.format = nvrhi::Format::R32_UINT;
                                        opaqueIdDesc.debugName = "SceneOpaqueCeilingId";
                                        auto opaqueDepthDesc = frontDepthDesc;
                                        opaqueDepthDesc.debugName = "SceneOpaqueCeilingDepth";
                                        auto opaqueColor = GetDevice()->createTexture(opaqueColorDesc);
                                        auto opaqueId = GetDevice()->createTexture(opaqueIdDesc);
                                        opaqueDepth = GetDevice()->createTexture(opaqueDepthDesc);
                                        if (!opaqueColor || !opaqueId || !opaqueDepth)
                                            temporal_diagnostics::fail_scene_subpixel("create_opaque_ceiling_targets");
                                        else
                                        {
                                            FramebufferFactory opaqueFramebuffer(GetDevice());
                                            opaqueFramebuffer.RenderTargets = { opaqueColor, opaqueId };
                                            opaqueFramebuffer.DepthTarget = opaqueDepth;
                                            DiagnosticOpaqueDepthPass opaquePass(GetDevice(), m_CommonPasses, m_CommandList);
                                            opaquePass.Init(*m_ShaderFactory, opaqueFramebuffer, *m_View, referenceParams);
                                            m_CommandList->clearTextureFloat(opaqueColor, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                            m_CommandList->clearTextureUInt(opaqueId, nvrhi::AllSubresources, 0);
                                            m_CommandList->clearTextureFloat(opaqueDepth, nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                                            if (opaqueCeiling)
                                                RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), opaqueFramebuffer,
                                                    *m_OpaqueDrawStrategy, opaquePass, "SceneOpaqueCeiling", false);
                                            temporal_diagnostics::capture_scene_opaque_depth(GetDevice(), opaqueDepth,
                                                renderSize.x, renderSize.y, opaqueCeiling);
                                        }
                                    }
                                    for (unsigned layer = 0; layer < 8; ++layer)
                                    {
                                        if (!primitiveIdsRepresentable)
                                        {
                                            temporal_diagnostics::fail_scene_subpixel("primitive_id_precision");
                                            break;
                                        }
                                        auto frontColor = GetDevice()->createTexture(frontColorDesc);
                                        auto frontGradients = GetDevice()->createTexture(frontColorDesc);
                                        auto frontPositionPrimitive = GetDevice()->createTexture(frontColorDesc);
                                        auto frontDrawId = GetDevice()->createTexture(frontColorDesc);
                                        auto frontDepth = GetDevice()->createTexture(frontDepthDesc);
                                        if (!frontColor || !frontGradients || !frontPositionPrimitive || !frontDrawId || !frontDepth)
                                        {
                                            temporal_diagnostics::fail_scene_subpixel("create_front_alpha_targets");
                                            break;
                                        }
                                        FramebufferFactory frontFramebuffer(GetDevice());
                                        frontFramebuffer.RenderTargets = { frontColor, frontGradients, frontPositionPrimitive, frontDrawId };
                                        frontFramebuffer.DepthTarget = frontDepth;
                                        DiagnosticFrontAlphaPass frontPass(GetDevice(), m_CommonPasses, m_CommandList);
                                        frontPass.SetPreviousDepth(previousDepth);
                                        if (!frontPass.PrepareDrawIdentity(m_Scene->GetMeshes()))
                                        {
                                            temporal_diagnostics::fail_scene_subpixel("prepare_alpha_draw_identity");
                                            break;
                                        }
                                        frontPass.Init(*m_ShaderFactory, frontFramebuffer, *m_View, referenceParams);
                                        m_CommandList->clearTextureFloat(frontColor, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                        m_CommandList->clearTextureFloat(frontGradients, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                        m_CommandList->clearTextureFloat(frontPositionPrimitive, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                        m_CommandList->clearTextureFloat(frontDrawId, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                        m_CommandList->clearTextureFloat(frontDepth, nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                                        RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), frontFramebuffer,
                                            *m_OpaqueDrawStrategy, frontPass, "SceneFrontAlpha", false, &frontPass);
                                        if (!frontPass.ValidDraws())
                                        {
                                            temporal_diagnostics::fail_scene_subpixel("alpha_draw_identity");
                                            break;
                                        }
                                        hashLayer = layer;
                                        captureOrderHash = temporal_diagnostics::log_scene_alpha_draw_order("capture", layer, frontPass.Draws());
                                        temporal_diagnostics::capture_scene_front_alpha(GetDevice(), frontColor, frontDepth,
                                            frontGradients, frontPositionPrimitive, frontDrawId, frontPass.Draws(), frontPass.Groups(),
                                            renderSize.x, renderSize.y, m_Scene->GetMaterials(), previousDepth, layer);
                                        alphaDrawCount = frontPass.Draws().size();
                                        if (layer > 0)
                                        {
                                            if (!zeroIdentity || !minusOneIdentity)
                                            {
                                                temporal_diagnostics::fail_scene_subpixel("create_alpha_tie_control");
                                                break;
                                            }
                                            auto ties = runAlphaCount(DiagnosticFrontAlphaPass::Mode::Tie, previousDepth,
                                                previousColor, previousPositionPrimitive, previousDrawId, "SceneAlphaTies");
                                            if (!ties) break;
                                            temporal_diagnostics::capture_scene_alpha_ties(GetDevice(), ties, renderSize.x,
                                                renderSize.y, layer, nullptr, captureOrderHash, lastCountHash);
                                            if (!runTieControls(layer, previousDepth, previousColor, previousPositionPrimitive, previousDrawId))
                                                break;
                                        }
                                        previousDepth = frontDepth;
                                        previousColor = frontColor;
                                        previousPositionPrimitive = frontPositionPrimitive;
                                        previousDrawId = frontDrawId;
                                        ++completedLayers;
                                    }
                                    if (completedLayers == 8)
                                    {
                                        // Ties against the 8th layer, then what the 8-layer limit leaves unobserved.
                                        hashLayer = 8;
                                        auto ties = runAlphaCount(DiagnosticFrontAlphaPass::Mode::Tie, previousDepth,
                                            previousColor, previousPositionPrimitive, previousDrawId, "SceneAlphaTiesAfterLimit");
                                        if (ties)
                                        {
                                            temporal_diagnostics::capture_scene_alpha_ties(GetDevice(), ties, renderSize.x,
                                                renderSize.y, 8, nullptr, captureOrderHash, lastCountHash);
                                            runTieControls(8, previousDepth, previousColor, previousPositionPrimitive, previousDrawId);
                                        }
                                        if (ties)
                                        {
                                            auto deeper = runAlphaCount(DiagnosticFrontAlphaPass::Mode::Deeper, previousDepth,
                                                nullptr, nullptr, nullptr, "SceneAlphaLimit");
                                            if (deeper)
                                                temporal_diagnostics::capture_scene_alpha_limit(GetDevice(), deeper,
                                                    renderSize.x, renderSize.y, 8);
                                            if (deeper && opaqueDepth)
                                            {
                                                auto visible = runAlphaCount(DiagnosticFrontAlphaPass::Mode::DeeperVisible, previousDepth,
                                                    nullptr, nullptr, nullptr, "SceneAlphaLimitVisible", false);
                                                if (visible)
                                                    temporal_diagnostics::capture_scene_alpha_limit_visible(GetDevice(), visible,
                                                        renderSize.x, renderSize.y, 8, opaqueCeiling);
                                            }
                                        }
                                    }
                                    if (temporal_diagnostics::gbuffer_identity_enabled())
                                        temporal_diagnostics::finish_gbuffer_identity_crosscheck();
                                    auto coverageColor = GetDevice()->createTexture(sources[0]->GetDesc());
                                    auto coverageIdDesc = sources[0]->GetDesc();
                                    coverageIdDesc.format = nvrhi::Format::R32_UINT;
                                    coverageIdDesc.debugName = "SceneNoAlphaCoverageId";
                                    auto coverageId = GetDevice()->createTexture(coverageIdDesc);
                                    auto coverageDepth = GetDevice()->createTexture(frontDepthDesc);
                                    if (!coverageColor || !coverageId || !coverageDepth)
                                        temporal_diagnostics::fail_scene_subpixel("create_no_alpha_coverage_targets");
                                    else
                                    {
                                        FramebufferFactory coverageFramebuffer(GetDevice());
                                        coverageFramebuffer.RenderTargets = { coverageColor, coverageId };
                                        coverageFramebuffer.DepthTarget = coverageDepth;
                                        DiagnosticNoAlphaCoveragePass coveragePass(GetDevice(), m_CommonPasses, m_CommandList);
                                        coveragePass.Init(*m_ShaderFactory, coverageFramebuffer, *m_View, referenceParams);
                                        m_CommandList->clearTextureFloat(coverageColor, nvrhi::AllSubresources, nvrhi::Color(0.f));
                                        m_CommandList->clearTextureUInt(coverageId, nvrhi::AllSubresources, 0);
                                        m_CommandList->clearTextureFloat(coverageDepth, nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
                                        RenderCompositeView(m_CommandList, m_View.get(), m_ViewPrevious.get(), coverageFramebuffer,
                                            *m_OpaqueDrawStrategy, coveragePass, "SceneNoAlphaCoverage", false);
                                        temporal_diagnostics::capture_scene_no_alpha_coverage(GetDevice(), coverageDepth,
                                            renderSize.x, renderSize.y);
                                    }
                                }
                            }
                        }
                        if (testSceneNormals)
                            temporal_diagnostics::capture_scene_normals(GetDevice(), m_RenderTargets->m_GBufferNormals,
                                m_RenderTargets->m_GBufferDiffuse, 3, renderSize.x, renderSize.y,
                                renderOffset.x, renderOffset.y, m_RenderTargets->m_GBufferSpecular, m_RenderTargets->m_MotionVectors,
                                m_RenderTargets->m_Depth, normalMapCount);
                        temporal_diagnostics::capture_scene_jitter(GetDevice(), m_RenderTargets->m_GBufferDiffuse, 5,
                            renderSize.x, renderSize.y, renderOffset.x, renderOffset.y);
                    }
                }
            }
        }
        if (m_ui.DiagnosticObjectIds)
        {
            const auto* view = m_View->GetChildView(ViewType::PLANAR, 0);
            const auto* previousView = m_ViewPrevious->GetChildView(ViewType::PLANAR, 0);
            auto* target = m_RenderTargets->m_GBufferFramebuffer->GetFramebuffer(*view);
            for (size_t i = 0; i < m_DiagnosticObjects.size(); ++i)
            {
                const MeshInstance* instance = m_DiagnosticObjects[m_ui.DiagnosticOverlapSelftest ? 0 : i].instance;
                if (view->IsMeshVisible(instance->transformedBounds))
                    RenderView(m_CommandList, view, previousView, target, &instance, 1, *m_DiagnosticObjectIdPasses[i]);
            }
        }
#endif
        m_DeferredLightingPass->Render(m_CommandList, *m_RenderTargets->m_HdrFramebuffer, *m_View, m_Scene->Lights,
            GetGBufferBindingSet(nullptr), m_AmbientTop, m_AmbientBottom, lightProbes);

        if (m_EnvironmentMapPass && !m_ui.EnableProceduralSky)
            m_EnvironmentMapPass->Render(m_CommandList, *m_View);
        else
            m_SkyPass->Render(m_CommandList, *m_View, *m_SunLight);

        if (m_ui.EnableSsao)
        {
#ifdef DONUT_WITH_HBAO_PLUS
            if (m_HbaoPlusPass->CanRender())
            {
                m_HbaoPlusPass->Render(m_CommandList, m_ui.SsaoParameters, *m_View, m_RenderTargets->m_Depth, m_RenderTargets->m_GBufferNormals, m_RenderTargets->m_HdrColor);
            }
            else
#endif
            {
                float2 randomOffset = float2(float(rand()), float(rand()));
#if USE_DX11
                if (m_Bench)
                    randomOffset = float2(0.f); // the same noise every frame: runs must give equal bytes
#endif
                m_SsaoPass->Render(m_CommandList, m_ui.SsaoParameters, *m_View, randomOffset);
            }
        }

        if (m_ui.EnableTranslucency)
        {
            RenderCompositeView(m_CommandList,
                m_View.get(), m_ViewPrevious.get(),
                *m_RenderTargets->m_ForwardFramebuffer,
                *m_TransparentDrawStrategy,
                *m_ForwardPass,
                "ForwardTransparent",
                m_ui.EnableMaterialEvents);
        }
#if USE_DX11
        if (m_Bench)
        {
            const auto* view = m_View->GetChildView(ViewType::PLANAR, 0);
            m_Bench->DrawTransparent(m_CommandList, *view, *m_ViewPrevious->GetChildView(ViewType::PLANAR, 0),
                                     m_RenderTargets->m_ForwardFramebuffer->GetFramebuffer(*view));
        }
#endif

        nvrhi::ITexture* renderColor = m_RenderTargets->m_HdrColor;
        nvrhi::ITexture* preResolveColor;
        nvrhi::ITexture* postResolveColor;
        nvrhi::ITexture* finalTonemappedColor;

        if (m_ui.EnableBloom)
        {
            float effectiveBloomSigma = m_ui.BloomSigma * (((float)renderSize.x) / m_RenderTargets->m_DisplaySize.x);
            m_BloomPass->Render(m_CommandList, m_RenderTargets->m_HdrFramebuffer, *m_View, renderColor, effectiveBloomSigma);
        }


        m_ui.ToneMappingParams.minAdaptedLuminance = 0.1f;
        m_ui.ToneMappingParams.maxAdaptedLuminance = m_ui.ToneMappingParams.minAdaptedLuminance;
        m_ui.ToneMappingParams.eyeAdaptationSpeedDown = 0.0f;
        m_ui.ToneMappingParams.eyeAdaptationSpeedUp = m_ui.ToneMappingParams.eyeAdaptationSpeedDown;
        if (!preTonemapping)
        {
            m_ToneMappingPass->SimpleRender(m_CommandList, m_ui.ToneMappingParams, *m_TonemappingView, renderColor);
            preResolveColor = m_RenderTargets->m_LdrColor;
        }
        else
        {
            // will tonemap after resolve, simply pass through
            preResolveColor = renderColor;
        }

        if ((m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS) &&
            (!m_NGXWrapper->IsDLSSAvailable() || !m_NGXWrapper->IsDLSSInitialized()))
        {
            log::warning("DLSS is not available.  NGX wasn't initialized, or scale factor recommended DLSS to be off as perf too high.");
            m_ui.AntiAliasingMode = UIData::AntiAliasingMode::TEMPORAL;
            diagnosticAaFallback = true;
        }

        if (m_SrReportQuality)
        {
            char line[128];
            sprintf_s(line, "mode=%s quality=%s render=%dx%d output=%dx%d",
                      m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS ? "DLSS" :
                      m_ui.AntiAliasingMode == UIData::AntiAliasingMode::TEMPORAL ? "TemporalAA" : "None",
                      m_ui.PERF_QUALITY_LIST[m_ui.PerfModeListIdx].PerfQualityText, renderSize.x, renderSize.y,
                      displaySize.x, displaySize.y);
            if (m_SrLastRender != line)
            {
                m_SrLastRender = line;
                printf("sr_render %s\n", line);
                fflush(stdout);
            }
        }

#if USE_DX11
        if (temporal_diagnostics::enabled(GetDevice()))
        {
            const char* mode = m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS ? "DLSS" :
                               m_ui.AntiAliasingMode == UIData::AntiAliasingMode::TEMPORAL ? "TemporalAA" : "None";
            auto view = std::dynamic_pointer_cast<PlanarView, IView>(m_View);
            const float2 pixelOffset = view->GetPixelOffset();
            temporal_diagnostics::begin_frame(GetDevice(), ++m_DiagnosticFrame, mode, renderSize.x, renderSize.y,
                                               displaySize.x, displaySize.y, renderOffset.x, renderOffset.y,
                                               pixelOffset.x, pixelOffset.y, m_PreviousViewsValid,
                                               m_ui.DiagnosticCameraMotion,
                                               m_ui.PERF_QUALITY_LIST[m_ui.PerfModeListIdx].PerfQualityText,
                                               m_DiagnosticTimedStep, m_DiagnosticElapsedMs, diagnosticReset,
                                               diagnosticCut, diagnosticRecovery, m_DiagnosticFrameIntervalNs,
                                               m_DiagnosticAnimationDeltaSeconds);
            if (diagnosticAaFallback && !m_DiagnosticAaFallbackLogged)
            {
                m_DiagnosticAaFallbackLogged = true;
                temporal_diagnostics::log_aa_fallback("dlss", "temporal");
            }
            temporal_diagnostics::log_gbuffer(GetDevice(), m_RenderTargets->m_GBufferDiffuse,
                m_RenderTargets->m_GBufferSpecular, m_RenderTargets->m_GBufferNormals,
                m_RenderTargets->m_MotionVectors, renderSize.x, renderSize.y, renderOffset.x, renderOffset.y);
            temporal_diagnostics::verify_gbuffer_reference(GetDevice(), m_ShaderFactory.get());
            temporal_diagnostics::verify_scene_mips(GetDevice(), m_ShaderFactory.get(), m_Scene->GetMaterials());
        }
#endif
        if ((m_ui.AntiAliasingMode == UIData::AntiAliasingMode::TEMPORAL) ||
            (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS))
        {
#if USE_DX11
            if (m_ui.DiagnosticClearStencil && temporal_diagnostics::enabled(GetDevice()))
                temporal_diagnostics::clear_stencil(GetDevice(), m_RenderTargets->m_Depth);
#endif
#if USE_DX11
            // E1.3: MV texture exactly as the G-buffer pass left it, before RenderMotionVectors / the clear below.
            if (temporal_diagnostics::enabled(GetDevice()) && !m_PreviousViewsValid)
                temporal_diagnostics::log_mv_sanity_stage(GetDevice(), m_RenderTargets->m_MotionVectors, renderSize.x, renderSize.y,
                    renderOffset.x, renderOffset.y, "pre_clear");
#endif
            if (m_PreviousViewsValid)
            {
                m_TemporalAntiAliasingPass->RenderMotionVectors(m_CommandList, *m_View, *m_ViewPrevious);
            }
            else if (m_ui.DiagnosticNoMvClear)
            {
                // E1.3 diagnostic: no clear; run RenderMotionVectors with the (possibly unset) previous view so its effect is observable.
                m_TemporalAntiAliasingPass->RenderMotionVectors(m_CommandList, *m_View, *m_ViewPrevious);
#if USE_DX11
                if (temporal_diagnostics::enabled(GetDevice()))
                    temporal_diagnostics::log_mv_sanity_stage(GetDevice(), m_RenderTargets->m_MotionVectors, renderSize.x, renderSize.y,
                        renderOffset.x, renderOffset.y, "post_render_mv");
#endif
            }
            else
            {
                // No valid previous view: the G-buffer pass wrote motion against an unset previous matrix (mv_sanity saw
                // 65504 px vectors on frame 1). DLSS resets on this frame and ignores them, so hand it defined zero motion.
                m_CommandList->clearTextureFloat(m_RenderTargets->m_MotionVectors, nvrhi::AllSubresources, nvrhi::Color(0.f));
            }

#if USE_DX11
            if (temporal_diagnostics::enabled(GetDevice()))
                temporal_diagnostics::capture_temporal(GetDevice(), m_RenderTargets->m_Depth,
                    m_RenderTargets->m_MotionVectors, renderSize.x, renderSize.y, renderOffset.x, renderOffset.y,
                    m_View->GetChildView(ViewType::PLANAR, 0), m_ViewPrevious->GetChildView(ViewType::PLANAR, 0),
                    m_PreviousViewsValid, m_ui.DiagnosticObjects ? &m_DiagnosticObjects[0].delta : nullptr,
                    m_ui.DiagnosticObjects ? &m_DiagnosticObjects[1].delta : nullptr, m_ui.DiagnosticObjectIds);
#endif
            if (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS)
            {
                bool ResetScene = !m_PreviousViewsValid || m_ui.ForceReset;
                std::shared_ptr<PlanarView> renderPlanarView = std::dynamic_pointer_cast<PlanarView, IView>(m_View);
                float2 jitterOffset = renderPlanarView->GetPixelOffset();

#if USE_DX11
                // E1.14a (D12): off unless OPTISCALER_DEMO_DLSSD_GUIDES=1; the G-buffer was filled above for this frame.
                static const bool dlssdGuides = []
                {
                    wchar_t value[8] = {};
                    return GetEnvironmentVariableW(L"OPTISCALER_DEMO_DLSSD_GUIDES", value, 8) == 1 && value[0] == L'1';
                }();
                if (dlssdGuides)
                    m_NGXWrapper->PublishRayReconstructionGuides(m_RenderTargets->m_GBufferDiffuse,
                        m_RenderTargets->m_GBufferSpecular, m_RenderTargets->m_GBufferNormals,
                        static_cast<unsigned int>(renderOffset.x), static_cast<unsigned int>(renderOffset.y),
                        affineToHomogeneous(renderPlanarView->GetViewMatrix()), renderPlanarView->GetProjectionMatrix(false));
#endif

                m_NGXWrapper->EvaluateSuperSampling(m_CommandList, preResolveColor, m_RenderTargets->m_ResolvedColor,
                    m_RenderTargets->m_MotionVectors, m_RenderTargets->m_Depth, m_ToneMappingPass->GetExposureTexture(), *m_View, ResetScene, true, jitterOffset);
#if USE_DX11
                // C6: the same lifecycle probes as the TAA path, also under DLSS. Both return unless their env var is set.
                if (temporal_diagnostics::enabled(GetDevice()))
                {
                    temporal_diagnostics::verify_multiple_swapchains(GetDevice());
                    temporal_diagnostics::verify_late_addon_resource(GetDevice());
                }
#endif
            }
            else
            {
#if USE_DX11
                if (GetDevice()->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
                {
                    temporal_diagnostics::log_taa(GetDevice(), m_RenderTargets->m_HdrColor, m_RenderTargets->m_ResolvedColor,
                        m_RenderTargets->m_Depth, m_RenderTargets->m_MotionVectors,
                        m_RenderTargets->m_TemporalFeedback1, m_RenderTargets->m_TemporalFeedback2,
                        renderSize.x, renderSize.y, renderOffset.x, renderOffset.y, m_PreviousViewsValid);
                    temporal_diagnostics::begin_taa_history_test(GetDevice(), m_RenderTargets->m_TemporalFeedback1, m_RenderTargets->m_TemporalFeedback2);
                }
#endif
                m_TemporalAntiAliasingPass->TemporalResolve(m_CommandList, m_ui.TemporalAntiAliasingParams, m_PreviousViewsValid, *m_View, m_PreviousViewsValid ? *m_ViewPrevious : *m_View);
#if USE_DX11
                if (temporal_diagnostics::enabled(GetDevice()))
                {
                    temporal_diagnostics::log_taa_bindings(GetDevice(), m_RenderTargets->m_MotionVectors,
                        m_RenderTargets->m_TemporalFeedback1, m_RenderTargets->m_TemporalFeedback2);
                    temporal_diagnostics::finish_taa_history_test(GetDevice());
                    if (temporal_diagnostics::begin_taa_influence_test(GetDevice(), m_RenderTargets->m_ResolvedColor, m_PreviousViewsValid))
                    {
                        m_TemporalAntiAliasingPass->TemporalResolve(m_CommandList, m_ui.TemporalAntiAliasingParams, m_PreviousViewsValid, *m_View, m_PreviousViewsValid ? *m_ViewPrevious : *m_View);
                        temporal_diagnostics::finish_taa_influence_test(GetDevice());
                    }
                    temporal_diagnostics::verify_taa_gpu_completion(GetDevice());
                    temporal_diagnostics::verify_taa_gpu_pipeline(GetDevice());
                    temporal_diagnostics::verify_multiple_swapchains(GetDevice());
                    temporal_diagnostics::verify_late_addon_resource(GetDevice());
                }
#endif
            }

            postResolveColor = m_RenderTargets->m_ResolvedColor;

            m_PreviousViewsValid = true;
        }
        else
        {
            postResolveColor = preResolveColor;

            m_PreviousViewsValid = false;
        }

        if (preTonemapping)
        {
            m_ToneMappingPass->SimpleRender(m_CommandList, m_ui.ToneMappingParams, *m_TonemappingView, postResolveColor);
#if USE_DX11
            if (m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS && temporal_diagnostics::enabled(GetDevice()))
            {
                temporal_diagnostics::verify_dlss_consumer(GetDevice(), postResolveColor, m_RenderTargets->m_LdrColor);
                if (temporal_diagnostics::begin_output_influence_test(GetDevice(), postResolveColor, m_RenderTargets->m_LdrColor))
                {
                    m_ToneMappingPass->Render(m_CommandList, m_ui.ToneMappingParams, *m_TonemappingView, postResolveColor);
                    temporal_diagnostics::restore_output_influence_source(GetDevice(), postResolveColor, m_RenderTargets->m_LdrColor);
                    m_ToneMappingPass->Render(m_CommandList, m_ui.ToneMappingParams, *m_TonemappingView, postResolveColor);
                    temporal_diagnostics::finish_output_influence_test(GetDevice(), m_RenderTargets->m_LdrColor);
                }
            }
#endif
            finalTonemappedColor = m_RenderTargets->m_LdrColor;
        }
        else
        {
            finalTonemappedColor = postResolveColor;
        }


        m_CommonPasses->BlitTexture(m_CommandList, framebuffer, windowViewport, box2(0.f, 1.f), finalTonemappedColor, box2(0.f, 1.f));

#if USE_DX11
        if (!preTonemapping && m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS &&
            temporal_diagnostics::enabled(GetDevice()))
        {
            temporal_diagnostics::verify_dlss_consumer(GetDevice(), finalTonemappedColor, framebufferTexture);
            if (temporal_diagnostics::begin_output_influence_test(GetDevice(), finalTonemappedColor, framebufferTexture))
            {
                m_CommonPasses->BlitTexture(m_CommandList, framebuffer, windowViewport, box2(0.f, 1.f), finalTonemappedColor, box2(0.f, 1.f));
                temporal_diagnostics::restore_output_influence_source(GetDevice(), finalTonemappedColor, framebufferTexture);
                m_CommonPasses->BlitTexture(m_CommandList, framebuffer, windowViewport, box2(0.f, 1.f), finalTonemappedColor, box2(0.f, 1.f));
                temporal_diagnostics::finish_output_influence_test(GetDevice(), framebufferTexture);
            }
        }
        if (preTonemapping && m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS && temporal_diagnostics::enabled(GetDevice()))
            temporal_diagnostics::verify_combined_diagnostics(GetDevice(), finalTonemappedColor, framebufferTexture);
        // Synthetic game-like HUD: copies the HUD-less backbuffer, draws the HUD and its opacity mask, then verifies them.
        // Runs after the consumer-binding checks above because those inspect the last bound blit state.
        // E1.14f1: OPTISCALER_DEMO_SR_TEST hud=lines draws the HUD (with thin lines and digits) without the diagnostics.
        static const bool srHud = [] { wchar_t value[256] = {}; const DWORD size = GetEnvironmentVariableW(
            L"OPTISCALER_DEMO_SR_TEST", value, 256); return size != 0 && size < 256 && wcsstr(value, L"hud=lines") != nullptr; }();
        if (m_ui.DiagnosticHud && (temporal_diagnostics::enabled(GetDevice()) || srHud))
            temporal_diagnostics::draw_diagnostic_hud(GetDevice(), m_CommandList, m_CommonPasses.get(), framebuffer, windowViewport);
        if (m_Bench)
        {
            const auto* view = m_View->GetChildView(ViewType::PLANAR, 0);
            const auto* previous = m_ViewPrevious->GetChildView(ViewType::PLANAR, 0);
            m_Bench->DrawHud(m_CommandList, *view, framebuffer);
            m_Bench->Capture(m_CommandList, { m_RenderTargets->m_Depth, m_RenderTargets->m_MotionVectors }, *view, *previous,
                             framebuffer);
        }
#endif
        m_ToneMappingPass->SaveCurrentState(m_CommandList);

        m_CommandList->close();
        GetDevice()->executeCommandList(m_CommandList);

#if USE_DX11
        if (m_Bench && m_Bench->Finish())
            glfwSetWindowShouldClose(GetDeviceManager()->GetWindow(), 1);
        // E1.14f scene bench, check B1: OPTISCALER_DEMO_FRAME_PICTURE=<file.png>@N saves what rendered frame N shows.
        {
            static const std::wstring picture = [] { wchar_t value[512] = {}; const DWORD size = GetEnvironmentVariableW(
                L"OPTISCALER_DEMO_FRAME_PICTURE", value, 512); return size != 0 && size < 512 ? std::wstring(value) : std::wstring(); }();
            static unsigned rendered = 0;
            const size_t at = picture.find_last_of(L'@');
            if (at != std::wstring::npos && ++rendered == static_cast<unsigned>(_wtoi(picture.c_str() + at + 1)))
            {
                const std::filesystem::path file(picture.substr(0, at));
                m_ui.ScreenshotFileName = file.string();
            }
        }
        // E1.14e1 step Q (off unless OPTISCALER_DEMO_REFERENCE is set): supersampled reference of the frame just upscaled.
        // Runs after the frame was submitted and before AdvanceFrame, so the camera matrices are still this frame's.
        if (reference_image::Requested() && GetDevice()->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11 &&
            m_ui.AntiAliasingMode == UIData::AntiAliasingMode::DLSS && preTonemapping)
        {
            const auto view = std::dynamic_pointer_cast<PlanarView, IView>(m_View);
            reference_image::Frame reference;
            reference.inputColor = preResolveColor;
            reference.inputDepth = m_RenderTargets->m_Depth;
            reference.inputMotion = m_RenderTargets->m_MotionVectors;
            reference.output = m_RenderTargets->m_ResolvedColor;
            reference.renderOffset = renderOffset;
            reference.renderSize = renderSize;
            reference.displaySize = m_RenderTargets->m_DisplaySize;
            reference.jitter = view->GetPixelOffset();
            reference.view = m_Camera.GetWorldToViewMatrix();
            reference.previousView = m_CameraPreviousMatrix;
            reference.projection = view->GetProjectionMatrix(false);
            reference.cameraPosition = m_Camera.GetPosition();
            reference.ambientTop = m_AmbientTop;
            reference.ambientBottom = m_AmbientBottom;
            reference.opaque = m_OpaqueDrawStrategy.get();
            reference.transparent = m_ui.EnableTranslucency ? m_TransparentDrawStrategy.get() : nullptr;
            reference.lights = &m_Scene->Lights;
            reference.sun = m_SunLight.get();
            reference.ssao = m_ui.EnableSsao ? &m_ui.SsaoParameters : nullptr;
            reference.bloomSigma = m_ui.EnableBloom ? m_ui.BloomSigma : 0.f;
            reference_image::OnEvaluate(GetDevice(), m_ShaderFactory, m_CommonPasses, reference);
        }
#endif

        if (!m_ui.ScreenshotFileName.empty())
        {
            SaveTextureToFile(GetDevice(), m_CommonPasses.get(), framebufferTexture, nvrhi::ResourceStates::RENDER_TARGET, m_ui.ScreenshotFileName.c_str());
            m_ui.ScreenshotFileName = "";
        }

        m_TemporalAntiAliasingPass->AdvanceFrame();

        AdvanceFrame();

        GetDeviceManager()->SetVsyncEnabled(m_ui.EnableVsync);

    }

#if USE_DX11
    virtual ~FeatureDemo()
    {
        reference_image::Reset(); // its targets must not outlive the device
    }

#endif
    std::shared_ptr<ShaderFactory> GetShaderFactory()
    {
        return m_ShaderFactory;
    }

    bool IsDLSSAvailable() const
    {
        return m_NGXWrapper && m_NGXWrapper->IsDLSSAvailable();
    }


    bool IsFeatureSupported(NVSDK_NGX_FeatureDiscoveryInfo* dis)
    {
        return m_NGXWrapper->IsFeatureSupported(dis);
    }

};

// Just some UX glue code.  Go here to add a button or muck with the UX controls.
#include "glue/UIRenderer.hpp"

#ifdef _WIN32
bool ProcessCommandLine(DeviceCreationParameters& deviceParams, UIData& uiData, bool& useNgxSdkExtApi,
                        bool& diagnosticDxgiAdapter)
{
    LPWSTR *szArglist;
    int nArgs;
    int i;

    szArglist = CommandLineToArgvW(GetCommandLineW(), &nArgs);
    if (!szArglist)
    {
        return false;
    }
    else
    {
        for (i = 0; i < nArgs; i++)
        {
            if (!lstrcmpW(szArglist[i], L"-width"))
            {
                deviceParams.backBufferWidth = std::stoi(szArglist[++i]);
            }
            else if (!lstrcmpW(szArglist[i], L"-height"))
            {
                deviceParams.backBufferHeight = std::stoi(szArglist[++i]);
            }
            else if (!lstrcmpW(szArglist[i], L"-fullscreen"))
            {
                deviceParams.startFullscreen = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-useNgxSdkExtApi"))
            {
                useNgxSdkExtApi = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-camera"))
            {
                uiData.DiagnosticCameraMotion = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-ldr"))
            {
                uiData.PreTonemapping = false;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-dxgi-adapter"))
            {
                diagnosticDxgiAdapter = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-stress-fps"))
            {
                uiData.FrameLimit = 300;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-cycle"))
            {
                uiData.DiagnosticModeCycle = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-timed-cycle"))
            {
                uiData.DiagnosticTimedCycle = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-scene-inventory"))
            {
                uiData.DiagnosticSceneInventory = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-objects"))
            {
                uiData.DiagnosticObjects = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-object-ids"))
            {
                uiData.DiagnosticObjectIds = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-overlap-selftest"))
            {
                uiData.DiagnosticOverlapSelftest = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-clear-stencil"))
            {
                uiData.DiagnosticClearStencil = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-history-resets"))
            {
                uiData.DiagnosticHistoryResets = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-resize"))
            {
                uiData.DiagnosticResize = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-hud"))
            {
                uiData.DiagnosticHud = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-diagnostic-no-mv-clear"))
            {
                uiData.DiagnosticNoMvClear = true;
            }
            else if (!lstrcmpW(szArglist[i], L"-aamode"))
            {
                if (i + 1 >= nArgs)
                {
                    log::error("-aamode requires none, temporal or dlss");
                    LocalFree(szArglist);
                    return false;
                }
                const wchar_t* mode = szArglist[++i];
                if (!lstrcmpiW(mode, L"none"))
                    uiData.AntiAliasingMode = UIData::AntiAliasingMode::NONE;
                else if (!lstrcmpiW(mode, L"temporal"))
                    uiData.AntiAliasingMode = UIData::AntiAliasingMode::TEMPORAL;
                else if (!lstrcmpiW(mode, L"dlss"))
                    uiData.AntiAliasingMode = UIData::AntiAliasingMode::DLSS;
                else
                {
                    log::error("Invalid -aamode; use none, temporal or dlss");
                    LocalFree(szArglist);
                    return false;
                }
            }
        }
    }

    if (uiData.DiagnosticModeCycle && uiData.DiagnosticTimedCycle)
    {
        log::error("Choose only one diagnostic cycle");
        LocalFree(szArglist);
        return false;
    }
    if (uiData.DiagnosticObjectIds && (!uiData.DiagnosticObjects || uiData.DiagnosticClearStencil))
    {
        log::warning("Object IDs disabled: diagnostic objects are required and stencil clearing is incompatible");
        uiData.DiagnosticObjectIds = false;
    }
    if (uiData.DiagnosticOverlapSelftest && !uiData.DiagnosticObjectIds)
    {
        log::warning("Diagnostic overlap self-test disabled: object ID mode is required");
        uiData.DiagnosticOverlapSelftest = false;
    }
    LocalFree(szArglist);
    return true;
}
#else
#include <getopt.h>
bool ProcessCommandLine(DeviceCreationParameters& deviceParams, UIData& uiData, bool& useNgxSdkExtApi, int argc, char *argv[])
{
    static const char *USAGE_STR =
        "Usage: ngx_dlss_demo [--width|-w <width>] [--height|-h <height>]\n"
        "       ngx_dlss_demo [--fullscreen|-f]\n"
        "       ngx_dlss_demo [--useNgxSdkExtApi]\n"
        "       ngx_dlss_demo [--aamode <value>]\n"
        "\n"
        "  --aamode\n"
        "       Set the starting antialiasing mode. Can be one of:\n"
        "              0: NONE\n"
        "              1: TEMPORAL\n"
        "              2: DLSS\n"
        ;

    static const struct option long_options[] = {
        {"width",      required_argument, 0, 'w' },
        {"height",     required_argument, 0, 'h' },
        {"fullscreen", no_argument,       0, 'f' },
        {"useNgxSdkExtApi",  no_argument,       0, 'n' },
        {"aamode",     required_argument, 0, 'a' },
        {"help",       no_argument,       0, 'z' },
        {0,            0,                 0,  0  }
    };

    while (true)
    {
        int option_index = 0;
        int c = getopt_long(argc, argv, "w:h:f", long_options, &option_index);
        if (c == -1) break;

        switch (c)
        {
        case 'w':
            deviceParams.backBufferWidth = atoi(optarg);
            break;
        case 'h':
            deviceParams.backBufferHeight = atoi(optarg);
            break;
        case 'f':
            deviceParams.startFullscreen = true;
            break;
        case 'n':
            useNgxSdkExtApi = true;
            break;
        case 'a':
            {
                int aamode = atoi(optarg);
                switch (aamode)
                {
                case 0:
                    uiData.AntiAliasingMode = UIData::AntiAliasingMode::NONE;
                    break;
                case 1:
                    uiData.AntiAliasingMode = UIData::AntiAliasingMode::TEMPORAL;
                    break;
                case 2:
                    uiData.AntiAliasingMode = UIData::AntiAliasingMode::DLSS;
                    break;
                default:
                    printf("%s: Invalid --aamode value '%d'\n"
                           "Try '%s --help' for more information.\n",
                           argv[0], aamode, argv[0]);
                    exit(1);
                    break;
                }
            }
            break;
        case 'z':
            printf("%s\n", USAGE_STR);
            exit(0);
            break;
        case '?':
        default:
            printf("Try '%s --help' for more information.\n", argv[0]);
            exit(1);
            break;
        }
    }

    return true;
}
#endif


#ifdef _WIN32
int WINAPI WinMain(HINSTANCE hInstance, HINSTANCE hPrevInstance, LPSTR lpCmdLine, int nCmdShow)
{
    nvrhi::GraphicsAPI api = app::GetGraphicsAPIFromCommandLine(__argc, __argv);

    _putenv("DISABLE_VK_LAYER_VALVE_steam_overlay_1=1");
#else //  _WIN32
int main(int argc, char *argv[])
{
    nvrhi::GraphicsAPI api = nvrhi::GraphicsAPI::VULKAN;
#endif //  _WIN32
    DeviceCreationParameters deviceParams;
    UIData uiData;


#if !__linux__
    NvAPI_Initialize();
#endif

    deviceParams.backBufferWidth = 2560;
    deviceParams.backBufferHeight = 1440;
    deviceParams.swapChainSampleCount = 1;
    deviceParams.swapChainBufferCount = 3;
    deviceParams.startFullscreen = false;
    deviceParams.enablePerMonitorDPI = true;
#ifdef _DEBUG
    deviceParams.enableDebugRuntime = true;
    deviceParams.enableNvrhiValidationLayer = true;
#endif
    deviceParams.vsyncEnabled = true;
    // E1.14e1b: back buffer formats the add-on menu has to draw on (the default is 8 bit).
    {
        wchar_t value[512] = {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_MENU_TEST", value, 512);
        const std::wstring text = size != 0 && size < 512 ? std::wstring(value) : std::wstring();
        if (text.find(L"format=rgb10") != std::wstring::npos)
            deviceParams.swapChainFormat = nvrhi::Format::R10G10B10A2_UNORM;
        else if (text.find(L"format=rgba16f") != std::wstring::npos)
            deviceParams.swapChainFormat = nvrhi::Format::RGBA16_FLOAT;
        else if (text.find(L"format=bgra8") != std::wstring::npos)
            deviceParams.swapChainFormat = nvrhi::Format::BGRA8_UNORM;
    }

    bool useNgxSdkExtApi = false;
#ifdef _WIN32
    bool diagnosticDxgiAdapter = false;
    if (!ProcessCommandLine(deviceParams, uiData, useNgxSdkExtApi, diagnosticDxgiAdapter))
#else
    if (!ProcessCommandLine(deviceParams, uiData, useNgxSdkExtApi, argc, argv))
#endif
    {
        log::error("Failed to process the command line.");
        return 1;
    }

#if defined(_WIN32) && USE_DX11
    Microsoft::WRL::ComPtr<IDXGIAdapter1> diagnosticAdapter;
    if (diagnosticDxgiAdapter)
    {
        if (api != nvrhi::GraphicsAPI::D3D11)
        {
            log::error("-diagnostic-dxgi-adapter requires -d3d11");
            return 1;
        }
        Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
        HRESULT hr = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        if (FAILED(hr))
        {
            log::error("Diagnostic adapter: CreateDXGIFactory1 failed: 0x%08X", static_cast<unsigned>(hr));
            return 1;
        }
        for (UINT index = 0;; ++index)
        {
            Microsoft::WRL::ComPtr<IDXGIAdapter1> candidate;
            hr = factory->EnumAdapters1(index, &candidate);
            if (hr == DXGI_ERROR_NOT_FOUND)
                break;
            if (FAILED(hr))
            {
                log::error("Diagnostic adapter: EnumAdapters1(%u) failed: 0x%08X", index, static_cast<unsigned>(hr));
                return 1;
            }
            DXGI_ADAPTER_DESC1 desc {};
            hr = candidate->GetDesc1(&desc);
            if (FAILED(hr))
            {
                log::error("Diagnostic adapter: GetDesc1(%u) failed: 0x%08X", index, static_cast<unsigned>(hr));
                return 1;
            }
            if ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0)
            {
                log::info("Diagnostic DXGI adapter[%u]: %ls vendor=0x%04X LUID=%08X:%08X", index,
                          desc.Description, desc.VendorId, static_cast<unsigned>(desc.AdapterLuid.HighPart),
                          desc.AdapterLuid.LowPart);
                diagnosticAdapter = candidate;
                break;
            }
        }
        if (!diagnosticAdapter)
        {
            log::error("Diagnostic adapter: no hardware DXGI adapter available");
            return 1;
        }
        deviceParams.adapter = diagnosticAdapter.Get();
    }
#elif defined(_WIN32)
    if (diagnosticDxgiAdapter)
    {
        log::error("-diagnostic-dxgi-adapter requires a DX11 build");
        return 1;
    }
#endif

#if defined(_WIN32) && USE_DX11
    // E1.7a: must run before the D3D11 device is created so RenderDoc can hook it.
    temporal_diagnostics::renderdoc_init();
    debug_layers::enable();
    if (debug_layers::requested())
        deviceParams.enableDebugRuntime = true;
#endif
    DeviceManager* deviceManager = DeviceManager::Create(api);
    const char* apiString = nvrhi::utils::GraphicsAPIToString(deviceManager->GetGraphicsAPI());

    std::string windowTitle = "NVIDIA NGX DLSS Sample (" + std::string(apiString) + ")";

    if (!deviceManager->CreateWindowDeviceAndSwapChain(deviceParams, windowTitle.c_str()))
    {
        log::error("Cannot initialize a %s graphics device with the requested parameters", apiString);
        return 1;
    }
#if defined(_WIN32) && USE_DX11
    if (api == nvrhi::GraphicsAPI::D3D11)
        debug_layers::run_control(deviceManager->GetDevice()->getNativeObject(nvrhi::ObjectTypes::D3D11_Device));
#endif

    {
        std::shared_ptr<FeatureDemo> demo = std::make_shared<FeatureDemo>(deviceManager, uiData, useNgxSdkExtApi, deviceParams);
        std::shared_ptr<UIRenderer> gui = std::make_shared<UIRenderer>(deviceManager, demo, uiData);

        NVSDK_NGX_FeatureDiscoveryInfo dis;        
        memset(&dis, 0, sizeof(NVSDK_NGX_FeatureDiscoveryInfo));

        std::wstring ApplicationDataPath = L".";
        dis.SDKVersion                   = NVSDK_NGX_Version_API;
        dis.FeatureID                    = NVSDK_NGX_Feature_SuperSampling;
        dis.Identifier.IdentifierType    = NVSDK_NGX_Application_Identifier_Type_Application_Id;        
        dis.ApplicationDataPath          = ApplicationDataPath.data();
        dis.Identifier.v.ApplicationId   = 0x0023;
        
        if (!demo->IsFeatureSupported(&dis))
        {
            log::error("Requested NGX DLSS Feature not supported");
            return 1;
        }        

        gui->LoadFont(*demo->GetMediaFolder().GetFileSystem(), demo->GetMediaFolder().GetPath() / "OpenSansFont/OpenSans-Regular.ttf", 17.f);
        gui->Init(demo->GetShaderFactory());

        deviceManager->AddRenderPassToBack(demo.get());
        deviceManager->AddRenderPassToBack(gui.get());

        deviceManager->RunMessageLoop();
    }

#if defined(_WIN32) && USE_DX11
    temporal_diagnostics::renderdoc_finish();
    temporal_diagnostics::release_diagnostic_hud();
    if (api == nvrhi::GraphicsAPI::D3D11)
        debug_layers::prepare_report(deviceManager->GetDevice()->getNativeObject(nvrhi::ObjectTypes::D3D11_Device));
#endif
    deviceManager->Shutdown();
#if defined(_WIN32) && USE_DX11
    debug_layers::finish();
#endif
#ifdef _DEBUG
    deviceManager->ReportLiveObjects();
#endif
    delete deviceManager;
    
    return 0;
}
