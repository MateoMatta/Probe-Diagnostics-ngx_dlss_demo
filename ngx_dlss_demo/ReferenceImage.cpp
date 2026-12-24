// E1.14e1 step Q, see ReferenceImage.h.
//
// Reference: for every output pixel the box average of grid x grid renders at display size, each with the pixel offset of one
// cell of a regular grid (the same samples as rendering grid times larger and box filtering), with texture mip bias
// -log2(grid). Linear HDR, after SSAO and bloom (where the upscaler input is taken), before tonemapping.
// Passes that depend on resolution: SSAO runs per sample at display size (same world radius; its blur is in pixels) with a
// per-sample rotation offset; bloom runs per sample with the sigma of the display size (same size on screen as the demo's);
// the shadow map of the frame is reused (independent of the render size); shadow filter noise gets a per-sample offset.
// Metrics: same definitions as OptiScaler/AddonUpscaleEval.cpp (Map01, Bilinear, Nearest, EdgeMask, mean absolute difference).

#include "ReferenceImage.h"

#include "TemporalDiagnostics.h"

#include <donut/render/BloomPass.h>
#include <donut/render/DeferredLightingPass.h>
#include <donut/render/ForwardShadingPass.h>
#include <donut/render/GBufferFillPass.h>
#include <donut/render/GeometryPasses.h>
#include <donut/render/SkyPass.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>

#include <windows.h>
#include <d3d11.h>
#include <wrl/client.h>

#include "glue/RenderTargets.hpp"

using Microsoft::WRL::ComPtr;
using namespace donut::render;

namespace
{
constexpr unsigned kGridReference = 8; // 64 samples per output pixel: the reference
constexpr unsigned kGridControl = 4;   // 16 samples at other positions: convergence control and previous-camera control
constexpr double kEdgeGradient = 0.02;

int Mode()
{
    static const int mode = [] {
        wchar_t value[16] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_REFERENCE", value, 16);
        if (size == 0 || size >= 16)
            return 0;
        if (std::wcscmp(value, L"inputs") == 0)
            return 1;
        if (std::wcscmp(value, L"1") == 0)
            return 2;
        temporal_diagnostics::log_line("event=demo_reference_error stage=config error=expected_1_or_inputs");
        return 0;
    }();
    return mode;
}

struct Image
{
    unsigned width = 0, height = 0;
    std::vector<float> rgb; // linear, 3 floats per pixel
};

float HalfToFloat(uint16_t value)
{
    const unsigned sign = value >> 15, exponent = (value >> 10) & 31, fraction = value & 1023;
    float result;
    if (exponent == 31)
        result = fraction ? NAN : INFINITY;
    else if (exponent == 0)
        result = std::ldexp(static_cast<float>(fraction), -24);
    else
        result = std::ldexp(static_cast<float>(1024 + fraction), static_cast<int>(exponent) - 25);
    return sign ? -result : result;
}

float Map01(float value)
{
    if (!std::isfinite(value) || value <= 0.f)
        return 0.f;
    return value / (1.f + value);
}

Image Bilinear(const Image& source, unsigned width, unsigned height, float shiftX = 0.f, float shiftY = 0.f)
{
    Image out;
    out.width = width;
    out.height = height;
    out.rgb.resize(static_cast<size_t>(width) * height * 3);
    for (unsigned y = 0; y < height; ++y)
    {
        const float sy = (std::max)(0.f, (y + 0.5f) * source.height / height - 0.5f + shiftY);
        const unsigned y0 = (std::min)(static_cast<unsigned>(sy), source.height - 1), y1 = (std::min)(y0 + 1, source.height - 1);
        const float fy = sy - y0;
        for (unsigned x = 0; x < width; ++x)
        {
            const float sx = (std::max)(0.f, (x + 0.5f) * source.width / width - 0.5f + shiftX);
            const unsigned x0 = (std::min)(static_cast<unsigned>(sx), source.width - 1), x1 = (std::min)(x0 + 1, source.width - 1);
            const float fx = sx - x0;
            for (unsigned c = 0; c < 3; ++c)
            {
                const auto at = [&](unsigned px, unsigned py) {
                    return source.rgb[(static_cast<size_t>(py) * source.width + px) * 3 + c];
                };
                out.rgb[(static_cast<size_t>(y) * width + x) * 3 + c] =
                    (at(x0, y0) * (1 - fx) + at(x1, y0) * fx) * (1 - fy) + (at(x0, y1) * (1 - fx) + at(x1, y1) * fx) * fy;
            }
        }
    }
    return out;
}

Image Nearest(const Image& source, unsigned width, unsigned height)
{
    Image out;
    out.width = width;
    out.height = height;
    out.rgb.resize(static_cast<size_t>(width) * height * 3);
    for (unsigned y = 0; y < height; ++y)
    {
        const unsigned sy = (std::min)(static_cast<unsigned>((y + 0.5f) * source.height / height), source.height - 1);
        for (unsigned x = 0; x < width; ++x)
        {
            const unsigned sx = (std::min)(static_cast<unsigned>((x + 0.5f) * source.width / width), source.width - 1);
            std::memcpy(&out.rgb[(static_cast<size_t>(y) * width + x) * 3],
                        &source.rgb[(static_cast<size_t>(sy) * source.width + sx) * 3], 3 * sizeof(float));
        }
    }
    return out;
}

// The image moved by one output pixel to the left (last column repeated): the second wrong reference.
Image ShiftOnePixel(const Image& source)
{
    Image out = source;
    for (unsigned y = 0; y < source.height; ++y)
        for (unsigned x = 0; x + 1 < source.width; ++x)
            std::memcpy(&out.rgb[(static_cast<size_t>(y) * source.width + x) * 3],
                        &source.rgb[(static_cast<size_t>(y) * source.width + x + 1) * 3], 3 * sizeof(float));
    return out;
}

std::vector<uint8_t> EdgeMask(const Image& image, size_t& count)
{
    const unsigned w = image.width, h = image.height;
    const auto luma = [&](unsigned x, unsigned y) {
        const float* p = &image.rgb[(static_cast<size_t>(y) * w + x) * 3];
        return (static_cast<double>(Map01(p[0])) + Map01(p[1]) + Map01(p[2])) / 3.0;
    };
    std::vector<uint8_t> mask(static_cast<size_t>(w) * h, 0);
    count = 0;
    for (unsigned y = 0; y + 1 < h; ++y)
        for (unsigned x = 0; x + 1 < w; ++x)
            if (std::fabs(luma(x + 1, y) - luma(x, y)) + std::fabs(luma(x, y + 1) - luma(x, y)) > kEdgeGradient)
            {
                mask[static_cast<size_t>(y) * w + x] = 1;
                ++count;
            }
    return mask;
}

double Mad(const Image& a, const Image& b)
{
    if (a.rgb.size() != b.rgb.size() || a.rgb.empty())
        return -1.0;
    double sum = 0.0;
    for (size_t i = 0; i < a.rgb.size(); ++i)
        sum += std::fabs(static_cast<double>(Map01(a.rgb[i])) - static_cast<double>(Map01(b.rgb[i])));
    return sum / static_cast<double>(a.rgb.size());
}

double MaskedMad(const Image& a, const Image& b, const std::vector<uint8_t>& mask, size_t count)
{
    if (a.rgb.size() != b.rgb.size() || a.rgb.size() != mask.size() * 3 || count == 0)
        return -1.0;
    double sum = 0.0;
    for (size_t i = 0; i < mask.size(); ++i)
        if (mask[i])
            for (unsigned c = 0; c < 3; ++c)
                sum += std::fabs(static_cast<double>(Map01(a.rgb[i * 3 + c])) - static_cast<double>(Map01(b.rgb[i * 3 + c])));
    return sum / (static_cast<double>(count) * 3.0);
}

// Staging copy of the whole texture, mapped for read while the object lives.
struct Mapped
{
    ID3D11DeviceContext* context = nullptr;
    ComPtr<ID3D11Texture2D> staging;
    D3D11_TEXTURE2D_DESC desc {};
    D3D11_MAPPED_SUBRESOURCE data {};
    bool ok = false;

    Mapped(ID3D11DeviceContext* context_, nvrhi::ITexture* texture) : context(context_)
    {
        ID3D11Resource* resource = texture ? texture->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource) : nullptr;
        ComPtr<ID3D11Texture2D> source;
        if (!resource || FAILED(resource->QueryInterface(IID_PPV_ARGS(&source))))
            return;
        source->GetDesc(&desc);
        D3D11_TEXTURE2D_DESC copy = desc;
        copy.Usage = D3D11_USAGE_STAGING;
        copy.BindFlags = 0;
        copy.MiscFlags = 0;
        copy.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        if (desc.SampleDesc.Count != 1 || FAILED(device->CreateTexture2D(&copy, nullptr, &staging)))
            return;
        context->CopyResource(staging.Get(), source.Get());
        ok = SUCCEEDED(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &data));
    }
    ~Mapped()
    {
        if (ok)
            context->Unmap(staging.Get(), 0);
    }
    const uint8_t* Row(unsigned y) const { return static_cast<const uint8_t*>(data.pData) + static_cast<size_t>(y) * data.RowPitch; }
};

bool ReadImage(ID3D11DeviceContext* context, nvrhi::ITexture* texture, unsigned offX, unsigned offY, unsigned width,
               unsigned height, Image& image)
{
    const Mapped mapped(context, texture);
    if (!mapped.ok || mapped.desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT || width == 0 || height == 0 ||
        offX + width > mapped.desc.Width || offY + height > mapped.desc.Height)
        return false;
    image.width = width;
    image.height = height;
    image.rgb.resize(static_cast<size_t>(width) * height * 3);
    for (unsigned y = 0; y < height; ++y)
    {
        const auto* row = reinterpret_cast<const uint16_t*>(mapped.Row(y + offY)) + static_cast<size_t>(offX) * 4;
        for (unsigned x = 0; x < width; ++x)
            for (unsigned c = 0; c < 3; ++c)
                image.rgb[(static_cast<size_t>(y) * width + x) * 3 + c] = HalfToFloat(row[x * 4 + c]);
    }
    return true;
}

// FNV-1a 64 of the raw texels of the render subrect; 0 = not readable.
uint64_t Hash(ID3D11DeviceContext* context, nvrhi::ITexture* texture, unsigned offX, unsigned offY, unsigned width, unsigned height)
{
    const Mapped mapped(context, texture);
    size_t bytes = 0;
    switch (mapped.desc.Format)
    {
    case DXGI_FORMAT_R16G16B16A16_FLOAT: bytes = 8; break;
    case DXGI_FORMAT_R16G16_FLOAT:
    case DXGI_FORMAT_R24G8_TYPELESS: bytes = 4; break;
    default: break;
    }
    if (!mapped.ok || bytes == 0 || offX + width > mapped.desc.Width || offY + height > mapped.desc.Height)
        return 0;
    uint64_t hash = 1469598103934665603ull;
    for (unsigned y = 0; y < height; ++y)
    {
        const uint8_t* data = mapped.Row(y + offY) + offX * bytes;
        for (size_t i = 0; i < width * bytes; ++i)
            hash = (hash ^ data[i]) * 1099511628211ull;
    }
    return hash;
}

// Optional pictures for the analysis (OPTISCALER_DEMO_REFERENCE_DUMP=<folder>): the mapped values as 8 bit PPM.
void Dump(const Image& image, unsigned long long frame, const char* name)
{
    static const std::wstring folder = [] {
        wchar_t value[MAX_PATH] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_REFERENCE_DUMP", value, MAX_PATH);
        return size != 0 && size < MAX_PATH ? std::wstring(value) : std::wstring();
    }();
    if (folder.empty())
        return;
    wchar_t path[MAX_PATH] {};
    swprintf(path, MAX_PATH, L"%ls\\f%llu-%hs.ppm", folder.c_str(), frame, name);
    FILE* file = nullptr;
    if (_wfopen_s(&file, path, L"wb") != 0 || !file)
        return;
    fprintf(file, "P6\n%u %u\n255\n", image.width, image.height);
    std::vector<uint8_t> bytes(image.rgb.size());
    for (size_t i = 0; i < bytes.size(); ++i)
        bytes[i] = static_cast<uint8_t>(Map01(image.rgb[i]) * 255.f + 0.5f);
    fwrite(bytes.data(), 1, bytes.size(), file);
    fclose(file);
}

// The passes of one reference grid: own targets of the display size and own material sampler with the bias of that grid.
struct Renderer
{
    unsigned grid = 0;
    nvrhi::IDevice* device = nullptr;
    std::shared_ptr<donut::engine::CommonRenderPasses> common;
    std::unique_ptr<RenderTargets> targets;
    donut::engine::PlanarView view;
    std::unique_ptr<GBufferFillPass> gbuffer;
    std::unique_ptr<DeferredLightingPass> lighting;
    std::unique_ptr<ForwardShadingPass> forward;
    std::unique_ptr<SkyPass> sky;
    std::unique_ptr<SsaoPass> ssao;
    std::unique_ptr<BloomPass> bloom;
    nvrhi::BindingSetHandle gbufferBindings;
    nvrhi::CommandListHandle commands;

    void SetView(const reference_image::Frame& frame, const donut::math::affine3& worldToView, donut::math::float2 offset)
    {
        view.SetViewport(nvrhi::Viewport(float(frame.displaySize.x), float(frame.displaySize.y)));
        view.SetPixelOffset(offset);
        view.SetMatrices(worldToView, frame.projection);
    }

    void Create(nvrhi::IDevice* device_, const std::shared_ptr<donut::engine::ShaderFactory>& shaders,
                const std::shared_ptr<donut::engine::CommonRenderPasses>& common_, const reference_image::Frame& frame, unsigned grid_)
    {
        grid = grid_;
        device = device_;
        common = common_;
        targets = std::make_unique<RenderTargets>(device, frame.displaySize, frame.displaySize, true);
        SetView(frame, frame.view, donut::math::float2(0.f));
        commands = device->createCommandList();

        // Material passes capture the anisotropic sampler when they are created: give them the bias of this grid, then put
        // the demo's sampler back.
        const nvrhi::SamplerHandle demoSampler = common->m_AnisotropicWrapSampler;
        nvrhi::SamplerDesc desc = demoSampler->GetDesc();
        desc.mipBias = -std::log2(float(grid));
        common->m_AnisotropicWrapSampler = device->createSampler(desc);

        GBufferFillPass::CreateParameters params;
        params.enableMotionVectors = true;
        params.stencilWriteMask = 0x01;
        gbuffer = std::make_unique<GBufferFillPass>(device, common);
        gbuffer->Init(*shaders, *targets->m_GBufferFramebuffer, view, params);
        forward = std::make_unique<ForwardShadingPass>(device, common);
        forward->Init(*shaders, *targets->m_ForwardFramebuffer, view, ForwardShadingPass::CreateParameters());
        common->m_AnisotropicWrapSampler = demoSampler;

        lighting = std::make_unique<DeferredLightingPass>(device, common);
        lighting->Init(*shaders, *targets->m_HdrFramebuffer, view);
        gbufferBindings = lighting->CreateGBufferBindingSet(nvrhi::AllSubresources, targets->m_Depth, targets->m_GBufferDiffuse,
            targets->m_GBufferSpecular, targets->m_GBufferNormals, nullptr);
        sky = std::make_unique<SkyPass>(device, shaders, common, targets->m_ForwardFramebuffer, view);
        ssao = std::make_unique<SsaoPass>(device, shaders, common, targets->m_HdrFramebuffer, targets->m_Depth,
            targets->m_GBufferNormals, view, true);
        bloom = std::make_unique<BloomPass>(device, shaders, common, targets->m_HdrFramebuffer, view);
    }

    void RenderSample(const reference_image::Frame& frame, const donut::math::affine3& worldToView, unsigned index)
    {
        const donut::math::float2 offset((float(index % grid) + 0.5f) / float(grid) - 0.5f,
                                         (float(index / grid) + 0.5f) / float(grid) - 0.5f);
        SetView(frame, worldToView, offset);
        const std::vector<std::shared_ptr<donut::engine::LightProbe>> noProbes;
        commands->open();
        targets->Clear(commands);
        if (frame.transparent)
            forward->PrepareLights(commands, *frame.lights, frame.ambientTop, frame.ambientBottom, noProbes);
        RenderCompositeView(commands, &view, &view, *targets->m_GBufferFramebuffer, *frame.opaque, *gbuffer, "ReferenceGBuffer");
        lighting->Render(commands, *targets->m_HdrFramebuffer, view, *frame.lights, gbufferBindings, frame.ambientTop,
            frame.ambientBottom, noProbes, donut::math::float2(float(index % 4), float((index / 4) % 4)));
        sky->Render(commands, view, *frame.sun);
        if (frame.ssao)
            ssao->Render(commands, *frame.ssao, view, donut::math::float2(float(index * 37), float(index * 17)));
        if (frame.transparent)
            RenderCompositeView(commands, &view, &view, *targets->m_ForwardFramebuffer, *frame.transparent, *forward,
                "ReferenceTransparent");
        if (frame.bloomSigma > 0.f)
            bloom->Render(commands, targets->m_HdrFramebuffer, view, targets->m_HdrColor, frame.bloomSigma);
        commands->close();
        device->executeCommandList(commands);
    }

    // Box average of the grid x grid samples; non-finite texels count as 0 and are reported.
    bool Render(ID3D11DeviceContext* context, const reference_image::Frame& frame, const donut::math::affine3& worldToView,
                Image& out, unsigned long long& nonfinite)
    {
        const unsigned w = frame.displaySize.x, h = frame.displaySize.y, samples = grid * grid;
        std::vector<double> sum(static_cast<size_t>(w) * h * 3, 0.0);
        for (unsigned index = 0; index < samples; ++index)
        {
            RenderSample(frame, worldToView, index);
            Image sample;
            if (!ReadImage(context, targets->m_HdrColor, 0, 0, w, h, sample))
                return false;
            for (size_t i = 0; i < sum.size(); ++i)
            {
                if (std::isfinite(sample.rgb[i]))
                    sum[i] += sample.rgb[i];
                else
                    ++nonfinite;
            }
        }
        out.width = w;
        out.height = h;
        out.rgb.resize(sum.size());
        for (size_t i = 0; i < sum.size(); ++i)
            out.rgb[i] = static_cast<float>(sum[i] / samples);
        return true;
    }
};

std::unique_ptr<Renderer> s_reference, s_control;
unsigned long long s_evaluate = 0;

bool Sampled(unsigned long long f) { return f == 120 || f == 240 || f == 480 || f == 960 || f == 1920; }

void Fail(const char* stage, unsigned long long frame)
{
    char line[160];
    snprintf(line, sizeof(line), "event=demo_reference_error stage=%s evaluate=%llu", stage, frame);
    temporal_diagnostics::log_line(line);
}

void Measure(ID3D11DeviceContext* context, const reference_image::Frame& frame, unsigned long long evaluate)
{
    const unsigned w = frame.displaySize.x, h = frame.displaySize.y;
    Image output, color, reference, control, previous;
    if (!ReadImage(context, frame.output, 0, 0, w, h, output) ||
        !ReadImage(context, frame.inputColor, frame.renderOffset.x, frame.renderOffset.y, frame.renderSize.x, frame.renderSize.y, color))
        return Fail("read_frame", evaluate);
    unsigned long long nonfinite = 0, ignored = 0;
    if (!s_reference->Render(context, frame, frame.view, reference, nonfinite) ||
        !s_control->Render(context, frame, frame.view, control, ignored) ||
        !s_control->Render(context, frame, frame.previousView, previous, ignored))
        return Fail("read_sample", evaluate);

    const Image plain = Bilinear(color, w, h);
    const Image jittered = Bilinear(color, w, h, frame.jitter.x, frame.jitter.y);
    const Image opposite = Bilinear(color, w, h, -frame.jitter.x, -frame.jitter.y);
    const Image nearest = Nearest(color, w, h);
    size_t edges = 0;
    const std::vector<uint8_t> mask = EdgeMask(plain, edges);
    char line[768];
    snprintf(line, sizeof(line),
        "event=demo_reference evaluate=%llu samples=%u size=%ux%u output_mad=%.6f bilinear_mad=%.6f jitter_mad=%.6f "
        "antijitter_mad=%.6f nearest_mad=%.6f bilinear_output_mad=%.6f nonfinite=%llu",
        evaluate, kGridReference * kGridReference, w, h, Mad(output, reference), Mad(plain, reference), Mad(jittered, reference),
        Mad(opposite, reference), Mad(nearest, reference), Mad(plain, output), nonfinite);
    temporal_diagnostics::log_line(line);
    snprintf(line, sizeof(line),
        "event=demo_reference_edge evaluate=%llu edge_pixels=%llu output_mad=%.6f bilinear_mad=%.6f jitter_mad=%.6f "
        "antijitter_mad=%.6f nearest_mad=%.6f",
        evaluate, static_cast<unsigned long long>(edges), MaskedMad(output, reference, mask, edges),
        MaskedMad(plain, reference, mask, edges), MaskedMad(jittered, reference, mask, edges),
        MaskedMad(opposite, reference, mask, edges), MaskedMad(nearest, reference, mask, edges));
    temporal_diagnostics::log_line(line);
    const Image shifted = ShiftOnePixel(reference);
    snprintf(line, sizeof(line),
        "event=demo_reference_control evaluate=%llu samples=%u samples_mad=%.6f previous_camera_mad=%.6f shift_pixel_mad=%.6f "
        "samples_edge_mad=%.6f previous_camera_edge_mad=%.6f shift_pixel_edge_mad=%.6f",
        evaluate, kGridControl * kGridControl, Mad(control, reference), Mad(previous, reference), Mad(shifted, reference),
        MaskedMad(control, reference, mask, edges), MaskedMad(previous, reference, mask, edges),
        MaskedMad(shifted, reference, mask, edges));
    temporal_diagnostics::log_line(line);

    Dump(reference, evaluate, "reference");
    Dump(output, evaluate, "output");
    Dump(jittered, evaluate, "jitterbilinear");
}
} // namespace

namespace reference_image
{
bool Requested() { return Mode() != 0; }

void OnEvaluate(nvrhi::IDevice* device, const std::shared_ptr<donut::engine::ShaderFactory>& shaders,
                const std::shared_ptr<donut::engine::CommonRenderPasses>& commonPasses, const Frame& frame)
{
    if (!Requested())
        return;
    const unsigned long long evaluate = ++s_evaluate;
    // The frame after a sampled one is hashed too: it is the first that a reference render could have altered.
    if (!Sampled(evaluate) && !Sampled(evaluate - 1))
        return;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context)
        return Fail("context", evaluate);
    const unsigned x = frame.renderOffset.x, y = frame.renderOffset.y, w = frame.renderSize.x, h = frame.renderSize.y;
    const uint64_t color = Hash(context, frame.inputColor, x, y, w, h);
    const uint64_t depth = Hash(context, frame.inputDepth, x, y, w, h);
    const uint64_t motion = Hash(context, frame.inputMotion, x, y, w, h);
    char line[384];
    snprintf(line, sizeof(line),
        "event=demo_reference_inputs evaluate=%llu color=%016llX depth=%016llX motion=%016llX render=%ux%u "
        "jitter=%.6f,%.6f camera=%.3f,%.3f,%.3f status=%s",
        evaluate, static_cast<unsigned long long>(color), static_cast<unsigned long long>(depth),
        static_cast<unsigned long long>(motion), w, h, frame.jitter.x, frame.jitter.y, frame.cameraPosition.x,
        frame.cameraPosition.y, frame.cameraPosition.z, color && depth && motion ? "ok" : "error");
    temporal_diagnostics::log_line(line);
    if (Mode() != 2 || !Sampled(evaluate))
        return;
    if (!s_reference || any(int2(s_reference->targets->m_DisplaySize) != frame.displaySize))
    {
        s_reference = std::make_unique<Renderer>();
        s_control = std::make_unique<Renderer>();
        s_reference->Create(device, shaders, commonPasses, frame, kGridReference);
        s_control->Create(device, shaders, commonPasses, frame, kGridControl);
    }
    Measure(context, frame, evaluate);
    device->waitForIdle();
}

void Reset()
{
    s_reference.reset();
    s_control.reset();
}
} // namespace reference_image
