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
Texture2D<float> inputAlpha : register(t0);
float4 vs(uint id : SV_VertexID) : SV_Position
{
    float2 pos = float2((id << 1) & 2, id & 2);
    return float4(pos * float2(2, -2) + float2(-1, 1), 0, 1);
}
struct Output { float4 color : SV_Target0; float4 signal : SV_Target1; };
Output ps(float4 pos : SV_Position)
{
    float alpha = inputAlpha.Load(int3(uint2(pos.xy), 0));
    clip(alpha - 0.5);
    Output result;
    result.color = float4(1, 1, 1, alpha);
    result.signal = float4(1, alpha, 0, 1);
    return result;
})";

static bool check(HRESULT hr, const char* operation)
{
    if (SUCCEEDED(hr)) return true;
    std::printf("error=%s hr=0x%08lX\n", operation, static_cast<unsigned long>(hr));
    return false;
}

int wmain()
{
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

    ComPtr<ID3DBlob> vsCode, psCode, errors;
    HRESULT hr = D3DCompile(source, std::strlen(source), "alpha_coverage", nullptr, nullptr,
                            "vs", "vs_5_0", 0, 0, &vsCode, &errors);
    if (FAILED(hr)) { check(hr, "compile_vs"); if (errors) std::printf("%s\n", static_cast<const char*>(errors->GetBufferPointer())); return 1; }
    hr = D3DCompile(source, std::strlen(source), "alpha_coverage", nullptr, nullptr,
                    "ps", "ps_5_0", 0, 0, &psCode, &errors);
    if (FAILED(hr)) { check(hr, "compile_ps"); if (errors) std::printf("%s\n", static_cast<const char*>(errors->GetBufferPointer())); return 1; }
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    if (!check(device->CreateVertexShader(vsCode->GetBufferPointer(), vsCode->GetBufferSize(), nullptr, &vs), "vs") ||
        !check(device->CreatePixelShader(psCode->GetBufferPointer(), psCode->GetBufferSize(), nullptr, &ps), "ps")) return 1;

    constexpr unsigned width = 517, height = 180;
    const float sceneExamples[] = { 0.5000229f, 0.5000992f, 0.50365454f, 0.524361f };
    std::vector<float> alphas(width * height);
    for (unsigned y = 0; y < height; ++y)
        for (unsigned x = 0; x < width; ++x)
            alphas[y * width + x] = x < 513 ? 0.49f + 0.02f * float(x) / 512.f : sceneExamples[x - 513];
    D3D11_TEXTURE2D_DESC desc {};
    desc.Width = width; desc.Height = height; desc.MipLevels = desc.ArraySize = 1;
    desc.SampleDesc.Count = 1; desc.Format = DXGI_FORMAT_R32_FLOAT;
    alphas[103 * width + 224] = sceneExamples[0];
    alphas[97 * width + 224] = sceneExamples[1];
    desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA data {};
    data.pSysMem = alphas.data(); data.SysMemPitch = width * sizeof(float);
    ComPtr<ID3D11Texture2D> input;
    ComPtr<ID3D11ShaderResourceView> inputView;
    if (!check(device->CreateTexture2D(&desc, &data, &input), "input") ||
        !check(device->CreateShaderResourceView(input.Get(), nullptr, &inputView), "input_view")) return 1;
    desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Texture2D> outputs[2], signalStage;
    ComPtr<ID3D11RenderTargetView> views[2];
    for (unsigned i = 0; i < 2; ++i)
    {
        desc.Format = i == 0 ? DXGI_FORMAT_R8G8B8A8_UNORM_SRGB : DXGI_FORMAT_R32G32B32A32_FLOAT;
        if (!check(device->CreateTexture2D(&desc, nullptr, &outputs[i]), "output") ||
            !check(device->CreateRenderTargetView(outputs[i].Get(), nullptr, &views[i]), "output_view")) return 1;
    }
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (!check(device->CreateTexture2D(&desc, nullptr, &signalStage), "stage")) return 1;
    D3D11_RASTERIZER_DESC rasterDesc {};
    rasterDesc.FillMode = D3D11_FILL_SOLID; rasterDesc.CullMode = D3D11_CULL_NONE;
    rasterDesc.DepthClipEnable = TRUE;
    ComPtr<ID3D11RasterizerState> raster;
    if (!check(device->CreateRasterizerState(&rasterDesc, &raster), "raster")) return 1;
    D3D11_BLEND_DESC blendDesc {};
    blendDesc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    ComPtr<ID3D11BlendState> blend[2];
    for (unsigned i = 0; i < 2; ++i)
    {
        blendDesc.AlphaToCoverageEnable = i != 0;
        if (!check(device->CreateBlendState(&blendDesc, &blend[i]), "blend")) return 1;
    }
    D3D11_DEPTH_STENCIL_DESC depthDesc {};
    depthDesc.DepthEnable = FALSE;
    depthDesc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
    depthDesc.DepthFunc = D3D11_COMPARISON_ALWAYS;
    ComPtr<ID3D11DepthStencilState> depth;
    if (!check(device->CreateDepthStencilState(&depthDesc, &depth), "depth")) return 1;
    D3D11_VIEWPORT viewport { 0, 0, float(width), float(height), 0, 1 };
    ID3D11RenderTargetView* targets[] = { views[0].Get(), views[1].Get() };
    ID3D11ShaderResourceView* srv = inputView.Get();
    context->RSSetState(raster.Get()); context->RSSetViewports(1, &viewport);
    context->OMSetDepthStencilState(depth.Get(), 0);
    context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context->VSSetShader(vs.Get(), nullptr, 0); context->PSSetShader(ps.Get(), nullptr, 0);
    context->PSSetShaderResources(0, 1, &srv);
    std::vector<unsigned char> covered[2] = { std::vector<unsigned char>(width * height), std::vector<unsigned char>(width * height) };
    const float clear[] = { 0, 0, 0, 0 };
    unsigned errorsFound = 0;
    for (unsigned batch = 0; batch < 2; ++batch)
    {
        if (batch)
        {
            alphas[103 * width + 224] = sceneExamples[2];
            alphas[97 * width + 224] = sceneExamples[3];
            context->UpdateSubresource(input.Get(), 0, nullptr, alphas.data(), width * sizeof(float), 0);
        }
        for (unsigned mode = 0; mode < 2; ++mode)
        {
            context->ClearRenderTargetView(views[0].Get(), clear);
            context->ClearRenderTargetView(views[1].Get(), clear);
            context->OMSetRenderTargets(2, targets, nullptr);
            context->OMSetBlendState(blend[mode].Get(), nullptr, 0xffffffffu);
            context->Draw(3, 0);
            context->CopyResource(signalStage.Get(), outputs[1].Get());
            D3D11_MAPPED_SUBRESOURCE mapped {};
            if (!check(context->Map(signalStage.Get(), 0, D3D11_MAP_READ, 0, &mapped), "map")) return 1;
            for (unsigned y = 0; y < height; ++y)
            {
                const auto* row = reinterpret_cast<const float*>(static_cast<const unsigned char*>(mapped.pData) + y * mapped.RowPitch);
                for (unsigned x = 0; x < width; ++x)
                {
                    const unsigned p = y * width + x;
                    covered[mode][p] = row[x * 4] == 1.f;
                    if ((row[x * 4] != 0.f && row[x * 4] != 1.f) ||
                        (covered[mode][p] && std::abs(row[x * 4 + 1] - alphas[p]) > 0.000001f) ||
                        (!mode && covered[mode][p] != (alphas[p] >= 0.5f))) ++errorsFound;
                }
            }
            context->Unmap(signalStage.Get(), 0);
        }
        unsigned suppressed = 0, exampleCovered[4] {};
        for (unsigned y = 0; y < height; ++y)
        {
            for (unsigned x = 0; x < width; ++x)
            {
                const unsigned p = y * width + x;
                if (covered[1][p] && !covered[0][p]) ++errorsFound;
                if (covered[0][p] && !covered[1][p]) ++suppressed;
            }
            for (unsigned i = 0; i < 4; ++i)
                exampleCovered[i] += covered[1][y * width + 513 + i];
        }
        std::printf("batch=%u status=%s pixels=%u clip_control_errors=%u a2c_suppressed=%u alpha_0.5000229_covered=%u "
                    "alpha_0.5000992_covered=%u alpha_0.50365454_covered=%u alpha_0.524361_covered=%u positions=%u "
                    "forward_scene_position=%u reverse_scene_position=%u\n",
                    batch, errorsFound == 0 ? "pass" : "error", width * height, errorsFound, suppressed,
                    exampleCovered[0], exampleCovered[1], exampleCovered[2], exampleCovered[3], height,
                    unsigned(covered[1][103 * width + 224]), unsigned(covered[1][97 * width + 224]));
    }
    return errorsFound ? 1 : 0;
}
