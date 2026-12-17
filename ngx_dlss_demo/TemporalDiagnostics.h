#pragma once

#if USE_DX11
#include <cstdint>
#include <vector>
#include <nvrhi/nvrhi.h>
#include <donut/core/math/math.h>

struct ID3D11Resource;
struct ID3D11DeviceContext;
namespace donut::engine { class IView; class ShaderFactory; struct Material; struct BufferGroup; }

namespace temporal_diagnostics
{
    struct SceneAlphaDraw
    {
        uint32_t materialId, bufferGroup, indexStart, vertexStart, firstInstance, indexCount, instanceCount;
    };
    bool enabled(nvrhi::IDevice* device);
    void log_frame_pacing(unsigned limit, int64_t intervalNs);
    void log_resize_request(unsigned step, int width, int height);
    void log_scene_instance(const char* name, unsigned index, float x, float y, float z,
                            float sizeX, float sizeY, float sizeZ);
    void begin_frame(nvrhi::IDevice* device, uint64_t frame, const char* mode, int width, int height,
                     int displayWidth, int displayHeight, int offsetX, int offsetY,
                     float jitterX, float jitterY, bool previousValid, bool diagnosticCameraMotion,
                     const char* quality, int timedCycleStep, int64_t timedCycleElapsedMs,
                     bool diagnosticReset, bool diagnosticCut, bool diagnosticRecovery,
                     int64_t frameStartIntervalNs, float animationDeltaSeconds);
    void clear_stencil(nvrhi::IDevice* device, nvrhi::ITexture* depth);
    void log_gbuffer(nvrhi::IDevice* device, nvrhi::ITexture* diffuse, nvrhi::ITexture* specular,
                     nvrhi::ITexture* normals, nvrhi::ITexture* motion,
                     unsigned width, unsigned height, unsigned offsetX, unsigned offsetY);
    void verify_gbuffer_reference(nvrhi::IDevice* device, donut::engine::ShaderFactory* shaders);
    void verify_scene_mips(nvrhi::IDevice* device, donut::engine::ShaderFactory* shaders,
                           const std::vector<donut::engine::Material*>& materials);
    void capture_gbuffer_jitter(nvrhi::IDevice* device, nvrhi::IBuffer* viewBuffer, nvrhi::ITexture* diffuse,
                                donut::engine::ShaderFactory* shaders, uint64_t frame);
    bool scene_jitter_test_enabled(uint64_t frame);
    bool scene_coverage_test_enabled();
    bool scene_phase_sweep_enabled(uint64_t frame);
    bool capture_scene_jitter(nvrhi::IDevice* device, nvrhi::ITexture* texture, unsigned index,
                              unsigned width, unsigned height, unsigned x, unsigned y);
    void fail_scene_jitter(const char* stage);
    void fail_scene_normals(const char* stage);
    void fail_scene_subpixel(const char* stage);
    void begin_scene_subpixel();
    bool capture_scene_material_ids(nvrhi::IDevice* device, nvrhi::ITexture* texture, unsigned index,
                                    unsigned width, unsigned height, unsigned scale,
                                    const std::vector<donut::engine::Material*>& materials);
    bool capture_scene_material_id_depth(nvrhi::IDevice* device, nvrhi::ITexture* depth, unsigned width, unsigned height);
    void capture_scene_material_reference(nvrhi::IDevice* device, nvrhi::ITexture* const* textures, nvrhi::ITexture* depth,
                                          unsigned width, unsigned height,
                                          const std::vector<donut::engine::Material*>& materials);
    void capture_scene_front_alpha(nvrhi::IDevice* device, nvrhi::ITexture* color, nvrhi::ITexture* depth,
                                   nvrhi::ITexture* gradients, nvrhi::ITexture* positionPrimitive,
                                   nvrhi::ITexture* drawId, const std::vector<SceneAlphaDraw>& draws,
                                   const std::vector<const donut::engine::BufferGroup*>& groups,
                                   unsigned width, unsigned height,
                                   const std::vector<donut::engine::Material*>& materials,
                                   nvrhi::ITexture* previousDepth = nullptr, unsigned layer = 0);
    void capture_scene_no_alpha_coverage(nvrhi::IDevice* device, nvrhi::ITexture* depth,
                                         unsigned width, unsigned height);
    void capture_scene_material_map(nvrhi::IDevice* device, nvrhi::ITexture* texture, unsigned map,
                                    unsigned width, unsigned height, unsigned x, unsigned y, unsigned maps);
    bool capture_scene_normals(nvrhi::IDevice* device, nvrhi::ITexture* normals, nvrhi::ITexture* diffuse,
                               unsigned index, unsigned width, unsigned height, unsigned x, unsigned y,
                               nvrhi::ITexture* specular, nvrhi::ITexture* motion, nvrhi::ITexture* depth,
                               unsigned normalMaps = 0);
    void log_taa(nvrhi::IDevice* device, nvrhi::ITexture* color, nvrhi::ITexture* output,
                 nvrhi::ITexture* depth, nvrhi::ITexture* motion, nvrhi::ITexture* feedback1,
                 nvrhi::ITexture* feedback2, unsigned width, unsigned height, unsigned offsetX, unsigned offsetY,
                 bool feedbackValid);
    void capture_temporal(nvrhi::IDevice* device, nvrhi::ITexture* depth, nvrhi::ITexture* motion,
                          unsigned width, unsigned height, unsigned offsetX, unsigned offsetY,
                          const donut::engine::IView* view, const donut::engine::IView* previousView,
                          bool previousValid, const donut::math::float3* objectDelta0,
                          const donut::math::float3* objectDelta1, bool objectIds);
    void log_taa_bindings(nvrhi::IDevice* device, nvrhi::ITexture* motion,
                          nvrhi::ITexture* feedback1, nvrhi::ITexture* feedback2);
    void begin_taa_history_test(nvrhi::IDevice* device, nvrhi::ITexture* feedback1, nvrhi::ITexture* feedback2);
    void finish_taa_history_test(nvrhi::IDevice* device);
    bool begin_taa_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* resolved, bool feedbackValid);
    void finish_taa_influence_test(nvrhi::IDevice* device);
    void verify_taa_gpu_completion(nvrhi::IDevice* device);
    void verify_taa_gpu_pipeline(nvrhi::IDevice* device);
    void verify_dlss_gpu_pipeline(ID3D11DeviceContext* context, ID3D11Resource* output, bool evaluationSucceeded);
    void verify_dlss_resize_gpu(ID3D11DeviceContext* context, ID3D11Resource* output, bool evaluationSucceeded);
    void verify_multiple_swapchains(nvrhi::IDevice* device);
    void verify_late_addon_resource(nvrhi::IDevice* device);
    void log_dlss_create_flags(unsigned flags, bool hdr);
    void log_jitter_projection(ID3D11DeviceContext* context, const donut::engine::IView* view, unsigned width, unsigned height,
                               float jitterX, float jitterY);
    void log_dlss_inputs(ID3D11DeviceContext* context, ID3D11Resource* color, ID3D11Resource* output, ID3D11Resource* depth,
                         ID3D11Resource* motion, ID3D11Resource* exposure, unsigned width, unsigned height,
                         unsigned offsetX, unsigned offsetY, float jitterX, float jitterY,
                         float motionScaleX, float motionScaleY, bool reset);
    void log_dlss_result(unsigned result);
    bool prepare_dlss_output_test(ID3D11DeviceContext* context, ID3D11Resource* output);
    void verify_dlss_output_test(ID3D11DeviceContext* context, ID3D11Resource* output, bool evaluationSucceeded);
    void verify_dlss_consumer(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target);
    bool begin_output_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target);
    void restore_output_influence_source(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target);
    void finish_output_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* target);
    void verify_combined_diagnostics(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* backBuffer);
}
#endif
