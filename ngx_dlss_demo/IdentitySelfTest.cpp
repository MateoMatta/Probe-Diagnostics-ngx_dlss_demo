#include "IdentitySelfTest.h"

#if USE_DX11
#include <Windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <dxgi.h>
#include <wrl/client.h>
#include <donut/core/math/math.h>
#include <nvrhi/common/shader-blob.h>
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <iterator>

using Microsoft::WRL::ComPtr;
using namespace donut::math;
#include <donut/shaders/gbuffer_cb.h>
#include <donut/shaders/material_cb.h>

namespace
{
    constexpr unsigned size = 64;
    const char shader[] = R"(
cbuffer Test : register(b0) { uint reverseOrder; uint equalDepth; uint transparent; uint partialEdge; };
struct Vertex { float4 position : SV_Position; nointerpolation uint instance : INSTANCE; };
Vertex vs(uint vertex : SV_VertexID, uint inst : SV_InstanceID)
{
    uint id = reverseOrder != 0 ? 1 - inst : inst;
    float2 corners[6] = { float2(0,0), float2(1,0), float2(0,1),
                          float2(0,1), float2(1,0), float2(1,1) };
    float2 p = corners[vertex];
    float left = id == 0 ? 4.0 : 16.0;
    float right = id == 0 ? 48.0 : 60.0;
    if (partialEdge != 0) { left += 0.5; right += 0.5; }
    Vertex o;
    o.position = float4(2.0 * lerp(left, right, p.x) / 64.0 - 1.0,
                        1.0 - 2.0 * p.y,
                        id == 0 || equalDepth != 0 ? 0.6 : 0.4, 1.0);
    o.instance = id;
    return o;
}
struct Output { float4 color : SV_Target0; uint2 id : SV_Target1; float4 contributors : SV_Target2; };
Output ps(Vertex i)
{
    if (i.instance == 1 && i.position.y < 32.0) discard;
    Output o;
    o.color = i.instance == 0 ? float4(1,0,0,1) : float4(0,1,0,1);
    if (transparent != 0) o.color.a = 0.5;
    o.id = uint2(i.instance + 1, 123);
    o.contributors = i.instance == 0 ? float4(1,0,0,0) : float4(0,1,0,0);
    return o;
}
Texture2DMS<uint2, 4> idsMS : register(t0);
RWStructuredBuffer<uint2> samples : register(u0);
[numthreads(8,8,1)]
void cs(uint3 thread : SV_DispatchThreadID)
{
    for (uint s = 0; s < 4; ++s)
        samples[(thread.y * 64 + thread.x) * 4 + s] = idsMS.Load(thread.xy, s);
}
)";

    struct Constants { uint32_t reverse, equal, transparent, padding; };

    struct GBufferVertex
    {
        float position[3], uv[2], normal[3], tangent[3], bitangent[3];
        float transform[3][4], previous[3][4];
    };
    const D3D11_INPUT_ELEMENT_DESC gbufferElements[] = {
        { "POS", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, offsetof(GBufferVertex, position), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "UV", 0, DXGI_FORMAT_R32G32_FLOAT, 0, offsetof(GBufferVertex, uv), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "NORMAL", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, offsetof(GBufferVertex, normal), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "TANGENT", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, offsetof(GBufferVertex, tangent), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "BITANGENT", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, offsetof(GBufferVertex, bitangent), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "TRANSFORM", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(GBufferVertex, transform), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "TRANSFORM", 1, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(GBufferVertex, transform) + 16, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "TRANSFORM", 2, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(GBufferVertex, transform) + 32, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "PREV_TRANSFORM", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(GBufferVertex, previous), D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "PREV_TRANSFORM", 1, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(GBufferVertex, previous) + 16, D3D11_INPUT_PER_VERTEX_DATA, 0 },
        { "PREV_TRANSFORM", 2, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, offsetof(GBufferVertex, previous) + 32, D3D11_INPUT_PER_VERTEX_DATA, 0 }
    };
}

long run_srgb_selftest(ID3D11Device* sourceDevice, uint8_t values[2][4])
{
    if (!sourceDevice || !values) return static_cast<long>(E_POINTER);
    ComPtr<IDXGIDevice> dxgiDevice;
    HRESULT hr = sourceDevice->QueryInterface(IID_PPV_ARGS(&dxgiDevice));
    if (FAILED(hr)) return static_cast<long>(hr);
    ComPtr<IDXGIAdapter> adapter;
    hr = dxgiDevice->GetAdapter(&adapter);
    if (FAILED(hr)) return static_cast<long>(hr);
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    const D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_0 };
    hr = D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, levels, 1,
                           D3D11_SDK_VERSION, &device, nullptr, &context);
    if (FAILED(hr)) return static_cast<long>(hr);
    const char shader[] = R"(
float4 vs(uint id : SV_VertexID) : SV_Position {
    float2 p[3] = { float2(-1,-1), float2(-1,3), float2(3,-1) };
    return float4(p[id], 0, 1);
}
float4 ps() : SV_Target { return float4(0.25, 0.25, 0.25, 0.5); }
)";
    ComPtr<ID3DBlob> vsCode, psCode, errors;
    hr = D3DCompile(shader, sizeof(shader) - 1, "srgb-selftest", nullptr, nullptr, "vs", "vs_5_0", 0, 0, &vsCode, &errors);
    if (FAILED(hr)) { if (errors) OutputDebugStringA(static_cast<const char*>(errors->GetBufferPointer())); return static_cast<long>(hr); }
    errors.Reset();
    hr = D3DCompile(shader, sizeof(shader) - 1, "srgb-selftest", nullptr, nullptr, "ps", "ps_5_0", 0, 0, &psCode, &errors);
    if (FAILED(hr)) { if (errors) OutputDebugStringA(static_cast<const char*>(errors->GetBufferPointer())); return static_cast<long>(hr); }
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    hr = device->CreateVertexShader(vsCode->GetBufferPointer(), vsCode->GetBufferSize(), nullptr, &vs);
    if (SUCCEEDED(hr)) hr = device->CreatePixelShader(psCode->GetBufferPointer(), psCode->GetBufferSize(), nullptr, &ps);
    if (FAILED(hr)) return static_cast<long>(hr);
    D3D11_TEXTURE2D_DESC desc {};
    desc.Width = 1; desc.Height = 1; desc.MipLevels = 1; desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_TYPELESS; desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Texture2D> texture, staging;
    hr = device->CreateTexture2D(&desc, nullptr, &texture);
    D3D11_RENDER_TARGET_VIEW_DESC rtvDesc {};
    rtvDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; rtvDesc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
    ComPtr<ID3D11RenderTargetView> linear, srgb;
    if (SUCCEEDED(hr)) hr = device->CreateRenderTargetView(texture.Get(), &rtvDesc, &linear);
    rtvDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM_SRGB;
    if (SUCCEEDED(hr)) hr = device->CreateRenderTargetView(texture.Get(), &rtvDesc, &srgb);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (SUCCEEDED(hr)) hr = device->CreateTexture2D(&desc, nullptr, &staging);
    D3D11_RASTERIZER_DESC rasterDesc {};
    rasterDesc.FillMode = D3D11_FILL_SOLID; rasterDesc.CullMode = D3D11_CULL_NONE; rasterDesc.DepthClipEnable = TRUE;
    ComPtr<ID3D11RasterizerState> raster;
    if (SUCCEEDED(hr)) hr = device->CreateRasterizerState(&rasterDesc, &raster);
    if (FAILED(hr)) return static_cast<long>(hr);
    D3D11_VIEWPORT viewport { 0, 0, 1, 1, 0, 1 };
    context->RSSetState(raster.Get()); context->RSSetViewports(1, &viewport);
    context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context->VSSetShader(vs.Get(), nullptr, 0); context->PSSetShader(ps.Get(), nullptr, 0);
    ID3D11RenderTargetView* views[] = { linear.Get(), srgb.Get() };
    for (unsigned i = 0; i < 2; ++i)
    {
        const float clear[4] = { 0, 0, 0, 0 };
        context->ClearRenderTargetView(views[i], clear);
        context->OMSetRenderTargets(1, &views[i], nullptr);
        context->Draw(3, 0);
        context->CopyResource(staging.Get(), texture.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr)) return static_cast<long>(hr);
        memcpy(values[i], mapped.pData, 4);
        context->Unmap(staging.Get(), 0);
    }
    return static_cast<long>(S_OK);
}

IdentityTestResult run_identity_selftest(ID3D11Device* sourceDevice)
{
    IdentityTestResult result;
    auto fail = [&](HRESULT hr) { result.error = static_cast<long>(hr); return result; };
    if (!sourceDevice) return fail(E_POINTER);
    ComPtr<IDXGIDevice> dxgiDevice;
    HRESULT hr = sourceDevice->QueryInterface(IID_PPV_ARGS(&dxgiDevice));
    if (FAILED(hr)) return fail(hr);
    ComPtr<IDXGIAdapter> adapter;
    hr = dxgiDevice->GetAdapter(&adapter);
    if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    const D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_0 };
    hr = D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, levels, 1,
                           D3D11_SDK_VERSION, &device, nullptr, &context);
    if (FAILED(hr)) return fail(hr);
    ComPtr<ID3DBlob> vsCode, psCode, errors;
    hr = D3DCompile(shader, sizeof(shader) - 1, "identity-selftest", nullptr, nullptr,
                    "vs", "vs_5_0", 0, 0, &vsCode, &errors);
    if (FAILED(hr)) { if (errors) OutputDebugStringA(static_cast<const char*>(errors->GetBufferPointer())); return fail(hr); }
    errors.Reset();
    hr = D3DCompile(shader, sizeof(shader) - 1, "identity-selftest", nullptr, nullptr,
                    "ps", "ps_5_0", 0, 0, &psCode, &errors);
    if (FAILED(hr)) { if (errors) OutputDebugStringA(static_cast<const char*>(errors->GetBufferPointer())); return fail(hr); }
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    hr = device->CreateVertexShader(vsCode->GetBufferPointer(), vsCode->GetBufferSize(), nullptr, &vs);
    if (FAILED(hr)) return fail(hr);
    hr = device->CreatePixelShader(psCode->GetBufferPointer(), psCode->GetBufferSize(), nullptr, &ps);
    if (FAILED(hr)) return fail(hr);

    D3D11_TEXTURE2D_DESC desc {};
    desc.Width = size; desc.Height = size; desc.MipLevels = 1; desc.ArraySize = 1;
    desc.SampleDesc.Count = 1; desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Texture2D> color, ids, depth, colorRead, idRead, contributors, contributorsRead;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    hr = device->CreateTexture2D(&desc, nullptr, &color); if (FAILED(hr)) return fail(hr);
    hr = device->CreateTexture2D(&desc, nullptr, &contributors); if (FAILED(hr)) return fail(hr);
    desc.Format = DXGI_FORMAT_R32G32_UINT;
    hr = device->CreateTexture2D(&desc, nullptr, &ids); if (FAILED(hr)) return fail(hr);
    desc.Format = DXGI_FORMAT_D32_FLOAT; desc.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    hr = device->CreateTexture2D(&desc, nullptr, &depth); if (FAILED(hr)) return fail(hr);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    hr = device->CreateTexture2D(&desc, nullptr, &colorRead); if (FAILED(hr)) return fail(hr);
    hr = device->CreateTexture2D(&desc, nullptr, &contributorsRead); if (FAILED(hr)) return fail(hr);
    desc.Format = DXGI_FORMAT_R32G32_UINT;
    hr = device->CreateTexture2D(&desc, nullptr, &idRead); if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11RenderTargetView> colorView, idView, contributorsView;
    ComPtr<ID3D11DepthStencilView> depthView;
    hr = device->CreateRenderTargetView(color.Get(), nullptr, &colorView); if (FAILED(hr)) return fail(hr);
    hr = device->CreateRenderTargetView(ids.Get(), nullptr, &idView); if (FAILED(hr)) return fail(hr);
    hr = device->CreateRenderTargetView(contributors.Get(), nullptr, &contributorsView); if (FAILED(hr)) return fail(hr);
    hr = device->CreateDepthStencilView(depth.Get(), nullptr, &depthView); if (FAILED(hr)) return fail(hr);
    D3D11_BUFFER_DESC bufferDesc {};
    bufferDesc.ByteWidth = sizeof(Constants); bufferDesc.Usage = D3D11_USAGE_DEFAULT;
    bufferDesc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    ComPtr<ID3D11Buffer> constants;
    hr = device->CreateBuffer(&bufferDesc, nullptr, &constants); if (FAILED(hr)) return fail(hr);
    D3D11_RASTERIZER_DESC rasterDesc {};
    rasterDesc.FillMode = D3D11_FILL_SOLID; rasterDesc.CullMode = D3D11_CULL_NONE;
    rasterDesc.DepthClipEnable = TRUE;
    ComPtr<ID3D11RasterizerState> raster;
    hr = device->CreateRasterizerState(&rasterDesc, &raster); if (FAILED(hr)) return fail(hr);

    ID3D11RenderTargetView* views[] = { colorView.Get(), idView.Get() };
    ID3D11Buffer* cb = constants.Get();
    D3D11_VIEWPORT viewport { 0, 0, static_cast<float>(size), static_cast<float>(size), 0, 1 };
    context->OMSetRenderTargets(2, views, depthView.Get());
    context->RSSetState(raster.Get()); context->RSSetViewports(1, &viewport);
    context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context->VSSetShader(vs.Get(), nullptr, 0); context->PSSetShader(ps.Get(), nullptr, 0);
    context->VSSetConstantBuffers(0, 1, &cb);
    context->PSSetConstantBuffers(0, 1, &cb);
    const float clear[4] = { 0, 0, 0, 0 };
    for (unsigned equal = 0; equal != 2; ++equal)
    for (unsigned lessEqual = 0; lessEqual != 2; ++lessEqual)
    for (unsigned reverse = 0; reverse != 2; ++reverse)
    {
        D3D11_DEPTH_STENCIL_DESC depthDesc {};
        depthDesc.DepthEnable = TRUE; depthDesc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
        depthDesc.DepthFunc = lessEqual ? D3D11_COMPARISON_LESS_EQUAL : D3D11_COMPARISON_LESS;
        ComPtr<ID3D11DepthStencilState> state;
        hr = device->CreateDepthStencilState(&depthDesc, &state); if (FAILED(hr)) return fail(hr);
        context->OMSetDepthStencilState(state.Get(), 0);
        context->ClearRenderTargetView(colorView.Get(), clear);
        context->ClearRenderTargetView(idView.Get(), clear);
        context->ClearDepthStencilView(depthView.Get(), D3D11_CLEAR_DEPTH, 1, 0);
        Constants data { reverse, equal, 0, 0 };
        context->UpdateSubresource(constants.Get(), 0, nullptr, &data, 0, 0);
        context->DrawInstanced(6, 2, 0, 0);
        context->CopyResource(colorRead.Get(), color.Get());
        context->CopyResource(idRead.Get(), ids.Get());
        D3D11_MAPPED_SUBRESOURCE colorMap {}, idMap {};
        hr = context->Map(colorRead.Get(), 0, D3D11_MAP_READ, 0, &colorMap); if (FAILED(hr)) return fail(hr);
        hr = context->Map(idRead.Get(), 0, D3D11_MAP_READ, 0, &idMap);
        if (FAILED(hr)) { context->Unmap(colorRead.Get(), 0); return fail(hr); }
        for (unsigned y = 0; y < size; ++y)
        for (unsigned x = 0; x < size; ++x)
        {
            const bool a = x >= 4 && x < 48;
            const bool b = x >= 16 && x < 60 && y >= 32;
            unsigned expected = a ? 1 : 0;
            if (b && (!a || !equal || (lessEqual ? !reverse : reverse))) expected = 2;
            uint32_t pixel[2];
            std::memcpy(pixel, static_cast<const uint8_t*>(idMap.pData) + y * idMap.RowPitch + x * 8, 8);
            const auto* rgba = static_cast<const uint8_t*>(colorMap.pData) + y * colorMap.RowPitch + x * 4;
            if (pixel[0] != expected || pixel[1] != (expected ? 123u : 0u) ||
                rgba[0] != (expected == 1 ? 255 : 0) || rgba[1] != (expected == 2 ? 255 : 0) ||
                rgba[2] != 0 || rgba[3] != (expected ? 255 : 0))
                ++result.mismatches;
            ++result.pixels;
        }
        context->Unmap(idRead.Get(), 0);
        context->Unmap(colorRead.Get(), 0);
        ++result.cases;
    }
    D3D11_BLEND_DESC blendDesc {};
    blendDesc.IndependentBlendEnable = TRUE;
    blendDesc.RenderTarget[0].BlendEnable = TRUE;
    blendDesc.RenderTarget[0].SrcBlend = D3D11_BLEND_SRC_ALPHA;
    blendDesc.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    blendDesc.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    blendDesc.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    blendDesc.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    blendDesc.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    blendDesc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    blendDesc.RenderTarget[1].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    blendDesc.RenderTarget[2].BlendEnable = TRUE;
    blendDesc.RenderTarget[2].SrcBlend = D3D11_BLEND_ONE;
    blendDesc.RenderTarget[2].DestBlend = D3D11_BLEND_ONE;
    blendDesc.RenderTarget[2].BlendOp = D3D11_BLEND_OP_ADD;
    blendDesc.RenderTarget[2].SrcBlendAlpha = D3D11_BLEND_ONE;
    blendDesc.RenderTarget[2].DestBlendAlpha = D3D11_BLEND_ONE;
    blendDesc.RenderTarget[2].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    blendDesc.RenderTarget[2].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    ComPtr<ID3D11BlendState> blend;
    hr = device->CreateBlendState(&blendDesc, &blend); if (FAILED(hr)) return fail(hr);
    D3D11_DEPTH_STENCIL_DESC transparentDepth {};
    transparentDepth.DepthEnable = TRUE; transparentDepth.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
    transparentDepth.DepthFunc = D3D11_COMPARISON_ALWAYS;
    ComPtr<ID3D11DepthStencilState> transparentState;
    hr = device->CreateDepthStencilState(&transparentDepth, &transparentState); if (FAILED(hr)) return fail(hr);
    ID3D11RenderTargetView* transparentViews[] = { colorView.Get(), idView.Get(), contributorsView.Get() };
    context->OMSetRenderTargets(3, transparentViews, depthView.Get());
    context->OMSetBlendState(blend.Get(), nullptr, 0xffffffffu);
    context->OMSetDepthStencilState(transparentState.Get(), 0);
    for (unsigned reverse = 0; reverse != 2; ++reverse)
    {
        context->ClearRenderTargetView(colorView.Get(), clear);
        context->ClearRenderTargetView(idView.Get(), clear);
        context->ClearRenderTargetView(contributorsView.Get(), clear);
        context->ClearDepthStencilView(depthView.Get(), D3D11_CLEAR_DEPTH, 1, 0);
        Constants data { reverse, 0, 1, 0 };
        context->UpdateSubresource(constants.Get(), 0, nullptr, &data, 0, 0);
        context->DrawInstanced(6, 2, 0, 0);
        context->CopyResource(colorRead.Get(), color.Get());
        context->CopyResource(idRead.Get(), ids.Get());
        context->CopyResource(contributorsRead.Get(), contributors.Get());
        D3D11_MAPPED_SUBRESOURCE colorMap {}, idMap {}, contributorsMap {};
        hr = context->Map(colorRead.Get(), 0, D3D11_MAP_READ, 0, &colorMap); if (FAILED(hr)) return fail(hr);
        hr = context->Map(idRead.Get(), 0, D3D11_MAP_READ, 0, &idMap);
        if (FAILED(hr)) { context->Unmap(colorRead.Get(), 0); return fail(hr); }
        hr = context->Map(contributorsRead.Get(), 0, D3D11_MAP_READ, 0, &contributorsMap);
        if (FAILED(hr)) { context->Unmap(idRead.Get(), 0); context->Unmap(colorRead.Get(), 0); return fail(hr); }
        for (unsigned y = 0; y < size; ++y)
        for (unsigned x = 0; x < size; ++x)
        {
            const bool a = x >= 4 && x < 48;
            const bool b = x >= 16 && x < 60 && y >= 32;
            const unsigned last = a && b ? (reverse ? 1u : 2u) : (a ? 1u : (b ? 2u : 0u));
            const int expectedRed = a ? (b && !reverse ? 64 : 128) : 0;
            const int expectedGreen = b ? (a && reverse ? 64 : 128) : 0;
            uint32_t pixel[2];
            std::memcpy(pixel, static_cast<const uint8_t*>(idMap.pData) + y * idMap.RowPitch + x * 8, 8);
            const auto* rgba = static_cast<const uint8_t*>(colorMap.pData) + y * colorMap.RowPitch + x * 4;
            const auto* contributor = static_cast<const uint8_t*>(contributorsMap.pData) + y * contributorsMap.RowPitch + x * 4;
            const int redError = static_cast<int>(rgba[0]) - expectedRed;
            const int greenError = static_cast<int>(rgba[1]) - expectedGreen;
            if (pixel[0] != last || pixel[1] != (last ? 123u : 0u) ||
                redError < -1 || redError > 1 || greenError < -1 || greenError > 1 || rgba[2] != 0 ||
                contributor[0] != (a ? 255 : 0) || contributor[1] != (b ? 255 : 0) ||
                contributor[2] != 0 || contributor[3] != 0)
                ++result.mismatches;
            ++result.pixels;
        }
        context->Unmap(idRead.Get(), 0);
        context->Unmap(contributorsRead.Get(), 0);
        context->Unmap(colorRead.Get(), 0);
        ++result.cases;
    }
    const DXGI_FORMAT msFormats[] = { DXGI_FORMAT_R8G8B8A8_UNORM, DXGI_FORMAT_R32G32_UINT, DXGI_FORMAT_D32_FLOAT };
    for (DXGI_FORMAT format : msFormats)
    {
        UINT quality = 0;
        hr = device->CheckMultisampleQualityLevels(format, 4, &quality);
        if (FAILED(hr)) return fail(hr);
        if (quality == 0) return fail(DXGI_ERROR_UNSUPPORTED);
    }
    ComPtr<ID3DBlob> csCode;
    errors.Reset();
    hr = D3DCompile(shader, sizeof(shader) - 1, "identity-selftest", nullptr, nullptr,
                    "cs", "cs_5_0", 0, 0, &csCode, &errors);
    if (FAILED(hr)) { if (errors) OutputDebugStringA(static_cast<const char*>(errors->GetBufferPointer())); return fail(hr); }
    ComPtr<ID3D11ComputeShader> cs;
    hr = device->CreateComputeShader(csCode->GetBufferPointer(), csCode->GetBufferSize(), nullptr, &cs);
    if (FAILED(hr)) return fail(hr);
    D3D11_TEXTURE2D_DESC msDesc {};
    msDesc.Width = size; msDesc.Height = size; msDesc.MipLevels = 1; msDesc.ArraySize = 1;
    msDesc.SampleDesc.Count = 4; msDesc.SampleDesc.Quality = D3D11_STANDARD_MULTISAMPLE_PATTERN;
    msDesc.Usage = D3D11_USAGE_DEFAULT;
    msDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; msDesc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Texture2D> msColor, msIds, msDepth;
    hr = device->CreateTexture2D(&msDesc, nullptr, &msColor); if (FAILED(hr)) return fail(hr);
    msDesc.Format = DXGI_FORMAT_R32G32_UINT;
    msDesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    hr = device->CreateTexture2D(&msDesc, nullptr, &msIds); if (FAILED(hr)) return fail(hr);
    msDesc.Format = DXGI_FORMAT_D32_FLOAT; msDesc.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    hr = device->CreateTexture2D(&msDesc, nullptr, &msDepth); if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11RenderTargetView> msColorView, msIdView;
    ComPtr<ID3D11DepthStencilView> msDepthView;
    ComPtr<ID3D11ShaderResourceView> msIdResource;
    hr = device->CreateRenderTargetView(msColor.Get(), nullptr, &msColorView); if (FAILED(hr)) return fail(hr);
    hr = device->CreateRenderTargetView(msIds.Get(), nullptr, &msIdView); if (FAILED(hr)) return fail(hr);
    hr = device->CreateDepthStencilView(msDepth.Get(), nullptr, &msDepthView); if (FAILED(hr)) return fail(hr);
    hr = device->CreateShaderResourceView(msIds.Get(), nullptr, &msIdResource); if (FAILED(hr)) return fail(hr);
    D3D11_BUFFER_DESC samplesDesc {};
    samplesDesc.ByteWidth = size * size * 4 * 8;
    samplesDesc.Usage = D3D11_USAGE_DEFAULT; samplesDesc.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
    samplesDesc.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED; samplesDesc.StructureByteStride = 8;
    ComPtr<ID3D11Buffer> samples, samplesRead;
    hr = device->CreateBuffer(&samplesDesc, nullptr, &samples); if (FAILED(hr)) return fail(hr);
    D3D11_UNORDERED_ACCESS_VIEW_DESC uavDesc {};
    uavDesc.Format = DXGI_FORMAT_UNKNOWN; uavDesc.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
    uavDesc.Buffer.NumElements = size * size * 4;
    ComPtr<ID3D11UnorderedAccessView> samplesView;
    hr = device->CreateUnorderedAccessView(samples.Get(), &uavDesc, &samplesView); if (FAILED(hr)) return fail(hr);
    samplesDesc.Usage = D3D11_USAGE_STAGING; samplesDesc.BindFlags = 0;
    samplesDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; samplesDesc.MiscFlags = 0;
    samplesDesc.StructureByteStride = 0;
    hr = device->CreateBuffer(&samplesDesc, nullptr, &samplesRead); if (FAILED(hr)) return fail(hr);
    D3D11_DEPTH_STENCIL_DESC msDepthDesc {};
    msDepthDesc.DepthEnable = TRUE; msDepthDesc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
    msDepthDesc.DepthFunc = D3D11_COMPARISON_LESS_EQUAL;
    ComPtr<ID3D11DepthStencilState> msState;
    hr = device->CreateDepthStencilState(&msDepthDesc, &msState); if (FAILED(hr)) return fail(hr);
    rasterDesc.MultisampleEnable = TRUE;
    ComPtr<ID3D11RasterizerState> msRaster;
    hr = device->CreateRasterizerState(&rasterDesc, &msRaster); if (FAILED(hr)) return fail(hr);
    ID3D11RenderTargetView* msViews[] = { msColorView.Get(), msIdView.Get() };
    ID3D11ShaderResourceView* srv = msIdResource.Get();
    ID3D11UnorderedAccessView* uav = samplesView.Get();
    for (unsigned partial = 0; partial != 2; ++partial)
    for (unsigned reverse = 0; reverse != 2; ++reverse)
    {
        context->OMSetRenderTargets(2, msViews, msDepthView.Get());
        context->OMSetDepthStencilState(msState.Get(), 0);
        context->OMSetBlendState(nullptr, nullptr, 0xffffffffu);
        context->RSSetState(msRaster.Get());
        context->ClearRenderTargetView(msColorView.Get(), clear);
        context->ClearRenderTargetView(msIdView.Get(), clear);
        context->ClearDepthStencilView(msDepthView.Get(), D3D11_CLEAR_DEPTH, 1, 0);
        Constants data { reverse, 1, 0, partial };
        context->UpdateSubresource(constants.Get(), 0, nullptr, &data, 0, 0);
        context->DrawInstanced(6, 2, 0, 0);
        context->OMSetRenderTargets(0, nullptr, nullptr);
        context->CSSetShader(cs.Get(), nullptr, 0);
        context->CSSetShaderResources(0, 1, &srv);
        context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
        context->Dispatch(size / 8, size / 8, 1);
        ID3D11ShaderResourceView* nullSrv = nullptr;
        ID3D11UnorderedAccessView* nullUav = nullptr;
        context->CSSetShaderResources(0, 1, &nullSrv);
        context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
        context->CopyResource(samplesRead.Get(), samples.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(samplesRead.Get(), 0, D3D11_MAP_READ, 0, &mapped); if (FAILED(hr)) return fail(hr);
        const auto* pixels = static_cast<const uint32_t*>(mapped.pData);
        for (unsigned y = 0; y < size; ++y)
        for (unsigned x = 0; x < size; ++x)
        for (unsigned s = 0; s < 4; ++s)
        {
            const int sampleX[] = { -2, 6, -6, 2 };
            const int positionX = static_cast<int>(x * 16 + 8) + sampleX[s];
            const int offset = partial ? 8 : 0;
            const bool a = positionX >= 4 * 16 + offset && positionX < 48 * 16 + offset;
            const bool b = positionX >= 16 * 16 + offset && positionX < 60 * 16 + offset && y >= 32;
            const unsigned expected = a && b ? (reverse ? 1u : 2u) : (a ? 1u : (b ? 2u : 0u));
            const unsigned index = ((y * size + x) * 4 + s) * 2;
            if (pixels[index] != expected || pixels[index + 1] != (expected ? 123u : 0u))
                ++result.mismatches;
            ++result.pixels;
        }
        context->Unmap(samplesRead.Get(), 0);
        ++result.cases;
    }
    return result;
}
ToksvigTestResult run_toksvig_test(ID3D11Device* sourceDevice, const void* blob, size_t blobSize)
{
    ToksvigTestResult result;
    auto fail = [&](HRESULT hr) { result.error = static_cast<long>(hr); return result; };
    if (!sourceDevice || !blob) return fail(E_POINTER);
    const void* code = nullptr;
    size_t codeSize = 0;
    if (!nvrhi::FindPermutationInBlob(blob, blobSize, nullptr, 0, &code, &codeSize)) return fail(E_FAIL);
    ComPtr<IDXGIDevice> dxgiDevice;
    HRESULT hr = sourceDevice->QueryInterface(IID_PPV_ARGS(&dxgiDevice));
    if (FAILED(hr)) return fail(hr);
    ComPtr<IDXGIAdapter> adapter;
    hr = dxgiDevice->GetAdapter(&adapter);
    if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    const D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_0 };
    hr = D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, levels, 1,
                           D3D11_SDK_VERSION, &device, nullptr, &context);
    if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11ComputeShader> shader;
    hr = device->CreateComputeShader(code, codeSize, nullptr, &shader);
    if (FAILED(hr)) return fail(hr);
    struct Pair { float x, y; };
    const Pair inputs[] = {
        {0.f, 0.25f}, {0.f, 0.5f}, {0.f, 0.99999f}, {0.f, 1.f}, {0.f, 1.1f},
        {0.00001f, 0.25f}, {0.00001f, 0.5f}, {0.00001f, 0.99999f}, {0.00001f, 1.f}, {0.00001f, 1.1f},
        {0.001f, 0.25f}, {0.001f, 0.5f}, {0.001f, 0.99999f}, {0.001f, 1.f}, {0.001f, 1.1f},
        {0.3f, 0.25f}, {0.3f, 0.5f}, {0.3f, 0.99999f}, {0.3f, 1.f}, {0.3f, 1.1f},
        {1.f, 0.25f}, {1.f, 0.5f}, {1.f, 0.99999f}, {1.f, 1.f}, {1.f, 1.1f},
        {0.0005f, 1.00000011920928955078125f}, {0.0005f, 1.0000002384185791015625f},
        {0.001f, 1.00000011920928955078125f}, {0.001f, 1.0000002384185791015625f},
        {0.002f, 1.00000011920928955078125f}, {0.002f, 1.0000002384185791015625f},
        {0.01f, 1.00000011920928955078125f}, {0.01f, 1.0000002384185791015625f}
    };
    D3D11_BUFFER_DESC desc {};
    desc.ByteWidth = sizeof(inputs); desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE; desc.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
    desc.StructureByteStride = sizeof(Pair);
    D3D11_SUBRESOURCE_DATA initial {}; initial.pSysMem = inputs;
    ComPtr<ID3D11Buffer> input, output, staging;
    hr = device->CreateBuffer(&desc, &initial, &input);
    desc.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &output);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0; desc.StructureByteStride = 0;
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &staging);
    ComPtr<ID3D11ShaderResourceView> inputView;
    D3D11_SHADER_RESOURCE_VIEW_DESC srv {};
    srv.Format = DXGI_FORMAT_UNKNOWN; srv.ViewDimension = D3D11_SRV_DIMENSION_BUFFER;
    srv.Buffer.NumElements = static_cast<UINT>(std::size(inputs));
    if (SUCCEEDED(hr)) hr = device->CreateShaderResourceView(input.Get(), &srv, &inputView);
    ComPtr<ID3D11UnorderedAccessView> outputView;
    D3D11_UNORDERED_ACCESS_VIEW_DESC uav {};
    uav.Format = DXGI_FORMAT_UNKNOWN; uav.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
    uav.Buffer.NumElements = static_cast<UINT>(std::size(inputs));
    if (SUCCEEDED(hr)) hr = device->CreateUnorderedAccessView(output.Get(), &uav, &outputView);
    if (FAILED(hr)) return fail(hr);
    ID3D11ShaderResourceView* inputPtr = inputView.Get();
    ID3D11UnorderedAccessView* outputPtr = outputView.Get();
    context->CSSetShader(shader.Get(), nullptr, 0);
    context->CSSetShaderResources(10, 1, &inputPtr);
    context->CSSetUnorderedAccessViews(0, 1, &outputPtr, nullptr);
    context->Dispatch(static_cast<UINT>(std::size(inputs)), 1, 1);
    context->CopyResource(staging.Get(), output.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr)) return fail(hr);
    const auto* observed = static_cast<const Pair*>(mapped.pData);
    for (size_t i = 0; i < std::size(inputs); ++i)
    {
        const double r = inputs[i].x, len = inputs[i].y;
        double expected = 0.0;
        if (r > 0.0)
        {
            const double power = (2.0 / (r * r) - 2.0) * 2.0;
            const double ft = (std::max)(len / (power * (1.0 - len) + len), 0.01);
            expected = std::sqrt(2.0 / (ft * power / 2.0 + 2.0));
        }
        if (!std::isfinite(observed[i].x)) ++result.nonfinite;
        else
        {
            const float error = static_cast<float>(std::abs(observed[i].x - expected));
            result.maxError = (std::max)(result.maxError, error);
            if (error > 0.0000001 + expected * 0.000002)
            {
                if (result.mismatches == 0)
                {
                    result.firstMismatch = static_cast<unsigned>(i);
                    result.firstExpected = static_cast<float>(expected);
                    result.firstActual = observed[i].x;
                }
                ++result.mismatches;
            }
        }
        if (r == 0.0 && !std::isfinite(observed[i].y)) ++result.zeroPowerNonfinite;
        ++result.cases;
    }
    context->Unmap(staging.Get(), 0);
    return result;
}

GBufferReferenceResult run_gbuffer_reference_test(ID3D11Device* sourceDevice,
    const void* vertexBlob, size_t vertexSize, const void* pixelBlob, size_t pixelSize, bool texturedMaterials)
{
    GBufferReferenceResult result;
    auto fail = [&](HRESULT hr) { result.error = static_cast<long>(hr); return result; };
    if (!sourceDevice || !vertexBlob || !pixelBlob) return fail(E_POINTER);
    const nvrhi::ShaderConstant defines[] = { { "SINGLE_PASS_STEREO", "0" }, { "MOTION_VECTORS", "1" } };
    const void* vertexCode = nullptr;
    const void* pixelCode = nullptr;
    size_t vertexCodeSize = 0, pixelCodeSize = 0;
    if (!nvrhi::FindPermutationInBlob(vertexBlob, vertexSize, defines, 2, &vertexCode, &vertexCodeSize) ||
        !nvrhi::FindPermutationInBlob(pixelBlob, pixelSize, defines, 2, &pixelCode, &pixelCodeSize))
        return fail(E_FAIL);

    ComPtr<IDXGIDevice> dxgiDevice;
    HRESULT hr = sourceDevice->QueryInterface(IID_PPV_ARGS(&dxgiDevice));
    if (FAILED(hr)) return fail(hr);
    ComPtr<IDXGIAdapter> adapter;
    hr = dxgiDevice->GetAdapter(&adapter);
    if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    const D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_0 };
    hr = D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, levels, 1,
                           D3D11_SDK_VERSION, &device, nullptr, &context);
    if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    hr = device->CreateVertexShader(vertexCode, vertexCodeSize, nullptr, &vs);
    if (SUCCEEDED(hr)) hr = device->CreatePixelShader(pixelCode, pixelCodeSize, nullptr, &ps);
    if (FAILED(hr)) return fail(hr);

    ComPtr<ID3D11InputLayout> layout;
    hr = device->CreateInputLayout(gbufferElements, static_cast<UINT>(std::size(gbufferElements)), vertexCode, vertexCodeSize, &layout);
    if (FAILED(hr)) return fail(hr);

    D3D11_BUFFER_DESC bufferDesc {};
    bufferDesc.Usage = D3D11_USAGE_DEFAULT; bufferDesc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    bufferDesc.ByteWidth = sizeof(GBufferVertex) * 3;
    ComPtr<ID3D11Buffer> vertices, viewBuffer, materialBuffer;
    hr = device->CreateBuffer(&bufferDesc, nullptr, &vertices);
    bufferDesc.BindFlags = D3D11_BIND_CONSTANT_BUFFER; bufferDesc.ByteWidth = sizeof(GBufferFillConstants);
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&bufferDesc, nullptr, &viewBuffer);
    bufferDesc.ByteWidth = sizeof(MaterialConstants);
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&bufferDesc, nullptr, &materialBuffer);
    if (FAILED(hr)) return fail(hr);

    ComPtr<ID3D11Texture2D> targets[3], staging[3];
    ComPtr<ID3D11RenderTargetView> views[3];
    for (unsigned i = 0; i < 3; ++i)
    {
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 8; desc.Height = 8; desc.MipLevels = 1; desc.ArraySize = 1;
        desc.Format = i == 2 ? DXGI_FORMAT_R16G16B16A16_SNORM : DXGI_FORMAT_R8G8B8A8_UNORM_SRGB;
        desc.SampleDesc.Count = 1; desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_RENDER_TARGET;
        hr = device->CreateTexture2D(&desc, nullptr, &targets[i]);
        if (SUCCEEDED(hr)) hr = device->CreateRenderTargetView(targets[i].Get(), nullptr, &views[i]);
        desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        if (SUCCEEDED(hr)) hr = device->CreateTexture2D(&desc, nullptr, &staging[i]);
        if (FAILED(hr)) return fail(hr);
    }
    D3D11_RASTERIZER_DESC rasterDesc {};
    rasterDesc.FillMode = D3D11_FILL_SOLID; rasterDesc.CullMode = D3D11_CULL_NONE; rasterDesc.DepthClipEnable = TRUE;
    ComPtr<ID3D11RasterizerState> raster;
    hr = device->CreateRasterizerState(&rasterDesc, &raster);
    if (FAILED(hr)) return fail(hr);
    D3D11_VIEWPORT viewport { 0, 0, 8, 8, 0, 1 };
    context->RSSetState(raster.Get()); context->RSSetViewports(1, &viewport);
    context->IASetInputLayout(layout.Get()); context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    UINT stride = sizeof(GBufferVertex), offset = 0;
    ID3D11Buffer* vertexBuffer = vertices.Get();
    context->IASetVertexBuffers(0, 1, &vertexBuffer, &stride, &offset);
    context->VSSetShader(vs.Get(), nullptr, 0); context->PSSetShader(ps.Get(), nullptr, 0);
    ID3D11Buffer* vb = viewBuffer.Get();
    ID3D11Buffer* mb = materialBuffer.Get();
    context->VSSetConstantBuffers(0, 1, &vb);
    context->PSSetConstantBuffers(0, 1, &mb);
    context->PSSetConstantBuffers(1, 1, &vb);
    ID3D11RenderTargetView* targetViews[] = { views[0].Get(), views[1].Get(), views[2].Get() };
    context->OMSetRenderTargets(3, targetViews, nullptr);
    ComPtr<ID3D11Texture2D> textureInputs[4];
    ComPtr<ID3D11ShaderResourceView> textureViews[4];
    ComPtr<ID3D11SamplerState> sampler;
    if (texturedMaterials)
    {
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 1; desc.Height = 1; desc.MipLevels = 1; desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_R32G32B32A32_FLOAT; desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        ID3D11ShaderResourceView* bound[4] {};
        for (unsigned i = 0; i < 4; ++i)
        {
            hr = device->CreateTexture2D(&desc, nullptr, &textureInputs[i]);
            if (SUCCEEDED(hr)) hr = device->CreateShaderResourceView(textureInputs[i].Get(), nullptr, &textureViews[i]);
            if (FAILED(hr)) return fail(hr);
            bound[i] = textureViews[i].Get();
        }
        D3D11_SAMPLER_DESC samplerDesc {};
        samplerDesc.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
        samplerDesc.AddressU = samplerDesc.AddressV = samplerDesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        samplerDesc.MaxAnisotropy = 1;
        samplerDesc.ComparisonFunc = D3D11_COMPARISON_NEVER;
        samplerDesc.MaxLOD = D3D11_FLOAT32_MAX;
        hr = device->CreateSamplerState(&samplerDesc, &sampler);
        if (FAILED(hr)) return fail(hr);
        ID3D11SamplerState* samplerPtr = sampler.Get();
        context->PSSetShaderResources(0, 4, bound);
        context->PSSetSamplers(0, 1, &samplerPtr);
    }
    const float positions[3][2] = { { -1.f, -1.f }, { -1.f, 3.f }, { 3.f, -1.f } };
    const float transforms[4][4] = { { 1, 0, 0, 1 }, { 0, -1, 1, 0 }, { 0, -1, 1, 0 }, { 0, 1, -1, 0 } };
    const float expectedNormals[4][3] = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 1, 0 }, { 0, -1, 0 } };
    const auto srgb = [](float x) {
        return x <= 0.0031308f ? 12.92f * x : 1.055f * std::pow(x, 1.f / 2.4f) - 0.055f;
    };
    const unsigned caseCount = texturedMaterials ? 11 : 4;
    for (unsigned test = 0; test < caseCount; ++test)
    {
        const unsigned mismatchesBefore = result.mismatches;
        GBufferVertex data[3] {};
        for (unsigned i = 0; i < 3; ++i)
        {
            data[i].position[0] = positions[i][0]; data[i].position[1] = positions[i][1]; data[i].position[2] = 0.5f;
            data[i].normal[0] = 1.f; data[i].tangent[1] = 1.f; data[i].bitangent[2] = 1.f;
            if (texturedMaterials && test >= 7)
            {
                constexpr float diagonal = 0.70710678f;
                data[i].normal[0] = diagonal; data[i].normal[1] = diagonal;
                data[i].tangent[0] = -diagonal; data[i].tangent[1] = diagonal;
            }
            const unsigned transform = texturedMaterials ? 0 : test;
            data[i].transform[0][0] = transforms[transform][0]; data[i].transform[0][1] = transforms[transform][1];
            data[i].transform[1][0] = transforms[transform][2]; data[i].transform[1][1] = transforms[transform][3];
            data[i].transform[2][2] = 1.f;
            if (texturedMaterials && test >= 7) data[i].transform[0][0] = test == 9 ? -2.f : 2.f;
            if (texturedMaterials && test == 10) data[i].transform[0][1] = 0.5f;
            memcpy(data[i].previous, data[i].transform, sizeof(data[i].previous));
        }
        context->UpdateSubresource(vertices.Get(), 0, nullptr, data, 0, 0);
        GBufferFillConstants camera {};
        camera.leftView.matWorldToView = float4x4::identity();
        if (!texturedMaterials && test >= 2)
        {
            camera.leftView.matWorldToView[0][0] = 0.f; camera.leftView.matWorldToView[0][1] = 1.f;
            camera.leftView.matWorldToView[1][0] = -1.f; camera.leftView.matWorldToView[1][1] = 0.f;
        }
        camera.leftView.matViewToClip = float4x4::identity();
        camera.leftView.matWorldToClip = camera.leftView.matWorldToView;
        camera.leftView.viewportSize = float2(8.f, 8.f);
        camera.leftView.clipToWindowScale = float2(4.f, -4.f);
        camera.leftView.clipToWindowBias = float2(4.f, 4.f);
        camera.leftViewPrev = camera.leftView;
        context->UpdateSubresource(viewBuffer.Get(), 0, nullptr, &camera, 0, 0);
        MaterialConstants material {};
        material.diffuseColor = float3(0.4f, 0.2f, 0.1f);
        material.specularColor = float3(0.25f, 0.5f, 0.75f);
        material.emissiveColor = ((!texturedMaterials && test == 3) || (texturedMaterials && test == 6))
            ? float3(0.2f, 0.4f, 0.6f) : float3(0.f);
        material.roughness = !texturedMaterials && test == 3 ? 0.75f : 0.3f;
        material.opacity = 1.f;
        if (texturedMaterials)
        {
            const float textures[4][4] = {
                { 0.5f, 0.25f, 0.75f, 0.8f },
                { test == 3 ? 0.9f : 0.5f, test == 3 ? 0.4f : 0.25f, test == 3 ? 0.6f : 1.f, 0.6f },
                { test == 4 || test == 8 ? 0.65f : 0.f, test == 4 || test == 8 ? 0.5f : 0.f, test == 4 || test == 8 ? 0.7f : 0.f, 1.f },
                { 0.5f, 0.75f, 0.25f, 1.f }
            };
            material.useDiffuseTexture = test == 0 ? 1 : 0;
            material.specularTextureType = test >= 1 && test <= 3 ? static_cast<int>(test) : 0;
            material.useNormalsTexture = test == 4 || test == 5 || test == 8 ? 1 : 0;
            material.useEmissiveTexture = test == 6 ? 1 : 0;
            for (unsigned i = 0; i < 4; ++i)
                context->UpdateSubresource(textureInputs[i].Get(), 0, nullptr, textures[i], 0, 0);
        }
        context->UpdateSubresource(materialBuffer.Get(), 0, nullptr, &material, 0, 0);
        const float clear[4] = {};
        for (auto& view : views) context->ClearRenderTargetView(view.Get(), clear);
        context->Draw(3, 0);
        uint8_t rgba[2][4] {};
        int16_t normal[4] {};
        for (unsigned i = 0; i < 3; ++i)
        {
            context->CopyResource(staging[i].Get(), targets[i].Get());
            D3D11_MAPPED_SUBRESOURCE mapped {};
            hr = context->Map(staging[i].Get(), 0, D3D11_MAP_READ, 0, &mapped);
            if (FAILED(hr)) return fail(hr);
            const auto* pixel = static_cast<const uint8_t*>(mapped.pData) + 4 * mapped.RowPitch + 4 * (i == 2 ? 8 : 4);
            if (i == 2) memcpy(normal, pixel, sizeof(normal)); else memcpy(rgba[i], pixel, 4);
            context->Unmap(staging[i].Get(), 0);
        }
        if (texturedMaterials && test >= 7)
        {
            if (test == 8)
            {
                result.nonUniformMapped = std::abs(normal[0] / 32767.f - 0.07124705f) < 0.001f &&
                                          std::abs(normal[1] / 32767.f - 0.9974587f) < 0.001f;
                continue;
            }
            if (test == 9)
            {
                result.nonUniformMirrored = std::abs(normal[0] / 32767.f + 0.4472136f) < 0.001f &&
                                            std::abs(normal[1] / 32767.f - 0.8944272f) < 0.001f;
                continue;
            }
            if (test == 10)
            {
                result.nonUniformSheared = std::abs(normal[0] / 32767.f - 0.5547002f) < 0.001f &&
                                           std::abs(normal[1] / 32767.f - 0.8320503f) < 0.001f;
                continue;
            }
            for (unsigned c = 0; c < 3; ++c) result.nonUniformNormal[c] = normal[c] / 32767.f;
            const float x = result.nonUniformNormal[0], y = result.nonUniformNormal[1];
            result.nonUniformDot = (-2.f * x + y) / std::sqrt(5.f);
            result.nonUniformTested = true;
            result.nonUniformCorrect = std::abs(x - 0.4472136f) < 0.001f &&
                                       std::abs(y - 0.8944272f) < 0.001f && std::abs(result.nonUniformDot) < 0.001f;
            result.nonUniformNaive = std::abs(x - 0.8944272f) < 0.001f &&
                                     std::abs(y - 0.4472136f) < 0.001f &&
                                     std::abs(result.nonUniformDot + 0.6f) < 0.001f;
            continue;
        }
        const float diffuseReference[7][3] = {
            { 0.15f, 0.025f, 0.01875f }, { 0.35f, 0.15f, 0.0625f }, { 0.35f, 0.175f, 0.025f },
            { 0.16f, 0.08f, 0.04f }, { 0.3f, 0.1f, 0.025f }, { 0.3f, 0.1f, 0.025f }, { 0.3f, 0.1f, 0.025f }
        };
        const float specularReference[7][3] = {
            { 0.25f, 0.5f, 0.75f }, { 0.125f, 0.25f, 0.375f }, { 0.125f, 0.125f, 0.75f },
            { 0.256f, 0.136f, 0.076f }, { 0.25f, 0.5f, 0.75f }, { 0.25f, 0.5f, 0.75f }, { 0.1f, 0.3f, 0.15f }
        };
        const float normalReference[7][3] = {
            { 1, 0, 0 }, { 1, 0, 0 }, { 1, 0, 0 }, { 1, 0, 0 },
            { 0.8f, 0.6f, 0.f }, { 0.57735027f, -0.57735027f, 0.57735027f }, { 1, 0, 0 }
        };
        const float roughnessReference[7] = { 0.3f, 0.3f, 0.58f, 0.58f, 0.89659317f, 0.3f, 0.3f };
        const float diffuse[] = { 0.3f, 0.1f, 0.025f };
        const float specular[] = { 0.25f, 0.5f, 0.75f };
        const float emissive[] = { 0.2f, 0.4f, 0.6f };
        for (unsigned c = 0; c < 3; ++c)
        {
            const float expectedDiffuse = texturedMaterials ? diffuseReference[test][c] : diffuse[c];
            const float expectedSpecular = texturedMaterials ? specularReference[test][c] : (test == 3 ? emissive[c] : specular[c]);
            const float expectedNormal = texturedMaterials ? normalReference[test][c] : expectedNormals[test][c];
            if (std::abs(static_cast<float>(rgba[0][c]) / 255.f - srgb(expectedDiffuse)) > 2.f / 255.f) ++result.mismatches;
            if (std::abs(static_cast<float>(rgba[1][c]) / 255.f - srgb(expectedSpecular)) > 2.f / 255.f) ++result.mismatches;
            if (std::abs((std::max)(-1.f, normal[c] / 32767.f) - expectedNormal) > 0.001f) ++result.mismatches;
        }
        if (!texturedMaterials && test > 0 && std::abs((std::max)(-1.f, normal[0] / 32767.f) - 1.f) > 0.1f)
            ++result.localRejected;
        if (!texturedMaterials && test >= 2 && std::abs((std::max)(-1.f, normal[0] / 32767.f) + expectedNormals[test][1]) > 0.1f)
            ++result.viewRejected;
        if (texturedMaterials && (test == 4 || test == 5) && std::abs(normal[1] / 32767.f) > 0.1f)
            ++result.normalMapRejected;
        if (texturedMaterials && test == 4 && std::abs(normal[3] / 32767.f - 0.3f) > 0.1f)
            ++result.roughnessRejected;
        if (rgba[0][3] != (texturedMaterials && test == 0 ? 204 : 255) ||
            rgba[1][3] != ((texturedMaterials ? test == 6 : test == 3) ? 255 : 0)) ++result.mismatches;
        if (std::abs(normal[3] / 32767.f - (texturedMaterials ? roughnessReference[test] : material.roughness)) > 0.001f)
            ++result.mismatches;
        result.caseMismatches[test] = result.mismatches - mismatchesBefore;
        ++result.cases;
    }
    return result;
}
JitterRasterResult run_jitter_raster_test(ID3D11Device* sourceDevice, const float* inverseBase,
    const float* base, const float* jittered, unsigned width, unsigned height, float jitterX, float jitterY,
    const void* vertexBlob, size_t vertexSize, const GBufferFillConstants* captured)
{
    JitterRasterResult result;
    auto fail = [&](HRESULT hr) { result.error = static_cast<long>(hr); return result; };
    if (!sourceDevice || !inverseBase || !base || !jittered) return fail(E_POINTER);
    const bool realShader = vertexBlob && vertexSize && captured;
    if ((vertexBlob || vertexSize || captured) && !realShader) return fail(E_INVALIDARG);
    if (width < 96 || height < 56 || std::abs(jitterX) < 0.03f || std::abs(jitterY) < 0.03f ||
        std::abs(jitterX) > 0.49f || std::abs(jitterY) > 0.49f) return fail(E_INVALIDARG);

    ComPtr<IDXGIDevice> dxgiDevice;
    HRESULT hr = sourceDevice->QueryInterface(IID_PPV_ARGS(&dxgiDevice));
    if (FAILED(hr)) return fail(hr);
    ComPtr<IDXGIAdapter> adapter;
    hr = dxgiDevice->GetAdapter(&adapter);
    if (FAILED(hr)) return fail(hr);
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    const D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_0 };
    hr = D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, levels, 1,
                           D3D11_SDK_VERSION, &device, nullptr, &context);
    if (FAILED(hr)) return fail(hr);

    const char shader[] = R"(
cbuffer Test : register(b0) {
    row_major float4x4 inverseBase;
    row_major float4x4 jittered;
    float4 rects[4];
    float4 viewport;
};
float4 vs(uint vertex : SV_VertexID, uint instance : SV_InstanceID) : SV_Position {
    float2 corners[6] = { float2(0,0), float2(1,0), float2(0,1),
                          float2(0,1), float2(1,0), float2(1,1) };
    float4 r = rects[instance];
    float2 p = lerp(r.xy, r.zw, corners[vertex]);
    float2 ndc = float2(2.0 * p.x / viewport.x - 1.0, 1.0 - 2.0 * p.y / viewport.y);
    return mul(mul(float4(ndc, 0.5, 1), inverseBase), jittered);
}
float4 ps() : SV_Target { return float4(1,1,1,1); }
)";
    ComPtr<ID3DBlob> vsCode, psCode, errors;
    const void* vertexCode = nullptr;
    size_t vertexCodeSize = 0;
    if (realShader)
    {
        const nvrhi::ShaderConstant defines[] = { { "SINGLE_PASS_STEREO", "0" }, { "MOTION_VECTORS", "1" } };
        if (!nvrhi::FindPermutationInBlob(vertexBlob, vertexSize, defines, 2, &vertexCode, &vertexCodeSize))
            return fail(E_FAIL);
    }
    else
    {
        hr = D3DCompile(shader, sizeof(shader) - 1, "jitter-raster", nullptr, nullptr,
                        "vs", "vs_5_0", 0, 0, &vsCode, &errors);
        if (FAILED(hr)) { if (errors) OutputDebugStringA(static_cast<const char*>(errors->GetBufferPointer())); return fail(hr); }
        vertexCode = vsCode->GetBufferPointer();
        vertexCodeSize = vsCode->GetBufferSize();
    }
    errors.Reset();
    hr = D3DCompile(shader, sizeof(shader) - 1, "jitter-raster", nullptr, nullptr,
                    "ps", "ps_5_0", 0, 0, &psCode, &errors);
    if (FAILED(hr)) { if (errors) OutputDebugStringA(static_cast<const char*>(errors->GetBufferPointer())); return fail(hr); }
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    hr = device->CreateVertexShader(vertexCode, vertexCodeSize, nullptr, &vs);
    if (SUCCEEDED(hr)) hr = device->CreatePixelShader(psCode->GetBufferPointer(), psCode->GetBufferSize(), nullptr, &ps);
    if (FAILED(hr)) return fail(hr);

    struct Constants { float inverseBase[16], jittered[16], rects[4][4], viewport[4]; } constants {};
    memcpy(constants.inverseBase, inverseBase, sizeof(constants.inverseBase));
    memcpy(constants.jittered, jittered, sizeof(constants.jittered));
    const float rects[4][4] = {
        { 20.5f - 0.5f * jitterX, 10.f, 29.f, 16.f },
        { 40.5f - 1.5f * jitterX, 10.f, 49.f, 16.f },
        { 80.f, 20.5f - 0.5f * jitterY, 86.f, 29.f },
        { 80.f, 40.5f - 1.5f * jitterY, 86.f, 49.f }
    };
    memcpy(constants.rects, rects, sizeof(rects));
    constants.viewport[0] = static_cast<float>(width); constants.viewport[1] = static_cast<float>(height);
    GBufferFillConstants camera {};
    ComPtr<ID3D11InputLayout> layout;
    ComPtr<ID3D11Buffer> vertices;
    if (realShader)
    {
        camera = *captured;
        camera.leftView.matWorldToView = float4x4::identity();
        hr = device->CreateInputLayout(gbufferElements, static_cast<UINT>(std::size(gbufferElements)),
                                       vertexCode, vertexCodeSize, &layout);
        if (FAILED(hr)) return fail(hr);
        const unsigned corners[6][2] = { { 0, 0 }, { 1, 0 }, { 0, 1 }, { 0, 1 }, { 1, 0 }, { 1, 1 } };
        GBufferVertex data[24] {};
        for (unsigned rect = 0; rect < 4; ++rect)
            for (unsigned vertex = 0; vertex < 6; ++vertex)
            {
                const float px = rects[rect][corners[vertex][0] ? 2 : 0];
                const float py = rects[rect][corners[vertex][1] ? 3 : 1];
                const float clip[] = { 2.f * px / width - 1.f, 1.f - 2.f * py / height, 0.5f, 1.f };
                float view[4] {};
                for (unsigned col = 0; col < 4; ++col)
                    for (unsigned row = 0; row < 4; ++row)
                        view[col] += clip[row] * inverseBase[row * 4 + col];
                if (!std::isfinite(view[3]) || std::abs(view[3]) < 1e-6f) return fail(E_FAIL);
                auto& v = data[rect * 6 + vertex];
                for (unsigned axis = 0; axis < 3; ++axis)
                {
                    v.position[axis] = view[axis] / view[3];
                    if (!std::isfinite(v.position[axis])) return fail(E_FAIL);
                    v.transform[axis][axis] = 1.f;
                }
                memcpy(v.previous, v.transform, sizeof(v.previous));
            }
        D3D11_BUFFER_DESC vertexDesc {};
        vertexDesc.ByteWidth = sizeof(data); vertexDesc.Usage = D3D11_USAGE_DEFAULT;
        vertexDesc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
        D3D11_SUBRESOURCE_DATA vertexInitial {};
        vertexInitial.pSysMem = data;
        hr = device->CreateBuffer(&vertexDesc, &vertexInitial, &vertices);
        if (FAILED(hr)) return fail(hr);
    }
    D3D11_BUFFER_DESC bufferDesc {};
    bufferDesc.ByteWidth = realShader ? sizeof(camera) : sizeof(constants); bufferDesc.Usage = D3D11_USAGE_DEFAULT;
    bufferDesc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    D3D11_SUBRESOURCE_DATA initial {};
    initial.pSysMem = realShader ? static_cast<const void*>(&camera) : static_cast<const void*>(&constants);
    ComPtr<ID3D11Buffer> buffer;
    hr = device->CreateBuffer(&bufferDesc, &initial, &buffer);
    if (FAILED(hr)) return fail(hr);

    D3D11_TEXTURE2D_DESC desc {};
    desc.Width = width; desc.Height = height; desc.MipLevels = 1; desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Texture2D> target, staging;
    ComPtr<ID3D11RenderTargetView> view;
    hr = device->CreateTexture2D(&desc, nullptr, &target);
    if (SUCCEEDED(hr)) hr = device->CreateRenderTargetView(target.Get(), nullptr, &view);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (SUCCEEDED(hr)) hr = device->CreateTexture2D(&desc, nullptr, &staging);
    D3D11_RASTERIZER_DESC rasterDesc {};
    rasterDesc.FillMode = D3D11_FILL_SOLID; rasterDesc.CullMode = D3D11_CULL_NONE; rasterDesc.DepthClipEnable = TRUE;
    ComPtr<ID3D11RasterizerState> raster;
    if (SUCCEEDED(hr)) hr = device->CreateRasterizerState(&rasterDesc, &raster);
    if (FAILED(hr)) return fail(hr);
    D3D11_VIEWPORT viewport { 0, 0, static_cast<float>(width), static_cast<float>(height), 0, 1 };
    context->RSSetState(raster.Get()); context->RSSetViewports(1, &viewport);
    context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    if (realShader)
    {
        context->IASetInputLayout(layout.Get());
        ID3D11Buffer* vertexBuffer = vertices.Get();
        UINT stride = sizeof(GBufferVertex), offset = 0;
        context->IASetVertexBuffers(0, 1, &vertexBuffer, &stride, &offset);
    }
    context->VSSetShader(vs.Get(), nullptr, 0); context->PSSetShader(ps.Get(), nullptr, 0);
    ID3D11Buffer* cb = buffer.Get();
    context->VSSetConstantBuffers(0, 1, &cb);
    ID3D11RenderTargetView* targetView = view.Get();
    context->OMSetRenderTargets(1, &targetView, nullptr);
    const unsigned x[] = { 20, 40, 82, 82 }, y[] = { 12, 12, 20, 40 };
    const unsigned expected[] = { jitterX < 0.f, jitterX > 0.f, jitterY < 0.f, jitterY > 0.f };
    unsigned coverage[5][4] {};
    for (unsigned pass = 0; pass < 5; ++pass)
    {
        for (unsigned i = 0; i < 16; ++i)
        {
            const unsigned column = i % 4;
            const float factor = (column == 0 && pass == 1) || (column == 1 && pass == 3) ? -1.f :
                                 (column == 0 && pass == 2) || (column == 1 && pass == 4) ? 2.f : 1.f;
            const float value = factor == 1.f ? jittered[i] : base[i] + factor * (jittered[i] - base[i]);
            if (realShader) camera.leftView.matViewToClip[i / 4][i % 4] = value;
            else constants.jittered[i] = value;
        }
        context->UpdateSubresource(buffer.Get(), 0, nullptr, realShader ? static_cast<const void*>(&camera) : static_cast<const void*>(&constants), 0, 0);
        const float clear[4] = {};
        context->ClearRenderTargetView(targetView, clear);
        if (realShader) context->Draw(24, 0);
        else context->DrawInstanced(6, 4, 0, 0);
        context->CopyResource(staging.Get(), target.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr)) return fail(hr);
        for (unsigned i = 0; i < 4; ++i)
        {
            const auto* pixel = static_cast<const uint8_t*>(mapped.pData) + y[i] * mapped.RowPitch + x[i] * 4;
            coverage[pass][i] = pixel[0] == 255 ? 1u : 0u;
            if (pixel[0] != 0 && pixel[0] != 255) ++result.mismatches;
        }
        context->Unmap(staging.Get(), 0);
    }
    for (unsigned i = 0; i < 4; ++i)
    {
        result.coverage[i] = coverage[0][i];
        if (coverage[0][i] != expected[i]) ++result.mismatches;
    }
    if (coverage[1][0] != coverage[0][0]) ++result.signRejected;
    if (coverage[2][1] != coverage[0][1]) ++result.doubleScaleRejected;
    if (coverage[3][2] != coverage[0][2]) ++result.signRejected;
    if (coverage[4][3] != coverage[0][3]) ++result.doubleScaleRejected;
    for (unsigned pass = 1; pass < 5; ++pass)
    {
        const unsigned otherAxis = pass <= 2 ? 2 : 0;
        for (unsigned i = otherAxis; i < otherAxis + 2; ++i)
            if (coverage[pass][i] != coverage[0][i]) ++result.crossAxisMismatches;
    }
    return result;
}
#endif
