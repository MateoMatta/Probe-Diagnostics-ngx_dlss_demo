#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <dxgi.h>
#include <wrl/client.h>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <vector>

// Standalone diagnostic; this file is not linked into the demo.
using Microsoft::WRL::ComPtr;

static const char* source = R"(
Texture2D<float4> image : register(t0);
SamplerState anisotropicSampler : register(s0);
float4 vs(uint id : SV_VertexID) : SV_Position
{
    float2 pos = float2((id << 1) & 2, id & 2);
    return float4(pos * float2(2, -2) + float2(-1, 1), 0, 1);
}
struct Output
{
    float4 values : SV_Target0;
    float4 derivatives : SV_Target1;
    float4 coordinates : SV_Target2;
};
Output evaluate(float4 pos)
{
    uint2 pixel = uint2(pos.xy);
    uint2 tile = pixel / 16;
    float ratio = float(1u << (tile.x % 5));
    float stepSize = float(8u + (tile.y % 8)) / 2048.0;
    float2 dx = float2(ratio * stepSize, 0.0);
    float2 dy = float2(0.0, stepSize);
    float2 uv = float2(0.137, 0.253) + pos.x * dx + pos.y * dy;
    float2 actualDx = ddx(uv), actualDy = ddy(uv);
    Output output;
    output.values = float4(image.Sample(anisotropicSampler, uv).r,
                           image.SampleGrad(anisotropicSampler, uv, actualDx, actualDy).r,
                           image.CalculateLevelOfDetail(anisotropicSampler, uv),
                           image.SampleGrad(anisotropicSampler, uv, actualDx * 4.0, actualDy * 4.0).r);
    output.derivatives = float4(actualDx, actualDy);
    output.coordinates = float4(uv, pos.xy);
    return output;
}
Output ps(float4 pos : SV_Position) { return evaluate(pos); }
float4 psClip(float4 pos : SV_Position) : SV_Target0
{
    float alpha = evaluate(pos).values.x;
    clip(alpha - 0.5);
    return float4(alpha, 1, 1, 1);
})";

static bool check(HRESULT hr, const char* operation)
{
    if (SUCCEEDED(hr)) return true;
    std::printf("error=%s hr=0x%08lX\n", operation, static_cast<unsigned long>(hr));
    return false;
}

int wmain(int argc, wchar_t** argv)
{
    if (argc != 2 && !(argc == 3 && std::wcscmp(argv[2], L"--alpha") == 0))
    { std::printf("usage=FixedDerivativeFixture.exe output.bin [--alpha]\n"); return 2; }
    const bool alphaTest = argc == 3;
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    if (!check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION,
                                 &device, nullptr, &context), "device")) return 1;
    ComPtr<IDXGIDevice> dxgi;
    ComPtr<IDXGIAdapter> adapter;
    DXGI_ADAPTER_DESC adapterDesc {};
    if (!check(device.As(&dxgi), "dxgi") || !check(dxgi->GetAdapter(&adapter), "adapter") ||
        !check(adapter->GetDesc(&adapterDesc), "adapter_desc")) return 1;
    std::printf("adapter=%ls vendor=0x%04X device=0x%04X\n", adapterDesc.Description,
                adapterDesc.VendorId, adapterDesc.DeviceId);
    if (adapterDesc.VendorId != 0x10DE || !std::wcsstr(adapterDesc.Description, L"RTX 5070"))
    { std::printf("error=unexpected_adapter\n"); return 1; }
    ComPtr<ID3DBlob> vsCode, psCode, clipCode, errors;
    HRESULT hr = D3DCompile(source, std::strlen(source), "spatial_profile", nullptr, nullptr,
                            "vs", "vs_5_0", 0, 0, &vsCode, &errors);
    if (FAILED(hr)) { check(hr, "compile_vs"); if (errors) std::printf("%s\n", static_cast<const char*>(errors->GetBufferPointer())); return 1; }
    hr = D3DCompile(source, std::strlen(source), "spatial_profile", nullptr, nullptr,
                    "ps", "ps_5_0", 0, 0, &psCode, &errors);
    if (FAILED(hr)) { check(hr, "compile_ps"); if (errors) std::printf("%s\n", static_cast<const char*>(errors->GetBufferPointer())); return 1; }
    if (alphaTest)
    {
        hr = D3DCompile(source, std::strlen(source), "spatial_profile", nullptr, nullptr,
                        "psClip", "ps_5_0", 0, 0, &clipCode, &errors);
        if (FAILED(hr)) { check(hr, "compile_clip"); if (errors) std::printf("%s\n", static_cast<const char*>(errors->GetBufferPointer())); return 1; }
    }
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps, psClip;
    if (!check(device->CreateVertexShader(vsCode->GetBufferPointer(), vsCode->GetBufferSize(), nullptr, &vs), "vs") ||
        !check(device->CreatePixelShader(psCode->GetBufferPointer(), psCode->GetBufferSize(), nullptr, &ps), "ps"))
        return 1;
    if (alphaTest && !check(device->CreatePixelShader(clipCode->GetBufferPointer(), clipCode->GetBufferSize(), nullptr, &psClip), "clip_ps"))
        return 1;
    constexpr unsigned levels = 9, size = 256, width = 128, height = 128;
    std::vector<unsigned char> data[levels];
    D3D11_SUBRESOURCE_DATA subresources[levels] {};
    for (unsigned level = 0; level < levels; ++level)
    {
        const unsigned side = size >> level;
        data[level].resize(side * side * 4);
        for (unsigned y = 0; y < side; ++y)
            for (unsigned x = 0; x < side; ++x)
            {
                unsigned h = (x + 1) * 0x9E3779B9u ^ (y + 3) * 0x85EBCA6Bu ^ (level + 7) * 0xC2B2AE35u;
                h ^= h >> 16; h *= 0x7FEB352Du; h ^= h >> 15;
                const size_t p = (static_cast<size_t>(y) * side + x) * 4;
                data[level][p] = static_cast<unsigned char>(h);
                data[level][p + 1] = static_cast<unsigned char>(h >> 8);
                data[level][p + 2] = static_cast<unsigned char>(h >> 16);
                data[level][p + 3] = 255;
            }
        subresources[level].pSysMem = data[level].data();
        subresources[level].SysMemPitch = side * 4;
    }
    D3D11_TEXTURE2D_DESC desc {};
    desc.Width = desc.Height = size; desc.MipLevels = levels; desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_IMMUTABLE; desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    ComPtr<ID3D11Texture2D> texture, textureStage;
    if (!check(device->CreateTexture2D(&desc, subresources, &texture), "texture")) return 1;
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (!check(device->CreateTexture2D(&desc, nullptr, &textureStage), "texture_stage")) return 1;
    context->CopyResource(textureStage.Get(), texture.Get());
    for (unsigned level = 0; level < levels; ++level)
    {
        D3D11_MAPPED_SUBRESOURCE mapped {};
        if (!check(context->Map(textureStage.Get(), level, D3D11_MAP_READ, 0, &mapped), "texture_map")) return 1;
        const unsigned side = size >> level;
        bool matches = true;
        for (unsigned y = 0; y < side; ++y)
            matches = matches && std::memcmp(static_cast<const unsigned char*>(mapped.pData) + y * mapped.RowPitch,
                                              data[level].data() + y * side * 4, side * 4) == 0;
        context->Unmap(textureStage.Get(), level);
        if (!matches) { std::printf("error=source_mismatch level=%u\n", level); return 1; }
    }
    ComPtr<ID3D11ShaderResourceView> view;
    if (!check(device->CreateShaderResourceView(texture.Get(), nullptr, &view), "srv")) return 1;
    D3D11_SAMPLER_DESC sampler {};
    sampler.Filter = D3D11_FILTER_ANISOTROPIC; sampler.MaxAnisotropy = 16;
    sampler.AddressU = sampler.AddressV = sampler.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
    sampler.ComparisonFunc = D3D11_COMPARISON_NEVER; sampler.MaxLOD = D3D11_FLOAT32_MAX;
    ComPtr<ID3D11SamplerState> anisotropic;
    if (!check(device->CreateSamplerState(&sampler, &anisotropic), "aniso_sampler")) return 1;
    D3D11_SAMPLER_DESC actual {};
    anisotropic->GetDesc(&actual);
    if (actual.Filter != D3D11_FILTER_ANISOTROPIC || actual.MaxAnisotropy != 16 ||
        actual.AddressU != D3D11_TEXTURE_ADDRESS_WRAP || actual.AddressV != D3D11_TEXTURE_ADDRESS_WRAP ||
        actual.AddressW != D3D11_TEXTURE_ADDRESS_WRAP || actual.MipLODBias != 0.f ||
        actual.MinLOD != 0.f || actual.MaxLOD != D3D11_FLOAT32_MAX)
    { std::printf("error=sampler_descriptor\n"); return 1; }
    D3D11_TEXTURE2D_DESC outDesc {};
    outDesc.Width = width; outDesc.Height = height; outDesc.MipLevels = outDesc.ArraySize = 1;
    outDesc.Format = DXGI_FORMAT_R32G32B32A32_FLOAT; outDesc.SampleDesc.Count = 1;
    outDesc.Usage = D3D11_USAGE_DEFAULT; outDesc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Texture2D> output[3], stage[3];
    ComPtr<ID3D11RenderTargetView> rtv[3];
    for (unsigned i = 0; i < 3; ++i)
    {
        if (!check(device->CreateTexture2D(&outDesc, nullptr, &output[i]), "output") ||
            !check(device->CreateRenderTargetView(output[i].Get(), nullptr, &rtv[i]), "rtv")) return 1;
    }
    outDesc.Usage = D3D11_USAGE_STAGING; outDesc.BindFlags = 0; outDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    for (unsigned i = 0; i < 3; ++i)
        if (!check(device->CreateTexture2D(&outDesc, nullptr, &stage[i]), "output_stage")) return 1;
    D3D11_RASTERIZER_DESC rasterDesc {};
    rasterDesc.FillMode = D3D11_FILL_SOLID; rasterDesc.CullMode = D3D11_CULL_NONE;
    rasterDesc.DepthClipEnable = TRUE;
    ComPtr<ID3D11RasterizerState> raster;
    if (!check(device->CreateRasterizerState(&rasterDesc, &raster), "raster")) return 1;
    const float clear[] = { -1, -1, -1, -1 };
    ID3D11RenderTargetView* targets[] = { rtv[0].Get(), rtv[1].Get(), rtv[2].Get() };
    for (auto* target : targets) context->ClearRenderTargetView(target, clear);
    ID3D11ShaderResourceView* srv = view.Get();
    ID3D11SamplerState* samplers[] = { anisotropic.Get() };
    D3D11_VIEWPORT viewport { 0, 0, static_cast<float>(width), static_cast<float>(height), 0, 1 };
    context->OMSetRenderTargets(3, targets, nullptr);
    context->RSSetState(raster.Get()); context->RSSetViewports(1, &viewport);
    context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context->VSSetShader(vs.Get(), nullptr, 0); context->PSSetShader(ps.Get(), nullptr, 0);
    context->PSSetShaderResources(0, 1, &srv); context->PSSetSamplers(0, 1, samplers);
    context->Draw(3, 0);
    std::vector<float> values[3] = { std::vector<float>(width * height * 4), std::vector<float>(width * height * 4),
                                     std::vector<float>(width * height * 4) };
    for (unsigned i = 0; i < 3; ++i)
    {
        context->CopyResource(stage[i].Get(), output[i].Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        if (!check(context->Map(stage[i].Get(), 0, D3D11_MAP_READ, 0, &mapped), "output_map")) return 1;
        for (unsigned y = 0; y < height; ++y)
            std::memcpy(values[i].data() + static_cast<size_t>(y) * width * 4,
                        static_cast<const unsigned char*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch,
                        width * 4 * sizeof(float));
        context->Unmap(stage[i].Get(), 0);
    }
    unsigned invalid = 0, wrongRejected = 0, sampleMismatch = 0, derivativeMismatch = 0, coordinateMismatch = 0;
    for (unsigned y = 0; y < height; ++y)
    {
        for (unsigned x = 0; x < width; ++x)
        {
            const size_t offset = (static_cast<size_t>(y) * width + x) * 4;
            const float* pixel = values[0].data() + offset;
            const float* deriv = values[1].data() + offset;
            const float* coord = values[2].data() + offset;
            for (unsigned c = 0; c < 4; ++c)
                if (!std::isfinite(pixel[c]) || !std::isfinite(deriv[c]) || !std::isfinite(coord[c])) ++invalid;
            if (pixel[0] < 0.f || pixel[0] > 1.f || pixel[1] < 0.f || pixel[1] > 1.f ||
                pixel[2] < 0.f || pixel[2] > 8.f || pixel[3] < 0.f || pixel[3] > 1.f) ++invalid;
            const float step = float(8u + ((y / 16) % 8)) / 2048.f;
            const float dx = float(1u << ((x / 16) % 5)) * step;
            if (std::abs(deriv[0] - dx) > 0.00001f || std::abs(deriv[1]) > 0.00001f ||
                std::abs(deriv[2]) > 0.00001f || std::abs(deriv[3] - step) > 0.00001f) ++derivativeMismatch;
            if (coord[2] != float(x) + 0.5f || coord[3] != float(y) + 0.5f ||
                std::abs(coord[0] - (0.137f + coord[2] * dx)) > 0.00001f ||
                std::abs(coord[1] - (0.253f + coord[3] * step)) > 0.00001f) ++coordinateMismatch;
            if (std::abs(pixel[0] - pixel[1]) > 0.002f) ++sampleMismatch;
            if (std::abs(pixel[0] - pixel[3]) > 0.002f) ++wrongRejected;
        }
    }
    std::printf("pixels=%u source_bad=0 invalid=%u derivative_mismatch=%u coordinate_mismatch=%u sample_mismatch=%u wrong_gradient_rejected=%u\n",
                width * height, invalid, derivativeMismatch, coordinateMismatch, sampleMismatch, wrongRejected);
    if (invalid != 0 || derivativeMismatch != 0 || coordinateMismatch != 0 || sampleMismatch != 0 || wrongRejected < 1000) return 1;
    std::vector<float> clipped;
    if (alphaTest)
    {
        context->OMSetRenderTargets(1, targets, nullptr);
        context->ClearRenderTargetView(targets[0], clear);
        context->PSSetShader(psClip.Get(), nullptr, 0);
        context->Draw(3, 0);
        context->CopyResource(stage[0].Get(), output[0].Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        if (!check(context->Map(stage[0].Get(), 0, D3D11_MAP_READ, 0, &mapped), "clip_map")) return 1;
        clipped.resize(width * height * 4);
        for (unsigned y = 0; y < height; ++y)
            std::memcpy(clipped.data() + static_cast<size_t>(y) * width * 4,
                        static_cast<const unsigned char*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch,
                        width * 4 * sizeof(float));
        context->Unmap(stage[0].Get(), 0);
        unsigned visible = 0, discarded = 0, ambiguous = 0, mismatch = 0;
        for (size_t p = 0; p < static_cast<size_t>(width) * height; ++p)
        {
            const float sample = values[0][p * 4];
            const float* pixel = &clipped[p * 4];
            const bool hit = pixel[0] != -1.f;
            if (hit) ++visible; else ++discarded;
            if (!std::isfinite(pixel[0]) || !std::isfinite(pixel[1]) || !std::isfinite(pixel[2]) || !std::isfinite(pixel[3]) ||
                (hit && (pixel[0] < 0.5f || pixel[0] > 1.f || pixel[1] != 1.f || pixel[2] != 1.f || pixel[3] != 1.f)) ||
                (!hit && (pixel[1] != -1.f || pixel[2] != -1.f || pixel[3] != -1.f))) ++mismatch;
            if (std::abs(sample - 0.5f) <= 0.00001f) ++ambiguous;
            else if (hit != (sample >= 0.5f) || (hit && std::abs(pixel[0] - sample) > 0.002f)) ++mismatch;
        }
        std::printf("alpha_visible=%u alpha_discarded=%u alpha_near_threshold=%u alpha_mismatch=%u\n",
                    visible, discarded, ambiguous, mismatch);
        if (visible < 1000 || discarded < 1000 || ambiguous > 32 || mismatch != 0) return 1;
    }
    FILE* file = nullptr;
    if (_wfopen_s(&file, argv[1], L"wb") != 0 || !file) { std::printf("error=output_open\n"); return 1; }
    const bool saved = std::fwrite(values[0].data(), sizeof(float), values[0].size(), file) == values[0].size() &&
                       std::fwrite(values[1].data(), sizeof(float), values[1].size(), file) == values[1].size() &&
                       std::fwrite(values[2].data(), sizeof(float), values[2].size(), file) == values[2].size() &&
                       (!alphaTest || std::fwrite(clipped.data(), sizeof(float), clipped.size(), file) == clipped.size());
    const bool closed = std::fclose(file) == 0;
    if (!saved || !closed) { std::printf("error=output_write\n"); return 1; }
    return 0;
}
