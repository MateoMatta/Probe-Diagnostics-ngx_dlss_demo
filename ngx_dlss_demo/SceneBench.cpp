// SceneBench.cpp - see SceneBench.h. Grammar of OPTISCALER_DEMO_SCENE_BENCH (semicolon separated):
//   beam=regular | beam=random | speed=N | hud=text | hud=moving | particles | fire | fire=light | lamp | spot |
//   light=fixed | light=dynamic | shadow=beam | shadow=light | wall | cables | glass | turn[=h|v|d1|d2] | pan[=h|v|d1|d2] | cut=N | all |
//   dump=<folder> | frames=A/B/C | exit=N | layers=colour/colour_hud/depth/mv_game/mv_true/region (what a dump writes; all
//   of them without the token; the json header is always written)
#include "SceneBench.h"

#include <d3d11.h>
#include <d3dcompiler.h>
#include <wrl/client.h>
#include <donut/engine/FramebufferFactory.h>
#include <donut/render/DepthPass.h>
#include <donut/render/GeometryPasses.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <limits>
#include <map>
#include <random>
#include <string>
#include <tuple>
#include <unordered_map>
#include <vector>
#include <Windows.h>

using namespace donut;
using namespace donut::math;
using namespace donut::engine;

namespace scene_bench
{
namespace
{
    constexpr float kNear = 0.1f, kFar = 200.f; // FeatureDemo::SetupView
    constexpr uint32_t kQuadCapacity = 4096, kRectCapacity = 8192;
    constexpr uint32_t kNewborn = 0x80000000u;
    // Region ids of the dump.
    enum Region : uint8_t
    {
        RegionBackground = 0, RegionBeamRegular, RegionBeamRandom, RegionBeamEdge, RegionParticles, RegionFire, RegionGlass,
        RegionCables, RegionWall, RegionHudOpaque, RegionHudTranslucent, RegionHudMoving, RegionLightChanged, RegionCount
    };
    const char* const kRegionNames[RegionCount] = { "background", "beam_regular", "beam_random", "beam_edge", "particles",
        "fire", "glass", "cables", "wall", "hud_opaque", "hud_translucent", "hud_moving", "light_changed" };

    // One world-space quad (HLSL StructuredBuffer, 96 bytes).
    struct Quad
    {
        float3 center; float kind;      // shape: 0 rectangle, 1 disc, 2 glass pane
        float3 axisU; uint32_t id;      // truth: (region << 24) | index, high bit = no previous position
        float3 axisV; float additive;
        float3 prevCenter; float alpha;
        float3 color; float pad0;
        float3 normal; float pad1;
    };
    static_assert(sizeof(Quad) == 96, "quad layout");
    struct Rect { float4 box; float4 color; }; // pixels of the target: x, y, width, height
    struct HudRect { float x, y, w, h; float4 color; uint8_t kind; uint16_t element; float mvx, mvy; bool newborn; };
    struct Constants { float4x4 viewProj; float4x4 prevViewProj; float4 viewport; }; // viewport: x, y, width, height

    const char* const kShaders = R"(
struct Quad { float3 center; float kind; float3 axisU; uint id; float3 axisV; float additive;
              float3 prevCenter; float alpha; float3 color; float pad0; float3 normal; float pad1; };
struct Rect { float4 box; float4 color; };
cbuffer Constants : register(b0) { row_major float4x4 viewProj; row_major float4x4 prevViewProj; float4 viewport; };
StructuredBuffer<Quad> quads : register(t0);
StructuredBuffer<Rect> rects : register(t0);
struct V { float4 position : SV_Position; float2 uv : UV; float4 previous : PREV; nointerpolation uint instance : ID; };
void QuadVS(uint vertex : SV_VertexID, uint instance : SV_InstanceID, out V v)
{
    static const float2 corner[6] = { float2(-1,-1), float2(1,-1), float2(1,1), float2(-1,-1), float2(1,1), float2(-1,1) };
    Quad q = quads[instance];
    float2 c = corner[vertex];
    float3 offset = q.axisU * c.x + q.axisV * c.y;
    v.position = mul(float4(q.center + offset, 1), viewProj);
    v.previous = mul(float4(q.prevCenter + offset, 1), prevViewProj);
    v.uv = c;
    v.instance = instance;
}
float2 Motion(V v)
{
    if (v.previous.w <= 0) return 0;
    float2 ndc = v.previous.xy / v.previous.w;
    return viewport.xy + (ndc * float2(0.5, -0.5) + 0.5) * viewport.zw - v.position.xy;
}
float Coverage(Quad q, float2 uv)
{
    if (q.kind == 1) return saturate((1 - length(uv)) * 3);
    if (q.kind == 2) return (max(abs(uv.x), abs(uv.y)) > 0.92 || frac((uv.x + uv.y) * 2.5) < 0.12) ? 1.0 : 0.52;
    return 1;
}
// Cables and wall: part of the game's own G-buffer (depth, normals, motion), lit by the deferred pass.
void GBufferPS(V v, out float4 diffuse : SV_Target0, out float4 specular : SV_Target1, out float4 normal : SV_Target2,
               out float2 motion : SV_Target3)
{
    Quad q = quads[v.instance];
    float3 base = q.color;
    if ((q.id >> 24) == 8 && (frac(v.uv.x * 3) < 0.06 || frac(v.uv.y * 3) < 0.06)) base *= 0.55; // joints of the wall
    diffuse = float4(base, 1);
    specular = float4(0.02, 0.02, 0.02, 0);
    normal = float4(q.normal, 0.9);
    motion = Motion(v);
}
float4 ColorPS(V v) : SV_Target0
{
    Quad q = quads[v.instance];
    float alpha = q.alpha * Coverage(q, v.uv);
    float3 color = q.color;
    if (q.kind == 1) color *= 0.75 + 0.25 * saturate(1 - length(v.uv - 0.25));
    if ((q.id >> 24) == 5) color *= 0.65 + 0.35 * sin(v.uv.x * 6.3) * sin(v.uv.y * 6.3);
    return float4(color * alpha, alpha * (1 - q.additive)); // premultiplied; additive sprites keep what is behind
}
void TruthPS(V v, out float2 motion : SV_Target0, out uint id : SV_Target1)
{
    Quad q = quads[v.instance];
    if (q.alpha * Coverage(q, v.uv) < 0.5) discard; // what is visible at the pixel
    motion = Motion(v);
    id = q.id;
}
void IdPS(V v, out uint id : SV_Target0) { id = quads[v.instance].id; }
struct R { float4 position : SV_Position; float4 color : COLOR; };
void RectVS(uint vertex : SV_VertexID, uint instance : SV_InstanceID, out R r)
{
    static const float2 corner[6] = { float2(0,0), float2(1,0), float2(1,1), float2(0,0), float2(1,1), float2(0,1) };
    Rect q = rects[instance];
    float2 pixel = q.box.xy + corner[vertex] * q.box.zw;
    r.position = float4(pixel / viewport.zw * float2(2, -2) + float2(-1, 1), 0, 1);
    r.color = q.color;
}
float4 RectPS(R r) : SV_Target0 { return r.color; }
)";

    std::wstring variable(const wchar_t* name)
    {
        std::vector<wchar_t> value(2048, 0);
        const DWORD size = GetEnvironmentVariableW(name, value.data(), static_cast<DWORD>(value.size()));
        return size != 0 && size < value.size() ? std::wstring(value.data()) : std::wstring();
    }

    // A whole positive decimal number, or 0 (which no token accepts).
    uint64_t positive(const std::wstring& text)
    {
        if (text.empty() || text.size() > 9 || text.find_first_not_of(L"0123456789") != std::wstring::npos)
            return 0;
        return _wtoi64(text.c_str());
    }

    bool g_noBeamShadow = false; // shadow=off

    float hashed(uint32_t seed)
    {
        seed = (seed ^ 61u) ^ (seed >> 16);
        seed *= 9u;
        seed ^= seed >> 4;
        seed *= 0x27d4eb2du;
        seed ^= seed >> 15;
        return float(seed & 0xFFFFFF) / float(0x1000000);
    }

    float half_to_float(uint16_t h)
    {
        const uint32_t sign = uint32_t(h & 0x8000) << 16, exponent = (h >> 10) & 31, mantissa = h & 0x3FF;
        uint32_t bits;
        if (exponent == 0)
        {
            const float value = float(mantissa) / 16777216.f;
            return sign ? -value : value;
        }
        bits = exponent == 31 ? sign | 0x7F800000u | (mantissa << 13) : sign | ((exponent + 112) << 23) | (mantissa << 13);
        float value;
        memcpy(&value, &bits, sizeof(value));
        return value;
    }

    struct Frame
    {
        uint64_t number = 0;
        unsigned width = 0, height = 0, displayWidth = 0, displayHeight = 0;
        bool history = false, cameraStill = false, bgra = false, srgb = false;
        float4x4 viewProj, prevViewProj;
        float2 jitter;
        float3 beamDelta[2];
        std::vector<float> depth, mvGame, spriteMv;          // mvGame / spriteMv: 2 per pixel
        std::vector<uint8_t> beam, colour, colourHud;        // beam: 0 none, 1 regular, 2 random; colour: render-display bytes
        std::vector<uint32_t> extraId, spriteId;
        std::vector<uint8_t> hudKind;                        // render resolution
        std::vector<uint16_t> hudElement;
        std::vector<float> hudMv;
        std::vector<uint8_t> hudNewborn;
    };
}

struct Bench::Impl
{
    nvrhi::IDevice* device = nullptr;
    std::shared_ptr<CommonRenderPasses> passes;
    std::shared_ptr<ShaderFactory> shaders;

    // Options.
    bool beam[2] = {}, hudText = false, hudMoving = false, particles = false, fire = false, fireLight = false, lamp = false,
         spot = false, dynamic = false, shadowBeam = false, shadowLight = false, wall = false, cables = false, glass = false,
         turn = false, pan = false;
    // Camera motion directions, x (+ right) and y (+ up). h = (1,0), v = (0,1), d1 = right+up, d2 = right+down.
    float2 turnAxis = float2(1.f, 0.f), panAxis = float2(1.f, 0.f);
    float speed = 1.f;
    uint64_t cutFrame = 0, exitFrame = 0, resizeFrame = 0;
    bool resizePending = false;
    std::wstring dump;
    std::vector<uint64_t> dumpFrames, stops;
    unsigned layers = 63; // bit per layer, in the order of kLayerNames

    // State.
    uint64_t frame = 0;
    unsigned held = 0;
    bool holding = false;
    bool haveBase = false;
    float3 basePosition, forward, right, up;
    MeshInstance* instance[2] = {};
    affine3 baseTransform[2];
    float3 beamDelta[2] = { float3(0.f), float3(0.f) };
    std::shared_ptr<DirectionalLight> sun;
    float3 sunDirection;
    std::shared_ptr<PointLight> lampLight, fireLamp;
    std::shared_ptr<SpotLight> spotLight, wallLight;
    float3 damageWorld = float3(0.f);
    std::map<uint64_t, float2> damageSpawn; // spawn frame -> pixel of a 1920x1080 picture
    std::vector<Quad> opaqueQuads, sprites;
    std::vector<HudRect> hud;

    // GPU.
    nvrhi::ShaderHandle quadVS, gbufferPS, colorPS, truthPS, idPS, rectVS, rectPS;
    nvrhi::BindingLayoutHandle quadLayout;
    nvrhi::BufferHandle constants, opaqueBuffer, spriteBuffer, rectBuffer;
    nvrhi::BindingSetHandle opaqueSet, spriteSet, rectSet;
    std::unordered_map<nvrhi::FramebufferInfo, nvrhi::GraphicsPipelineHandle> gbufferPso, colorPso, truthPso, idPso, rectPso;
    std::unique_ptr<render::DepthPass> beamPass;
    nvrhi::TextureHandle beamDepth[2], truthMv, truthId, extraId;
    nvrhi::FramebufferHandle beamFramebuffer[2], truthFramebuffer, extraFramebuffer;
    std::shared_ptr<FramebufferFactory> beamFactory[2];
    nvrhi::ITexture* boundDepth = nullptr;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> sDepth, sMotion, sBeam[2], sMv, sId, sExtra, sColour, sColourHud;
    Frame pending;
    bool capturing = false;
    std::map<uint64_t, Frame> frames;

    bool wantsCapture() const
    {
        if (holding || dump.empty())
            return false;
        for (uint64_t f : dumpFrames)
            if (frame == f || frame + 1 == f || frame + 2 == f)
                return true;
        return false;
    }

    float3 at(float ahead, float side, float height) const { return basePosition + forward * ahead + right * side + up * height; }

    nvrhi::ShaderHandle compile(const char* entry, const char* target, nvrhi::ShaderType::Enum type)
    {
        ID3DBlob* code = nullptr;
        ID3DBlob* errors = nullptr;
        const HRESULT result = D3DCompile(kShaders, strlen(kShaders), "scene_bench", nullptr, nullptr, entry, target,
                                          D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &code, &errors);
        if (FAILED(result))
        {
            printf("bench_error shader=%s %s\n", entry, errors ? static_cast<const char*>(errors->GetBufferPointer()) : "");
            fflush(stdout);
            ExitProcess(3);
        }
        nvrhi::ShaderDesc desc(type);
        desc.debugName = entry;
        desc.entryName = entry;
        nvrhi::ShaderHandle shader = device->createShader(desc, code->GetBufferPointer(), code->GetBufferSize());
        code->Release();
        if (errors) errors->Release();
        return shader;
    }

    nvrhi::BufferHandle structured(uint32_t count, uint32_t stride, const char* name)
    {
        nvrhi::BufferDesc desc;
        desc.byteSize = count * stride;
        desc.structStride = stride;
        desc.debugName = name;
        desc.initialState = nvrhi::ResourceStates::SHADER_RESOURCE;
        desc.keepInitialState = true;
        return device->createBuffer(desc);
    }

    void createGpu()
    {
        quadVS = compile("QuadVS", "vs_5_0", nvrhi::ShaderType::SHADER_VERTEX);
        gbufferPS = compile("GBufferPS", "ps_5_0", nvrhi::ShaderType::SHADER_PIXEL);
        colorPS = compile("ColorPS", "ps_5_0", nvrhi::ShaderType::SHADER_PIXEL);
        truthPS = compile("TruthPS", "ps_5_0", nvrhi::ShaderType::SHADER_PIXEL);
        idPS = compile("IdPS", "ps_5_0", nvrhi::ShaderType::SHADER_PIXEL);
        rectVS = compile("RectVS", "vs_5_0", nvrhi::ShaderType::SHADER_VERTEX);
        rectPS = compile("RectPS", "ps_5_0", nvrhi::ShaderType::SHADER_PIXEL);

        nvrhi::BindingLayoutDesc layout;
        layout.VS = { { 0, nvrhi::ResourceType::ConstantBuffer }, { 0, nvrhi::ResourceType::StructuredBuffer_SRV } };
        layout.PS = layout.VS;
        quadLayout = device->createBindingLayout(layout);

        nvrhi::BufferDesc constantDesc;
        constantDesc.byteSize = (sizeof(Constants) + 15) & ~15u;
        constantDesc.debugName = "BenchConstants";
        constantDesc.isConstantBuffer = true;
        constantDesc.initialState = nvrhi::ResourceStates::CONSTANT_BUFFER;
        constantDesc.keepInitialState = true;
        constants = device->createBuffer(constantDesc);
        opaqueBuffer = structured(kQuadCapacity, sizeof(Quad), "BenchOpaque");
        spriteBuffer = structured(kQuadCapacity, sizeof(Quad), "BenchSprites");
        rectBuffer = structured(kRectCapacity, sizeof(Rect), "BenchRects");
        const auto set = [&](nvrhi::IBuffer* buffer)
        {
            nvrhi::BindingSetDesc desc;
            desc.VS = { nvrhi::BindingSetItem::ConstantBuffer(0, constants),
                        nvrhi::BindingSetItem::StructuredBuffer_SRV(0, buffer) };
            desc.PS = desc.VS;
            return device->createBindingSet(desc, quadLayout);
        };
        opaqueSet = set(opaqueBuffer);
        spriteSet = set(spriteBuffer);
        rectSet = set(rectBuffer);
    }

    enum class Kind { GBuffer, Color, Truth, Id, Rects };

    nvrhi::IGraphicsPipeline* pipeline(Kind kind, nvrhi::IFramebuffer* target)
    {
        auto& cache = kind == Kind::GBuffer ? gbufferPso : kind == Kind::Color ? colorPso : kind == Kind::Truth ? truthPso :
                      kind == Kind::Id ? idPso : rectPso;
        nvrhi::GraphicsPipelineHandle& pso = cache[target->GetFramebufferInfo()];
        if (pso)
            return pso;
        nvrhi::GraphicsPipelineDesc desc;
        desc.bindingLayouts = { quadLayout };
        desc.VS = kind == Kind::Rects ? rectVS : quadVS;
        desc.PS = kind == Kind::GBuffer ? gbufferPS : kind == Kind::Color ? colorPS : kind == Kind::Truth ? truthPS :
                  kind == Kind::Id ? idPS : rectPS;
        desc.primType = nvrhi::PrimitiveType::TRIANGLE_LIST;
        desc.renderState.rasterState.cullMode = nvrhi::RasterState::CULL_NONE;
        auto& depth = desc.renderState.depthStencilState;
        depth.stencilEnable = false;
        depth.depthEnable = kind != Kind::Rects;
        depth.depthWriteMask = kind == Kind::GBuffer ? nvrhi::DepthStencilState::DEPTH_WRITE_MASK_ALL
                                                     : nvrhi::DepthStencilState::DEPTH_WRITE_MASK_ZERO;
        depth.depthFunc = nvrhi::DepthStencilState::COMPARISON_LESS_EQUAL;
        if (kind == Kind::GBuffer)
        {
            // As the game's own G-buffer pass: stencil 1 keeps the camera-motion pass of TAA off these pixels.
            depth.stencilEnable = true;
            depth.stencilReadMask = 0;
            depth.stencilWriteMask = 0x01;
            depth.stencilRefValue = 0x01;
            depth.frontFace.stencilPassOp = nvrhi::DepthStencilState::STENCIL_OP_REPLACE;
            depth.backFace = depth.frontFace;
        }
        if (kind == Kind::Color || kind == Kind::Rects)
        {
            auto& blend = desc.renderState.blendState;
            blend.blendEnable[0] = true;
            blend.srcBlend[0] = kind == Kind::Color ? nvrhi::BlendState::BLEND_ONE : nvrhi::BlendState::BLEND_SRC_ALPHA;
            blend.destBlend[0] = nvrhi::BlendState::BLEND_INV_SRC_ALPHA;
            blend.blendOp[0] = nvrhi::BlendState::BLEND_OP_ADD;
            blend.srcBlendAlpha[0] = nvrhi::BlendState::BLEND_ZERO;
            blend.destBlendAlpha[0] = nvrhi::BlendState::BLEND_ONE;
            blend.blendOpAlpha[0] = nvrhi::BlendState::BLEND_OP_ADD;
        }
        pso = device->createGraphicsPipeline(desc, target);
        return pso;
    }

    void draw(nvrhi::ICommandList* list, Kind kind, nvrhi::IFramebuffer* target, const nvrhi::ViewportState& viewport,
              nvrhi::IBindingSet* set, size_t count)
    {
        if (!count)
            return;
        nvrhi::GraphicsState state;
        state.pipeline = pipeline(kind, target);
        state.framebuffer = target;
        state.bindings = { set };
        state.viewport = viewport;
        list->setGraphicsState(state);
        nvrhi::DrawArguments args;
        args.vertexCount = 6;
        args.instanceCount = static_cast<uint32_t>(count);
        list->draw(args);
    }

    void writeConstants(nvrhi::ICommandList* list, const IView& view, const IView& previous)
    {
        Constants c = {};
        c.viewProj = view.GetViewProjectionMatrix();
        c.prevViewProj = previous.GetViewProjectionMatrix();
        const nvrhi::Viewport v = view.GetViewportState().viewports[0];
        c.viewport = float4(v.minX, v.minY, v.maxX - v.minX, v.maxY - v.minY);
        list->writeBuffer(constants, &c, sizeof(c));
    }

    // ---- scene content, all a function of the scene frame number ----

    void beamOffsets(uint64_t number, float3 (&offsets)[2]) const
    {
        const float f = float(number) * speed;
        const float t = f / 60.f;
        const uint64_t segment = static_cast<uint64_t>(f / 90.f);
        std::mt19937 random(0x5EEDu);
        std::uniform_real_distribution<float> range(-0.45f, 0.45f);
        float2 start(0.f), target(0.f);
        for (uint64_t i = 0; i <= segment; ++i)
        {
            start = target;
            const float x = range(random);
            const float y = range(random);
            target = float2(x, y);
        }
        const float phase = (f - float(segment) * 90.f) / 90.f;
        const float blend = phase * phase * (3.f - 2.f * phase);
        const float2 r = start + (target - start) * blend;
        offsets[0] = float3(3.f, 0.f, -1.65f + 0.65f * std::sin(t * 1.7f));
        offsets[1] = float3(4.f, r.x, 1.8f + r.y);
    }

    Quad quad(float3 center, float3 axisU, float3 axisV, float kind, float3 color, float alpha, Region region, uint32_t index) const
    {
        Quad q = {};
        q.center = center; q.prevCenter = center; q.axisU = axisU; q.axisV = axisV; q.kind = kind;
        q.color = color; q.alpha = alpha; q.normal = -forward;
        q.id = (uint32_t(region) << 24) | index;
        return q;
    }

    void addParticle(uint32_t i, uint64_t now, uint64_t before, bool flame)
    {
        const uint32_t seed = (flame ? 20000u : 10000u) + i * 16u;
        const int life = flame ? 36 + int(hashed(seed) * 24) : 80 + int(hashed(seed) * 60);
        const int shift = int(hashed(seed + 1) * life);
        const auto position = [&](int age)
        {
            if (flame)
            {
                const float a = float(age) / life;
                const float x = (hashed(seed + 2) - 0.5f) * 0.45f * (1.f - a * 0.7f) + 0.03f * std::sin(age * 0.23f + hashed(seed + 3) * 6.f);
                return at(3.3f + (hashed(seed + 4) - 0.5f) * 0.3f, 1.05f + x, -1.35f + a * (0.8f + hashed(seed + 5) * 0.5f));
            }
            // A drifting cloud: each mote crosses its own short path.
            const float3 origin(hashed(seed + 2) - 0.5f, hashed(seed + 3) - 0.5f, hashed(seed + 4) - 0.5f);
            const float vx = 0.008f + 0.008f * hashed(seed + 5), vy = -0.006f + 0.012f * hashed(seed + 6);
            return at(2.6f + origin.x * 0.5f, -0.75f + origin.y * 1.1f + vx * (age - life / 2),
                      0.35f + origin.z * 0.9f + vy * (age - life / 2));
        };
        const int age = int((now + shift) % life);
        const bool newborn = now != before && age == 0;
        const float radius = flame ? 0.062f * (1.f - 0.35f * float(age) / life) : 0.018f + 0.010f * hashed(seed + 7);
        const float heat = float(age) / life;
        const float3 color = flame ? float3(1.1f - 0.6f * heat, 0.45f * (1.f - heat) * (1.f - heat) + 0.03f, 0.015f)
                                   : float3(0.08f + 0.25f * hashed(seed + 8), 0.14f + hashed(seed + 9) * 0.2f, 0.4f);
        Quad q = quad(position(age), right * radius, up * radius, 1.f, color, 0.95f,
                      flame ? RegionFire : RegionParticles, i);
        q.prevCenter = now == before || newborn ? q.center : position(age - 1);
        q.additive = 0.f;
        if (newborn)
            q.id |= kNewborn;
        sprites.push_back(q);
    }

    void buildGeometry()
    {
        const uint64_t before = holding || frame <= 1 ? frame : frame - 1;
        opaqueQuads.clear();
        sprites.clear();
        uint32_t index = 0;
        if (cables)
        {
            // A fence: thin posts and wires, 1 to 4 pixels wide at 1080p.
            const float3 colour(0.75f, 0.42f, 0.2f);
            for (int i = 0; i < 11; ++i)
                opaqueQuads.push_back(quad(at(2.4f, -1.5f + i * 0.085f, -0.2f), right * (i % 2 ? 0.0012f : 0.004f),
                                           up * 0.5f, 0.f, colour, 1.f, RegionCables, index++));
            for (int i = 0; i < 4; ++i)
                opaqueQuads.push_back(quad(at(2.399f, -1.07f, -0.6f + i * 0.27f), right * 0.45f, up * (i % 2 ? 0.0012f : 0.003f),
                                           0.f, colour, 1.f, RegionCables, index++));
        }
        if (wall)
            opaqueQuads.push_back(quad(at(4.2f, 0.35f, 0.25f), right * 0.8f, up * 0.75f, 0.f, float3(0.6f, 0.58f, 0.55f), 1.f,
                                       RegionWall, index++));
        if (particles)
            for (uint32_t i = 0; i < 260; ++i)
                addParticle(i, frame, before, false);
        if (fire)
            for (uint32_t i = 0; i < 170; ++i)
                addParticle(i, frame, before, true);
        if (glass)
        {
            const auto center = [&](uint64_t n) { return at(2.1f, 0.55f + 0.35f * std::sin(float(n) * 0.045f), -0.05f); };
            Quad pane = quad(center(frame), right * 0.34f, up * 0.42f, 2.f, float3(0.03f, 0.11f, 0.1f), 0.98f, RegionGlass, 0);
            pane.prevCenter = center(before);
            sprites.push_back(pane);
        }
        std::stable_sort(sprites.begin(), sprites.end(), [&](const Quad& a, const Quad& b)
        { return dot(a.center - basePosition, forward) > dot(b.center - basePosition, forward); });
    }

    void updateLights()
    {
        const float t = float(frame);
        const float flicker = dynamic ? 0.65f + 0.35f * hashed(uint32_t(frame / 3) * 7919u) : 1.f;
        if (lampLight)
        {
            lampLight->position = at(3.f, -1.0f, 0.5f) + (dynamic ? right * (0.7f * std::sin(t * 0.08f)) +
                                     up * (0.35f * std::cos(t * 0.11f)) : float3(0.f));
            lampLight->color = dynamic ? float3(0.55f + 0.45f * std::sin(t * 0.05f), 0.55f + 0.45f * std::sin(t * 0.05f + 2.1f),
                                                0.55f + 0.45f * std::sin(t * 0.05f + 4.2f)) : float3(0.45f, 0.65f, 1.f);
            lampLight->flux = 0.8f * flicker;
        }
        if (spotLight)
        {
            const float sweep = dynamic ? std::sin(t * 0.07f) : 0.f;
            spotLight->position = at(2.0f, -0.2f, 1.6f);
            spotLight->direction = normalize(at(4.5f, -1.5f + 0.8f * sweep, -0.3f) - spotLight->position);
            spotLight->color = dynamic ? float3(1.f, 0.6f + 0.4f * std::sin(t * 0.09f), 0.45f) : float3(1.f, 0.9f, 0.75f);
            spotLight->flux = 1500.f * flicker;
        }
        if (wallLight)
        {
            const float sweep = dynamic ? std::sin(t * 0.075f) : 0.f;
            wallLight->position = at(2.6f, 0.35f, 1.0f);
            wallLight->direction = normalize(at(4.2f, 0.35f + 0.6f * sweep, 0.25f) - wallLight->position);
            wallLight->color = float3(1.f, 0.95f, 0.8f);
            wallLight->flux = 45.f * flicker;
        }
        if (fireLamp)
        {
            fireLamp->position = at(3.2f, 1.05f, -0.9f) + (dynamic ? right * (0.08f * (hashed(uint32_t(frame) * 31u) - 0.5f))
                                                                   : float3(0.f));
            fireLamp->color = float3(1.f, 0.45f, 0.12f);
            fireLamp->flux = 0.5f * flicker;
        }
    }

    // ---- HUD (pixels of a 1920x1080 picture) ----

    void rect(float x, float y, float w, float h, float4 color, uint8_t kind, uint16_t element, float mvx = 0, float mvy = 0,
              bool newborn = false)
    {
        hud.push_back({ x, y, w, h, color, kind, element, mvx, mvy, newborn });
    }

    void text(float x, float y, float cell, const char* characters, float4 color, uint8_t kind, uint16_t element,
              float mvy = 0, bool newborn = false)
    {
        static const uint16_t digits[] = { 0x7B6F, 0x2C97, 0x73E7, 0x73CF, 0x5BC9, 0x79CF, 0x79EF, 0x7249, 0x7BEF, 0x7BCF };
        for (int n = 0; characters[n] != 0; ++n)
        {
            const char c = characters[n];
            const uint16_t glyph = c >= '0' && c <= '9' ? digits[c - '0'] : c == 'H' ? 0x5BED : c == 'P' ? 0x7BE4 :
                                   c == 'A' ? 0x2BED : c == 'M' ? 0x5FED : c == 'O' ? 0x7B6F : 0;
            for (int bit = 0; bit < 15; ++bit)
                if (glyph & (0x4000 >> bit))
                    rect(x + (n * 4 + bit % 3) * cell, y + (bit / 3) * cell, cell, cell, color, kind, element, 0, mvy, newborn);
        }
    }

    void buildHud(const IView& view)
    {
        hud.clear();
        const float4 white(1.f, 1.f, 1.f, 1.f), red(0.6f, 0.02f, 0.02f, 1.f), blue(0.02f, 0.19f, 0.72f, 0.5f),
                     white_half(1.f, 1.f, 1.f, 0.5f);
        if (hudText)
        {
            rect(96, 929, 576, 86, red, RegionHudOpaque, 1);
            rect(768, 842, 576, 173, blue, RegionHudTranslucent, 2);
            static const uint8_t heart[7] = { 0x36, 0x7F, 0x7F, 0x7F, 0x3E, 0x1C, 0x08 };
            static const uint8_t shield[7] = { 0x7F, 0x41, 0x5D, 0x5D, 0x22, 0x14, 0x08 };
            for (int row = 0; row < 7; ++row)
                for (int column = 0; column < 7; ++column)
                {
                    if (heart[row] & (0x40 >> column))
                        rect(520 + column * 6.f, 946 + row * 6.f, 6, 6, white, RegionHudOpaque, 1);
                    if (shield[row] & (0x40 >> column))
                        rect(1220 + column * 6.f, 862 + row * 6.f, 6, 6, white, RegionHudOpaque, 3);
                }
            text(115, 942, 9, "HP 100", white, RegionHudOpaque, 1);
            text(330, 975, 4, "AMMO 24", white, RegionHudOpaque, 1);
            text(790, 866, 9, "MAP 07", white, RegionHudOpaque, 3);
            text(790, 940, 4, "0123456789", white, RegionHudOpaque, 3);
            // Thin lines: 1 and 2 pixel wide, opaque over the world and 50 %.
            for (int i = 0; i < 24; ++i)
                rect(96 + i * 9.f, 760, 1 + float(i % 2), 56, white, RegionHudOpaque, 4);
            for (int i = 0; i < 3; ++i)
                rect(96, 830 + i * 8.f, 480, 1, white, RegionHudOpaque, 4);
            for (int i = 0; i < 24; ++i)
                rect(768 + i * 9.f, 760, 1 + float(i % 2), 56, white_half, RegionHudTranslucent, 5);
        }
        if (hudMoving)
        {
            const auto position = [](uint64_t n)
            { return float2(std::floor(960 + 60 * std::sin(n * 0.11f)), std::floor(540 + 36 * std::sin(n * 0.17f))); };
            const uint64_t before = holding || frame <= 1 ? frame : frame - 1;
            const float2 c = position(frame), move = position(before) - c;
            const float4 green(0.1f, 1.f, 0.2f, 1.f);
            rect(c.x - 22, c.y - 2, 16, 4, green, RegionHudMoving, 10, move.x, move.y);
            rect(c.x + 6, c.y - 2, 16, 4, green, RegionHudMoving, 10, move.x, move.y);
            rect(c.x - 2, c.y - 22, 4, 16, green, RegionHudMoving, 10, move.x, move.y);
            rect(c.x - 2, c.y + 6, 4, 16, green, RegionHudMoving, 10, move.x, move.y);
            // Health bar: the fill loses 3 pixels a frame.
            rect(96, 1030, 420, 26, float4(0.02f, 0.02f, 0.02f, 1.f), RegionHudMoving, 11);
            rect(100, 1034, float(412 - int(frame * 3 % 360)), 18, float4(0.85f, 0.1f, 0.05f, 1.f), RegionHudMoving, 12);
            // Damage numbers that rise from over a beam, 3 pixels a frame.
            constexpr uint64_t every = 24, life = 48;
            const uint64_t spawn = frame - frame % every;
            if (!damageSpawn.count(spawn))
            {
                float2 pixel(1180, 520);
                if (beam[0] || beam[1])
                {
                    const float4 clip = float4(damageWorld, 1.f) * view.GetViewProjectionMatrix();
                    if (clip.w > 0.f)
                        pixel = float2((clip.x / clip.w * 0.5f + 0.5f) * 1920.f, (0.5f - clip.y / clip.w * 0.5f) * 1080.f);
                }
                pixel.x = std::floor(std::max(200.f, std::min(1600.f, pixel.x)));
                pixel.y = std::floor(std::max(250.f, std::min(700.f, pixel.y)));
                damageSpawn[spawn] = pixel;
            }
            for (const auto& entry : damageSpawn)
            {
                const uint64_t age = frame - entry.first;
                if (frame < entry.first || age >= life)
                    continue;
                const char value[4] = { char('1' + (entry.first / every) % 9), char('0' + (entry.first / every * 7) % 10), 0, 0 };
                text(entry.second.x + float((entry.first / every) % 3) * 70.f - 70.f, entry.second.y - 3.f * age, 8, value,
                     float4(1.f, 0.85f, 0.1f, 1.f), RegionHudMoving, uint16_t(20 + (entry.first / every) % 8),
                     holding ? 0.f : 3.f, !holding && age == 0);
            }
        }
    }

    // ---- readback ----

    // Raw D3D11 staging copies: a depth-stencil resource can only be copied whole (CopyResource).
    using Staging = Microsoft::WRL::ComPtr<ID3D11Texture2D>;

    ID3D11DeviceContext* context() const
    {
        return static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext).pointer);
    }

    void copy(Staging& target, nvrhi::ITexture* source)
    {
        auto* texture = static_cast<ID3D11Texture2D*>(source->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource).pointer);
        D3D11_TEXTURE2D_DESC desc = {};
        texture->GetDesc(&desc);
        if (target)
        {
            // The back buffer changes size under the bench: a staging copy of another size is not copied into at all.
            D3D11_TEXTURE2D_DESC have = {};
            target->GetDesc(&have);
            if (have.Width != desc.Width || have.Height != desc.Height || have.Format != desc.Format)
                target.Reset();
        }
        if (!target)
        {
            desc.Usage = D3D11_USAGE_STAGING;
            desc.BindFlags = 0;
            desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
            desc.MiscFlags = 0;
            auto* d3d = static_cast<ID3D11Device*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_Device).pointer);
            if (FAILED(d3d->CreateTexture2D(&desc, nullptr, &target)))
            {
                printf("bench_error stage=staging\n");
                fflush(stdout);
                ExitProcess(3);
            }
        }
        context()->CopyResource(target.Get(), texture);
    }

    // Corner of the game's viewport inside its render targets (they are larger than the render size under DLSS).
    unsigned viewX = 0, viewY = 0;

    template <typename F> void read(const Staging& texture, unsigned height, F&& row, size_t skipBytes = 0, unsigned skipRows = 0)
    {
        D3D11_MAPPED_SUBRESOURCE mapped = {};
        if (!texture || FAILED(context()->Map(texture.Get(), 0, D3D11_MAP_READ, 0, &mapped)))
        {
            printf("bench_error stage=map\n");
            fflush(stdout);
            ExitProcess(3);
        }
        for (unsigned y = 0; y < height; ++y)
            row(y, static_cast<const uint8_t*>(mapped.pData) + size_t(y + skipRows) * mapped.RowPitch + skipBytes);
        context()->Unmap(texture.Get(), 0);
    }

    template <typename T> void write(const std::wstring& path, const std::vector<T>& values)
    {
        FILE* file = nullptr;
        if (_wfopen_s(&file, path.c_str(), L"wb") != 0 ||
            fwrite(values.data(), sizeof(T), values.size(), file) != values.size() || fclose(file) != 0)
        {
            printf("bench_error stage=write\n");
            fflush(stdout);
            ExitProcess(3);
        }
    }

    void rasterizeHud(Frame& f)
    {
        const size_t n = size_t(f.width) * f.height;
        f.hudKind.assign(n, 0);
        f.hudElement.assign(n, 0);
        f.hudMv.assign(n * 2, 0.f);
        f.hudNewborn.assign(n, 0);
        const float sx = float(f.width) / 1920.f, sy = float(f.height) / 1080.f;
        for (const HudRect& r : hud)
        {
            const int x0 = std::max(0, int(std::ceil(r.x * sx - 0.5f))), x1 = std::min(int(f.width), int(std::ceil((r.x + r.w) * sx - 0.5f)));
            const int y0 = std::max(0, int(std::ceil(r.y * sy - 0.5f))), y1 = std::min(int(f.height), int(std::ceil((r.y + r.h) * sy - 0.5f)));
            for (int y = y0; y < y1; ++y)
                for (int x = x0; x < x1; ++x)
                {
                    const size_t i = size_t(y) * f.width + x;
                    // A translucent element never hides the kind of an opaque one below it.
                    f.hudKind[i] = r.kind;
                    f.hudElement[i] = r.element;
                    f.hudMv[i * 2] = r.mvx * sx;
                    f.hudMv[i * 2 + 1] = r.mvy * sy;
                    f.hudNewborn[i] = r.newborn;
                }
        }
    }

    // Truth of frame f; previous is the frame before it (null for none).
    void compose(const Frame& f, const Frame* previous, std::vector<float>& mv, std::vector<uint8_t>& region)
    {
        const unsigned w = f.width, h = f.height;
        const size_t n = size_t(w) * h;
        const float nan = std::numeric_limits<float>::quiet_NaN();
        mv.assign(n * 2, nan);
        region.assign(n, RegionBackground);
        const float4x4 inverseViewProj = inverse(f.viewProj);
        const auto surface = [](const Frame& frame, size_t i) -> uint8_t
        {
            const uint32_t extra = frame.extraId[i];
            if (extra)
                return uint8_t((extra >> 24) & 0x7F);
            return frame.beam[i];
        };
        const auto linear = [](float z) { return kNear * kFar / (kFar - z * (kFar - kNear)); };
        const bool usable = previous && f.history && previous->width == w && previous->height == h &&
                            previous->displayWidth == f.displayWidth && previous->displayHeight == f.displayHeight;
        const bool hdrLike = f.colour.size() == size_t(f.displayWidth) * f.displayHeight * 4;
        const bool sameSize = f.width == f.displayWidth && f.height == f.displayHeight;
        for (unsigned y = 0; y < h; ++y)
            for (unsigned x = 0; x < w; ++x)
            {
                const size_t i = size_t(y) * w + x;
                const uint8_t opaque = surface(f, i);
                const uint32_t sprite = f.spriteId[i];
                const uint8_t spriteRegion = uint8_t((sprite >> 24) & 0x7F);
                const uint8_t kind = f.hudKind[i];
                region[i] = kind ? kind : sprite ? spriteRegion : opaque;
                float mx = 0, my = 0;
                bool valid = usable;
                const float z = f.depth[i];
                float expected = 0;
                if (kind)
                {
                    mx = f.hudMv[i * 2];
                    my = f.hudMv[i * 2 + 1];
                    valid = valid && !f.hudNewborn[i];
                }
                else if (sprite)
                {
                    mx = f.spriteMv[i * 2];
                    my = f.spriteMv[i * 2 + 1];
                    valid = valid && !(sprite & kNewborn);
                }
                else if (usable)
                {
                    const float4 ndc((x + 0.5f) / w * 2.f - 1.f, 1.f - (y + 0.5f) / h * 2.f, std::min(z, 0.9999999f), 1.f);
                    float4 world = ndc * inverseViewProj;
                    world = world / world.w;
                    float4 before;
                    if (z >= 1.f)
                    {
                        // Sky: a direction. Only the camera's rotation moves it.
                        const float4 nearPoint = float4(ndc.x, ndc.y, 0.f, 1.f) * inverseViewProj;
                        const float3 direction = world.xyz() - nearPoint.xyz() / nearPoint.w;
                        before = float4(direction, 0.f) * f.prevViewProj;
                    }
                    else
                    {
                        if (opaque == RegionBeamRegular || opaque == RegionBeamRandom)
                            world = float4(world.xyz() - f.beamDelta[opaque - 1], 1.f);
                        before = world * f.prevViewProj;
                    }
                    if (before.w <= 0.f)
                        valid = false;
                    else
                    {
                        mx = (before.x / before.w * 0.5f + 0.5f) * w - (x + 0.5f);
                        my = (0.5f - before.y / before.w * 0.5f) * h - (y + 0.5f);
                        expected = before.w;
                    }
                }
                if (!valid)
                    continue;
                // Was it on screen and in front in the previous frame? Otherwise it is uncovered now.
                const float px = x + 0.5f + mx, py = y + 0.5f + my;
                if (px < 0.f || py < 0.f || px >= float(w) || py >= float(h))
                    continue;
                const size_t p = size_t(py) * w + size_t(px);
                bool seen = false;
                const int left = std::max(0, int(std::floor(px - 0.5f))), top = std::max(0, int(std::floor(py - 0.5f)));
                for (int k = 0; k < 4 && !seen; ++k)
                {
                    const size_t q = size_t(std::min(int(h) - 1, top + k / 2)) * w + std::min(int(w) - 1, left + k % 2);
                    if (kind)
                    {
                        // Standing still, only the very same pixel counts: a neighbour would hide what a shrinking bar uncovers.
                        const size_t from = mx == 0.f && my == 0.f ? p : q;
                        seen = previous->hudKind[from] && previous->hudElement[from] == f.hudElement[i];
                    }
                    else if (sprite)
                        seen = !previous->hudKind[q] && (previous->spriteId[q] & ~kNewborn) == (sprite & ~kNewborn);
                    else
                    {
                        if (previous->hudKind[p] || previous->spriteId[p])
                            break;
                        if (surface(*previous, q) != opaque)
                            continue;
                        const float zq = previous->depth[q];
                        seen = z >= 1.f ? zq >= 1.f : zq < 1.f && std::abs(linear(zq) - expected) < 0.02f * expected + 0.01f;
                    }
                }
                if (!seen)
                    continue;
                mv[i * 2] = mx;
                mv[i * 2 + 1] = my;
                // A still surface whose light or shadow changes: true motion 0, pixels differ.
                if (!kind && !sprite && sameSize && hdrLike && opaque != RegionBeamRegular && opaque != RegionBeamRandom)
                {
                    const uint8_t* now = &f.colour[i * 4];
                    const uint8_t* then = &previous->colour[p * 4];
                    int difference = 0;
                    for (int c = 0; c < 3; ++c)
                        difference = std::max(difference, std::abs(int(now[c]) - int(then[c])));
                    if (difference > (f.cameraStill ? 3 : 24))
                        region[i] = RegionLightChanged;
                }
            }
        // Band of 3 pixels on both sides of a beam's outline.
        std::vector<uint8_t> edge(n, 0);
        for (unsigned y = 0; y < h; ++y)
            for (unsigned x = 0; x < w; ++x)
            {
                const size_t i = size_t(y) * w + x;
                const uint8_t a = f.beam[i];
                if ((x + 1 < w && f.beam[i + 1] != a) || (y + 1 < h && f.beam[i + w] != a))
                    for (int dy = -2; dy <= 3; ++dy)
                        for (int dx = -2; dx <= 3; ++dx)
                        {
                            const int ex = int(x) + dx, ey = int(y) + dy;
                            if (ex >= 0 && ey >= 0 && ex < int(w) && ey < int(h))
                                edge[size_t(ey) * w + ex] = 1;
                        }
            }
        for (size_t i = 0; i < n; ++i)
            if (edge[i] && (region[i] == RegionBackground || region[i] == RegionBeamRegular || region[i] == RegionBeamRandom ||
                            region[i] == RegionLightChanged))
                region[i] = RegionBeamEdge;
    }

    void dumpFrame(const Frame& f, const Frame* previous)
    {
        std::vector<float> mv;
        std::vector<uint8_t> region;
        compose(f, previous, mv, region);
        std::filesystem::create_directories(dump);
        const std::wstring stem = dump + L"\\f" + std::to_wstring(f.number);
        if (layers & 1) write(stem + L"_colour.raw", f.colour);
        if (layers & 2) write(stem + L"_colour_hud.raw", f.colourHud);
        if (layers & 4) write(stem + L"_depth.raw", f.depth);
        if (layers & 8) write(stem + L"_mv_game.raw", f.mvGame);
        if (layers & 16) write(stem + L"_mv_true.raw", mv);
        if (layers & 32) write(stem + L"_region.raw", region);
        uint64_t counts[RegionCount] = {}, invalid = 0;
        for (size_t i = 0; i < region.size(); ++i)
        {
            ++counts[region[i]];
            if (std::isnan(mv[i * 2]))
                ++invalid;
        }
        FILE* file = nullptr;
        if (_wfopen_s(&file, (stem + L".json").c_str(), L"w") != 0)
        {
            printf("bench_error stage=header\n");
            ExitProcess(3);
        }
        fprintf(file, "{\n  \"frame\": %llu,\n  \"width\": %u,\n  \"height\": %u,\n  \"display_width\": %u,\n"
                      "  \"display_height\": %u,\n", static_cast<unsigned long long>(f.number), f.width, f.height,
                f.displayWidth, f.displayHeight);
        fprintf(file, "  \"colour\": \"%s8_%s, display size, 4 bytes per pixel, rows top to bottom; colour = before the HUD, "
                      "colour_hud = as presented\",\n", f.bgra ? "bgra" : "rgba", f.srgb ? "srgb" : "unorm");
        fprintf(file, "  \"depth\": \"float32, render size, D3D [0,1] not reversed, 1 = sky\",\n  \"near\": %g,\n  \"far\": %g,\n",
                kNear, kFar);
        fprintf(file, "  \"jitter\": [%g, %g],\n  \"history_valid\": %s,\n  \"cut\": %s,\n", f.jitter.x, f.jitter.y,
                f.history ? "true" : "false", cutFrame == f.number ? "true" : "false");
        const auto matrix = [&](const char* name, const float4x4& m)
        {
            const float* v = &m.m00;
            fprintf(file, "  \"%s\": [", name);
            for (int i = 0; i < 16; ++i)
                fprintf(file, "%s%.9g", i ? ", " : "", v[i]);
            fprintf(file, "],\n");
        };
        matrix("view_projection", f.viewProj);
        matrix("previous_view_projection", f.prevViewProj);
        fprintf(file, "  \"mv\": \"float32 x,y per pixel, render size, in render pixels, +x right +y down, pointing from the pixel "
                      "in frame N to its place in frame N-1 (previous = current + mv), jitter removed\",\n");
        fprintf(file, "  \"mv_game\": \"what the game's motion buffer holds: particles, fire, glass and HUD are not written into it; "
                      "without temporal AA or DLSS the sky is 0\",\n");
        fprintf(file, "  \"mv_true\": \"motion of what is visible at each pixel; NaN = invalid (uncovered, born this frame, first "
                      "frame, cut). Transparent layers count where their alpha is at least 0.5\",\n");
        fprintf(file, "  \"region_limits\": \"light_changed = still opaque pixel whose colour differs from the previous frame "
                      "(threshold 3/255 with a still camera, 24/255 on the reprojected pixel with a moving one, so edges can "
                      "be marked too then); only when render size = display size\",\n");
        fprintf(file, "  \"invalid_pixels\": %llu,\n  \"regions\": {", static_cast<unsigned long long>(invalid));
        for (int r = 0; r < RegionCount; ++r)
            fprintf(file, "%s\"%s\": {\"id\": %d, \"pixels\": %llu}", r ? ", " : "", kRegionNames[r], r,
                    static_cast<unsigned long long>(counts[r]));
        fprintf(file, "}\n}\n");
        fclose(file);
        printf("bench_dump frame=%llu size=%ux%u invalid=%llu\n", static_cast<unsigned long long>(f.number), f.width, f.height,
               static_cast<unsigned long long>(invalid));
        fflush(stdout);
    }
};

Bench::Bench() : m(std::make_unique<Impl>()) {}
Bench::~Bench() = default;

std::unique_ptr<Bench> Bench::FromEnvironment(nvrhi::IDevice* device, std::shared_ptr<CommonRenderPasses> passes,
                                              std::shared_ptr<ShaderFactory> shaders)
{
    // A value that does not fit would read as unset and measure nothing: an error, like any other bad value.
    if (GetEnvironmentVariableW(L"OPTISCALER_DEMO_SCENE_BENCH", nullptr, 0) > 2048)
    {
        printf("bench_error variable_too_long\n");
        fflush(stdout);
        ExitProcess(3);
    }
    const std::wstring text = variable(L"OPTISCALER_DEMO_SCENE_BENCH");
    if (text.empty())
        return nullptr;
    if (device->getGraphicsAPI() != nvrhi::GraphicsAPI::D3D11)
    {
        printf("bench_error api=not_d3d11\n");
        return nullptr;
    }
    std::unique_ptr<Bench> bench(new Bench());
    Impl& s = *bench->m;
    s.device = device;
    s.passes = passes;
    s.shaders = shaders;
    const auto list = [](const std::wstring& value)
    {
        std::vector<uint64_t> result;
        for (size_t from = 0; from < value.size();)
        {
            const size_t end = std::min(value.find(L'/', from), value.size());
            result.push_back(_wtoi64(value.substr(from, end - from).c_str()));
            from = end + 1;
        }
        return result;
    };
    bool lightGiven = false, all = false;
    for (size_t from = 0; from <= text.size();)
    {
        const size_t end = std::min(text.find(L';', from), text.size());
        const std::wstring token = text.substr(from, end - from);
        from = end + 1;
        const size_t equals = token.find(L'=');
        const std::wstring key = token.substr(0, equals), value = equals == std::wstring::npos ? L"" : token.substr(equals + 1);
        bool known = true;
        if (token.empty()) {}
        else if (token == L"beam=regular") s.beam[0] = true;
        else if (token == L"beam=random") s.beam[1] = true;
        else if (key == L"speed" && _wtof(value.c_str()) > 0) s.speed = float(_wtof(value.c_str()));
        else if (token == L"hud=text") s.hudText = true;
        else if (token == L"hud=moving") s.hudMoving = true;
        else if (token == L"particles") s.particles = true;
        else if (token == L"fire") s.fire = true;
        else if (token == L"fire=light") s.fire = s.fireLight = true;
        else if (token == L"lamp") s.lamp = true;
        else if (token == L"spot") s.spot = true;
        else if (token == L"light=fixed") { s.dynamic = false; lightGiven = true; }
        else if (token == L"light=dynamic") { s.dynamic = true; lightGiven = true; }
        else if (token == L"shadow=beam") s.shadowBeam = true;
        else if (token == L"shadow=off") g_noBeamShadow = true;
        else if (token == L"shadow=light") s.shadowLight = true;
        else if (token == L"wall") s.wall = true;
        else if (token == L"cables") s.cables = true;
        else if (token == L"glass") s.glass = true;
        else if (key == L"turn" || key == L"pan")
        {
            const std::wstring direction = equals == std::wstring::npos ? L"h" : value;
            float2 axis(0.f, 0.f);
            if (direction == L"h") axis = float2(1.f, 0.f);
            else if (direction == L"v") axis = float2(0.f, 1.f);
            else if (direction == L"d1") axis = float2(1.f, 1.f);
            else if (direction == L"d2") axis = float2(1.f, -1.f);
            else known = false;
            if (known && key == L"turn") { s.turn = true; s.turnAxis = axis; }
            else if (known) { s.pan = true; s.panAxis = axis; }
        }
        else if (key == L"cut") known = (s.cutFrame = positive(value)) != 0;
        else if (key == L"dump")
        {
            s.dump = value;
            std::error_code error;
            std::filesystem::create_directories(value, error);
            known = !value.empty() && !error && std::filesystem::is_directory(value, error);
        }
        else if (key == L"frames")
        {
            for (size_t at = 0; known && at <= value.size();)
            {
                const size_t slash = std::min(value.find(L'/', at), value.size());
                const uint64_t number = positive(value.substr(at, slash - at));
                known = number != 0;
                s.dumpFrames.push_back(number);
                at = slash + 1;
            }
        }
        else if (key == L"layers")
        {
            static const wchar_t* const kLayerNames[] = { L"colour", L"colour_hud", L"depth", L"mv_game", L"mv_true", L"region" };
            s.layers = 0;
            for (size_t at = 0; known && at <= value.size();)
            {
                const size_t slash = std::min(value.find(L'/', at), value.size());
                const std::wstring name = value.substr(at, slash - at);
                unsigned bit = 0;
                for (int i = 0; i < 6; ++i)
                    if (name == kLayerNames[i])
                        bit = 1u << i;
                known = bit != 0;
                s.layers |= bit;
                at = slash + 1;
            }
        }
        else if (key == L"resize") known = (s.resizeFrame = positive(value)) != 0;
        else if (key == L"exit") known = (s.exitFrame = positive(value)) != 0;
        else if (token == L"all") all = true;
        else known = false;
        if (!known)
        {
            // A bench that silently drops a token would measure another scene than the one asked for.
            printf("bench_error token=%ls\n", token.c_str());
            fflush(stdout);
            ExitProcess(3);
        }
    }
    if (all)
    {
        s.beam[0] = s.beam[1] = s.hudText = s.hudMoving = s.particles = s.fire = s.fireLight = s.lamp = s.spot = true;
        s.shadowBeam = s.shadowLight = s.wall = s.cables = s.glass = true;
        if (!lightGiven)
            s.dynamic = true;
    }
    if (s.shadowBeam && !s.beam[0] && !s.beam[1])
        s.beam[0] = true;
    if (s.shadowLight && !lightGiven)
        s.dynamic = true;
    const std::wstring fgTest = L"," + variable(L"OPTISCALER_DEMO_FG_TEST") + L",";
    const size_t stopsAt = fgTest.find(L",stops=");
    if (stopsAt != std::wstring::npos)
        s.stops = list(fgTest.substr(stopsAt + 7, fgTest.find(L',', stopsAt + 1) - stopsAt - 7));
    s.createGpu();
    printf("bench_on tokens=%ls\n", text.c_str());
    fflush(stdout);
    return bench;
}

void Bench::SceneLoaded(Scene& scene, std::shared_ptr<DirectionalLight> sun)
{
    Impl& s = *m;
    const char* names[] = { "sponza_11", "sponza_15" };
    for (int i = 0; i < 2; ++i)
        for (auto* instance : scene.GetMeshInstances())
            if (instance->name == names[i])
            {
                s.instance[i] = instance;
                s.baseTransform[i] = instance->localTransform;
            }
    if (!s.instance[0] || !s.instance[1])
    {
        printf("bench_error stage=beams\n");
        fflush(stdout);
        ExitProcess(3);
    }
    s.sun = sun;
    s.sunDirection = sun->direction;
    const auto point = [&](const char* name)
    {
        auto light = std::make_shared<PointLight>();
        light->name = name;
        light->radius = 0.05f;
        light->range = 6.f;
        scene.Lights.push_back(light);
        return light;
    };
    const auto cone = [&](const char* name, float inner, float outer)
    {
        auto light = std::make_shared<SpotLight>();
        light->name = name;
        light->radius = 0.05f;
        light->range = 9.f;
        light->innerAngle = inner;
        light->outerAngle = outer;
        scene.Lights.push_back(light);
        return light;
    };
    // The point light's radiance has a factor 100 and both fall with the radius squared: flux is set per frame.
    if (s.lamp) s.lampLight = point("BenchLamp");
    if (s.fireLight) s.fireLamp = point("BenchFire");
    if (s.spot) s.spotLight = cone("BenchSpot", 18.f, 30.f);
    if (s.wall) s.wallLight = cone("BenchWall", 10.f, 20.f);
}

void Bench::SceneUnloading()
{
    Impl& s = *m;
    s.instance[0] = s.instance[1] = nullptr;
    s.sun.reset();
    s.lampLight.reset();
    s.fireLamp.reset();
    s.spotLight.reset();
    s.wallLight.reset();
    s.frame = 0;
    s.held = 0;
    s.damageSpawn.clear();
    s.frames.clear();
    if (s.beamPass) s.beamPass->ResetBindingCache();
}

void Bench::Advance(app::FPSCamera& camera)
{
    Impl& s = *m;
    if (!s.haveBase)
    {
        s.haveBase = true;
        s.basePosition = camera.GetPosition();
        s.forward = normalize(camera.GetDir());
        s.up = normalize(camera.GetUp());
        s.right = normalize(cross(s.forward, s.up));
    }
    if (s.held > 0)
    {
        --s.held;
        s.holding = true;
    }
    else
    {
        s.holding = false;
        ++s.frame;
        if (std::find(s.stops.begin(), s.stops.end(), s.frame) != s.stops.end())
        {
            s.held = 300;
            printf("sr_hold frame=%llu\n", static_cast<unsigned long long>(s.frame));
            fflush(stdout);
        }
        if (s.resizeFrame && s.frame == s.resizeFrame)
            s.resizePending = true;
    }
    float3 position = s.basePosition, direction = s.forward;
    float yaw = 0.f, pitch = 0.f;
    // The same perpendicular up as "up" of the picture: used for the vertical part of pan and turn.
    const float3 upright = normalize(cross(s.right, s.forward));
    if (s.turn)
    {
        const float swing = radians(40.f) * std::sin(float(s.frame) * 6.2831853f / 80.f);
        yaw = swing * s.turnAxis.x;
        pitch = swing * s.turnAxis.y;
    }
    if (s.pan)
    {
        // To and fro, 2 cm every frame on each axis in use (a triangle: the speed is the same at every frame).
        const float offset = 0.02f * (20.f - std::abs(float((s.frame + 20) % 80) - 40.f));
        position = position + s.right * (offset * s.panAxis.x);
        if (s.panAxis.y != 0.f)
            position = position + upright * (offset * s.panAxis.y);
    }
    if (s.cutFrame && s.frame >= s.cutFrame)
    {
        position = position + s.right * 0.9f + s.forward * 0.6f;
        yaw += radians(22.f);
    }
    direction = normalize(s.forward * std::cos(yaw) + s.right * std::sin(yaw));
    float3 up = s.up;
    if (pitch != 0.f)
    {
        // Rotation about the camera's own right axis: direction and up stay perpendicular. 40 degrees, far from the pole.
        up = upright * std::cos(pitch) - direction * std::sin(pitch);
        direction = direction * std::cos(pitch) + upright * std::sin(pitch);
    }
    camera.LookAt(position, position + direction, up);
}

bool Bench::TakeResize(int& width, int& height)
{
    // resize=N: the window shrinks once, at scene frame N.
    if (!m->resizePending)
        return false;
    m->resizePending = false;
    width = 960;
    height = 540;
    return true;
}

bool Bench::HistoryValid() const
{
    const Impl& s = *m;
    return s.frame > 1 && !(s.cutFrame == s.frame && !s.holding);
}

void Bench::Apply(nvrhi::ICommandList* commandList, Scene& scene)
{
    Impl& s = *m;
    float3 offsets[2];
    if (s.beam[0] || s.beam[1])
    {
        s.beamOffsets(s.frame - 1, offsets);
        for (int i = 0; i < 2; ++i)
        {
            if (!s.beam[i])
                continue;
            const affine3 next = s.baseTransform[i] * translation(offsets[i]);
            MeshInstance* instance = s.instance[i];
            instance->previousTransform = s.holding || s.frame == 1 ? next : instance->localTransform;
            instance->localTransform = next;
            s.beamDelta[i] = next.m_translation - instance->previousTransform.m_translation;
        }
        scene.UpdateMeshBounds();
        scene.UpdateTransformBuffers(commandList);
        s.damageWorld = s.instance[s.beam[0] ? 0 : 1]->transformedBounds.center();
    }
    if (s.sun)
    {
        s.sun->direction = s.sunDirection;
        if (s.shadowLight && s.dynamic)
        {
            const float a = float(s.frame) * 0.035f;
            s.sun->direction = normalize(s.sunDirection + float3(0.22f * std::sin(a), 0.f, 0.22f * std::sin(a * 0.7f)));
        }
    }
    s.buildGeometry();
    s.updateLights();
}

void Bench::DrawOpaque(nvrhi::ICommandList* commandList, const IView& view, const IView& previous, nvrhi::IFramebuffer* gbuffer)
{
    Impl& s = *m;
    if (s.opaqueQuads.empty())
        return;
    s.writeConstants(commandList, view, previous);
    commandList->writeBuffer(s.opaqueBuffer, s.opaqueQuads.data(), s.opaqueQuads.size() * sizeof(Quad));
    s.draw(commandList, Impl::Kind::GBuffer, gbuffer, view.GetViewportState(), s.opaqueSet, s.opaqueQuads.size());
}

void Bench::DrawTransparent(nvrhi::ICommandList* commandList, const IView& view, const IView& previous,
                            nvrhi::IFramebuffer* forward)
{
    Impl& s = *m;
    if (s.sprites.empty())
        return;
    s.writeConstants(commandList, view, previous);
    commandList->writeBuffer(s.spriteBuffer, s.sprites.data(), s.sprites.size() * sizeof(Quad));
    s.draw(commandList, Impl::Kind::Color, forward, view.GetViewportState(), s.spriteSet, s.sprites.size());
}

void Bench::DrawHud(nvrhi::ICommandList* commandList, const IView& view, nvrhi::IFramebuffer* backBuffer)
{
    Impl& s = *m;
    s.buildHud(view);
    nvrhi::ITexture* texture = backBuffer->GetDesc().colorAttachments[0].texture;
    // The scene frame number on the back buffer: the add-on's diagnostic capture names its pictures by it.
    static const GUID frameTag = { 0x6d1f4a52, 0x0b3e, 0x4c8d, { 0x9a, 0x21, 0x5e, 0x07, 0xc4, 0x9b, 0x36, 0xf1 } };
    if (auto* resource = static_cast<ID3D11Resource*>(texture->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource).pointer))
    {
        const uint64_t number = s.frame;
        resource->SetPrivateData(frameTag, sizeof(number), &number);
    }
    if (s.wantsCapture())
        s.copy(s.sColour, texture);
    if (s.hud.empty())
        return;
    const nvrhi::TextureDesc& desc = texture->GetDesc();
    const float sx = float(desc.width) / 1920.f, sy = float(desc.height) / 1080.f;
    std::vector<Rect> rects;
    for (const HudRect& r : s.hud)
        rects.push_back({ float4(r.x * sx, r.y * sy, r.w * sx, r.h * sy), r.color });
    rects.resize(std::min<size_t>(rects.size(), kRectCapacity));
    Constants c = {};
    c.viewport = float4(0.f, 0.f, float(desc.width), float(desc.height));
    commandList->writeBuffer(s.constants, &c, sizeof(c));
    commandList->writeBuffer(s.rectBuffer, rects.data(), rects.size() * sizeof(Rect));
    nvrhi::ViewportState viewport;
    viewport.addViewportAndScissorRect(nvrhi::Viewport(float(desc.width), float(desc.height)));
    s.draw(commandList, Impl::Kind::Rects, backBuffer, viewport, s.rectSet, rects.size());
}

void Bench::Capture(nvrhi::ICommandList* commandList, const Targets& targets, const IView& view, const IView& previous,
                    nvrhi::IFramebuffer* backBuffer)
{
    Impl& s = *m;
    s.capturing = s.wantsCapture();
    if (!s.capturing)
        return;
    const nvrhi::TextureDesc depthDesc = targets.depth->GetDesc();
    if (s.boundDepth != targets.depth)
    {
        s.boundDepth = targets.depth;
        s.sDepth = nullptr; s.sMotion = nullptr; s.sBeam[0] = nullptr; s.sBeam[1] = nullptr;
        s.sMv = nullptr; s.sId = nullptr; s.sExtra = nullptr;
        nvrhi::TextureDesc desc;
        desc.width = depthDesc.width;
        desc.height = depthDesc.height;
        desc.isRenderTarget = true;
        desc.keepInitialState = true;
        desc.initialState = nvrhi::ResourceStates::RENDER_TARGET;
        desc.debugName = "BenchMv";
        desc.format = nvrhi::Format::RG32_FLOAT;
        s.truthMv = s.device->createTexture(desc);
        desc.debugName = "BenchId";
        desc.format = nvrhi::Format::R32_UINT;
        s.truthId = s.device->createTexture(desc);
        desc.debugName = "BenchExtraId";
        s.extraId = s.device->createTexture(desc);
        s.truthFramebuffer = s.device->createFramebuffer(nvrhi::FramebufferDesc().addColorAttachment(s.truthMv)
                                 .addColorAttachment(s.truthId).setDepthAttachment(targets.depth));
        s.extraFramebuffer = s.device->createFramebuffer(nvrhi::FramebufferDesc().addColorAttachment(s.extraId)
                                 .setDepthAttachment(targets.depth));
        nvrhi::TextureDesc depth = depthDesc;
        depth.debugName = "BenchBeamDepth";
        for (int i = 0; i < 2; ++i)
        {
            s.beamDepth[i] = s.device->createTexture(depth);
            s.beamFactory[i] = std::make_shared<FramebufferFactory>(s.device);
            s.beamFactory[i]->DepthTarget = s.beamDepth[i];
        }
    }
    // Which pixels each beam owns: its depth alone, compared with the scene's.
    for (int i = 0; i < 2; ++i)
    {
        commandList->clearTextureFloat(s.beamDepth[i], nvrhi::AllSubresources, nvrhi::Color(1.f, 0.f, 0.f, 0.f));
        if (!s.beam[i])
            continue;
        nvrhi::IFramebuffer* target = s.beamFactory[i]->GetFramebuffer(view);
        if (!s.beamPass)
        {
            render::DepthPass::CreateParameters params;
            params.rasterState.frontCounterClockwise = true;
            params.rasterState.cullMode = nvrhi::RasterState::CULL_BACK;
            s.beamPass = std::make_unique<render::DepthPass>(s.device, s.passes);
            s.beamPass->Init(*s.shaders, *s.beamFactory[i], view, params);
        }
        const MeshInstance* instance = s.instance[i];
        render::RenderView(commandList, &view, &previous, target, &instance, 1, *s.beamPass);
    }
    commandList->clearTextureFloat(s.truthMv, nvrhi::AllSubresources, nvrhi::Color(0.f));
    commandList->clearTextureUInt(s.truthId, nvrhi::AllSubresources, 0);
    commandList->clearTextureUInt(s.extraId, nvrhi::AllSubresources, 0);
    s.writeConstants(commandList, view, previous);
    s.draw(commandList, Impl::Kind::Id, s.extraFramebuffer, view.GetViewportState(), s.opaqueSet, s.opaqueQuads.size());
    s.draw(commandList, Impl::Kind::Truth, s.truthFramebuffer, view.GetViewportState(), s.spriteSet, s.sprites.size());

    nvrhi::ITexture* colour = backBuffer->GetDesc().colorAttachments[0].texture;
    s.copy(s.sDepth, targets.depth);
    s.copy(s.sMotion, targets.motion);
    s.copy(s.sBeam[0], s.beamDepth[0]);
    s.copy(s.sBeam[1], s.beamDepth[1]);
    s.copy(s.sMv, s.truthMv);
    s.copy(s.sId, s.truthId);
    s.copy(s.sExtra, s.extraId);
    s.copy(s.sColourHud, colour);

    Frame& f = s.pending;
    f = Frame();
    f.number = s.frame;
    const nvrhi::Viewport viewport = view.GetViewportState().viewports[0];
    f.width = unsigned(viewport.maxX - viewport.minX);
    f.height = unsigned(viewport.maxY - viewport.minY);
    s.viewX = unsigned(viewport.minX);
    s.viewY = unsigned(viewport.minY);
    f.displayWidth = colour->GetDesc().width;
    f.displayHeight = colour->GetDesc().height;
    f.bgra = colour->GetDesc().format == nvrhi::Format::BGRA8_UNORM || colour->GetDesc().format == nvrhi::Format::SBGRA8_UNORM;
    f.srgb = colour->GetDesc().format == nvrhi::Format::SRGBA8_UNORM || colour->GetDesc().format == nvrhi::Format::SBGRA8_UNORM;
    f.history = HistoryValid();
    f.viewProj = view.GetViewProjectionMatrix();
    f.prevViewProj = previous.GetViewProjectionMatrix();
    f.cameraStill = !s.turn && !s.pan;
    if (const auto* planar = dynamic_cast<const PlanarView*>(&view))
        f.jitter = planar->GetPixelOffset();
    f.beamDelta[0] = s.beamDelta[0];
    f.beamDelta[1] = s.beamDelta[1];
}

bool Bench::Finish()
{
    Impl& s = *m;
    if (s.capturing)
    {
        s.capturing = false;
        Frame& f = s.pending;
        const unsigned w = f.width, h = f.height;
        const size_t n = size_t(w) * h;
        const auto depthValue = [](const uint8_t* row, unsigned x)
        { uint32_t v; memcpy(&v, row + x * 4, 4); return float(v & 0xFFFFFF) / 16777215.f; };
        f.depth.resize(n);
        s.read(s.sDepth, h, [&](unsigned y, const uint8_t* row) { for (unsigned x = 0; x < w; ++x) f.depth[size_t(y) * w + x] = depthValue(row, x); }, s.viewX * 4, s.viewY);
        f.beam.assign(n, 0);
        for (int i = 0; i < 2; ++i)
            s.read(s.sBeam[i], h, [&](unsigned y, const uint8_t* row)
            {
                for (unsigned x = 0; x < w; ++x)
                {
                    const float d = depthValue(row, x);
                    if (d < 1.f && std::abs(d - f.depth[size_t(y) * w + x]) <= 4.f / 16777215.f)
                        f.beam[size_t(y) * w + x] = uint8_t(i + 1);
                }
            }, s.viewX * 4, s.viewY);
        f.mvGame.resize(n * 2);
        s.read(s.sMotion, h, [&](unsigned y, const uint8_t* row)
        {
            for (unsigned x = 0; x < w * 2; ++x)
            {
                uint16_t v;
                memcpy(&v, row + x * 2, 2);
                f.mvGame[size_t(y) * w * 2 + x] = half_to_float(v);
            }
        }, s.viewX * 4, s.viewY);
        f.spriteMv.resize(n * 2);
        s.read(s.sMv, h, [&](unsigned y, const uint8_t* row) { memcpy(&f.spriteMv[size_t(y) * w * 2], row, w * 8); }, s.viewX * 8, s.viewY);
        f.spriteId.resize(n);
        s.read(s.sId, h, [&](unsigned y, const uint8_t* row) { memcpy(&f.spriteId[size_t(y) * w], row, w * 4); }, s.viewX * 4, s.viewY);
        f.extraId.resize(n);
        s.read(s.sExtra, h, [&](unsigned y, const uint8_t* row) { memcpy(&f.extraId[size_t(y) * w], row, w * 4); }, s.viewX * 4, s.viewY);
        const unsigned dw = f.displayWidth, dh = f.displayHeight;
        f.colour.resize(size_t(dw) * dh * 4);
        s.read(s.sColour, dh, [&](unsigned y, const uint8_t* row) { memcpy(&f.colour[size_t(y) * dw * 4], row, dw * 4); });
        f.colourHud.resize(f.colour.size());
        s.read(s.sColourHud, dh, [&](unsigned y, const uint8_t* row) { memcpy(&f.colourHud[size_t(y) * dw * 4], row, dw * 4); });
        s.rasterizeHud(f);
        const uint64_t number = f.number;
        s.frames[number] = std::move(f);
        if (std::find(s.dumpFrames.begin(), s.dumpFrames.end(), number) != s.dumpFrames.end() ||
            std::find(s.dumpFrames.begin(), s.dumpFrames.end(), number + 1) != s.dumpFrames.end())
        {
            const auto before = s.frames.find(number - 1);
            s.dumpFrame(s.frames[number], before == s.frames.end() ? nullptr : &before->second);
        }
        while (!s.frames.empty() && s.frames.begin()->first + 1 < number)
            s.frames.erase(s.frames.begin());
    }
    const bool close = s.exitFrame && s.frame >= s.exitFrame && s.held == 0;
    if (close)
    {
        printf("bench_exit frame=%llu\n", static_cast<unsigned long long>(s.frame));
        fflush(stdout);
    }
    return close;
}
}

void scene_bench::SceneOrderDrawStrategy::PrepareForView(const donut::engine::IView* view,
                                                  std::vector<const donut::engine::MeshInstance*>& instancesToDraw)
{
    InstancedOpaqueDrawStrategy::PrepareForView(view, instancesToDraw);
    // shadow=off (control of check B3): the beams are left out of the sun's (orthographic) shadow map and of nothing else.
    if (g_noBeamShadow && view->GetProjectionMatrix().m33 == 1.f)
        instancesToDraw.erase(std::remove_if(instancesToDraw.begin(), instancesToDraw.end(),
                                             [](const donut::engine::MeshInstance* i)
                                             { return i->name == "sponza_11" || i->name == "sponza_15"; }),
                              instancesToDraw.end());
    std::sort(instancesToDraw.begin(), instancesToDraw.end(),
              [](const donut::engine::MeshInstance* a, const donut::engine::MeshInstance* b)
              {
                  // instanceOffset itself changes from run to run (loading order), so it is no key.
                  const auto key = [](const donut::engine::MeshInstance* i)
                  {
                      const float3 c = i->transformedCenter;
                      return std::make_tuple(std::cref(i->mesh->name), i->mesh->indexOffset, i->mesh->vertexOffset, c.x, c.y, c.z);
                  };
                  return key(a) < key(b);
              });
}
