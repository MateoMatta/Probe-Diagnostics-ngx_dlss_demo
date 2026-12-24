#pragma once

#if USE_DX11
#include <cstdint>
#include <vector>
#include <nvrhi/nvrhi.h>
#include <donut/core/math/math.h>

struct ID3D11Resource;
struct ID3D11DeviceContext;
struct NVSDK_NGX_Parameter;
namespace donut::engine { class IView; class ShaderFactory; class CommonRenderPasses; struct Material; struct BufferGroup; }

namespace temporal_diagnostics
{
    struct SceneAlphaDraw
    {
        uint32_t materialId, bufferGroup, indexStart, vertexStart, firstInstance, indexCount, instanceCount;
    };
    bool enabled(nvrhi::IDevice* device);
    void log_frame_pacing(unsigned limit, int64_t intervalNs);
    void log_resize_request(unsigned step, int width, int height);
    void log_aa_fallback(const char* from, const char* to);
    // E1.14e1 step Q: one already formatted line of ReferenceImage.cpp.
    void log_line(const char* text);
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
    // counts: RGBA32F additive tie/deeper counting target (see material_front_alpha_ps.hlsl main_tie/main_deeper).
    // kind == nullptr: baseline tie pass; otherwise a control ("material" | "draw" | "primitive" | "positive").
    // captureHash / passHash: draw-order hashes of the capture pass and of the counting pass that produced counts.
    bool capture_scene_alpha_ties(nvrhi::IDevice* device, nvrhi::ITexture* counts, unsigned width, unsigned height,
                                  unsigned layer, const char* kind, uint64_t captureHash, uint64_t passHash);
    // Logs and returns an FNV-1a 64 hash of the ordered (draw id, material, buffer group, index range, vertex start) list.
    uint64_t log_scene_alpha_draw_order(const char* pass, unsigned layer, const std::vector<SceneAlphaDraw>& draws);
    bool capture_scene_alpha_limit(nvrhi::IDevice* device, nvrhi::ITexture* counts, unsigned width, unsigned height,
                                   unsigned layers);
    void capture_scene_no_alpha_coverage(nvrhi::IDevice* device, nvrhi::ITexture* depth,
                                         unsigned width, unsigned height);
    // E1.5: OPTISCALER_DEMO_SCENE_OPAQUE_CEILING (unset or 1 = on; 0 = control, nothing drawn so the ceiling is far).
    bool scene_opaque_ceiling_enabled();
    // E1.5: OPTISCALER_DEMO_SCENE_REVERSE_VIEW=1 (diagnostic): camera looks the opposite way from the same position.
    bool scene_reverse_view_enabled();
    // E1.6: OPTISCALER_DEMO_GBUFFER_IDENTITY (unset or 1 = identity pass on; 0 = off, only the hash controls run).
    bool gbuffer_identity_enabled();
    bool log_gbuffer_identity_hash(nvrhi::IDevice* device, nvrhi::ITexture* diffuse, nvrhi::ITexture* depth,
                                   unsigned width, unsigned height, const char* stage, bool identityOn);
    bool capture_gbuffer_identity(nvrhi::IDevice* device, nvrhi::ITexture* identity, nvrhi::ITexture* counts,
                                  nvrhi::ITexture* depth, const std::vector<SceneAlphaDraw>& draws,
                                  const std::vector<const donut::engine::BufferGroup*>& groups,
                                  unsigned width, unsigned height,
                                  const std::vector<donut::engine::Material*>& materials);
    // Needs capture_scene_front_alpha(layer 0) and capture_gbuffer_identity to have run in the same frame.
    void finish_gbuffer_identity_crosscheck();
    // Logs event=scene_opaque_depth_result (opaque pixels = D24 depth below far).
    bool capture_scene_opaque_depth(nvrhi::IDevice* device, nvrhi::ITexture* depth, unsigned width, unsigned height,
                                    bool ceilingOn);
    // counts: RGBA32F additive target of main_deeper_visible (R = visible deeper fragments, G = with opacity >= 0.5).
    bool capture_scene_alpha_limit_visible(nvrhi::IDevice* device, nvrhi::ITexture* counts, unsigned width, unsigned height,
                                           unsigned layers, bool ceilingOn);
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
    // Stage 1 (c): every field of NVSDK_NGX_D3D11_DLSS_Eval_Params the demo hands to DLSS, plus the view's
    // projection (planes/FOV), so Stage 2 knows which optional inputs a DX11 title may or may not provide.
    struct DlssEvalContract
    {
        unsigned renderWidth = 0, renderHeight = 0;
        unsigned colorBase[2] = {}, depthBase[2] = {}, motionBase[2] = {}, translucencyBase[2] = {};
        unsigned biasColorBase[2] = {}, outputBase[2] = {};
        float jitter[2] = {}, motionScale[2] = {};
        int reset = 0;
        float preExposure = 0.f, exposureScale = 0.f, frameTimeDeltaMs = 0.f;
        int indicatorInvertX = 0, indicatorInvertY = 0, toneMapperType = 0;
        const void* transparencyMask = nullptr;
        const void* biasCurrentColorMask = nullptr;
        const void* particleMask = nullptr;
        const void* animatedTextureMask = nullptr;
        const void* motionVectors3D = nullptr;
        const void* depthHighRes = nullptr;
        const void* positionViewSpace = nullptr;
        const void* rayTracingHitDistance = nullptr;
        const void* motionVectorsReflections = nullptr;
    };
    // Test mode: the application asked for the optimal settings on its evaluate block; what the block holds afterwards.
    void log_dlss_optimal_query(unsigned result, const unsigned before[3], const unsigned after[3], int qualityBefore, int qualityAfter);
    void log_dlss_eval_contract(const DlssEvalContract& contract, const donut::engine::IView* view);
    // Stage 1 (c): readback of the NGX parameter object after NGX_D3D11_EVALUATE_DLSS_EXT, MV sanity counts on the DLSS
    // motion-vector input, and the jitter step between consecutive evaluates (tracked on every evaluate, logged on sampled ones).
    void log_ngx_param_readback(const NVSDK_NGX_Parameter* params, const DlssEvalContract& contract, ID3D11Resource* color,
                                ID3D11Resource* output, ID3D11Resource* depth, ID3D11Resource* motion);
    void log_mv_sanity(ID3D11DeviceContext* context, ID3D11Resource* motion, unsigned width, unsigned height,
                       unsigned offsetX, unsigned offsetY, float motionScaleX, float motionScaleY);
    // E1.3: MV sanity on a named stage (pre_clear / post_render_mv) straight from the nvrhi motion texture.
    void log_mv_sanity_stage(nvrhi::IDevice* device, nvrhi::ITexture* motion, unsigned width, unsigned height,
                             unsigned offsetX, unsigned offsetY, const char* stage);
    void track_dlss_jitter(unsigned width, unsigned height, float jitterX, float jitterY, bool reset);
    void log_dlss_result(unsigned result);
    bool prepare_dlss_output_test(ID3D11DeviceContext* context, ID3D11Resource* output);
    void verify_dlss_output_test(ID3D11DeviceContext* context, ID3D11Resource* output, bool evaluationSucceeded);
    void verify_dlss_consumer(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target);

    // E1.14e1, only with OPTISCALER_DEMO_OUTPUT_HASH=1. FNV-1a 64 over the raw texels on evaluates 120, 240, 480, 960 and 1920:
    // of the DLSS output right after the evaluate (count one call per evaluate).
    void log_dlss_output_hash(ID3D11DeviceContext* context, ID3D11Resource* output, unsigned x = 0, unsigned y = 0,
        unsigned width = 0, unsigned height = 0); // width 0 = the whole texture
    bool begin_output_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target);
    void restore_output_influence_source(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target);
    void finish_output_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* target);
    void verify_combined_diagnostics(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* backBuffer);
    // Stage 1 (c): synthetic HUD (opaque + 50% alpha rectangles) drawn into the backbuffer, with a HUD-less copy of the
    // backbuffer taken just before and a HUD opacity mask (0 / 1.0 opaque / 0.5 translucent), verified by readback.
    void draw_diagnostic_hud(nvrhi::IDevice* device, nvrhi::ICommandList* commandList,
                             donut::engine::CommonRenderPasses* passes, nvrhi::IFramebuffer* framebuffer,
                             const nvrhi::Viewport& viewport);
    // Releases the HUD device objects; call before the device is destroyed.
    void release_diagnostic_hud();
    // E1.7a: optional in-process RenderDoc capture of ONE frame, only when -diagnostic-renderdoc-capture-frame <N> is on the
    // command line. renderdoc_init loads renderdoc.dll only then (already injected, else OPTISCALER_RENDERDOC_DLL, else the
    // default install path). renderdoc_frame_begin(frame) is called at the start of every Render call with the frame number
    // the trace will use; it starts the capture when frame == N and ends it at the start of the next call.
    // renderdoc_finish logs event=renderdoc_capture_end status=not_reached when N was never reached.
    void renderdoc_init();
    void renderdoc_frame_begin(uint64_t frame);
    void renderdoc_finish();
    // E1.7a-fix: true (and bias set) when -diagnostic-lod-bias-like-dlss <displayWidth> is on the command line; bias is the DLSS
    // formula log2(renderWidth / displayWidth) - 1, logged once as event=diagnostic_lod_bias.
    bool diagnostic_lod_bias_like_dlss(int renderWidth, float& bias);
}
#endif
