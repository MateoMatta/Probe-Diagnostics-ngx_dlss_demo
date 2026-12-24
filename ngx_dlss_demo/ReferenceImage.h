// E1.14e1 step Q: supersampled reference image of the frame the upscaler just resolved, and the MAD of the upscaler output
// and of the trivial upscales against it. Inert unless OPTISCALER_DEMO_REFERENCE is set:
//   "inputs" = only hashes of the upscaler inputs; "1" = hashes, reference, metrics.
// D3D11 only. Renders into its own targets with its own passes; nothing of the demo's state is written.
#pragma once

#include <donut/engine/CommonRenderPasses.h>
#include <donut/engine/SceneTypes.h>
#include <donut/engine/ShaderFactory.h>
#include <donut/engine/View.h>
#include <donut/render/DrawStrategy.h>
#include <donut/render/SsaoPass.h>

#include <memory>
#include <vector>

namespace reference_image
{
// Everything comes from the frame just rendered; the pointers stay owned by the demo.
struct Frame
{
    nvrhi::ITexture* inputColor = nullptr; // HDR colour the upscaler read
    nvrhi::ITexture* inputDepth = nullptr;
    nvrhi::ITexture* inputMotion = nullptr;
    nvrhi::ITexture* output = nullptr;     // upscaler output (display size)
    donut::math::int2 renderOffset = 0;
    donut::math::int2 renderSize = 0;
    donut::math::int2 displaySize = 0;
    donut::math::float2 jitter = 0.f;
    donut::math::affine3 view = donut::math::affine3::identity();
    donut::math::affine3 previousView = donut::math::affine3::identity(); // wrong-reference control
    donut::math::float4x4 projection = donut::math::float4x4::identity();
    donut::math::float3 cameraPosition = 0.f;
    donut::math::float3 ambientTop = 0.f;
    donut::math::float3 ambientBottom = 0.f;
    donut::render::InstancedOpaqueDrawStrategy* opaque = nullptr;
    donut::render::TransparentDrawStrategy* transparent = nullptr; // null = translucency off
    const std::vector<std::shared_ptr<donut::engine::Light>>* lights = nullptr;
    donut::engine::DirectionalLight* sun = nullptr;
    const donut::render::SsaoParameters* ssao = nullptr; // null = SSAO off
    float bloomSigma = 0.f;                              // at display size; 0 = bloom off
};

bool Requested();

// Call once after every upscaler evaluate, after the frame's command list was executed.
void OnEvaluate(nvrhi::IDevice* device, const std::shared_ptr<donut::engine::ShaderFactory>& shaders,
                const std::shared_ptr<donut::engine::CommonRenderPasses>& commonPasses, const Frame& frame);

// Releases the reference passes and targets (scene change / shutdown).
void Reset();
} // namespace reference_image
