#include "TemporalDiagnostics.h"
#include "IdentitySelfTest.h"
#include "NgxParamReader.h"
#include "renderdoc_app.h"

#if USE_DX11
#include <Windows.h>
#include <wincrypt.h>
#include <d3d11.h>
#include <dxgi.h>
#include <donut/core/log.h>
#include <donut/core/vfs/VFS.h>
#include <donut/engine/CommonRenderPasses.h>
#include <donut/engine/ShaderFactory.h>
#include <donut/engine/SceneTypes.h>
#include <donut/engine/View.h>
#include <nvrhi/d3d11/d3d11.h>
#include <nvrhi/common/shader-blob.h>
#include <wrl/client.h>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iterator>
#include <limits>
#include <set>
#include <string>
#include <tuple>
#include <unordered_map>
#include <utility>
#include <vector>

using namespace donut::math;
#include <donut/shaders/blit_cb.h>
#include <donut/shaders/gbuffer_cb.h>
#include <donut/shaders/material_cb.h>

namespace temporal_diagnostics
{
namespace
{
    struct GBufferJitterCapture
    {
        uint64_t frame = 0;
        const char* error = "missing_capture";
        long hr = 0;
        GBufferFillConstants constants {};
        donut::engine::ShaderFactory* shaders = nullptr;
    };
    GBufferJitterCapture gbufferJitterCapture;

    struct SceneJitterCapture
    {
        std::vector<uint8_t> pixels[6];
        unsigned width = 0, height = 0;
        const char* error = nullptr;
    };
    SceneJitterCapture sceneJitterCapture;

    struct SceneNormalsCapture
    {
        std::vector<uint8_t> normals[4], diffuse[4];
        std::vector<uint8_t> other[2][3];
        std::vector<uint8_t> repeatDepth;
        std::vector<uint8_t> materialChangedPixels[2], normalChangedPixels;
        unsigned width = 0, height = 0;
        unsigned normalMaps = 0;
        unsigned materialMaps[2] {};
        uint64_t materialChanged[2] {};
        bool materialCaptured[2] {};
        uint64_t baselineMismatch = 0, originalChanged = 0, otherChanged = 0, normalChanged = 0, diffuseChanged = 0, roughnessChanged = 0;
        bool complete = false, pass = false, materialPass = false;
        const char* error = nullptr;
    };
    SceneNormalsCapture sceneNormalsCapture;

    struct SceneMaterialIdCapture
    {
        std::vector<uint32_t> ids[2];
        std::vector<uint8_t> depth;
        std::vector<std::string> names;
        std::vector<unsigned> maps;
        unsigned width = 0, height = 0, scale = 0;
        const char* error = nullptr;
    };
    SceneMaterialIdCapture sceneMaterialIdCapture;

    struct SceneMaterialReferenceCapture
    {
        struct MaterialResult
        {
            uint64_t checked = 0, diffuseMismatch = 0, specularMismatch = 0, normalMismatch = 0, roughnessMismatch = 0;
            uint64_t normalSkipped = 0, roughnessSkipped = 0;
            uint64_t gradientPixels = 0, gradientControl = 0;
        };
        const char* error = "missing_capture";
        uint64_t pixels = 0, idMismatch = 0, nonfinite = 0;
        uint64_t diffuseMismatch = 0, specularMismatch = 0, normalMismatch = 0, roughnessMismatch = 0;
        uint64_t normalSkipped = 0, roughnessSkipped = 0;
        uint64_t diffuseControl = 0, specularControl = 0, normalControl = 0, roughnessControl = 0;
        uint64_t gradientPixels = 0, gradientMismatch = 0, gradientControl = 0, minified = 0, lodClampMismatch = 0;
        uint64_t fractionalLod = 0;
        float gradientMaxError = 0.f, minLod = 1000.f, maxLod = -1000.f;
        unsigned textureWidth[2] {}, textureHeight[2] {};
        char textureDigest[2][65] {};
        std::vector<MaterialResult> materials;
        std::vector<float> selectedOpacity;
    };
    SceneMaterialReferenceCapture sceneMaterialReferenceCapture;

    int scene_jitter_setting()
    {
        static const int setting = [] {
            wchar_t value[8] {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_SCENE_JITTER_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND) return 0;
            if (size == 1 && value[0] == L'1') return 1;
            if (size == 1 && value[0] == L'2') return 2;
            return -1;
        }();
        return setting;
    }

    int scene_coverage_setting()
    {
        static const int setting = [] {
            wchar_t value[8] {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_SCENE_COVERAGE_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND) return 0;
            if (size == 1 && value[0] == L'1') return 1;
            return -1;
        }();
        return setting;
    }

    int gbuffer_jitter_setting()
    {
        static const int setting = [] {
            wchar_t value[8] {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_GBUFFER_JITTER_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND) return 0;
            if (size == 1 && value[0] == L'1') return 1;
            return -1;
        }();
        return setting;
    }

    struct Logger
    {
        FILE* file = nullptr;
        bool active = false;
        bool sampled = false;
        bool writeFailed = false;
        uint64_t lines = 0;   // E1.2: lines successfully written before trace_end
        uint64_t frame = 0;
        char lastMode[16] = {};
        char lastQuality[16] = {};
        int lastTimedCycleStep = -1;
        int lastWidth = 0, lastHeight = 0, lastDisplayWidth = 0, lastDisplayHeight = 0;
        int lastPreviousValid = -1;

        Logger()
        {
            wchar_t setting[8] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_TRACE", setting, 8);
            if (size == 0)
            {
                if (GetLastError() != ERROR_ENVVAR_NOT_FOUND)
                    donut::log::error("Temporal diagnostics: failed to read OPTISCALER_DEMO_TRACE (%lu)", GetLastError());
                return;
            }
            if (size >= 8 || wcscmp(setting, L"1") != 0)
            {
                donut::log::error("Temporal diagnostics: OPTISCALER_DEMO_TRACE must be 1 to enable tracing");
                return;
            }
            wchar_t path[32768] = {};
            const DWORD length = GetModuleFileNameW(nullptr, path, static_cast<DWORD>(std::size(path)));
            if (length == 0 || length >= std::size(path))
            {
                donut::log::error("Temporal diagnostics: failed to find executable path (%lu)", GetLastError());
                return;
            }
            wchar_t* separator = wcsrchr(path, L'\\');
            if (separator == nullptr)
            {
                donut::log::error("Temporal diagnostics: executable path has no directory");
                return;
            }
            LARGE_INTEGER counter {};
            if (!QueryPerformanceCounter(&counter) ||
                swprintf_s(separator + 1, std::size(path) - (separator + 1 - path),
                           L"TemporalInputs_%lu_%lld.log", GetCurrentProcessId(), counter.QuadPart) < 0)
            {
                donut::log::error("Temporal diagnostics: could not construct unique log path");
                return;
            }
            const errno_t error = _wfopen_s(&file, path, L"wx");
            if (error != 0 || file == nullptr)
            {
                donut::log::error("Temporal diagnostics: could not create log (errno=%d)", static_cast<int>(error));
                return;
            }
            active = true;
            donut::log::info("Temporal diagnostics enabled; writing beside the executable");
        }

        ~Logger()
        {
            // E1.2 (A14): closing marker. lines=N counts every line written before this one, so V2 can compare it with
            // the file; write_failed=1 means an earlier write/flush failed (best effort: the marker may then be absent).
            if (file != nullptr && active)
            {
                if (writeFailed)
                {
                    fprintf(file, "event=trace_end lines=%llu write_failed=1\n", static_cast<unsigned long long>(lines));
                    fflush(file);
                }
                else
                    write("event=trace_end lines=%llu write_failed=0", static_cast<unsigned long long>(lines));
            }
            if (file != nullptr && fclose(file) != 0)
                OutputDebugStringA("Temporal diagnostics: failed to close log\n");
        }

        template<typename... Args>
        void write(const char* format, Args... args)
        {
            if (!active || writeFailed)
                return;
            SYSTEMTIME now {};
            LARGE_INTEGER counter {};
            GetLocalTime(&now);
            if (!QueryPerformanceCounter(&counter))
            {
                donut::log::error("Temporal diagnostics: performance counter unavailable");
                writeFailed = true;
                return;
            }
            const int prefix = fprintf(file, "[%04u-%02u-%02u %02u:%02u:%02u.%03u] pid=%lu qpc=%lld frame=%llu ",
                now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond, now.wMilliseconds,
                GetCurrentProcessId(), counter.QuadPart, static_cast<unsigned long long>(frame));
            const int message = fprintf(file, format, args...);
            if (prefix < 0 || message < 0 || fputc('\n', file) == EOF || fflush(file) != 0)
            {
                donut::log::error("Temporal diagnostics: log write or flush failed");
                OutputDebugStringA("Temporal diagnostics: log write or flush failed\n");
                writeFailed = true;
                return;
            }
            ++lines;
        }
    };

    Logger& logger()
    {
        static Logger instance;
        return instance;
    }

    int gpu_pipeline_setting()
    {
        static const int setting = [] {
            wchar_t value[8] {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_GPU_PIPELINE_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
                return 0;
            if (size == 1 && value[0] == L'1')
                return 1;
            logger().write("event=gpu_sync_error stage=pipeline_config error=expected_1");
            return -1;
        }();
        return setting;
    }

    ID3D11Resource* native(nvrhi::ITexture* texture)
    {
        return texture ? texture->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource) : nullptr;
    }

    using Microsoft::WRL::ComPtr;

    const char* read_rgba_mip(ID3D11DeviceContext* context, ID3D11Texture2D* source, unsigned level,
                              std::vector<uint8_t>& pixels, unsigned& width, unsigned& height)
    {
        D3D11_TEXTURE2D_DESC desc {};
        source->GetDesc(&desc);
        if (level >= desc.MipLevels || level >= 32 || desc.ArraySize != 1 || desc.SampleDesc.Count != 1 ||
            (desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM && desc.Format != DXGI_FORMAT_R8G8B8A8_TYPELESS &&
             desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM_SRGB))
            return "source_texture_format";
        width = (std::max)(1u, desc.Width >> level);
        height = (std::max)(1u, desc.Height >> level);
        desc.Width = width; desc.Height = height; desc.MipLevels = 1;
        desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; desc.MiscFlags = 0;
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        ComPtr<ID3D11Texture2D> staging;
        HRESULT hr = device->CreateTexture2D(&desc, nullptr, &staging);
        if (FAILED(hr)) return "source_texture_staging";
        context->CopySubresourceRegion(staging.Get(), 0, 0, 0, 0, source, level, nullptr);
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr)) return "source_texture_map";
        pixels.resize(static_cast<size_t>(width) * height * 4);
        for (unsigned y = 0; y < height; ++y)
            memcpy(pixels.data() + static_cast<size_t>(y) * width * 4,
                   static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch, width * 4);
        context->Unmap(staging.Get(), 0);
        return nullptr;
    }

    bool sha256_rgba(const std::vector<uint8_t>& pixels, char (&hex)[65])
    {
        if (pixels.size() > (std::numeric_limits<DWORD>::max)()) return false;
        HCRYPTPROV provider = 0;
        HCRYPTHASH hash = 0;
        bool ok = CryptAcquireContextW(&provider, nullptr, nullptr, PROV_RSA_AES, CRYPT_VERIFYCONTEXT) != FALSE;
        if (ok) ok = CryptCreateHash(provider, CALG_SHA_256, 0, 0, &hash) != FALSE;
        if (ok) ok = CryptHashData(hash, pixels.data(), static_cast<DWORD>(pixels.size()), 0) != FALSE;
        BYTE digest[32] {};
        DWORD digestSize = sizeof(digest);
        if (ok) ok = CryptGetHashParam(hash, HP_HASHVAL, digest, &digestSize, 0) != FALSE && digestSize == sizeof(digest);
        if (hash) CryptDestroyHash(hash);
        if (provider) CryptReleaseContext(provider, 0);
        if (!ok) return false;
        for (unsigned i = 0; i < sizeof(digest); ++i) std::snprintf(hex + i * 2, 3, "%02x", digest[i]);
        return true;
    }

    bool sha256_buffer(ID3D11DeviceContext* context, nvrhi::IBuffer* buffer, char (&hex)[65],
                       std::vector<uint8_t>* copy = nullptr)
    {
        auto* source = buffer ? static_cast<ID3D11Buffer*>(buffer->getNativeObject(nvrhi::ObjectTypes::D3D11_Buffer)) : nullptr;
        if (!context || !source || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
            return false;
        ComPtr<ID3D11Device> device, owner;
        context->GetDevice(&device);
        source->GetDevice(&owner);
        if (!device || owner.Get() != device.Get())
            return false;
        D3D11_BUFFER_DESC desc {};
        source->GetDesc(&desc);
        if (!desc.ByteWidth)
            return false;
        desc.Usage = D3D11_USAGE_STAGING;
        desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        desc.MiscFlags = 0;
        desc.StructureByteStride = 0;
        ComPtr<ID3D11Buffer> staging;
        if (FAILED(device->CreateBuffer(&desc, nullptr, &staging)))
            return false;
        context->CopyResource(staging.Get(), source);
        D3D11_MAPPED_SUBRESOURCE mapped {};
        if (FAILED(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped)))
            return false;
        std::vector<uint8_t> bytes(desc.ByteWidth);
        memcpy(bytes.data(), mapped.pData, bytes.size());
        context->Unmap(staging.Get(), 0);
        const bool ok = sha256_rgba(bytes, hex);
        if (ok && copy) *copy = std::move(bytes);
        return ok;
    }

    bool region_fits(unsigned textureWidth, unsigned textureHeight, unsigned width, unsigned height,
                     unsigned offsetX, unsigned offsetY)
    {
        return width != 0 && height != 0 && offsetX <= textureWidth && offsetY <= textureHeight &&
            width <= textureWidth - offsetX && height <= textureHeight - offsetY;
    }

    bool log_resource_contract(ID3D11DeviceContext* context, const char* path, const char* role,
                               ID3D11Resource* resource, bool required, bool checkRegion,
                               unsigned width, unsigned height, unsigned offsetX, unsigned offsetY)
    {
        auto& log = logger();
        if (!resource)
        {
            log.write("event=resource_contract path=%s role=%s resource=null status=%s",
                      path, role, required ? "error" : "absent_optional");
            return !required;
        }
        ComPtr<ID3D11Texture2D> texture;
        const HRESULT hr = resource->QueryInterface(IID_PPV_ARGS(&texture));
        if (FAILED(hr) || !context)
        {
            log.write("event=resource_contract path=%s role=%s resource=%p status=error hr=0x%08X context=%p",
                      path, role, static_cast<void*>(resource), static_cast<unsigned>(hr), static_cast<void*>(context));
            return false;
        }
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        ComPtr<ID3D11Device> contextDevice, resourceDevice;
        context->GetDevice(&contextDevice);
        resource->GetDevice(&resourceDevice);
        const bool sameDevice = contextDevice && resourceDevice && contextDevice.Get() == resourceDevice.Get();
        const bool fits = !checkRegion || region_fits(desc.Width, desc.Height, width, height, offsetX, offsetY);
        const bool valid = sameDevice && fits && context->GetType() == D3D11_DEVICE_CONTEXT_IMMEDIATE;
        log.write("event=resource_contract path=%s role=%s resource=%p context=%p device=%p resource_device=%p "
                  "size=%ux%u format=%u samples=%u quality=%u mips=%u layers=%u usage=%u bind=0x%X "
                  "cpu_access=0x%X misc=0x%X region_checked=%u region_fits=%u same_device=%u status=%s",
                  path, role, static_cast<void*>(resource), static_cast<void*>(context),
                  static_cast<void*>(contextDevice.Get()), static_cast<void*>(resourceDevice.Get()),
                  desc.Width, desc.Height, static_cast<unsigned>(desc.Format), desc.SampleDesc.Count,
                  desc.SampleDesc.Quality, desc.MipLevels, desc.ArraySize, static_cast<unsigned>(desc.Usage),
                  desc.BindFlags, desc.CPUAccessFlags, desc.MiscFlags, checkRegion ? 1u : 0u,
                  fits ? 1u : 0u, sameDevice ? 1u : 0u, valid ? "pass" : "error");
        return valid;
    }

    void log_contract_selftest()
    {
        static bool tested = false;
        if (tested)
            return;
        tested = true;
        const bool passed = region_fits(10, 8, 4, 3, 6, 5) &&
            !region_fits(10, 8, 5, 3, 6, 5) && !region_fits(10, 8, 4, 4, 6, 5) &&
            !region_fits(10, 8, 0, 3, 0, 0) && !region_fits(10, 8, 1, 1, ~0u, 0);
        logger().write("event=resource_contract_selftest status=%s cases=5", passed ? "pass" : "error");
    }

    float half_to_float(uint16_t value)
    {
        const unsigned sign = value >> 15;
        const unsigned exponent = (value >> 10) & 31;
        const unsigned fraction = value & 1023;
        float result;
        if (exponent == 31)
            result = fraction ? std::numeric_limits<float>::quiet_NaN() : std::numeric_limits<float>::infinity();
        else if (exponent == 0)
            result = std::ldexp(static_cast<float>(fraction), -24);
        else
            result = std::ldexp(static_cast<float>(1024 + fraction), static_cast<int>(exponent) - 25);
        return sign ? -result : result;
    }

    struct ColorStats
    {
        uint64_t count = 0, nonfinite = 0, nonzero = 0, sentinel = 0, sentinelRgb = 0;
        float minimum[4] = { INFINITY, INFINITY, INFINITY, INFINITY };
        float maximum[4] = { -INFINITY, -INFINITY, -INFINITY, -INFINITY };
    };

    constexpr uint8_t ldrSentinel[] = { 17, 83, 147, 23 };

    bool sample_color(ID3D11DeviceContext* context, ID3D11Resource* resource,
                      unsigned width, unsigned height, unsigned offsetX, unsigned offsetY,
                      const char* label, ColorStats& stats, std::vector<uint8_t>* raw = nullptr, bool logSuccess = true)
    {
        auto& log = logger();
        ComPtr<ID3D11Texture2D> texture;
        HRESULT hr = resource ? resource->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
        if (FAILED(hr) || !context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
        {
            log.write("event=color_readback_error label=%s stage=resource_or_context hr=0x%08X",
                      label, static_cast<unsigned>(hr));
            return false;
        }
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        ComPtr<ID3D11Device> device, owner;
        context->GetDevice(&device);
        texture->GetDevice(&owner);
        if (!device || owner.Get() != device.Get() ||
            (desc.Format != DXGI_FORMAT_R32G32B32A32_FLOAT && desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT && desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM &&
             desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM_SRGB &&
             desc.Format != DXGI_FORMAT_R16G16B16A16_SNORM) ||
            desc.SampleDesc.Count != 1 || desc.ArraySize != 1 || desc.MipLevels != 1 ||
            !region_fits(desc.Width, desc.Height, width, height, offsetX, offsetY))
        {
            log.write("event=color_readback_error label=%s stage=unsupported_desc format=%u size=%ux%u "
                      "samples=%u mips=%u array=%u region=%u,%u,%u,%u same_device=%u",
                      label, static_cast<unsigned>(desc.Format), desc.Width, desc.Height, desc.SampleDesc.Count,
                      desc.MipLevels, desc.ArraySize, offsetX, offsetY, width, height, owner.Get() == device.Get());
            return false;
        }
        desc.Usage = D3D11_USAGE_STAGING;
        desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        desc.MiscFlags = 0;
        ComPtr<ID3D11Texture2D> staging;
        hr = device->CreateTexture2D(&desc, nullptr, &staging);
        if (FAILED(hr))
        {
            log.write("event=color_readback_error label=%s stage=create_staging hr=0x%08X", label, static_cast<unsigned>(hr));
            return false;
        }
        context->CopyResource(staging.Get(), texture.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr))
        {
            log.write("event=color_readback_error label=%s stage=map hr=0x%08X", label, static_cast<unsigned>(hr));
            return false;
        }
        const bool rgba8 = desc.Format == DXGI_FORMAT_R8G8B8A8_UNORM || desc.Format == DXGI_FORMAT_R8G8B8A8_UNORM_SRGB;
        const size_t pixelBytes = rgba8 ? 4 : (desc.Format == DXGI_FORMAT_R32G32B32A32_FLOAT ? 16 : 8);
        if (raw)
            raw->resize(static_cast<size_t>(width) * height * pixelBytes);
        for (unsigned y = offsetY; y < offsetY + height; ++y)
            for (unsigned x = offsetX; x < offsetX + width; ++x)
            {
                float values[4];
                const auto* row = static_cast<const uint8_t*>(mapped.pData) + y * mapped.RowPitch;
                if (raw)
                    memcpy(raw->data() + (static_cast<size_t>(y - offsetY) * width + x - offsetX) * pixelBytes,
                           row + static_cast<size_t>(x) * pixelBytes, pixelBytes);
                if (rgba8)
                {
                    const auto* bits = row + x * 4;
                    if (memcmp(bits, ldrSentinel, sizeof(ldrSentinel)) == 0)
                        ++stats.sentinel;
                    if (memcmp(bits, ldrSentinel, 3) == 0)
                        ++stats.sentinelRgb;
                    for (unsigned c = 0; c < 4; ++c)
                        values[c] = static_cast<float>(bits[c]) / 255.f;
                }
                else if (desc.Format == DXGI_FORMAT_R32G32B32A32_FLOAT)
                {
                    memcpy(values, row + static_cast<size_t>(x) * sizeof(values), sizeof(values));
                }
                else if (desc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT)
                {
                    uint16_t bits[4];
                    memcpy(bits, row + x * sizeof(bits), sizeof(bits));
                    if (bits[0] == 0xd000 && bits[1] == 0xd000 && bits[2] == 0xd000 && bits[3] == 0xd000)
                        ++stats.sentinel;
                    if (bits[0] == 0xd000 && bits[1] == 0xd000 && bits[2] == 0xd000)
                        ++stats.sentinelRgb;
                    for (unsigned c = 0; c < 4; ++c)
                        values[c] = half_to_float(bits[c]);
                }
                else
                {
                    int16_t valuesSnorm[4];
                    memcpy(valuesSnorm, row + static_cast<size_t>(x) * sizeof(valuesSnorm), sizeof(valuesSnorm));
                    for (unsigned c = 0; c < 4; ++c)
                        values[c] = (std::max)(-1.f, static_cast<float>(valuesSnorm[c]) / 32767.f);
                }
                bool finite = true, nonzero = false;
                for (unsigned c = 0; c < 4; ++c)
                {
                    const float value = values[c];
                    if (!std::isfinite(value))
                        finite = false;
                    else
                    {
                        stats.minimum[c] = (std::min)(stats.minimum[c], value);
                        stats.maximum[c] = (std::max)(stats.maximum[c], value);
                        nonzero = nonzero || (c < 3 && value != 0.f);
                    }
                }
                ++stats.count;
                if (!finite) ++stats.nonfinite;
                if (nonzero) ++stats.nonzero;
            }
        context->Unmap(staging.Get(), 0);
        if (logSuccess) log.write("event=color_readback label=%s resource=%p region=%u,%u,%u,%u pixels=%llu nonfinite=%llu nonzero=%llu "
                  "min=%.8g,%.8g,%.8g,%.8g max=%.8g,%.8g,%.8g,%.8g",
                  label, static_cast<void*>(resource), offsetX, offsetY, width, height,
                  static_cast<unsigned long long>(stats.count), static_cast<unsigned long long>(stats.nonfinite),
                  static_cast<unsigned long long>(stats.nonzero), stats.minimum[0], stats.minimum[1],
                  stats.minimum[2], stats.minimum[3], stats.maximum[0], stats.maximum[1], stats.maximum[2], stats.maximum[3]);
        return true;
    }

    bool synthetic_color_test(ID3D11DeviceContext* context, DXGI_FORMAT format)
    {
        uint16_t pixels[4][4][4] {};
        uint8_t ldrPixels[4][4][4] {};
        for (unsigned y = 0; y < 4; ++y)
            for (unsigned x = 0; x < 4; ++x)
            {
                pixels[y][x][0] = 0x4900; // 10 outside the selected region
                ldrPixels[y][x][0] = 255;
                if (x >= 1 && x < 3 && y >= 1 && y < 3)
                {
                    pixels[y][x][0] = 0x3400; // 0.25
                    pixels[y][x][1] = 0x3800; // 0.5
                    pixels[y][x][2] = 0x3c00; // 1
                    pixels[y][x][3] = 0x4000; // 2
                    memcpy(ldrPixels[y][x], ldrSentinel, sizeof(ldrSentinel));
                }
            }
        memcpy(ldrPixels[0][0], ldrSentinel, sizeof(ldrSentinel));
        ldrPixels[0][0][3] = 0;
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 4; desc.Height = 4; desc.MipLevels = 1; desc.ArraySize = 1;
        desc.Format = format;
        desc.SampleDesc.Count = 1; desc.Usage = D3D11_USAGE_DEFAULT;
        D3D11_SUBRESOURCE_DATA data {};
        const bool ldr = format == DXGI_FORMAT_R8G8B8A8_UNORM;
        data.pSysMem = ldr ? static_cast<const void*>(ldrPixels) : static_cast<const void*>(pixels);
        data.SysMemPitch = ldr ? sizeof(ldrPixels[0]) : sizeof(pixels[0]);
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        ComPtr<ID3D11Texture2D> texture;
        const HRESULT hr = device->CreateTexture2D(&desc, &data, &texture);
        if (FAILED(hr))
        {
            logger().write("event=color_selftest status=error stage=create hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        ColorStats stats;
        const bool read = sample_color(context, texture.Get(), 2, 2, 1, 1, "synthetic", stats);
        const float expected[] = { 0.25f, 0.5f, 1.f, 2.f };
        bool passed = read && stats.count == 4 && stats.nonfinite == 0 && stats.nonzero == 4;
        for (unsigned c = 0; c < 4; ++c)
        {
            const float value = ldr ? static_cast<float>(ldrSentinel[c]) / 255.f : expected[c];
            passed = passed && stats.minimum[c] == value && stats.maximum[c] == value;
        }
        passed = passed && stats.sentinel == (ldr ? 4u : 0u) && stats.sentinelRgb == (ldr ? 4u : 0u);
        if (ldr)
        {
            ColorStats differentAlpha;
            passed = passed && sample_color(context, texture.Get(), 1, 1, 0, 0, "synthetic_alpha_control", differentAlpha) &&
                differentAlpha.sentinel == 0 && differentAlpha.sentinelRgb == 1;
            logger().write("event=ldr_color_selftest status=%s region=1,1,2,2 rgba=17,83,147,23 sentinel=4",
                           passed ? "pass" : "error");
        }
        else
            logger().write("event=color_selftest status=%s region=1,1,2,2 expected=0.25,0.5,1,2", passed ? "pass" : "error");
        return passed;
    }

    bool gbuffer_content_enabled()
    {
        static const int setting = [] {
            wchar_t value[8] {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_GBUFFER_CONTENT_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
                return 0;
            if (size == 1 && value[0] == L'1')
                return 1;
            logger().write("event=gbuffer_content_error stage=config error=expected_1");
            return -1;
        }();
        return setting == 1;
    }

    struct GBufferContentStats
    {
        uint64_t geometry = 0, invalidOpacity = 0, invalidNormal = 0, invalidRoughness = 0;
        uint64_t diffuseNonzero = 0, specularNonzero = 0, invalidSpecularFlag = 0, emissive = 0;
    };

    GBufferContentStats analyze_gbuffer_content(const uint8_t* diffuse, const uint8_t* specular,
                                                 const uint8_t* normals, size_t count)
    {
        GBufferContentStats stats;
        for (size_t i = 0; i < count; ++i)
        {
            const uint8_t* d = diffuse + i * 4;
            const uint8_t* s = specular + i * 4;
            if (d[3] == 0)
                continue;
            ++stats.geometry;
            if (d[3] < 128) ++stats.invalidOpacity;
            if (d[0] || d[1] || d[2]) ++stats.diffuseNonzero;
            if (s[0] || s[1] || s[2]) ++stats.specularNonzero;
            if (s[3] != 0 && s[3] != 255) ++stats.invalidSpecularFlag;
            if (s[3] == 255) ++stats.emissive;
            int16_t n[4];
            memcpy(n, normals + i * sizeof(n), sizeof(n));
            const float nx = (std::max)(-1.f, n[0] / 32767.f);
            const float ny = (std::max)(-1.f, n[1] / 32767.f);
            const float nz = (std::max)(-1.f, n[2] / 32767.f);
            if (std::abs(std::sqrt(nx * nx + ny * ny + nz * nz) - 1.f) > 0.01f) ++stats.invalidNormal;
            if (n[3] < 0) ++stats.invalidRoughness;
        }
        return stats;
    }

    bool gbuffer_content_selftest(ID3D11DeviceContext* context)
    {
        const uint8_t rgba[4][4][4] = {
            {}, { {}, { 32, 64, 128, 255 }, { 32, 64, 128, 255 }, {} },
            { {}, { 32, 64, 128, 255 }, { 32, 64, 128, 255 }, {} }, {}
        };
        int16_t snorm[4][4][4] {};
        for (unsigned y = 1; y < 3; ++y)
            for (unsigned x = 1; x < 3; ++x)
            {
                snorm[y][x][0] = 32767;
                snorm[y][x][1] = -32768;
                snorm[y][x][2] = 0;
                snorm[y][x][3] = 16384;
            }
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        if (!device)
        {
            logger().write("event=gbuffer_content_error stage=selftest_device");
            return false;
        }
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 4; desc.Height = 4; desc.MipLevels = 1; desc.ArraySize = 1;
        desc.SampleDesc.Count = 1; desc.Usage = D3D11_USAGE_DEFAULT;
        D3D11_SUBRESOURCE_DATA data {};
        ComPtr<ID3D11Texture2D> texture;
        desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM_SRGB;
        data.pSysMem = rgba; data.SysMemPitch = sizeof(rgba[0]);
        HRESULT hr = device->CreateTexture2D(&desc, &data, &texture);
        if (FAILED(hr))
        {
            logger().write("event=gbuffer_content_error stage=selftest_srgb_create hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        ColorStats colors;
        std::vector<uint8_t> raw;
        bool passed = sample_color(context, texture.Get(), 2, 2, 1, 1, "gbuffer_srgb_selftest", colors, &raw) &&
            colors.count == 4 && raw.size() == 16 &&
            colors.minimum[0] == 32.f / 255.f && colors.maximum[2] == 128.f / 255.f &&
            colors.minimum[3] == 1.f && raw[0] == 32 && raw[1] == 64 && raw[2] == 128 && raw[3] == 255;
        texture.Reset();
        desc.Format = DXGI_FORMAT_R16G16B16A16_SNORM;
        data.pSysMem = snorm; data.SysMemPitch = sizeof(snorm[0]);
        hr = device->CreateTexture2D(&desc, &data, &texture);
        if (FAILED(hr))
        {
            logger().write("event=gbuffer_content_error stage=selftest_snorm_create hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        ColorStats normals;
        raw.clear();
        passed = sample_color(context, texture.Get(), 2, 2, 1, 1, "gbuffer_snorm_selftest", normals, &raw) &&
            passed && normals.count == 4 && raw.size() == 32 &&
            normals.minimum[0] == 1.f && normals.maximum[1] == -1.f && normals.maximum[2] == 0.f &&
            std::abs(normals.minimum[3] - 16384.f / 32767.f) < 1e-6f;
        const uint8_t testDiffuse[3][4] = { { 1, 0, 0, 255 }, { 1, 0, 0, 127 }, { 0, 0, 0, 0 } };
        const uint8_t testSpecular[3][4] = { { 1, 0, 0, 255 }, { 1, 0, 0, 10 }, { 0, 0, 0, 0 } };
        const int16_t testNormals[3][4] = { { 32767, 0, 0, 16384 }, { 0, 0, 0, -1 }, { 0, 0, 0, 0 } };
        const auto controls = analyze_gbuffer_content(&testDiffuse[0][0], &testSpecular[0][0],
            reinterpret_cast<const uint8_t*>(testNormals), 3);
        passed = passed && controls.geometry == 2 && controls.diffuseNonzero == 2 && controls.specularNonzero == 2 &&
            controls.emissive == 1 && controls.invalidOpacity == 1 && controls.invalidNormal == 1 &&
            controls.invalidRoughness == 1 && controls.invalidSpecularFlag == 1;
        logger().write("event=gbuffer_content_selftest status=%s formats=srgb8,snorm16 region=1,1,2,2 negative_controls=4",
                       passed ? "pass" : "error");
        return passed;
    }

    void verify_gbuffer_content(ID3D11DeviceContext* context, ID3D11Resource* diffuse, ID3D11Resource* specular,
                                ID3D11Resource* normals, unsigned width, unsigned height, unsigned x, unsigned y)
    {
        if (!gbuffer_content_enabled() || logger().frame != 120)
            return;
        if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE || !gbuffer_content_selftest(context))
        {
            logger().write("event=gbuffer_content_error stage=context_or_selftest");
            return;
        }
        const auto format_is = [](ID3D11Resource* resource, DXGI_FORMAT format) {
            ComPtr<ID3D11Texture2D> texture;
            if (!resource || FAILED(resource->QueryInterface(IID_PPV_ARGS(&texture))))
                return false;
            D3D11_TEXTURE2D_DESC desc {};
            texture->GetDesc(&desc);
            return desc.Format == format;
        };
        if (!format_is(diffuse, DXGI_FORMAT_R8G8B8A8_UNORM_SRGB) ||
            !format_is(specular, DXGI_FORMAT_R8G8B8A8_UNORM_SRGB) ||
            !format_is(normals, DXGI_FORMAT_R16G16B16A16_SNORM))
        {
            logger().write("event=gbuffer_content_error stage=unexpected_format");
            return;
        }
        ColorStats diffuseStats, specularStats, normalStats;
        std::vector<uint8_t> diffuseRaw, specularRaw, normalRaw;
        if (!sample_color(context, diffuse, width, height, x, y, "gbuffer_diffuse", diffuseStats, &diffuseRaw) ||
            !sample_color(context, specular, width, height, x, y, "gbuffer_specular", specularStats, &specularRaw) ||
            !sample_color(context, normals, width, height, x, y, "gbuffer_normals", normalStats, &normalRaw))
        {
            logger().write("event=gbuffer_content_error stage=readback");
            return;
        }
        const auto stats = analyze_gbuffer_content(diffuseRaw.data(), specularRaw.data(), normalRaw.data(),
                                                   static_cast<size_t>(width) * height);
        const bool passed = stats.geometry >= 1024 && stats.diffuseNonzero != 0 && stats.specularNonzero != 0 &&
            stats.invalidOpacity == 0 && stats.invalidNormal == 0 &&
            stats.invalidRoughness == 0 && stats.invalidSpecularFlag == 0;
        logger().write("event=gbuffer_content_result status=%s pixels=%llu geometry=%llu diffuse_nonzero=%llu "
                       "specular_or_emissive_nonzero=%llu emissive=%llu invalid_opacity=%llu invalid_normal=%llu "
                       "invalid_roughness=%llu invalid_specular_flag=%llu normal_tolerance=0.01",
                       passed ? "pass" : "error", static_cast<unsigned long long>(diffuseStats.count),
                       static_cast<unsigned long long>(stats.geometry), static_cast<unsigned long long>(stats.diffuseNonzero),
                       static_cast<unsigned long long>(stats.specularNonzero), static_cast<unsigned long long>(stats.emissive),
                       static_cast<unsigned long long>(stats.invalidOpacity), static_cast<unsigned long long>(stats.invalidNormal),
                       static_cast<unsigned long long>(stats.invalidRoughness), static_cast<unsigned long long>(stats.invalidSpecularFlag));
    }

    bool sample_exposure(ID3D11DeviceContext* context, ID3D11Resource* resource, const char* label, float& value)
    {
        auto& log = logger();
        ComPtr<ID3D11Texture2D> texture;
        const HRESULT query = resource ? resource->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
        if (FAILED(query) || !context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
        {
            log.write("event=exposure_readback_error label=%s stage=resource_or_context hr=0x%08X",
                      label, static_cast<unsigned>(query));
            return false;
        }
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        ComPtr<ID3D11Device> device, owner;
        context->GetDevice(&device);
        texture->GetDevice(&owner);
        if (!device || owner.Get() != device.Get() || desc.Format != DXGI_FORMAT_R16_FLOAT ||
            desc.Width != 1 || desc.Height != 1 || desc.SampleDesc.Count != 1 ||
            desc.ArraySize != 1 || desc.MipLevels != 1)
        {
            log.write("event=exposure_readback_error label=%s stage=unsupported_desc format=%u size=%ux%u "
                      "samples=%u mips=%u array=%u same_device=%u",
                      label, static_cast<unsigned>(desc.Format), desc.Width, desc.Height, desc.SampleDesc.Count,
                      desc.MipLevels, desc.ArraySize, owner.Get() == device.Get());
            return false;
        }
        desc.Usage = D3D11_USAGE_STAGING;
        desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        desc.MiscFlags = 0;
        ComPtr<ID3D11Texture2D> staging;
        HRESULT hr = device->CreateTexture2D(&desc, nullptr, &staging);
        if (FAILED(hr))
        {
            log.write("event=exposure_readback_error label=%s stage=create_staging hr=0x%08X", label, static_cast<unsigned>(hr));
            return false;
        }
        context->CopyResource(staging.Get(), texture.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr))
        {
            log.write("event=exposure_readback_error label=%s stage=map hr=0x%08X", label, static_cast<unsigned>(hr));
            return false;
        }
        uint16_t bits;
        memcpy(&bits, mapped.pData, sizeof(bits));
        context->Unmap(staging.Get(), 0);
        value = half_to_float(bits);
        log.write("event=exposure_readback label=%s resource=%p bits=0x%04X value=%.8g finite=%u",
                  label, static_cast<void*>(resource), static_cast<unsigned>(bits), value, std::isfinite(value) ? 1u : 0u);
        return true;
    }

    bool synthetic_exposure_test(ID3D11DeviceContext* context)
    {
        const uint16_t expectedBits = 0x3800;
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 1; desc.Height = 1; desc.MipLevels = 1; desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_R16_FLOAT; desc.SampleDesc.Count = 1; desc.Usage = D3D11_USAGE_DEFAULT;
        D3D11_SUBRESOURCE_DATA data {};
        data.pSysMem = &expectedBits; data.SysMemPitch = sizeof(expectedBits);
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        ComPtr<ID3D11Texture2D> texture;
        const HRESULT hr = device->CreateTexture2D(&desc, &data, &texture);
        if (FAILED(hr))
        {
            logger().write("event=exposure_selftest status=error stage=create hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        float value = 0.f;
        const bool passed = sample_exposure(context, texture.Get(), "synthetic", value) && value == 0.5f;
        logger().write("event=exposure_selftest status=%s expected=0.5", passed ? "pass" : "error");
        return passed;
    }

    bool readback_enabled()
    {
        static const bool result = [] {
            wchar_t value[8] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_READBACK", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
                return false;
            if (size != 1 || value[0] != L'1')
            {
                donut::log::error("Temporal diagnostics: OPTISCALER_DEMO_READBACK must be 1");
                return false;
            }
            return true;
        }();
        return result;
    }

    struct Stats
    {
        unsigned count = 0, nonfinite = 0, nonzero = 0;
        uint64_t sampleHash = 14695981039346656037ull;
        float x[256] {}, y[256] {};
        uint8_t stencil[256] {};
        float minX = std::numeric_limits<float>::infinity();
        float maxX = -std::numeric_limits<float>::infinity();
        float minY = std::numeric_limits<float>::infinity();
        float maxY = -std::numeric_limits<float>::infinity();
    };

    bool sample_texture(ID3D11DeviceContext* context, ID3D11Resource* resource, bool depth,
                        unsigned width, unsigned height, unsigned offsetX, unsigned offsetY,
                        const char* label, Stats& stats, std::vector<uint8_t>* raw = nullptr)
    {
        auto& log = logger();
        if (stats.count != 0)
        {
            log.write("event=readback_error label=%s stage=stats_not_empty count=%u", label, stats.count);
            return false;
        }
        ComPtr<ID3D11Texture2D> texture;
        HRESULT hr = resource ? resource->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
        if (FAILED(hr))
        {
            log.write("event=readback_error label=%s stage=query_texture hr=0x%08X", label, static_cast<unsigned>(hr));
            return false;
        }
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        const bool validFormat = depth ? desc.Format == DXGI_FORMAT_R24G8_TYPELESS
                                       : desc.Format == DXGI_FORMAT_R16G16_FLOAT;
        if (!validFormat || desc.SampleDesc.Count != 1 || desc.ArraySize != 1 || desc.MipLevels != 1 ||
            width == 0 || height == 0 || offsetX > desc.Width || width > desc.Width - offsetX ||
            offsetY > desc.Height || height > desc.Height - offsetY)
        {
            log.write("event=readback_error label=%s stage=unsupported_desc format=%u size=%ux%u samples=%u "
                      "mips=%u array=%u region=%u,%u,%u,%u", label, static_cast<unsigned>(desc.Format),
                      desc.Width, desc.Height, desc.SampleDesc.Count, desc.MipLevels, desc.ArraySize,
                      offsetX, offsetY, width, height);
            return false;
        }
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        desc.Usage = D3D11_USAGE_STAGING;
        desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        desc.MiscFlags = 0;
        ComPtr<ID3D11Texture2D> staging;
        hr = device->CreateTexture2D(&desc, nullptr, &staging);
        if (FAILED(hr))
        {
            log.write("event=readback_error label=%s stage=create_staging hr=0x%08X", label, static_cast<unsigned>(hr));
            return false;
        }
        context->CopyResource(staging.Get(), texture.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr))
        {
            log.write("event=readback_error label=%s stage=map hr=0x%08X", label, static_cast<unsigned>(hr));
            return false;
        }
        if (raw)
        {
            raw->resize(static_cast<size_t>(width) * height * 4);
            for (unsigned row = 0; row < height; ++row)
                memcpy(raw->data() + static_cast<size_t>(row) * width * 4,
                       static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(row + offsetY) * mapped.RowPitch + offsetX * 4,
                       static_cast<size_t>(width) * 4);
        }
        uint64_t fullHash = 14695981039346656037ull;
        uint64_t id0Pixels = 0, id1Pixels = 0, ambiguousPixels = 0;
        for (unsigned y = offsetY; y < offsetY + height; ++y)
            for (unsigned x = offsetX; x < offsetX + width; ++x)
            {
                uint32_t bits;
                memcpy(&bits, static_cast<const uint8_t*>(mapped.pData) + y * mapped.RowPitch + x * 4, sizeof(bits));
                fullHash ^= depth ? bits & 0x00ffffffu : bits;
                fullHash *= 1099511628211ull;
                if (depth)
                {
                    switch ((bits >> 24) & 6u)
                    {
                    case 2: ++id0Pixels; break;
                    case 4: ++id1Pixels; break;
                    case 6: ++ambiguousPixels; break;
                    }
                }
            }
        const unsigned gridX = (std::min)(width, 16u), gridY = (std::min)(height, 16u);
        for (unsigned y = 0; y < gridY; ++y)
            for (unsigned x = 0; x < gridX; ++x)
            {
                const unsigned px = offsetX + static_cast<unsigned>((static_cast<uint64_t>(2 * x + 1) * width) / (2 * gridX));
                const unsigned py = offsetY + static_cast<unsigned>((static_cast<uint64_t>(2 * y + 1) * height) / (2 * gridY));
                const auto* data = static_cast<const uint8_t*>(mapped.pData) + py * mapped.RowPitch + px * 4;
                uint32_t bits;
                memcpy(&bits, data, sizeof(bits));
                stats.sampleHash ^= depth ? bits & 0x00ffffffu : bits;
                stats.sampleHash *= 1099511628211ull;
                const float vx = depth ? static_cast<float>(bits & 0x00ffffffu) / 16777215.f
                                       : half_to_float(static_cast<uint16_t>(bits));
                const float vy = depth ? 0.f : half_to_float(static_cast<uint16_t>(bits >> 16));
                stats.x[stats.count] = vx;
                stats.y[stats.count] = vy;
                stats.stencil[stats.count] = depth ? static_cast<uint8_t>(bits >> 24) : 0;
                ++stats.count;
                if (!std::isfinite(vx) || !std::isfinite(vy))
                {
                    ++stats.nonfinite;
                    continue;
                }
                stats.minX = (std::min)(stats.minX, vx);
                stats.maxX = (std::max)(stats.maxX, vx);
                stats.minY = (std::min)(stats.minY, vy);
                stats.maxY = (std::max)(stats.maxY, vy);
                if (!depth && (vx != 0.f || vy != 0.f))
                    ++stats.nonzero;
            }
        context->Unmap(staging.Get(), 0);
        log.write("event=readback label=%s resource=%p region=%u,%u,%u,%u samples=%u nonfinite=%u nonzero=%u "
                  "min_x=%.8g max_x=%.8g min_y=%.8g max_y=%.8g sample_hash=%016llX full_hash=%016llX "
                  "id0_pixels=%llu id1_pixels=%llu ambiguous_pixels=%llu", label, static_cast<void*>(resource),
                  offsetX, offsetY, width, height, stats.count, stats.nonfinite, stats.nonzero,
                  stats.minX, stats.maxX, stats.minY, stats.maxY, static_cast<unsigned long long>(stats.sampleHash),
                  static_cast<unsigned long long>(fullHash), static_cast<unsigned long long>(id0Pixels),
                  static_cast<unsigned long long>(id1Pixels), static_cast<unsigned long long>(ambiguousPixels));
        return true;
    }

    bool synthetic_readback_test(ID3D11DeviceContext* context)
    {
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        uint32_t pixels[16 * 16];
        std::fill(std::begin(pixels), std::end(pixels), 0x4000bc00u);
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 16;
        desc.Height = 16;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_R16G16_FLOAT;
        desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_DEFAULT;
        D3D11_SUBRESOURCE_DATA data {};
        data.pSysMem = pixels;
        data.SysMemPitch = 16 * sizeof(uint32_t);
        ComPtr<ID3D11Texture2D> motion;
        HRESULT hr = device->CreateTexture2D(&desc, &data, &motion);
        if (FAILED(hr))
        {
            logger().write("event=readback_selftest status=error stage=create_motion hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        desc.Format = DXGI_FORMAT_R24G8_TYPELESS;
        desc.BindFlags = D3D11_BIND_DEPTH_STENCIL;
        ComPtr<ID3D11Texture2D> depth;
        hr = device->CreateTexture2D(&desc, nullptr, &depth);
        if (FAILED(hr))
        {
            logger().write("event=readback_selftest status=error stage=create_depth hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        D3D11_DEPTH_STENCIL_VIEW_DESC viewDesc {};
        viewDesc.Format = DXGI_FORMAT_D24_UNORM_S8_UINT;
        viewDesc.ViewDimension = D3D11_DSV_DIMENSION_TEXTURE2D;
        ComPtr<ID3D11DepthStencilView> view;
        hr = device->CreateDepthStencilView(depth.Get(), &viewDesc, &view);
        if (FAILED(hr))
        {
            logger().write("event=readback_selftest status=error stage=create_dsv hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        context->ClearDepthStencilView(view.Get(), D3D11_CLEAR_DEPTH | D3D11_CLEAR_STENCIL, 0.25f, 73);
        Stats mv, z;
        const bool motionOk = sample_texture(context, motion.Get(), false, 16, 16, 0, 0, "synthetic_motion", mv);
        const bool depthOk = sample_texture(context, depth.Get(), true, 16, 16, 0, 0, "synthetic_depth", z);
        const bool pass = motionOk && depthOk && mv.count == 256 && z.count == 256 &&
            mv.nonfinite == 0 && z.nonfinite == 0 && mv.minX == -1.f && mv.maxX == -1.f &&
            mv.minY == 2.f && mv.maxY == 2.f && std::abs(z.minX - 0.25f) < 0.000001f &&
            std::abs(z.maxX - 0.25f) < 0.000001f &&
            std::all_of(std::begin(z.stencil), std::end(z.stencil), [](uint8_t v) { return v == 73; });
        logger().write("event=readback_selftest status=%s expected_motion=-1,2 expected_depth=0.25 stencil=73",
                       pass ? "pass" : "fail");
        return pass;
    }
}

bool enabled(nvrhi::IDevice* device)
{
    return device != nullptr && device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11 && logger().active;
}

void log_frame_pacing(unsigned limit, int64_t intervalNs)
{
    logger().write("event=frame_pacing limit=%u interval_ns=%lld", limit, static_cast<long long>(intervalNs));
}

// E1.2 (A1): DemoMain reports that DLSS was requested but unavailable and the demo fell back to temporal AA.
// V2 fails any case that contains this line.
void log_aa_fallback(const char* from, const char* to)
{
    logger().write("event=aa_fallback from=%s to=%s status=error", from, to);
}

void log_resize_request(unsigned step, int width, int height)
{
    logger().write("event=resize_request step=%u size=%dx%d", step, width, height);
}

void log_scene_instance(const char* name, unsigned index, float x, float y, float z,
                        float sizeX, float sizeY, float sizeZ)
{
    logger().write("event=scene_instance index=%u name=%s center=%.4f,%.4f,%.4f size=%.4f,%.4f,%.4f",
                   index, name, x, y, z, sizeX, sizeY, sizeZ);
}

void begin_frame(nvrhi::IDevice* device, uint64_t frame, const char* mode, int width, int height,
                 int displayWidth, int displayHeight, int offsetX, int offsetY,
                 float jitterX, float jitterY, bool previousValid, bool diagnosticCameraMotion,
                 const char* quality, int timedCycleStep, int64_t timedCycleElapsedMs,
                 bool diagnosticReset, bool diagnosticCut, bool diagnosticRecovery,
                 int64_t frameStartIntervalNs, float animationDeltaSeconds)
{
    if (!enabled(device))
        return;
    auto& log = logger();
    if (!log.active)
        return;
    log.frame = frame;
    if (frame == 120)
    {
        wchar_t value[8] {};
        const DWORD length = GetEnvironmentVariableW(L"OPTISCALER_DEMO_IDENTITY_SELFTEST", value, 8);
        if (length != 0 || GetLastError() != ERROR_ENVVAR_NOT_FOUND)
        {
            if (length != 1 || value[0] != L'1')
                log.write("event=identity_selftest status=error stage=config");
            else
            {
                ID3D11Device* nativeDevice = device->getNativeObject(nvrhi::ObjectTypes::D3D11_Device);
                const auto result = run_identity_selftest(nativeDevice);
                log.write("event=identity_selftest status=%s cases=%u pixels=%llu mismatches=%llu hr=0x%08lX",
                          result.error == 0 && result.cases == 14 && result.pixels == 106496 &&
                              result.mismatches == 0 ? "pass" : "error",
                          result.cases, static_cast<unsigned long long>(result.pixels),
                          static_cast<unsigned long long>(result.mismatches), result.error);
            }
        }
    }
    const bool modeChanged = strcmp(log.lastMode, mode) != 0 || strcmp(log.lastQuality, quality) != 0;
    const bool previousValidityChanged = static_cast<int>(previousValid) != log.lastPreviousValid;
    const bool sizeChanged = width != log.lastWidth || height != log.lastHeight ||
        displayWidth != log.lastDisplayWidth || displayHeight != log.lastDisplayHeight;
    log.sampled = modeChanged || sizeChanged || previousValidityChanged ||
                  diagnosticReset || diagnosticRecovery ||
                  timedCycleStep != log.lastTimedCycleStep || frame <= 5 || frame % 120 == 0 ||
                  (scene_jitter_setting() != 0 && (frame <= 64 ||
                     (frame >= 120 && frame <= (scene_jitter_setting() == 2 ? 183 : 123)))) ||
                  (frame >= 120 && frame <= 128 && strcmp(mode, "DLSS") == 0 && gpu_pipeline_setting() == 1);
    if (!log.sampled)
        return;
    strcpy_s(log.lastMode, mode);
    strcpy_s(log.lastQuality, quality);
    log.lastTimedCycleStep = timedCycleStep;
    log.lastWidth = width;
    log.lastHeight = height;
    log.lastDisplayWidth = displayWidth;
    log.lastDisplayHeight = displayHeight;
    log.lastPreviousValid = previousValid ? 1 : 0;
    log.write("event=frame mode=%s quality_setting=%s cycle_step=%d cycle_elapsed_ms=%lld render=%dx%d display=%dx%d offset=%d,%d jitter=%.6f,%.6f previous_valid=%u diagnostic_camera=%u diagnostic_reset=%u diagnostic_cut=%u diagnostic_recovery=%u",
              mode, quality, timedCycleStep, static_cast<long long>(timedCycleElapsedMs), width, height,
              displayWidth, displayHeight, offsetX, offsetY, jitterX, jitterY, previousValid ? 1u : 0u,
              diagnosticCameraMotion ? 1u : 0u, diagnosticReset ? 1u : 0u, diagnosticCut ? 1u : 0u,
              diagnosticRecovery ? 1u : 0u);
    log.write("event=frame_timing frame_start_interval_ns=%lld animation_delta_seconds=%.9f",
              static_cast<long long>(frameStartIntervalNs), animationDeltaSeconds);
    if (width <= 0 || height <= 0 || displayWidth <= 0 || displayHeight <= 0 ||
        offsetX < 0 || offsetY < 0 || !std::isfinite(jitterX) || !std::isfinite(jitterY) ||
        frameStartIntervalNs < 0 || !std::isfinite(animationDeltaSeconds) || animationDeltaSeconds < 0.f)
        log.write("event=temporal_parameter_error path=frame error=invalid_dimensions_jitter_or_timing");
}

void clear_stencil(nvrhi::IDevice* device, nvrhi::ITexture* depth)
{
    auto& log = logger();
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    ComPtr<ID3D11Texture2D> texture;
    ID3D11Resource* resource = native(depth);
    HRESULT hr = resource ? resource->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
    D3D11_TEXTURE2D_DESC desc {};
    if (SUCCEEDED(hr))
        texture->GetDesc(&desc);
    if (FAILED(hr) || !context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE ||
        desc.Format != DXGI_FORMAT_R24G8_TYPELESS || desc.SampleDesc.Count != 1 ||
        desc.MipLevels != 1 || desc.ArraySize != 1)
    {
        log.write("event=stencil_clear_error stage=validate hr=0x%08X format=%u", static_cast<unsigned>(hr),
                  static_cast<unsigned>(desc.Format));
        return;
    }
    ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    D3D11_DEPTH_STENCIL_VIEW_DESC viewDesc {};
    viewDesc.Format = DXGI_FORMAT_D24_UNORM_S8_UINT;
    viewDesc.ViewDimension = D3D11_DSV_DIMENSION_TEXTURE2D;
    ComPtr<ID3D11DepthStencilView> depthView;
    hr = nativeDevice->CreateDepthStencilView(texture.Get(), &viewDesc, &depthView);
    if (FAILED(hr))
    {
        log.write("event=stencil_clear_error stage=create_view hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    context->ClearDepthStencilView(depthView.Get(), D3D11_CLEAR_STENCIL, 1.f, 0);
    if (log.sampled)
        log.write("event=stencil_clear scope=diagnostic stencil=0 depth_preserved=1");
}

void log_gbuffer(nvrhi::IDevice* device, nvrhi::ITexture* diffuse, nvrhi::ITexture* specular,
                 nvrhi::ITexture* normals, nvrhi::ITexture* motion,
                 unsigned width, unsigned height, unsigned offsetX, unsigned offsetY)
{
    if (!logger().sampled)
        return;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    log_resource_contract(context, "gbuffer", "diffuse", native(diffuse), true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "gbuffer", "specular", native(specular), true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "gbuffer", "normals", native(normals), true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "gbuffer", "motion", native(motion), true, true, width, height, offsetX, offsetY);
    verify_gbuffer_content(context, native(diffuse), native(specular), native(normals), width, height, offsetX, offsetY);
}

uint8_t synthetic_mip_sentinel(unsigned level, unsigned channel)
{
    switch (channel)
    {
    case 0: return static_cast<uint8_t>(16 + level * 20);
    case 1: return static_cast<uint8_t>(240 - level * 20);
    case 2: return static_cast<uint8_t>(10 + level * 16);
    default: return 255;
    }
}

uint8_t basis_mip_sentinel(unsigned level, unsigned channel, unsigned low = 1)
{
    if (channel == 3) return 255;
    if (channel == 0) return level == low ? 255 : 0;
    if (channel == 1) return level == low + 1 ? 255 : 0;
    return level != low && level != low + 1 ? 255 : 0;
}

const char* verify_scene_sampling(ID3D11DeviceContext* context, ID3D11Texture2D* source,
                                  donut::engine::ShaderFactory* shaders, const char* name, bool synthetic = false, bool sweep = false,
                                  bool basis = false, bool fineSweep = false, bool microSweep = false,
                                  bool ulpSweep = false, unsigned basisLow = 1, bool warpBasis = false)
{
    if (!shaders) return "sampling_shader_factory";
    const auto blob = shaders->GetBytecode(donut::engine::ShaderLocation::FRAMEWORK, "passes/scene_sampling_cs.hlsl", "main");
    const void* code = nullptr;
    size_t codeSize = 0;
    if (!blob || !nvrhi::FindPermutationInBlob(blob->data(), blob->size(), nullptr, 0, &code, &codeSize))
        return "sampling_shader_bytecode";
    struct Mip { std::vector<uint8_t> pixels; unsigned width = 0, height = 0; };
    std::vector<Mip> mips(11);
    uint64_t sentinelBad = 0;
    for (unsigned level = 0; level < mips.size(); ++level)
    {
        const char* error = read_rgba_mip(context, source, level, mips[level].pixels, mips[level].width, mips[level].height);
        if (error) return error;
        if (synthetic)
            for (size_t i = 0; i < mips[level].pixels.size(); ++i)
                if (mips[level].pixels[i] != (basis ? basis_mip_sentinel(level, static_cast<unsigned>(i % 4), basisLow) :
                                              synthetic_mip_sentinel(level, static_cast<unsigned>(i % 4)))) ++sentinelBad;
    }
    struct Request { float u, v, lod, padding; };
    struct Sample
    {
        float linear[4], anisotropic[4], pointMip[4], anisotropic1[4], anisotropic4[4], anisotropic8[4];
        float gradientLinear[4], gradientAnisotropic[4], gradientElongated[4];
        float gradientIsotropicRotated[4], gradientX8[4], gradientY8[4];
        float gradientDiagonalPositive8[4], gradientDiagonalNegative8[4], gradientInfo[4];
        float gradientNudgeUp[4], gradientNudgeDown[4], gradientNudgeInfo[4];
        float aspectAxisHigh[4], aspectDiagonalHigh[4], aspectAxisOther[4], aspectDiagonalOther[4];
        float anisotropicClamp[4], anisotropicBias[4], linearBias[4], anisotropicLodClamp[4];
    };
    const unsigned count = ulpSweep ? 2 * 129 : (microSweep ? 2 * 257 : (fineSweep ? 7 * 33 : (sweep ? 33 : 240)));
    const float centers[] = { 1.3125f, 1.34375f, 1.375f, 1.46875f, 1.53125f, 1.65625f, 1.6875f };
    const float microStarts[] = { 1.312744140625f, 1.533203125f };
    const float lods[] = { 0.f, 1.25f, 2.375f, 4.75f, 7.f, 9.625f };
    std::vector<Request> requests(count);
    for (unsigned i = 0; i < count; ++i)
    {
        const unsigned coordinate = i / static_cast<unsigned>(std::size(lods));
        requests[i].u = sweep ? 0.327f : ((coordinate * 97u % 997u) + 0.37f) / 997.f + static_cast<int>(coordinate % 3) - 1;
        requests[i].v = sweep ? 0.731f : ((coordinate * 271u % 991u) + 0.63f) / 991.f + static_cast<int>((coordinate / 3) % 3) - 1;
        requests[i].lod = microSweep ? microStarts[i / 257] + (i % 257) / 1048576.f :
            (fineSweep ? centers[i / 33] + (static_cast<int>(i % 33) - 16) / 4096.f :
            (sweep ? 1.f + i / 32.f : lods[i % std::size(lods)]));
        if (ulpSweep)
        {
            const float gradient = std::ldexp(i / 129 == 0 ? 2.484375f : 2.89453125f, static_cast<int>(basisLow) - 1);
            uint32_t bits = 0;
            static_assert(sizeof(bits) == sizeof(gradient), "Float and uint32 size mismatch");
            memcpy(&bits, &gradient, sizeof(bits));
            bits = static_cast<uint32_t>(static_cast<int64_t>(bits) + static_cast<int>(i % 129) - 64);
            memcpy(&requests[i].padding, &bits, sizeof(bits));
            requests[i].lod = std::log2(requests[i].padding);
        }
    }
    ComPtr<ID3D11Device> device;
    context->GetDevice(&device);
    ComPtr<ID3D11ComputeShader> shader;
    HRESULT hr = device->CreateComputeShader(code, codeSize, nullptr, &shader);
    if (FAILED(hr)) return "sampling_shader_create";
    D3D11_SHADER_RESOURCE_VIEW_DESC textureDesc {};
    textureDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    textureDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    textureDesc.Texture2D.MipLevels = static_cast<UINT>(mips.size());
    ComPtr<ID3D11ShaderResourceView> textureView;
    hr = device->CreateShaderResourceView(source, &textureDesc, &textureView);
    if (FAILED(hr)) return "sampling_texture_view";
    D3D11_BUFFER_DESC desc {};
    desc.ByteWidth = static_cast<UINT>(sizeof(Request) * requests.size()); desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE; desc.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
    desc.StructureByteStride = sizeof(Request);
    D3D11_SUBRESOURCE_DATA initial {}; initial.pSysMem = requests.data();
    ComPtr<ID3D11Buffer> input, output, staging;
    hr = device->CreateBuffer(&desc, &initial, &input);
    desc.ByteWidth = sizeof(Sample) * count; desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_UNORDERED_ACCESS; desc.StructureByteStride = sizeof(Sample);
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &output);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0; desc.StructureByteStride = 0;
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &staging);
    if (FAILED(hr)) return "sampling_buffer";
    D3D11_SHADER_RESOURCE_VIEW_DESC srv {};
    srv.Format = DXGI_FORMAT_UNKNOWN; srv.ViewDimension = D3D11_SRV_DIMENSION_BUFFER;
    srv.Buffer.NumElements = count;
    ComPtr<ID3D11ShaderResourceView> inputView;
    hr = device->CreateShaderResourceView(input.Get(), &srv, &inputView);
    D3D11_UNORDERED_ACCESS_VIEW_DESC uav {};
    uav.Format = DXGI_FORMAT_UNKNOWN; uav.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
    uav.Buffer.NumElements = count;
    ComPtr<ID3D11UnorderedAccessView> outputView;
    if (SUCCEEDED(hr)) hr = device->CreateUnorderedAccessView(output.Get(), &uav, &outputView);
    if (FAILED(hr)) return "sampling_buffer_view";
    D3D11_SAMPLER_DESC samplerDesc {};
    samplerDesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    samplerDesc.AddressU = samplerDesc.AddressV = samplerDesc.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
    samplerDesc.MaxAnisotropy = 1; samplerDesc.ComparisonFunc = D3D11_COMPARISON_NEVER;
    samplerDesc.MaxLOD = D3D11_FLOAT32_MAX;
    ComPtr<ID3D11SamplerState> linear, anisotropic, pointMip, anisotropic1, anisotropic4, anisotropic8;
    ComPtr<ID3D11SamplerState> anisotropicClamp, anisotropicBias, linearBias, anisotropicLodClamp;
    hr = device->CreateSamplerState(&samplerDesc, &linear);
    samplerDesc.Filter = D3D11_FILTER_ANISOTROPIC; samplerDesc.MaxAnisotropy = 16;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropic);
    samplerDesc.Filter = D3D11_FILTER_MIN_MAG_LINEAR_MIP_POINT; samplerDesc.MaxAnisotropy = 1;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &pointMip);
    samplerDesc.Filter = D3D11_FILTER_ANISOTROPIC;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropic1);
    samplerDesc.MaxAnisotropy = 4;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropic4);
    samplerDesc.MaxAnisotropy = 8;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropic8);
    samplerDesc.MaxAnisotropy = 16;
    samplerDesc.AddressU = samplerDesc.AddressV = samplerDesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropicClamp);
    samplerDesc.AddressU = samplerDesc.AddressV = samplerDesc.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
    samplerDesc.MipLODBias = 0.25f;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropicBias);
    samplerDesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR; samplerDesc.MaxAnisotropy = 1;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &linearBias);
    samplerDesc.Filter = D3D11_FILTER_ANISOTROPIC; samplerDesc.MaxAnisotropy = 16;
    samplerDesc.MipLODBias = 0.f; samplerDesc.MinLOD = samplerDesc.MaxLOD = 1.5f;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropicLodClamp);
    if (FAILED(hr)) return "sampling_sampler";
    D3D11_SAMPLER_DESC actual {};
    ID3D11SamplerState* anisotropyStates[] = { anisotropic1.Get(), anisotropic4.Get(), anisotropic8.Get() };
    const unsigned anisotropyLimits[] = { 1, 4, 8 };
    for (unsigned i = 0; i < std::size(anisotropyStates); ++i)
    {
        anisotropyStates[i]->GetDesc(&actual);
        if (actual.Filter != D3D11_FILTER_ANISOTROPIC || actual.MaxAnisotropy != anisotropyLimits[i] ||
            actual.AddressU != D3D11_TEXTURE_ADDRESS_WRAP || actual.AddressV != D3D11_TEXTURE_ADDRESS_WRAP ||
            actual.AddressW != D3D11_TEXTURE_ADDRESS_WRAP || actual.MipLODBias != 0.f ||
            actual.MinLOD != 0.f || actual.MaxLOD != D3D11_FLOAT32_MAX)
            return "sampling_anisotropy_descriptor";
    }
    anisotropic->GetDesc(&actual);
    if (actual.Filter != D3D11_FILTER_ANISOTROPIC || actual.MaxAnisotropy != 16 ||
        actual.AddressU != D3D11_TEXTURE_ADDRESS_WRAP || actual.AddressV != D3D11_TEXTURE_ADDRESS_WRAP ||
        actual.AddressW != D3D11_TEXTURE_ADDRESS_WRAP || actual.MipLODBias != 0.f ||
        actual.MinLOD != 0.f || actual.MaxLOD != D3D11_FLOAT32_MAX)
        return "sampling_sampler_descriptor";
    anisotropicClamp->GetDesc(&actual);
    if (actual.Filter != D3D11_FILTER_ANISOTROPIC || actual.MaxAnisotropy != 16 ||
        actual.AddressU != D3D11_TEXTURE_ADDRESS_CLAMP || actual.AddressV != D3D11_TEXTURE_ADDRESS_CLAMP ||
        actual.AddressW != D3D11_TEXTURE_ADDRESS_CLAMP || actual.MipLODBias != 0.f ||
        actual.MinLOD != 0.f || actual.MaxLOD != D3D11_FLOAT32_MAX)
        return "sampling_clamp_sampler_descriptor";
    anisotropicBias->GetDesc(&actual);
    if (actual.Filter != D3D11_FILTER_ANISOTROPIC || actual.MaxAnisotropy != 16 || actual.MipLODBias != 0.25f ||
        actual.AddressU != D3D11_TEXTURE_ADDRESS_WRAP || actual.AddressV != D3D11_TEXTURE_ADDRESS_WRAP ||
        actual.AddressW != D3D11_TEXTURE_ADDRESS_WRAP || actual.MinLOD != 0.f || actual.MaxLOD != D3D11_FLOAT32_MAX)
        return "sampling_bias_sampler_descriptor";
    linearBias->GetDesc(&actual);
    if (actual.Filter != D3D11_FILTER_MIN_MAG_MIP_LINEAR || actual.MipLODBias != 0.25f ||
        actual.AddressU != D3D11_TEXTURE_ADDRESS_WRAP || actual.AddressV != D3D11_TEXTURE_ADDRESS_WRAP ||
        actual.AddressW != D3D11_TEXTURE_ADDRESS_WRAP || actual.MinLOD != 0.f || actual.MaxLOD != D3D11_FLOAT32_MAX)
        return "sampling_linear_bias_sampler_descriptor";
    anisotropicLodClamp->GetDesc(&actual);
    if (actual.Filter != D3D11_FILTER_ANISOTROPIC || actual.MaxAnisotropy != 16 || actual.MipLODBias != 0.f ||
        actual.AddressU != D3D11_TEXTURE_ADDRESS_WRAP || actual.AddressV != D3D11_TEXTURE_ADDRESS_WRAP ||
        actual.AddressW != D3D11_TEXTURE_ADDRESS_WRAP || actual.MinLOD != 1.5f || actual.MaxLOD != 1.5f)
        return "sampling_lod_clamp_sampler_descriptor";
    ComPtr<ID3D11DeviceContext> deferred;
    hr = device->CreateDeferredContext(0, &deferred);
    if (FAILED(hr)) return "sampling_deferred_context";
    ID3D11ShaderResourceView* resources[] = { textureView.Get(), inputView.Get() };
    ID3D11SamplerState* samplers[] = { linear.Get(), anisotropic.Get(), pointMip.Get(), anisotropic1.Get(),
        anisotropic4.Get(), anisotropic8.Get(), anisotropicClamp.Get(), anisotropicBias.Get(),
        linearBias.Get(), anisotropicLodClamp.Get() };
    ID3D11UnorderedAccessView* outputPtr = outputView.Get();
    deferred->CSSetShader(shader.Get(), nullptr, 0);
    deferred->CSSetShaderResources(0, 2, resources);
    deferred->CSSetSamplers(0, static_cast<UINT>(std::size(samplers)), samplers);
    deferred->CSSetUnorderedAccessViews(0, 1, &outputPtr, nullptr);
    deferred->Dispatch(count, 1, 1);
    ComPtr<ID3D11CommandList> commands;
    hr = deferred->FinishCommandList(FALSE, &commands);
    if (FAILED(hr)) return "sampling_command_list";
    context->ExecuteCommandList(commands.Get(), TRUE);
    context->CopyResource(staging.Get(), output.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr)) return "sampling_map";
    const auto* observed = static_cast<const Sample*>(mapped.pData);
    if (warpBasis)
    {
        uint64_t nonfinite = 0, invalid = 0, mismatches[5] {}, wrongMipRejected = 0;
        double maxError[5] {};
        for (unsigned i = 0; i < count; ++i)
        {
            const auto& sample = observed[i];
            const float* values[] = { sample.linear, sample.anisotropic1, sample.anisotropic4,
                                      sample.anisotropic8, sample.anisotropic };
            const float expected = i / 32.f;
            if (std::abs(sample.anisotropic[1] - (expected < 0.5f ? 0.f : 1.f)) > 0.002f)
                ++wrongMipRejected;
            for (unsigned j = 0; j < std::size(values); ++j)
            {
                const float* value = values[j];
                if (!std::isfinite(value[0]) || !std::isfinite(value[1]) ||
                    !std::isfinite(value[2]) || !std::isfinite(value[3]))
                { ++nonfinite; continue; }
                if (std::abs(value[0] + value[1] - 1.f) > 0.002f ||
                    std::abs(value[2]) > 0.002f || std::abs(value[3] - 1.f) > 0.002f)
                    ++invalid;
                const double error = std::abs(value[1] - expected);
                maxError[j] = (std::max)(maxError[j], error);
                if (error > 0.002) ++mismatches[j];
            }
        }
        context->Unmap(staging.Get(), 0);
        const bool ok = count == 33 && sentinelBad == 0 && nonfinite == 0 && invalid == 0 &&
            mismatches[0] == 0 && mismatches[1] == 0 && mismatches[2] == 0 &&
            mismatches[3] == 0 && mismatches[4] == 0 && wrongMipRejected >= 30;
        logger().write("event=warp_basis_result status=%s samples=%u source_bad=%llu nonfinite=%llu invalid=%llu "
                       "linear_bad=%llu aniso1_bad=%llu aniso4_bad=%llu aniso8_bad=%llu aniso16_bad=%llu "
                       "max_error=%.6f wrong_mip_rejected=%llu",
                       ok ? "pass" : "error", count, static_cast<unsigned long long>(sentinelBad),
                       static_cast<unsigned long long>(nonfinite), static_cast<unsigned long long>(invalid),
                       static_cast<unsigned long long>(mismatches[0]), static_cast<unsigned long long>(mismatches[1]),
                       static_cast<unsigned long long>(mismatches[2]), static_cast<unsigned long long>(mismatches[3]),
                       static_cast<unsigned long long>(mismatches[4]),
                       *std::max_element(std::begin(maxError), std::end(maxError)),
                       static_cast<unsigned long long>(wrongMipRejected));
        return ok ? nullptr : "warp_basis_mismatch";
    }
    if (ulpSweep)
    {
        uint64_t nonfinite = 0, invalid = 0, gradientBad = 0, steps[2] {}, doubleSteps[2] {}, decreases[2] {};
        double largest[2] {};
        for (unsigned i = 0; i < count; ++i)
        {
            const float value = observed[i].gradientAnisotropic[1];
            const float other = observed[i].gradientAnisotropic[2];
            const float low = observed[i].gradientAnisotropic[0];
            const float gradient = observed[i].gradientInfo[0];
            if (!std::isfinite(value) || !std::isfinite(other) || !std::isfinite(low) || !std::isfinite(gradient))
                ++nonfinite;
            else
            {
                if (value < -0.002f || value > 1.002f || std::abs(low + value + other - 1.f) > 0.002f ||
                    std::abs(other) > 0.002f) ++invalid;
                if (gradient != requests[i].padding) ++gradientBad;
            }
            if (i % 129 != 0)
            {
                const double change = value - observed[i - 1].gradientAnisotropic[1];
                if (std::abs(change) > 0.002)
                {
                    ++steps[i / 129];
                    if (std::abs(change) > 0.01) ++doubleSteps[i / 129];
                    if (change < 0) ++decreases[i / 129];
                    largest[i / 129] = (std::max)(largest[i / 129], std::abs(change));
                }
            }
            uint32_t bits = 0;
            memcpy(&bits, &requests[i].padding, sizeof(bits));
            logger().write("event=mip_ulp_point base=%u group=%u index=%u bits=%08X gradient=%.9f lod=%.9f high=%.6f other=%.6f",
                           basisLow, i / 129, i % 129, bits, gradient, std::log2(static_cast<double>(gradient)), value, other);
        }
        context->Unmap(staging.Get(), 0);
        for (unsigned group = 0; group < 2; ++group)
            logger().write("event=mip_ulp_group base=%u group=%u transitions=%llu large=%llu decreases=%llu max_step=%.6f",
                           basisLow, group, static_cast<unsigned long long>(steps[group]),
                           static_cast<unsigned long long>(doubleSteps[group]), static_cast<unsigned long long>(decreases[group]),
                           largest[group]);
        logger().write("event=mip_ulp_result status=%s base=%u samples=%u source_bad=%llu nonfinite=%llu invalid=%llu gradient_bad=%llu",
                       sentinelBad == 0 && nonfinite == 0 && invalid == 0 && gradientBad == 0 ? "pass" : "error",
                       basisLow, count, static_cast<unsigned long long>(sentinelBad),
                       static_cast<unsigned long long>(nonfinite), static_cast<unsigned long long>(invalid),
                       static_cast<unsigned long long>(gradientBad));
        return nullptr;
    }
    if (microSweep)
    {
        uint64_t nonfinite = 0, invalid = 0, gradientBad = 0, duplicateGradient = 0, decreasingGradient = 0;
        uint64_t transitions[2] {}, smallSteps[2] {}, largeSteps[2] {}, decreases[2] {};
        double gradientMax = 0;
        for (unsigned i = 0; i < count; ++i)
        {
            const auto& sample = observed[i];
            const double actualLod = std::log2(static_cast<double>(sample.gradientInfo[0]));
            const float value = sample.gradientAnisotropic[1];
            if (!std::isfinite(actualLod) || !std::isfinite(value) ||
                !std::isfinite(sample.gradientAnisotropic[0]) || !std::isfinite(sample.gradientAnisotropic[2]))
                ++nonfinite;
            else
            {
                const double error = std::abs(actualLod - requests[i].lod);
                gradientMax = (std::max)(gradientMax, error);
                if (error > 0.00001) ++gradientBad;
                if (value < -0.002f || value > 1.002f ||
                    std::abs(sample.gradientAnisotropic[0] + value + sample.gradientAnisotropic[2] - 1.f) > 0.002f)
                    ++invalid;
            }
            if (i % 257 != 0)
            {
                if (sample.gradientInfo[0] == observed[i - 1].gradientInfo[0]) ++duplicateGradient;
                if (sample.gradientInfo[0] < observed[i - 1].gradientInfo[0]) ++decreasingGradient;
                const double difference = value - observed[i - 1].gradientAnisotropic[1];
                if (std::abs(difference) > 0.002)
                {
                    ++transitions[i / 257];
                    if (difference < 0) ++decreases[i / 257];
                    if (std::abs(difference) < 0.01) ++smallSteps[i / 257];
                    else ++largeSteps[i / 257];
                }
            }
            logger().write("event=mip_micro_point group=%u index=%u lod=%.9f actual_lod=%.9f gradient=%.9f high=%.6f other=%.6f",
                           i / 257, i % 257, requests[i].lod, actualLod, sample.gradientInfo[0], value,
                           sample.gradientAnisotropic[2]);
        }
        context->Unmap(staging.Get(), 0);
        for (unsigned group = 0; group < 2; ++group)
            logger().write("event=mip_micro_group group=%u start=%.9f end=%.9f transitions=%llu small=%llu large=%llu decreases=%llu",
                           group, microStarts[group], microStarts[group] + 1.0 / 4096.0,
                           static_cast<unsigned long long>(transitions[group]), static_cast<unsigned long long>(smallSteps[group]),
                           static_cast<unsigned long long>(largeSteps[group]), static_cast<unsigned long long>(decreases[group]));
        logger().write("event=mip_micro_result status=%s samples=%u source_bad=%llu nonfinite=%llu invalid=%llu gradient_bad=%llu "
                       "duplicate_gradient=%llu decreasing_gradient=%llu gradient_max=%.9f",
                       sentinelBad == 0 && nonfinite == 0 && invalid == 0 && gradientBad == 0 &&
                           duplicateGradient == 0 && decreasingGradient == 0 ? "pass" : "error",
                       count, static_cast<unsigned long long>(sentinelBad), static_cast<unsigned long long>(nonfinite),
                       static_cast<unsigned long long>(invalid), static_cast<unsigned long long>(gradientBad),
                       static_cast<unsigned long long>(duplicateGradient), static_cast<unsigned long long>(decreasingGradient), gradientMax);
        return nullptr;
    }
    if (fineSweep)
    {
        uint64_t nonfinite = 0, invalid = 0, gradientBad = 0, packingBad = 0;
        uint64_t changed[7] {}, axisDiagonalDifferent[4] {}, axisIsotropicDifferent[4] {}, otherNonzero = 0;
        double gradientMax = 0, otherMax = 0;
        for (unsigned i = 0; i < count; ++i)
        {
            const auto& sample = observed[i];
            const double actualLod = std::log2(static_cast<double>(sample.gradientInfo[0]));
            if (!std::isfinite(actualLod)) ++nonfinite;
            else
            {
                const double error = std::abs(actualLod - requests[i].lod);
                gradientMax = (std::max)(gradientMax, error);
                if (error > 0.00001) ++gradientBad;
            }
            const float* arrays[] = { sample.aspectAxisHigh, sample.aspectDiagonalHigh,
                                      sample.aspectAxisOther, sample.aspectDiagonalOther };
            for (const float* values : arrays)
                for (unsigned ratio = 0; ratio < 4; ++ratio)
                {
                    if (!std::isfinite(values[ratio])) ++nonfinite;
                    else if (values[ratio] < -0.002f || values[ratio] > 1.002f) ++invalid;
                }
            if (!std::isfinite(sample.gradientAnisotropic[1]) || !std::isfinite(sample.anisotropic[1]) ||
                !std::isfinite(sample.gradientX8[1]) || !std::isfinite(sample.gradientDiagonalPositive8[1]))
                ++nonfinite;
            if (std::abs(sample.aspectAxisHigh[2] - sample.gradientX8[1]) > 0.000001f ||
                std::abs(sample.aspectDiagonalHigh[2] - sample.gradientDiagonalPositive8[1]) > 0.000001f)
                ++packingBad;
            for (unsigned ratio = 0; ratio < 4; ++ratio)
            {
                if (std::abs(sample.aspectAxisHigh[ratio] - sample.aspectDiagonalHigh[ratio]) > 0.002f)
                    ++axisDiagonalDifferent[ratio];
                if (std::abs(sample.aspectAxisHigh[ratio] - sample.gradientAnisotropic[1]) > 0.002f)
                    ++axisIsotropicDifferent[ratio];
                const double other = (std::max)(std::abs(sample.aspectAxisOther[ratio]),
                                                std::abs(sample.aspectDiagonalOther[ratio]));
                otherMax = (std::max)(otherMax, other);
                if (other > 0.002) ++otherNonzero;
            }
            if (i % 33 != 0 && std::abs(sample.gradientAnisotropic[1] - observed[i - 1].gradientAnisotropic[1]) > 0.002f)
                ++changed[i / 33];
            logger().write("event=mip_fine_point group=%u index=%u lod=%.9f actual_lod=%.9f level=%.6f isotropic=%.6f "
                           "axis=%.6f,%.6f,%.6f,%.6f diagonal=%.6f,%.6f,%.6f,%.6f "
                           "axis_other=%.6f,%.6f,%.6f,%.6f diagonal_other=%.6f,%.6f,%.6f,%.6f",
                           i / 33, i % 33, requests[i].lod, actualLod, sample.anisotropic[1], sample.gradientAnisotropic[1],
                           sample.aspectAxisHigh[0], sample.aspectAxisHigh[1], sample.aspectAxisHigh[2], sample.aspectAxisHigh[3],
                           sample.aspectDiagonalHigh[0], sample.aspectDiagonalHigh[1], sample.aspectDiagonalHigh[2], sample.aspectDiagonalHigh[3],
                           sample.aspectAxisOther[0], sample.aspectAxisOther[1], sample.aspectAxisOther[2], sample.aspectAxisOther[3],
                           sample.aspectDiagonalOther[0], sample.aspectDiagonalOther[1], sample.aspectDiagonalOther[2], sample.aspectDiagonalOther[3]);
        }
        context->Unmap(staging.Get(), 0);
        for (unsigned group = 0; group < 7; ++group)
            logger().write("event=mip_fine_group group=%u center=%.5f transitions=%llu",
                           group, centers[group], static_cast<unsigned long long>(changed[group]));
        logger().write("event=mip_fine_result status=%s samples=%u source_bad=%llu nonfinite=%llu invalid=%llu gradient_bad=%llu "
                       "packing_bad=%llu gradient_max=%.9f axis_diagonal_2=%llu axis_diagonal_4=%llu axis_diagonal_8=%llu axis_diagonal_16=%llu",
                       sentinelBad == 0 && nonfinite == 0 && invalid == 0 && gradientBad == 0 && packingBad == 0 ? "pass" : "error",
                       count, static_cast<unsigned long long>(sentinelBad), static_cast<unsigned long long>(nonfinite),
                       static_cast<unsigned long long>(invalid), static_cast<unsigned long long>(gradientBad),
                       static_cast<unsigned long long>(packingBad), gradientMax,
                       static_cast<unsigned long long>(axisDiagonalDifferent[0]), static_cast<unsigned long long>(axisDiagonalDifferent[1]),
                       static_cast<unsigned long long>(axisDiagonalDifferent[2]), static_cast<unsigned long long>(axisDiagonalDifferent[3]));
        logger().write("event=mip_fine_aspect samples=%u axis_iso_2=%llu axis_iso_4=%llu axis_iso_8=%llu axis_iso_16=%llu "
                       "other_nonzero=%llu other_max=%.6f",
                       count, static_cast<unsigned long long>(axisIsotropicDifferent[0]),
                       static_cast<unsigned long long>(axisIsotropicDifferent[1]), static_cast<unsigned long long>(axisIsotropicDifferent[2]),
                       static_cast<unsigned long long>(axisIsotropicDifferent[3]), static_cast<unsigned long long>(otherNonzero), otherMax);
        return nullptr;
    }
    if (basis)
    {
        uint64_t stateNonfinite = 0, biasControlBad = 0, addressDifferent = 0, biasDifferent = 0, lodClampDifferent = 0;
        double maxLevelError = 0;
        for (unsigned i = 0; i < count; ++i)
        {
            const auto& sample = observed[i];
            const float* states[] = { sample.anisotropicClamp, sample.anisotropicBias,
                                      sample.linearBias, sample.anisotropicLodClamp };
            for (const float* state : states)
                for (unsigned channel = 0; channel < 4; ++channel)
                    if (!std::isfinite(state[channel])) ++stateNonfinite;
            const float fraction = i / 32.f;
            maxLevelError = (std::max)(maxLevelError, static_cast<double>(std::abs(sample.anisotropic[1] - fraction)));
            if (std::abs(sample.anisotropicClamp[1] - sample.anisotropic[1]) > 0.002f) ++addressDifferent;
            if (std::abs(sample.anisotropicLodClamp[1] - observed[16].anisotropic[1]) > 0.002f) ++lodClampDifferent;
            if (i <= 24)
            {
                if (std::abs(sample.linearBias[1] - (fraction + 0.25f)) > 0.002f) ++biasControlBad;
                if (std::abs(sample.anisotropicBias[1] - observed[i + 8].anisotropic[1]) > 0.002f) ++biasDifferent;
            }
            logger().write("event=mip_state_point index=%u lod=%.5f linear=%.6f aniso1=%.6f aniso4=%.6f aniso8=%.6f aniso16=%.6f address_clamp=%.6f bias=%.6f linear_bias=%.6f lod_clamp=%.6f",
                           i, requests[i].lod, sample.linear[1], sample.anisotropic1[1], sample.anisotropic4[1],
                           sample.anisotropic8[1], sample.anisotropic[1], sample.anisotropicClamp[1],
                           sample.anisotropicBias[1], sample.linearBias[1], sample.anisotropicLodClamp[1]);
        }
        logger().write("event=mip_state_result status=%s samples=%u source_bad=%llu nonfinite=%llu linear_bias_bad=%llu address_different=%llu bias_different=%llu lod_clamp_different=%llu max_level_error=%.6f",
                       sentinelBad == 0 && stateNonfinite == 0 && biasControlBad == 0 ? "pass" : "error",
                       count, static_cast<unsigned long long>(sentinelBad), static_cast<unsigned long long>(stateNonfinite),
                       static_cast<unsigned long long>(biasControlBad), static_cast<unsigned long long>(addressDifferent),
                       static_cast<unsigned long long>(biasDifferent), static_cast<unsigned long long>(lodClampDifferent), maxLevelError);
        uint64_t nonfinite = 0, invalid = 0, linearBad = 0, modelBad = 0, gradientDifferent = 0, linearRejected = 0;
        uint64_t orientationNonfinite = 0, orientationInvalid = 0, gradientInfoBad = 0;
        uint64_t rotatedDifferent = 0, axisDifferent = 0, diagonalDifferent = 0;
        uint64_t nudgeInfoBad = 0, upChanged = 0, downChanged = 0, upResolved = 0, downResolved = 0, signDifferent = 0;
        uint64_t linearGradientDifferent = 0, linearGradientModelBad = 0;
        double linearGradientMax = 0, linearGradientModelMax = 0;
        double modelMax = 0, gradientMax = 0, roundtripMax = 0, diagonalMax = 0, axisMax = 0, rotatedMax = 0;
        for (unsigned i = 0; i < count; ++i)
        {
            const float fraction = i / 32.f;
            const float expected = (std::min)(1.f, (std::max)(0.f, 2.f * fraction - 0.5f));
            const float* values[] = { observed[i].linear, observed[i].anisotropic1, observed[i].anisotropic,
                                      observed[i].gradientAnisotropic, observed[i].gradientLinear };
            for (const float* value : values)
            {
                if (!std::isfinite(value[0]) || !std::isfinite(value[1]) || !std::isfinite(value[2]))
                { ++nonfinite; continue; }
                if (std::abs(value[0] + value[1] - 1.f) > 0.002f || std::abs(value[2]) > 0.002f ||
                    value[0] < -0.002f || value[1] < -0.002f || value[0] > 1.002f || value[1] > 1.002f)
                    ++invalid;
            }
            if (std::abs(observed[i].linear[1] - fraction) > 0.002f ||
                std::abs(observed[i].anisotropic1[1] - fraction) > 0.002f) ++linearBad;
            const double modelError = std::abs(observed[i].anisotropic[1] - expected);
            const double gradientError = std::abs(observed[i].gradientAnisotropic[1] - observed[i].anisotropic[1]);
            modelMax = (std::max)(modelMax, modelError);
            gradientMax = (std::max)(gradientMax, gradientError);
            if (modelError > 0.002) ++modelBad;
            if (gradientError > 0.002) ++gradientDifferent;
            if (std::abs(observed[i].anisotropic[1] - fraction) > 0.002f) ++linearRejected;
            const auto& sample = observed[i];
            const float* orientations[] = { sample.gradientIsotropicRotated, sample.gradientX8, sample.gradientY8,
                                            sample.gradientDiagonalPositive8, sample.gradientDiagonalNegative8,
                                            sample.gradientNudgeUp, sample.gradientNudgeDown };
            for (const float* value : orientations)
            {
                for (unsigned channel = 0; channel < 4; ++channel)
                    if (!std::isfinite(value[channel])) ++orientationNonfinite;
                if (std::abs(value[0] + value[1] + value[2] - 1.f) > 0.002f ||
                    std::abs(value[3] - 1.f) > 0.002f ||
                    value[0] < -0.002f || value[1] < -0.002f || value[2] < -0.002f)
                    ++orientationInvalid;
            }
            const double gradient = sample.gradientInfo[0];
            const double actualLod = std::log2(gradient);
            const double roundtripError = std::abs(actualLod - requests[i].lod);
            roundtripMax = (std::max)(roundtripMax, roundtripError);
            if (!std::isfinite(gradient) || gradient <= 0.0 ||
                !std::isfinite(sample.gradientInfo[1]) || !std::isfinite(sample.gradientInfo[2]) ||
                !std::isfinite(sample.gradientInfo[3]) || roundtripError > 0.00001 ||
                std::abs(sample.gradientInfo[1] - actualLod) > 0.00001 ||
                std::abs(sample.gradientInfo[2] * 1024.0 - gradient) > 0.00001 ||
                std::abs(sample.gradientInfo[3] * 1024.0 * std::sqrt(2.0) - gradient) > 0.00001)
                ++gradientInfoBad;
            const double rotationError = std::abs(sample.gradientIsotropicRotated[1] - sample.gradientAnisotropic[1]);
            const double axisError = std::abs(sample.gradientY8[1] - sample.gradientX8[1]);
            const double diagonalError = std::abs(sample.gradientDiagonalPositive8[1] - sample.gradientX8[1]);
            rotatedMax = (std::max)(rotatedMax, rotationError);
            axisMax = (std::max)(axisMax, axisError);
            diagonalMax = (std::max)(diagonalMax, diagonalError);
            if (rotationError > 0.002) ++rotatedDifferent;
            if (axisError > 0.002) ++axisDifferent;
            if (diagonalError > 0.002) ++diagonalDifferent;
            if (std::abs(sample.gradientDiagonalPositive8[1] - sample.gradientDiagonalNegative8[1]) > 0.002)
                ++signDifferent;
            const double nudgeUpLod = std::log2(static_cast<double>(sample.gradientNudgeInfo[0]) * 1024.0);
            const double nudgeDownLod = std::log2(static_cast<double>(sample.gradientNudgeInfo[1]) * 1024.0);
            const double linearGradientError = std::abs(sample.gradientLinear[1] - fraction);
            const double inferredWeight = (std::min)(1.0, (std::max)(0.0, 2.0 * sample.gradientLinear[1] - 0.5));
            const double inferredError = std::abs(sample.gradientAnisotropic[1] - inferredWeight);
            linearGradientMax = (std::max)(linearGradientMax, linearGradientError);
            linearGradientModelMax = (std::max)(linearGradientModelMax, inferredError);
            if (linearGradientError > 0.002) ++linearGradientDifferent;
            if (inferredError > 0.002) ++linearGradientModelBad;
            if (!std::isfinite(nudgeUpLod) || !std::isfinite(nudgeDownLod) ||
                std::abs(nudgeUpLod - actualLod - 1.0 / 4096.0) > 0.00001 ||
                std::abs(nudgeDownLod - actualLod + 1.0 / 4096.0) > 0.00001)
                ++nudgeInfoBad;
            const double upError = std::abs(sample.gradientNudgeUp[1] - sample.gradientAnisotropic[1]);
            const double downError = std::abs(sample.gradientNudgeDown[1] - sample.gradientAnisotropic[1]);
            if (upError > 0.002) ++upChanged;
            if (downError > 0.002) ++downChanged;
            if (gradientError > 0.002 && std::abs(sample.gradientNudgeUp[1] - sample.anisotropic[1]) <= 0.002)
                ++upResolved;
            if (gradientError > 0.002 && std::abs(sample.gradientNudgeDown[1] - sample.anisotropic[1]) <= 0.002)
                ++downResolved;
            logger().write("event=mip_precision_point index=%u lod=%.5f actual_lod=%.9f up_lod=%.9f down_lod=%.9f "
                           "level_high=%.6f grad_high=%.6f up_high=%.6f down_high=%.6f linear_grad_high=%.6f",
                           i, requests[i].lod, actualLod, nudgeUpLod, nudgeDownLod, sample.anisotropic[1],
                           sample.gradientAnisotropic[1], sample.gradientNudgeUp[1], sample.gradientNudgeDown[1],
                           sample.gradientLinear[1]);
            logger().write("event=mip_orientation_point index=%u lod=%.5f gradient=%.9f actual_lod=%.9f "
                           "level_high=%.6f isotropic_high=%.6f rotated_high=%.6f x8_high=%.6f y8_high=%.6f "
                           "diagonal_positive_high=%.6f diagonal_negative_high=%.6f x8_other=%.6f diagonal_other=%.6f",
                           i, requests[i].lod, gradient, actualLod, sample.anisotropic[1], sample.gradientAnisotropic[1],
                           sample.gradientIsotropicRotated[1], sample.gradientX8[1], sample.gradientY8[1],
                           sample.gradientDiagonalPositive8[1], sample.gradientDiagonalNegative8[1],
                           sample.gradientX8[2], sample.gradientDiagonalPositive8[2]);
            if (i == 8 || i == 12 || i == 16 || i == 20 || i == 24)
                logger().write("event=mip_basis_point lod=%.5f linear_high=%.6f aniso_low=%.6f aniso_high=%.6f "
                               "other_mips=%.6f grad_high=%.6f",
                               requests[i].lod, observed[i].linear[1], observed[i].anisotropic[0],
                               observed[i].anisotropic[1], observed[i].anisotropic[2], observed[i].gradientAnisotropic[1]);
        }
        context->Unmap(staging.Get(), 0);
        const bool ok = sentinelBad == 0 && nonfinite == 0 && invalid == 0 && linearBad == 0;
        logger().write("event=mip_basis_result status=%s samples=%u source_bad=%llu nonfinite=%llu invalid=%llu linear_bad=%llu "
                       "model_status=%s model_bad=%llu model_max=%.6f gradient_different=%llu gradient_max=%.6f linear_rejected=%llu",
                       ok ? "pass" : "error", count, static_cast<unsigned long long>(sentinelBad),
                       static_cast<unsigned long long>(nonfinite), static_cast<unsigned long long>(invalid),
                       static_cast<unsigned long long>(linearBad), modelBad == 0 ? "match" : "different",
                       static_cast<unsigned long long>(modelBad), modelMax, static_cast<unsigned long long>(gradientDifferent),
                       gradientMax, static_cast<unsigned long long>(linearRejected));
        logger().write("event=mip_orientation_result status=%s samples=%u nonfinite=%llu invalid=%llu gradient_info_bad=%llu roundtrip_max=%.9f "
                       "rotated_different=%llu rotated_max=%.6f axis_different=%llu axis_max=%.6f diagonal_different=%llu diagonal_max=%.6f",
                       orientationNonfinite == 0 && orientationInvalid == 0 && gradientInfoBad == 0 ? "pass" : "error", count,
                       static_cast<unsigned long long>(orientationNonfinite), static_cast<unsigned long long>(orientationInvalid),
                       static_cast<unsigned long long>(gradientInfoBad), roundtripMax,
                       static_cast<unsigned long long>(rotatedDifferent), rotatedMax, static_cast<unsigned long long>(axisDifferent), axisMax,
                       static_cast<unsigned long long>(diagonalDifferent), diagonalMax);
        logger().write("event=mip_precision_result status=%s samples=%u nudge_info_bad=%llu up_changed=%llu down_changed=%llu "
                       "up_resolved=%llu down_resolved=%llu diagonal_sign_different=%llu linear_grad_different=%llu "
                       "linear_grad_max=%.6f linear_grad_model_bad=%llu linear_grad_model_max=%.6f",
                       nudgeInfoBad == 0 ? "pass" : "error", count, static_cast<unsigned long long>(nudgeInfoBad),
                       static_cast<unsigned long long>(upChanged), static_cast<unsigned long long>(downChanged),
                       static_cast<unsigned long long>(upResolved), static_cast<unsigned long long>(downResolved),
                       static_cast<unsigned long long>(signDifferent), static_cast<unsigned long long>(linearGradientDifferent),
                       linearGradientMax, static_cast<unsigned long long>(linearGradientModelBad), linearGradientModelMax);
        return nullptr;
    }
    const auto index = [](int coordinate, int size, bool wrap) {
        if (!wrap) return (std::min)(size - 1, (std::max)(0, coordinate));
        const int mod = coordinate % size;
        return mod < 0 ? mod + size : mod;
    };
    const auto bilinear = [&](unsigned level, float u, float v, unsigned channel, bool wrap) {
        const auto& mip = mips[level];
        const float px = u * mip.width - 0.5f, py = v * mip.height - 0.5f;
        const int x = static_cast<int>(std::floor(px)), y = static_cast<int>(std::floor(py));
        const float fx = px - x, fy = py - y;
        const auto pixel = [&](int dx, int dy) {
            const int xx = index(x + dx, static_cast<int>(mip.width), wrap);
            const int yy = index(y + dy, static_cast<int>(mip.height), wrap);
            return mip.pixels[(static_cast<size_t>(yy) * mip.width + xx) * 4 + channel] / 255.f;
        };
        const float top = pixel(0, 0) * (1.f - fx) + pixel(1, 0) * fx;
        const float bottom = pixel(0, 1) * (1.f - fx) + pixel(1, 1) * fx;
        return top * (1.f - fy) + bottom * fy;
    };
    const auto trilinear = [&](float u, float v, float lod, unsigned channel, bool wrap) {
        const unsigned low = static_cast<unsigned>(std::floor(lod));
        const unsigned high = (std::min)(low + 1, static_cast<unsigned>(mips.size() - 1));
        const float fraction = lod - low;
        return bilinear(low, u, v, channel, wrap) * (1.f - fraction) +
            bilinear(high, u, v, channel, wrap) * fraction;
    };
    uint64_t linearBad = 0, pointMipBad = 0, anisotropicIntegerBad = 0, anisotropicFractionalBad = 0, anisotropicPointMipBad = 0;
    uint64_t nonfinite = 0, wrongMip = 0, nearest = 0, wrongWrap = 0;
    uint64_t fractionalByLod[6] {}, pointByLod[6] {}, lowByLod[6] {}, highByLod[6] {};
    uint64_t differentAnisotropy[3] {}, differentAnisotropyByLod[6][3] {};
    uint64_t empiricalFractionalBad = 0;
    float empiricalFractionalMax = 0.f;
    uint64_t gradientLinearBad = 0, gradientAnisotropicBad = 0, gradientElongatedBad = 0;
    uint64_t gradientWrongLodRejected = 0, syntheticAniso1Bad = 0;
    float maxGradientLinear = 0.f, maxGradientAnisotropic = 0.f, maxGradientElongated = 0.f;
    uint64_t sweepModelBad[3] {}, sweepLinearRejected = 0;
    float sweepModelMax[3] {};
    float maxLinear = 0.f, maxPointMip = 0.f, maxAnisotropicInteger = 0.f, maxAnisotropicFractional = 0.f, maxAnisotropicPointMip = 0.f;
    constexpr float tolerance = 0.002f;
    for (unsigned i = 0; i < count; ++i)
    {
        bool rejectMip = false, rejectNearest = false, rejectWrap = false;
        const auto& request = requests[i];
        const unsigned pointLevel = static_cast<unsigned>(std::floor(request.lod + 0.5f));
        const auto& pointMip = mips[pointLevel];
        const int px = index(static_cast<int>(std::floor(request.u * pointMip.width)), pointMip.width, true);
        const int py = index(static_cast<int>(std::floor(request.v * pointMip.height)), pointMip.height, true);
        for (unsigned c = 0; c < 4; ++c)
        {
            const float expected = trilinear(request.u, request.v, request.lod, c, true);
            const float otherLod = (std::min)(10.f, std::floor(request.lod) + 1.f);
            const float point = pointMip.pixels[(static_cast<size_t>(py) * pointMip.width + px) * 4 + c] / 255.f;
            if (!std::isfinite(observed[i].linear[c]) || !std::isfinite(observed[i].anisotropic[c]) ||
                !std::isfinite(observed[i].pointMip[c]) || !std::isfinite(observed[i].anisotropic1[c]) ||
                !std::isfinite(observed[i].anisotropic4[c]) || !std::isfinite(observed[i].anisotropic8[c]) ||
                !std::isfinite(observed[i].gradientLinear[c]) || !std::isfinite(observed[i].gradientAnisotropic[c]) ||
                !std::isfinite(observed[i].gradientElongated[c]))
            { ++nonfinite; continue; }
            if (synthetic)
            {
                const unsigned low = static_cast<unsigned>(std::floor(request.lod));
                const unsigned high = (std::min)(low + 1, 10u);
                const float f = request.lod - low;
                const float independent = (synthetic_mip_sentinel(low, c) * (1.f - f) + synthetic_mip_sentinel(high, c) * f) / 255.f;
                const float linearGradientError = std::abs(observed[i].gradientLinear[c] - independent);
                const float anisoGradientError = std::abs(observed[i].gradientAnisotropic[c] - independent);
                const float elongatedError = std::abs(observed[i].gradientElongated[c] - independent);
                maxGradientLinear = (std::max)(maxGradientLinear, linearGradientError);
                maxGradientAnisotropic = (std::max)(maxGradientAnisotropic, anisoGradientError);
                maxGradientElongated = (std::max)(maxGradientElongated, elongatedError);
                if (linearGradientError > tolerance) ++gradientLinearBad;
                if (anisoGradientError > tolerance) ++gradientAnisotropicBad;
                if (elongatedError > tolerance) ++gradientElongatedBad;
                if (std::abs(observed[i].anisotropic1[c] - independent) > tolerance) ++syntheticAniso1Bad;
                if (sweep)
                {
                    const float slopes[] = { 1.75f, 2.f, 2.f };
                    const float values[] = { observed[i].anisotropic4[c], observed[i].anisotropic8[c], observed[i].anisotropic[c] };
                    for (unsigned model = 0; model < std::size(slopes); ++model)
                    {
                        const float weight = (std::min)(1.f, (std::max)(0.f, slopes[model] * (request.lod - 1.5f) + 0.5f));
                        const float predicted = (synthetic_mip_sentinel(1, c) * (1.f - weight) +
                                                 synthetic_mip_sentinel(2, c) * weight) / 255.f;
                        const float error = std::abs(values[model] - predicted);
                        sweepModelMax[model] = (std::max)(sweepModelMax[model], error);
                        if (error > tolerance) ++sweepModelBad[model];
                    }
                    if (std::abs(observed[i].anisotropic[c] - independent) > tolerance) ++sweepLinearRejected;
                }
                if (std::abs(observed[i].gradientLinear[c] - synthetic_mip_sentinel(high, c) / 255.f) > tolerance)
                    ++gradientWrongLodRejected;
            }
            const float alternatives[] = { observed[i].anisotropic1[c], observed[i].anisotropic4[c], observed[i].anisotropic8[c] };
            for (unsigned a = 0; a < std::size(alternatives); ++a)
                if (std::abs(alternatives[a] - observed[i].anisotropic[c]) > tolerance)
                { ++differentAnisotropy[a]; ++differentAnisotropyByLod[i % std::size(lods)][a]; }
            const float linearError = std::abs(observed[i].linear[c] - expected);
            const float anisotropicError = std::abs(observed[i].anisotropic[c] - expected);
            const float pointMipError = std::abs(observed[i].pointMip[c] -
                bilinear(pointLevel, request.u, request.v, c, true));
            maxPointMip = (std::max)(maxPointMip, pointMipError);
            if (pointMipError > tolerance && (!sweep || request.lod - std::floor(request.lod) != 0.5f)) ++pointMipBad;
            maxLinear = (std::max)(maxLinear, linearError);
            if (linearError > tolerance) ++linearBad;
            const bool integerLod = request.lod == std::floor(request.lod);
            if (integerLod)
            {
                maxAnisotropicInteger = (std::max)(maxAnisotropicInteger, anisotropicError);
                if (anisotropicError > tolerance) ++anisotropicIntegerBad;
            }
            else
            {
                maxAnisotropicFractional = (std::max)(maxAnisotropicFractional, anisotropicError);
                const float pointMipError = std::abs(observed[i].anisotropic[c] -
                    bilinear(pointLevel, request.u, request.v, c, true));
                const unsigned lowLevel = static_cast<unsigned>(std::floor(request.lod));
                const float weight = (std::min)(1.f, (std::max)(0.f, 2.f * (request.lod - lowLevel) - 0.5f));
                const float empiricalExpected = bilinear(lowLevel, request.u, request.v, c, true) * (1.f - weight) +
                    bilinear((std::min)(lowLevel + 1, 10u), request.u, request.v, c, true) * weight;
                const float empiricalError = std::abs(observed[i].anisotropic[c] - empiricalExpected);
                empiricalFractionalMax = (std::max)(empiricalFractionalMax, empiricalError);
                if (empiricalError > tolerance) ++empiricalFractionalBad;
                if (std::abs(observed[i].anisotropic[c] - bilinear(lowLevel, request.u, request.v, c, true)) > tolerance)
                    ++lowByLod[i % std::size(lods)];
                if (std::abs(observed[i].anisotropic[c] - bilinear((std::min)(lowLevel + 1, 10u), request.u, request.v, c, true)) > tolerance)
                    ++highByLod[i % std::size(lods)];
                maxAnisotropicPointMip = (std::max)(maxAnisotropicPointMip, pointMipError);
                if (pointMipError > tolerance) { ++anisotropicPointMipBad; ++pointByLod[i % std::size(lods)]; }
                if (anisotropicError > tolerance && anisotropicFractionalBad < 4)
                    logger().write("event=scene_sampling_detail name=%s index=%u channel=%u u=%.8f v=%.8f lod=%.2f expected=%.8f linear=%.8f anisotropic=%.8f low=%.8f high=%.8f",
                                   name, i, c, request.u, request.v, request.lod, expected,
                                   observed[i].linear[c], observed[i].anisotropic[c],
                                   bilinear(static_cast<unsigned>(std::floor(request.lod)), request.u, request.v, c, true),
                                   bilinear((std::min)(static_cast<unsigned>(std::floor(request.lod)) + 1, 10u), request.u, request.v, c, true));
                if (anisotropicError > tolerance) { ++anisotropicFractionalBad; ++fractionalByLod[i % std::size(lods)]; }
            }
            if (std::abs(observed[i].linear[c] - trilinear(request.u, request.v, otherLod, c, true)) > tolerance) rejectMip = true;
            if (std::abs(observed[i].linear[c] - point) > tolerance) rejectNearest = true;
            if (std::abs(observed[i].linear[c] - trilinear(request.u, request.v, request.lod, c, false)) > tolerance) rejectWrap = true;
        }
        wrongMip += rejectMip; nearest += rejectNearest; wrongWrap += rejectWrap;
    }
    if (synthetic && sweep)
    {
        for (unsigned i = 0; i < count; ++i)
            logger().write("event=synthetic_mip_sweep_point index=%u lod=%.5f aniso1=%.8f aniso4=%.8f aniso8=%.8f aniso16=%.8f",
                           i, requests[i].lod, observed[i].anisotropic1[0], observed[i].anisotropic4[0],
                           observed[i].anisotropic8[0], observed[i].anisotropic[0]);
    }
    else if (synthetic)
    {
        for (unsigned i = 0; i < std::size(lods); ++i)
        {
            const auto& value = observed[i];
            const float expected = (16.f + lods[i] * 20.f) / 255.f;
            logger().write("event=synthetic_mip_lod lod=%.3f expected=%.8f linear=%.8f aniso1=%.8f aniso4=%.8f aniso8=%.8f aniso16=%.8f grad_linear=%.8f grad_aniso16=%.8f grad_elongated=%.8f",
                           lods[i], expected, value.linear[0], value.anisotropic1[0], value.anisotropic4[0],
                           value.anisotropic8[0], value.anisotropic[0], value.gradientLinear[0],
                           value.gradientAnisotropic[0], value.gradientElongated[0]);
        }
    }
    context->Unmap(staging.Get(), 0);
    if (synthetic)
    {
        if (sweep)
        {
            const bool ok = sentinelBad == 0 && nonfinite == 0 && linearBad == 0 && pointMipBad == 0 &&
                            anisotropicIntegerBad == 0 && gradientLinearBad == 0 && syntheticAniso1Bad == 0 &&
                            gradientWrongLodRejected >= 20;
            logger().write("event=synthetic_mip_sweep status=%s samples=%u source_bad=%llu nonfinite=%llu linear_bad=%llu point_mip_bad=%llu "
                           "aniso_integer_bad=%llu aniso1_bad=%llu grad_linear_bad=%llu grad_control=%llu aniso_fractional_bad=%llu",
                           ok ? "pass" : "error", count, static_cast<unsigned long long>(sentinelBad),
                           static_cast<unsigned long long>(nonfinite), static_cast<unsigned long long>(linearBad),
                           static_cast<unsigned long long>(pointMipBad), static_cast<unsigned long long>(anisotropicIntegerBad),
                           static_cast<unsigned long long>(syntheticAniso1Bad), static_cast<unsigned long long>(gradientLinearBad),
                           static_cast<unsigned long long>(gradientWrongLodRejected), static_cast<unsigned long long>(anisotropicFractionalBad));
            logger().write("event=synthetic_mip_sweep_model status=%s channels=132 bad_4x=%llu max_4x=%.6f bad_8x=%llu max_8x=%.6f "
                           "bad_16x=%llu max_16x=%.6f linear_rejected=%llu tolerance=%.6f",
                           sweepModelBad[0] == 0 && sweepModelBad[1] == 0 && sweepModelBad[2] == 0 ? "match" : "different",
                           static_cast<unsigned long long>(sweepModelBad[0]), sweepModelMax[0],
                           static_cast<unsigned long long>(sweepModelBad[1]), sweepModelMax[1],
                           static_cast<unsigned long long>(sweepModelBad[2]), sweepModelMax[2],
                           static_cast<unsigned long long>(sweepLinearRejected), tolerance);
            return nullptr;
        }
        const bool ok = sentinelBad == 0 && nonfinite == 0 && linearBad == 0 && pointMipBad == 0 &&
                        anisotropicIntegerBad == 0 && gradientLinearBad == 0 && gradientWrongLodRejected >= 100;
        logger().write("event=synthetic_mip_result status=%s levels=11 samples=%u channels=%u source_bad=%llu nonfinite=%llu linear_bad=%llu point_mip_bad=%llu "
                       "aniso_integer_bad=%llu grad_linear_bad=%llu grad_control=%llu grad_linear_max=%.6f",
                       ok ? "pass" : "error", count, count * 4, static_cast<unsigned long long>(sentinelBad),
                       static_cast<unsigned long long>(nonfinite), static_cast<unsigned long long>(linearBad),
                       static_cast<unsigned long long>(pointMipBad), static_cast<unsigned long long>(anisotropicIntegerBad),
                       static_cast<unsigned long long>(gradientLinearBad), static_cast<unsigned long long>(gradientWrongLodRejected), maxGradientLinear);
        logger().write("event=synthetic_mip_anisotropic status=%s fractional_bad=%llu fractional_max=%.6f grad_bad=%llu grad_max=%.6f elongated_different=%llu elongated_max_difference=%.6f",
                       anisotropicFractionalBad == 0 && gradientAnisotropicBad == 0 ? "pass" : "issue",
                       static_cast<unsigned long long>(anisotropicFractionalBad), maxAnisotropicFractional,
                       static_cast<unsigned long long>(gradientAnisotropicBad), maxGradientAnisotropic,
                       static_cast<unsigned long long>(gradientElongatedBad), maxGradientElongated);
        return nullptr;
    }
    const bool pass = linearBad == 0 && pointMipBad == 0 && anisotropicIntegerBad == 0 && nonfinite == 0 &&
                      wrongMip >= 20 && nearest >= 20 && wrongWrap >= 20;
    logger().write("event=scene_sampling_result status=%s name=%s samples=%u channels=%u linear_bad=%llu point_mip_bad=%llu anisotropic_integer_bad=%llu "
                   "nonfinite=%llu max_linear=%.6f max_point_mip=%.6f max_anisotropic_integer=%.6f wrong_mip_rejected=%llu nearest_rejected=%llu wrap_rejected=%llu",
                   pass ? "pass" : "error", name, count, count * 4,
                   static_cast<unsigned long long>(linearBad), static_cast<unsigned long long>(pointMipBad),
                   static_cast<unsigned long long>(anisotropicIntegerBad),
                   static_cast<unsigned long long>(nonfinite), maxLinear, maxPointMip, maxAnisotropicInteger,
                   static_cast<unsigned long long>(wrongMip), static_cast<unsigned long long>(nearest),
                   static_cast<unsigned long long>(wrongWrap));
    logger().write("event=scene_sampling_anisotropic_fractional status=%s name=%s channels=640 mismatches=%llu max_error=%.6f tolerance=%.6f "
                   "nearest_mip_bad=%llu nearest_mip_max_error=%.6f",
                   anisotropicFractionalBad == 0 ? "pass" : "issue", name,
                   static_cast<unsigned long long>(anisotropicFractionalBad), maxAnisotropicFractional, tolerance,
                   static_cast<unsigned long long>(anisotropicPointMipBad), maxAnisotropicPointMip);
    logger().write("event=scene_sampling_anisotropy_comparison name=%s channels=960 different_1x=%llu different_4x=%llu different_8x=%llu tolerance=%.6f",
                   name, static_cast<unsigned long long>(differentAnisotropy[0]),
                   static_cast<unsigned long long>(differentAnisotropy[1]), static_cast<unsigned long long>(differentAnisotropy[2]), tolerance);
    logger().write("event=scene_sampling_empirical_model status=%s name=%s channels=640 mismatches=%llu max_error=%.6f tolerance=%.6f",
                   empiricalFractionalBad == 0 ? "match" : "different", name,
                   static_cast<unsigned long long>(empiricalFractionalBad), empiricalFractionalMax, tolerance);
    for (unsigned i : { 1u, 2u, 3u, 5u })
        logger().write("event=scene_sampling_anisotropic_lod name=%s lod=%.3f channels=160 trilinear_bad=%llu nearest_mip_bad=%llu low_bad=%llu high_bad=%llu different_1x=%llu different_4x=%llu different_8x=%llu",
                       name, lods[i], static_cast<unsigned long long>(fractionalByLod[i]),
                       static_cast<unsigned long long>(pointByLod[i]), static_cast<unsigned long long>(lowByLod[i]),
                       static_cast<unsigned long long>(highByLod[i]),
                       static_cast<unsigned long long>(differentAnisotropyByLod[i][0]),
                       static_cast<unsigned long long>(differentAnisotropyByLod[i][1]),
                       static_cast<unsigned long long>(differentAnisotropyByLod[i][2]));
    return nullptr;
}

const char* verify_spatial_sampling(ID3D11DeviceContext* context, donut::engine::ShaderFactory* shaders, bool subtexel)
{
    if (!context || !shaders) return "spatial_arguments";
    const auto blob = shaders->GetBytecode(donut::engine::ShaderLocation::FRAMEWORK, "passes/spatial_sampling_cs.hlsl", "main");
    const void* code = nullptr;
    size_t codeSize = 0;
    if (!blob || !nvrhi::FindPermutationInBlob(blob->data(), blob->size(), nullptr, 0, &code, &codeSize))
        return "spatial_shader_bytecode";
    constexpr unsigned textureSize = 1024, tileSize = 32, radius = 15, side = 31, count = side * side;
    const float fractionX = subtexel ? 0.25f : 0.f, fractionY = subtexel ? 0.375f : 0.f;
    const char* caseName = subtexel ? "subtexel" : "center";
    struct Coordinate { float u, v; };
    struct Sample { float values[6]; };
    std::vector<uint8_t> pixels(static_cast<size_t>(textureSize) * textureSize * 4, 0);
    std::vector<Coordinate> coordinates(count);
    for (unsigned i = 0; i < count; ++i)
    {
        const unsigned tileX = i % side, tileY = i / side;
        const int offsetX = static_cast<int>(tileX) - static_cast<int>(radius);
        const int offsetY = static_cast<int>(tileY) - static_cast<int>(radius);
        const unsigned x = static_cast<unsigned>(static_cast<int>(tileX * tileSize + 16) + offsetX);
        const unsigned y = static_cast<unsigned>(static_cast<int>(tileY * tileSize + 16) + offsetY);
        pixels[(static_cast<size_t>(y) * textureSize + x) * 4] = 255;
        coordinates[i] = { (tileX * tileSize + 16.5f + fractionX) / textureSize,
                           (tileY * tileSize + 16.5f + fractionY) / textureSize };
    }
    ComPtr<ID3D11Device> device;
    context->GetDevice(&device);
    D3D11_TEXTURE2D_DESC textureDesc {};
    textureDesc.Width = textureSize; textureDesc.Height = textureSize; textureDesc.MipLevels = 1; textureDesc.ArraySize = 1;
    textureDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; textureDesc.SampleDesc.Count = 1;
    textureDesc.Usage = D3D11_USAGE_IMMUTABLE; textureDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA initialTexture {};
    initialTexture.pSysMem = pixels.data(); initialTexture.SysMemPitch = textureSize * 4;
    ComPtr<ID3D11Texture2D> texture;
    HRESULT hr = device->CreateTexture2D(&textureDesc, &initialTexture, &texture);
    if (FAILED(hr)) return "spatial_texture_create";
    std::vector<uint8_t> readback;
    unsigned width = 0, height = 0;
    const char* error = read_rgba_mip(context, texture.Get(), 0, readback, width, height);
    if (error) return error;
    if (width != textureSize || height != textureSize || readback != pixels) return "spatial_texture_contents";
    ComPtr<ID3D11ComputeShader> shader;
    hr = device->CreateComputeShader(code, codeSize, nullptr, &shader);
    if (FAILED(hr)) return "spatial_shader_create";
    ComPtr<ID3D11ShaderResourceView> textureView;
    hr = device->CreateShaderResourceView(texture.Get(), nullptr, &textureView);
    if (FAILED(hr)) return "spatial_texture_view";
    D3D11_BUFFER_DESC desc {};
    desc.ByteWidth = sizeof(Coordinate) * count; desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE; desc.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
    desc.StructureByteStride = sizeof(Coordinate);
    D3D11_SUBRESOURCE_DATA initial {};
    initial.pSysMem = coordinates.data();
    ComPtr<ID3D11Buffer> input, output, staging;
    hr = device->CreateBuffer(&desc, &initial, &input);
    desc.ByteWidth = sizeof(Sample) * count; desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_UNORDERED_ACCESS; desc.StructureByteStride = sizeof(Sample);
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &output);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0; desc.StructureByteStride = 0;
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &staging);
    if (FAILED(hr)) return "spatial_buffer";
    D3D11_SHADER_RESOURCE_VIEW_DESC srv {};
    srv.Format = DXGI_FORMAT_UNKNOWN; srv.ViewDimension = D3D11_SRV_DIMENSION_BUFFER;
    srv.Buffer.NumElements = count;
    ComPtr<ID3D11ShaderResourceView> inputView;
    hr = device->CreateShaderResourceView(input.Get(), &srv, &inputView);
    D3D11_UNORDERED_ACCESS_VIEW_DESC uav {};
    uav.Format = DXGI_FORMAT_UNKNOWN; uav.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
    uav.Buffer.NumElements = count;
    ComPtr<ID3D11UnorderedAccessView> outputView;
    if (SUCCEEDED(hr)) hr = device->CreateUnorderedAccessView(output.Get(), &uav, &outputView);
    if (FAILED(hr)) return "spatial_buffer_view";
    D3D11_SAMPLER_DESC samplerDesc {};
    samplerDesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    samplerDesc.AddressU = samplerDesc.AddressV = samplerDesc.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
    samplerDesc.MaxAnisotropy = 1; samplerDesc.ComparisonFunc = D3D11_COMPARISON_NEVER;
    samplerDesc.MaxLOD = D3D11_FLOAT32_MAX;
    ComPtr<ID3D11SamplerState> linear, anisotropic;
    hr = device->CreateSamplerState(&samplerDesc, &linear);
    samplerDesc.Filter = D3D11_FILTER_ANISOTROPIC; samplerDesc.MaxAnisotropy = 16;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &anisotropic);
    if (FAILED(hr)) return "spatial_sampler";
    ComPtr<ID3D11DeviceContext> deferred;
    hr = device->CreateDeferredContext(0, &deferred);
    if (FAILED(hr)) return "spatial_deferred_context";
    ID3D11ShaderResourceView* resources[] = { textureView.Get(), inputView.Get() };
    ID3D11SamplerState* samplers[] = { linear.Get(), anisotropic.Get() };
    ID3D11UnorderedAccessView* outputPtr = outputView.Get();
    deferred->CSSetShader(shader.Get(), nullptr, 0);
    deferred->CSSetShaderResources(0, 2, resources);
    deferred->CSSetSamplers(0, 2, samplers);
    deferred->CSSetUnorderedAccessViews(0, 1, &outputPtr, nullptr);
    deferred->Dispatch(count, 1, 1);
    ComPtr<ID3D11CommandList> commands;
    hr = deferred->FinishCommandList(FALSE, &commands);
    if (FAILED(hr)) return "spatial_command_list";
    context->ExecuteCommandList(commands.Get(), TRUE);
    context->CopyResource(staging.Get(), output.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr)) return "spatial_map";
    const auto* samples = static_cast<const Sample*>(mapped.pData);
    struct Moments { double sum = 0, x = 0, y = 0, xx = 0, yy = 0, xy = 0, edge = 0; };
    Moments moments[6] {};
    uint64_t nonfinite = 0, outOfRange = 0, linearBad = 0;
    double xVsY = 0, positiveVsNegative = 0;
    for (unsigned i = 0; i < count; ++i)
    {
        const int x = static_cast<int>(i % side) - static_cast<int>(radius);
        const int y = static_cast<int>(i / side) - static_cast<int>(radius);
        const float wx = x == 0 ? 1.f - fractionX : (x == 1 ? fractionX : 0.f);
        const float wy = y == 0 ? 1.f - fractionY : (y == 1 ? fractionY : 0.f);
        if (std::abs(samples[i].values[0] - wx * wy) > 0.0001f) ++linearBad;
        for (unsigned c = 0; c < 6; ++c)
        {
            const float weight = samples[i].values[c];
            if (!std::isfinite(weight)) { ++nonfinite; continue; }
            if (weight < -0.00001f || weight > 1.00001f) ++outOfRange;
            auto& m = moments[c];
            m.sum += weight; m.x += x * weight; m.y += y * weight;
            m.xx += x * x * weight; m.yy += y * y * weight; m.xy += x * y * weight;
            if (std::abs(x) == static_cast<int>(radius) || std::abs(y) == static_cast<int>(radius)) m.edge += std::abs(weight);
        }
        xVsY += std::abs(samples[i].values[2] - samples[i].values[3]);
        positiveVsNegative += std::abs(samples[i].values[4] - samples[i].values[5]);
    }
    const std::vector<Sample> impulse(samples, samples + count);
    context->Unmap(staging.Get(), 0);
    const char* names[] = { "linear", "x4", "x8", "y8", "diagonal_positive", "diagonal_negative" };
    bool momentsOk = nonfinite == 0 && outOfRange == 0;
    for (unsigned c = 0; c < 6; ++c)
    {
        auto& m = moments[c];
        if (m.sum <= 0.0) momentsOk = false;
        else
        {
            m.x /= m.sum; m.y /= m.sum; m.xx = m.xx / m.sum - m.x * m.x;
            m.yy = m.yy / m.sum - m.y * m.y; m.xy = m.xy / m.sum - m.x * m.y;
        }
        if (std::abs(m.sum - 1.0) > 0.02 || std::abs(m.x - fractionX) > 0.1 || std::abs(m.y - fractionY) > 0.1 || m.edge > 0.001)
            momentsOk = false;
        logger().write("event=spatial_sampling_kernel case=%s name=%s sum=%.6f mean_x=%.6f mean_y=%.6f var_x=%.6f var_y=%.6f cov_xy=%.6f edge=%.6f",
                       caseName, names[c], m.sum, m.x, m.y, m.xx, m.yy, m.xy, m.edge);
    }
    const bool directionOk = moments[2].xx > moments[1].xx + 0.2 && moments[2].xx > moments[2].yy + 0.5 &&
                             moments[3].yy > moments[3].xx + 0.5 &&
                             moments[4].xy > 0.5 && moments[5].xy < -0.5 &&
                             xVsY > 0.2 && positiveVsNegative > 0.2;
    logger().write("event=spatial_sampling_result status=%s case=%s probes=%u kernels=6 source_bad=0 nonfinite=%llu out_of_range=%llu linear_bad=%llu "
                   "moments_ok=%u direction_ok=%u x_vs_y=%.6f positive_vs_negative=%.6f",
                   momentsOk && directionOk && linearBad == 0 ? "pass" : "error", caseName, count,
                   static_cast<unsigned long long>(nonfinite), static_cast<unsigned long long>(outOfRange),
                   static_cast<unsigned long long>(linearBad), momentsOk ? 1u : 0u, directionOk ? 1u : 0u,
                   xVsY, positiveVsNegative);
    if (!momentsOk || !directionOk || linearBad != 0) return nullptr;

    std::vector<uint8_t> pattern(pixels.size(), 0);
    for (unsigned tile = 0; tile < count; ++tile)
    {
        const unsigned baseX = (tile % side) * tileSize, baseY = (tile / side) * tileSize;
        for (unsigned y = 1; y < tileSize; ++y)
            for (unsigned x = 1; x < tileSize; ++x)
            {
                uint32_t hash = tile * 747796405u + x * 2891336453u + y * 277803737u;
                hash ^= hash >> 16; hash *= 2246822519u; hash ^= hash >> 13;
                pattern[(static_cast<size_t>(baseY + y) * textureSize + baseX + x) * 4] = static_cast<uint8_t>(hash >> 24);
            }
    }
    initialTexture.pSysMem = pattern.data();
    ComPtr<ID3D11Texture2D> patternTexture;
    hr = device->CreateTexture2D(&textureDesc, &initialTexture, &patternTexture);
    if (FAILED(hr)) return "spatial_pattern_create";
    error = read_rgba_mip(context, patternTexture.Get(), 0, readback, width, height);
    if (error) return error;
    if (width != textureSize || height != textureSize || readback != pattern) return "spatial_pattern_contents";
    ComPtr<ID3D11ShaderResourceView> patternView;
    hr = device->CreateShaderResourceView(patternTexture.Get(), nullptr, &patternView);
    if (FAILED(hr)) return "spatial_pattern_view";
    ID3D11ShaderResourceView* patternResources[] = { patternView.Get(), inputView.Get() };
    deferred->CSSetShader(shader.Get(), nullptr, 0);
    deferred->CSSetShaderResources(0, 2, patternResources);
    deferred->CSSetSamplers(0, 2, samplers);
    deferred->CSSetUnorderedAccessViews(0, 1, &outputPtr, nullptr);
    deferred->Dispatch(count, 1, 1);
    commands.Reset();
    hr = deferred->FinishCommandList(FALSE, &commands);
    if (FAILED(hr)) return "spatial_pattern_command_list";
    context->ExecuteCommandList(commands.Get(), TRUE);
    context->CopyResource(staging.Get(), output.Get());
    hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr)) return "spatial_pattern_map";
    const auto* observed = static_cast<const Sample*>(mapped.pData);
    uint64_t patternBad = 0, patternNonfinite = 0, wrongAxisRejected = 0, pointRejected = 0;
    double maxError = 0.0;
    constexpr double tolerance = 0.002;
    for (unsigned tile = 0; tile < count; ++tile)
    {
        const unsigned baseX = (tile % side) * tileSize, baseY = (tile / side) * tileSize;
        double expected[6] {};
        for (unsigned j = 0; j < count; ++j)
        {
            const unsigned x = baseX + 1 + j % side, y = baseY + 1 + j / side;
            const double value = pattern[(static_cast<size_t>(y) * textureSize + x) * 4] / 255.0;
            for (unsigned c = 0; c < 6; ++c) expected[c] += impulse[j].values[c] * value;
        }
        bool finite = true;
        for (unsigned c = 0; c < 6; ++c)
        {
            if (!std::isfinite(observed[tile].values[c])) { finite = false; continue; }
            const double difference = std::abs(observed[tile].values[c] - expected[c]);
            maxError = (std::max)(maxError, difference);
            if (difference > tolerance) ++patternBad;
        }
        if (!finite) { ++patternNonfinite; continue; }
        if (std::abs(observed[tile].values[2] - expected[3]) > 0.02) ++wrongAxisRejected;
        const double point = pattern[(static_cast<size_t>(baseY + 16) * textureSize + baseX + 16) * 4] / 255.0;
        if (std::abs(observed[tile].values[2] - point) > 0.02) ++pointRejected;
    }
    context->Unmap(staging.Get(), 0);
    logger().write("event=spatial_pattern_result status=%s case=%s tiles=%u samples=%u source_bad=0 nonfinite=%llu mismatches=%llu max_error=%.6f tolerance=%.6f "
                   "wrong_axis_rejected=%llu point_rejected=%llu",
                   patternBad == 0 && patternNonfinite == 0 && wrongAxisRejected >= 100 && pointRejected >= 100 ? "pass" : "error",
                   caseName, count, count * 6, static_cast<unsigned long long>(patternNonfinite),
                   static_cast<unsigned long long>(patternBad), maxError, tolerance,
                   static_cast<unsigned long long>(wrongAxisRejected), static_cast<unsigned long long>(pointRejected));
    return nullptr;
}

const char* verify_spatial_multimip(ID3D11DeviceContext* context, donut::engine::ShaderFactory* shaders)
{
    if (!context || !shaders) return "multimip_arguments";
    const auto blob = shaders->GetBytecode(donut::engine::ShaderLocation::FRAMEWORK, "passes/spatial_multimip_cs.hlsl", "main");
    const void* code = nullptr;
    size_t codeSize = 0;
    if (!blob || !nvrhi::FindPermutationInBlob(blob->data(), blob->size(), nullptr, 0, &code, &codeSize))
        return "multimip_shader_bytecode";
    constexpr unsigned side = 31, count = side * side, radius = 15;
    struct Coordinate { float u, v; };
    struct Sample { float value[3][4]; };
    std::vector<uint8_t> impulses[2], patterns[2];
    std::vector<Coordinate> coordinates(count);
    for (unsigned level = 0; level < 2; ++level)
    {
        const unsigned size = 2048u >> level, tileSize = 64u >> level;
        impulses[level].resize(static_cast<size_t>(size) * size * 4);
        patterns[level].resize(impulses[level].size());
        for (unsigned tile = 0; tile < count; ++tile)
        {
            const unsigned baseX = tile % side * tileSize, baseY = tile / side * tileSize;
            const unsigned center = tileSize / 2;
            const unsigned impulseX = baseX + center - radius + tile % side;
            const unsigned impulseY = baseY + center - radius + tile / side;
            impulses[level][(static_cast<size_t>(impulseY) * size + impulseX) * 4 + level] = 255;
            for (unsigned y = 0; y < side; ++y)
                for (unsigned x = 0; x < side; ++x)
                {
                    uint32_t hash = tile * 747796405u + x * 2891336453u + y * 277803737u + level * 1597334677u;
                    hash ^= hash >> 16; hash *= 2246822519u; hash ^= hash >> 13;
                    const unsigned px = baseX + center - radius + x, py = baseY + center - radius + y;
                    patterns[level][(static_cast<size_t>(py) * size + px) * 4 + level] = static_cast<uint8_t>(hash >> 24);
                }
            if (level == 0)
                coordinates[tile] = { (baseX + 32.75f) / size, (baseY + 32.875f) / size };
        }
    }
    ComPtr<ID3D11Device> device;
    context->GetDevice(&device);
    D3D11_TEXTURE2D_DESC textureDesc {};
    textureDesc.Width = textureDesc.Height = 2048; textureDesc.MipLevels = 2; textureDesc.ArraySize = 1;
    textureDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; textureDesc.SampleDesc.Count = 1;
    textureDesc.Usage = D3D11_USAGE_IMMUTABLE; textureDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    const auto createTexture = [&](std::vector<uint8_t> (&data)[2], ComPtr<ID3D11Texture2D>& texture) -> const char* {
        D3D11_SUBRESOURCE_DATA initial[2] {};
        for (unsigned level = 0; level < 2; ++level)
        {
            initial[level].pSysMem = data[level].data();
            initial[level].SysMemPitch = (2048u >> level) * 4;
        }
        if (FAILED(device->CreateTexture2D(&textureDesc, initial, &texture))) return "multimip_texture_create";
        for (unsigned level = 0; level < 2; ++level)
        {
            std::vector<uint8_t> bytes;
            unsigned width = 0, height = 0;
            const char* error = read_rgba_mip(context, texture.Get(), level, bytes, width, height);
            if (error) return error;
            if (width != (2048u >> level) || height != width || bytes != data[level]) return "multimip_texture_contents";
        }
        return nullptr;
    };
    ComPtr<ID3D11Texture2D> impulseTexture, patternTexture;
    const char* error = createTexture(impulses, impulseTexture);
    if (error) return error;
    error = createTexture(patterns, patternTexture);
    if (error) return error;
    ComPtr<ID3D11ComputeShader> shader;
    HRESULT hr = device->CreateComputeShader(code, codeSize, nullptr, &shader);
    if (FAILED(hr)) return "multimip_shader_create";
    ComPtr<ID3D11ShaderResourceView> impulseView, patternView;
    hr = device->CreateShaderResourceView(impulseTexture.Get(), nullptr, &impulseView);
    if (SUCCEEDED(hr)) hr = device->CreateShaderResourceView(patternTexture.Get(), nullptr, &patternView);
    if (FAILED(hr)) return "multimip_texture_view";
    D3D11_BUFFER_DESC desc {};
    desc.ByteWidth = sizeof(Coordinate) * count; desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE; desc.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
    desc.StructureByteStride = sizeof(Coordinate);
    D3D11_SUBRESOURCE_DATA initial {}; initial.pSysMem = coordinates.data();
    ComPtr<ID3D11Buffer> input, output, staging;
    hr = device->CreateBuffer(&desc, &initial, &input);
    desc.ByteWidth = sizeof(Sample) * count; desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_UNORDERED_ACCESS; desc.StructureByteStride = sizeof(Sample);
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &output);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0; desc.StructureByteStride = 0;
    if (SUCCEEDED(hr)) hr = device->CreateBuffer(&desc, nullptr, &staging);
    if (FAILED(hr)) return "multimip_buffer";
    D3D11_SHADER_RESOURCE_VIEW_DESC srv {};
    srv.Format = DXGI_FORMAT_UNKNOWN; srv.ViewDimension = D3D11_SRV_DIMENSION_BUFFER; srv.Buffer.NumElements = count;
    ComPtr<ID3D11ShaderResourceView> inputView;
    hr = device->CreateShaderResourceView(input.Get(), &srv, &inputView);
    D3D11_UNORDERED_ACCESS_VIEW_DESC uav {};
    uav.Format = DXGI_FORMAT_UNKNOWN; uav.ViewDimension = D3D11_UAV_DIMENSION_BUFFER; uav.Buffer.NumElements = count;
    ComPtr<ID3D11UnorderedAccessView> outputView;
    if (SUCCEEDED(hr)) hr = device->CreateUnorderedAccessView(output.Get(), &uav, &outputView);
    D3D11_SAMPLER_DESC samplerDesc {};
    samplerDesc.Filter = D3D11_FILTER_ANISOTROPIC; samplerDesc.MaxAnisotropy = 16;
    samplerDesc.AddressU = samplerDesc.AddressV = samplerDesc.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
    samplerDesc.ComparisonFunc = D3D11_COMPARISON_NEVER; samplerDesc.MaxLOD = D3D11_FLOAT32_MAX;
    ComPtr<ID3D11SamplerState> sampler;
    if (SUCCEEDED(hr)) hr = device->CreateSamplerState(&samplerDesc, &sampler);
    ComPtr<ID3D11DeviceContext> deferred;
    if (SUCCEEDED(hr)) hr = device->CreateDeferredContext(0, &deferred);
    if (FAILED(hr)) return "multimip_pipeline";
    const auto sample = [&](ID3D11ShaderResourceView* texture, std::vector<Sample>& result) -> const char* {
        ID3D11ShaderResourceView* resources[] = { texture, inputView.Get() };
        ID3D11SamplerState* samplerPtr = sampler.Get();
        ID3D11UnorderedAccessView* outputPtr = outputView.Get();
        deferred->CSSetShader(shader.Get(), nullptr, 0);
        deferred->CSSetShaderResources(0, 2, resources);
        deferred->CSSetSamplers(0, 1, &samplerPtr);
        deferred->CSSetUnorderedAccessViews(0, 1, &outputPtr, nullptr);
        deferred->Dispatch(count, 1, 1);
        ComPtr<ID3D11CommandList> commands;
        if (FAILED(deferred->FinishCommandList(FALSE, &commands))) return "multimip_command_list";
        context->ExecuteCommandList(commands.Get(), TRUE);
        context->CopyResource(staging.Get(), output.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        if (FAILED(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) return "multimip_map";
        const auto* values = static_cast<const Sample*>(mapped.pData);
        result.assign(values, values + count);
        context->Unmap(staging.Get(), 0);
        return nullptr;
    };
    std::vector<Sample> kernel, observed;
    error = sample(impulseView.Get(), kernel);
    if (error) return error;
    error = sample(patternView.Get(), observed);
    if (error) return error;
    struct Moments { double mass = 0, edge = 0, x = 0, y = 0, xx = 0, yy = 0, xy = 0; };
    Moments moments[3][2] {};
    uint64_t nonfinite = 0, invalid = 0, mismatches = 0, wrongAxis = 0, missingMip0 = 0, missingMip1 = 0;
    double maxError = 0;
    for (unsigned j = 0; j < count; ++j)
        for (unsigned c = 0; c < 3; ++c)
            for (unsigned level = 0; level < 2; ++level)
            {
                const float weight = kernel[j].value[c][level];
                if (!std::isfinite(weight)) { ++nonfinite; continue; }
                if (weight < -0.00001f || weight > 1.00001f) ++invalid;
                auto& m = moments[c][level];
                const int x = static_cast<int>(j % side) - static_cast<int>(radius);
                const int y = static_cast<int>(j / side) - static_cast<int>(radius);
                m.mass += weight; m.x += x * weight; m.y += y * weight;
                m.xx += x * x * weight; m.yy += y * y * weight; m.xy += x * y * weight;
                if (j % side == 0 || j % side == side - 1 || j / side == 0 || j / side == side - 1)
                    m.edge += std::abs(weight);
            }
    bool kernelOk = nonfinite == 0 && invalid == 0;
    for (unsigned c = 0; c < 3; ++c)
    {
        for (auto& m : moments[c])
        {
            if (m.mass <= 0.05) { kernelOk = false; continue; }
            m.x /= m.mass; m.y /= m.mass;
            m.xx = m.xx / m.mass - m.x * m.x;
            m.yy = m.yy / m.mass - m.y * m.y;
            m.xy = m.xy / m.mass - m.x * m.y;
            if ((c == 0 && m.xx <= m.yy + 0.1) ||
                (c == 1 && m.yy <= m.xx + 0.1) || (c == 2 && m.xy <= 0.1)) kernelOk = false;
        }
        kernelOk = kernelOk && std::abs(moments[c][0].mass + moments[c][1].mass - 1.0) < 0.02 &&
            moments[c][0].edge < 0.001 && moments[c][1].edge < 0.001;
        logger().write("event=multimip_kernel name=%s mip0=%.6f mip1=%.6f edge0=%.6f edge1=%.6f "
                       "var_x0=%.6f var_y0=%.6f cov0=%.6f var_x1=%.6f var_y1=%.6f cov1=%.6f",
                       c == 0 ? "horizontal" : (c == 1 ? "vertical" : "diagonal"),
                       moments[c][0].mass, moments[c][1].mass, moments[c][0].edge, moments[c][1].edge,
                       moments[c][0].xx, moments[c][0].yy, moments[c][0].xy,
                       moments[c][1].xx, moments[c][1].yy, moments[c][1].xy);
    }
    for (unsigned tile = 0; tile < count; ++tile)
    {
        double expected[3][2] {};
        for (unsigned level = 0; level < 2; ++level)
        {
            const unsigned size = 2048u >> level, tileSize = 64u >> level;
            const unsigned baseX = tile % side * tileSize + tileSize / 2 - radius;
            const unsigned baseY = tile / side * tileSize + tileSize / 2 - radius;
            for (unsigned j = 0; j < count; ++j)
            {
                const double value = patterns[level][(static_cast<size_t>(baseY + j / side) * size + baseX + j % side) * 4 + level] / 255.0;
                for (unsigned c = 0; c < 3; ++c) expected[c][level] += kernel[j].value[c][level] * value;
            }
        }
        for (unsigned c = 0; c < 3; ++c)
            for (unsigned level = 0; level < 2; ++level)
            {
                const float value = observed[tile].value[c][level];
                if (!std::isfinite(value)) { ++nonfinite; continue; }
                const double difference = std::abs(value - expected[c][level]);
                maxError = (std::max)(maxError, difference);
                if (difference > 0.002) ++mismatches;
            }
        const double total = observed[tile].value[0][0] + observed[tile].value[0][1];
        if (std::abs(total - expected[1][0] - expected[1][1]) > 0.02) ++wrongAxis;
        if (std::abs(total - expected[0][1]) > 0.02) ++missingMip0;
        if (std::abs(total - expected[0][0]) > 0.02) ++missingMip1;
    }
    const bool pass = kernelOk && nonfinite == 0 && mismatches == 0 && wrongAxis >= 100 &&
                      missingMip0 >= 100 && missingMip1 >= 100;
    logger().write("event=multimip_result status=%s tiles=%u samples=%u source_bad=0 nonfinite=%llu invalid=%llu kernel_ok=%u "
                   "mismatches=%llu max_error=%.6f tolerance=0.002000 wrong_axis=%llu missing_mip0=%llu missing_mip1=%llu",
                   pass ? "pass" : "error", count, count * 3 * 2, static_cast<unsigned long long>(nonfinite),
                   static_cast<unsigned long long>(invalid), kernelOk ? 1u : 0u, static_cast<unsigned long long>(mismatches),
                   maxError, static_cast<unsigned long long>(wrongAxis), static_cast<unsigned long long>(missingMip0),
                   static_cast<unsigned long long>(missingMip1));
    return nullptr;
}

void verify_scene_mips(nvrhi::IDevice* device, donut::engine::ShaderFactory* shaders,
                       const std::vector<donut::engine::Material*>& materials)
{
    static const int setting = [] {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_SCENE_MIP_TEST", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND) return 0;
        if (size == 1 && value[0] == L'1') return 1;
        if (size == 1 && value[0] == L'2') return 2;
        return -1;
    }();
    if (setting == 0 || logger().frame != 120) return;
    auto fail = [](const char* stage) { logger().write("event=scene_mip_error stage=%s", stage); };
    if (setting != 1 && setting != 2) { fail("config"); return; }
    if (!device) { fail("device"); return; }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    if (!context) { fail("context"); return; }
    for (const char* name : { "arch", "bricks" })
    {
        const donut::engine::Material* selected = nullptr;
        for (const auto* material : materials)
        {
            if (!material) { fail("material"); return; }
            if (material->name == name)
            {
                if (selected) { fail("duplicate_material"); return; }
                selected = material;
            }
        }
        if (!selected || !selected->normalsTexture || !selected->normalsTexture->texture ||
            selected->normalsTexture->texture->GetDesc().format != nvrhi::Format::RGBA8_UNORM)
        { fail("normal_texture"); return; }
        ComPtr<ID3D11Texture2D> source;
        auto* resource = native(selected->normalsTexture->texture);
        HRESULT hr = resource ? resource->QueryInterface(IID_PPV_ARGS(&source)) : E_POINTER;
        if (FAILED(hr)) { fail("native_texture"); return; }
        D3D11_TEXTURE2D_DESC desc {};
        source->GetDesc(&desc);
        if (desc.Width != 1024 || desc.Height != 1024 || desc.MipLevels != 11)
        { fail("expected_mip_chain"); return; }
        std::vector<uint8_t> previous;
        unsigned width = 0, height = 0;
        const char* error = read_rgba_mip(context, source.Get(), 0, previous, width, height);
        if (error) { fail(error); return; }
        char digest[65] {};
        if (!sha256_rgba(previous, digest)) { fail("source_texture_hash"); return; }
        logger().write("event=scene_mip_base name=%s width=%u height=%u levels=%u rgba_sha256=%s",
                       name, width, height, desc.MipLevels, digest);
        if (setting == 2)
        {
            error = verify_scene_sampling(context, source.Get(), shaders, name);
            if (error) { fail(error); return; }
            continue;
        }
        std::vector<uint8_t> cpuChain = previous;
        uint64_t rejectedTotal = 0;
        for (unsigned level = 1; level < desc.MipLevels; ++level)
        {
            std::vector<uint8_t> current;
            unsigned nextWidth = 0, nextHeight = 0;
            error = read_rgba_mip(context, source.Get(), level, current, nextWidth, nextHeight);
            if (error) { fail(error); return; }
            if (width != nextWidth * 2 || height != nextHeight * 2)
            { fail("mip_dimensions"); return; }
            uint64_t mismatches = 0, nearestRejected = 0, chainMismatches = 0;
            unsigned maxErrorQuarters = 0, chainMaxError = 0;
            std::vector<uint8_t> cpuNext(current.size());
            for (unsigned y = 0; y < nextHeight; ++y)
                for (unsigned x = 0; x < nextWidth; ++x)
                    for (unsigned channel = 0; channel < 4; ++channel)
                    {
                        const size_t top = (static_cast<size_t>(y * 2) * width + x * 2) * 4 + channel;
                        const unsigned sum = previous[top] + previous[top + 4] +
                            previous[top + width * 4] + previous[top + width * 4 + 4];
                        const size_t outputIndex = (static_cast<size_t>(y) * nextWidth + x) * 4 + channel;
                        const unsigned value = current[outputIndex];
                        const unsigned cpuSum = cpuChain[top] + cpuChain[top + 4] +
                            cpuChain[top + width * 4] + cpuChain[top + width * 4 + 4];
                        const unsigned quotient = cpuSum / 4, remainder = cpuSum % 4;
                        const unsigned cpuValue = quotient + (remainder > 2 || (remainder == 2 && (quotient & 1)) ? 1 : 0);
                        cpuNext[outputIndex] = static_cast<uint8_t>(cpuValue);
                        const unsigned chainError = static_cast<unsigned>(std::abs(static_cast<int>(value) - static_cast<int>(cpuValue)));
                        chainMaxError = (std::max)(chainMaxError, chainError);
                        if (chainError > level) ++chainMismatches;
                        const unsigned difference = static_cast<unsigned>(std::abs(static_cast<int>(value * 4) - static_cast<int>(sum)));
                        maxErrorQuarters = (std::max)(maxErrorQuarters, difference);
                        if (difference > 4) ++mismatches;
                        if (std::abs(static_cast<int>(value) - static_cast<int>(previous[top])) > 1) ++nearestRejected;
                    }
            rejectedTotal += nearestRejected;
            logger().write("event=scene_mip_result status=%s name=%s level=%u width=%u height=%u channels=%llu "
                           "mismatches=%llu max_error_quarters=%u nearest_rejected=%llu chain_mismatches=%llu chain_max_error=%u",
                           mismatches == 0 && chainMismatches == 0 ? "pass" : "error", name, level, nextWidth, nextHeight,
                           static_cast<unsigned long long>(current.size()), static_cast<unsigned long long>(mismatches),
                           maxErrorQuarters, static_cast<unsigned long long>(nearestRejected),
                           static_cast<unsigned long long>(chainMismatches), chainMaxError);
            previous = std::move(current);
            cpuChain = std::move(cpuNext);
            width = nextWidth; height = nextHeight;
        }
        logger().write("event=scene_mip_controls status=%s name=%s nearest_rejected=%llu",
                       rejectedTotal >= 1000 ? "pass" : "error", name, static_cast<unsigned long long>(rejectedTotal));
    }
    if (setting == 2)
    {
        std::vector<std::vector<uint8_t>> pixels(11);
        D3D11_SUBRESOURCE_DATA subresources[11] {};
        for (unsigned level = 0; level < 11; ++level)
        {
            const unsigned size = 1024u >> level;
            pixels[level].resize(static_cast<size_t>(size) * size * 4);
            for (size_t i = 0; i < pixels[level].size(); ++i)
                pixels[level][i] = synthetic_mip_sentinel(level, static_cast<unsigned>(i % 4));
            subresources[level].pSysMem = pixels[level].data();
            subresources[level].SysMemPitch = size * 4;
        }
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 1024; desc.Height = 1024; desc.MipLevels = 11; desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_IMMUTABLE; desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        ComPtr<ID3D11Device> nativeDevice;
        context->GetDevice(&nativeDevice);
        ComPtr<ID3D11Texture2D> texture;
        HRESULT hr = nativeDevice->CreateTexture2D(&desc, subresources, &texture);
        if (FAILED(hr)) { fail("synthetic_mip_texture_create"); return; }
        const char* error = verify_scene_sampling(context, texture.Get(), shaders, "synthetic", true);
        if (error) { fail(error); return; }
        error = verify_scene_sampling(context, texture.Get(), shaders, "synthetic_sweep", true, true);
        if (error) { fail(error); return; }
        for (unsigned level = 0; level < 11; ++level)
            for (size_t i = 0; i < pixels[level].size(); ++i)
                pixels[level][i] = basis_mip_sentinel(level, static_cast<unsigned>(i % 4));
        ComPtr<ID3D11Texture2D> basisTexture;
        hr = nativeDevice->CreateTexture2D(&desc, subresources, &basisTexture);
        if (FAILED(hr)) { fail("basis_mip_texture_create"); return; }
        error = verify_scene_sampling(context, basisTexture.Get(), shaders, "basis", true, true, true);
        if (error) { fail(error); return; }
        ComPtr<ID3D11Device> warpDevice;
        ComPtr<ID3D11DeviceContext> warpContext;
        hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION,
                               &warpDevice, nullptr, &warpContext);
        if (FAILED(hr)) { fail("warp_device_create"); return; }
        ComPtr<ID3D11Texture2D> warpTexture;
        hr = warpDevice->CreateTexture2D(&desc, subresources, &warpTexture);
        if (FAILED(hr)) { fail("warp_basis_texture_create"); return; }
        error = verify_scene_sampling(warpContext.Get(), warpTexture.Get(), shaders, "warp_basis",
                                      true, true, true, false, false, false, 1, true);
        if (error) { fail(error); return; }
        error = verify_scene_sampling(context, basisTexture.Get(), shaders, "fine", true, true, true, true);
        if (error) { fail(error); return; }
        error = verify_scene_sampling(context, basisTexture.Get(), shaders, "micro", true, true, true, false, true);
        if (error) { fail(error); return; }
        for (unsigned low : { 1u, 2u, 4u })
        {
            for (unsigned level = 0; level < 11; ++level)
                for (size_t i = 0; i < pixels[level].size(); ++i)
                    pixels[level][i] = basis_mip_sentinel(level, static_cast<unsigned>(i % 4), low);
            ComPtr<ID3D11Texture2D> ulpTexture;
            hr = nativeDevice->CreateTexture2D(&desc, subresources, &ulpTexture);
            if (FAILED(hr)) { fail("ulp_mip_texture_create"); return; }
            error = verify_scene_sampling(context, ulpTexture.Get(), shaders, "ulp", true, true, true, false, false, true, low);
            if (error) { fail(error); return; }
        }
        error = verify_spatial_sampling(context, shaders, false);
        if (error) { fail(error); return; }
        error = verify_spatial_sampling(context, shaders, true);
        if (error) { fail(error); return; }
        error = verify_spatial_multimip(context, shaders);
        if (error) { fail(error); return; }
    }
}

void verify_gbuffer_reference(nvrhi::IDevice* device, donut::engine::ShaderFactory* shaders)
{
    static const int setting = [] {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_GBUFFER_REFERENCE_TEST", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
            return 0;
        if (size == 1 && value[0] == L'1')
            return 1;
        if (size == 1 && value[0] == L'2')
            return 2;
        if (size == 1 && value[0] == L'3')
            return 3;
        logger().write("event=gbuffer_reference_error stage=config error=expected_1_2_or_3");
        return -1;
    }();
    if (setting <= 0 || logger().frame != 120)
        return;
    if (!device || !shaders)
    {
        logger().write("event=gbuffer_reference_error stage=arguments");
        return;
    }
    if (setting == 3)
    {
        const auto cs = shaders->GetBytecode(donut::engine::ShaderLocation::FRAMEWORK, "passes/toksvig_diagnostic_cs.hlsl", "main");
        if (!cs)
        {
            logger().write("event=gbuffer_reference_error stage=toksvig_bytecode");
            return;
        }
        auto* nativeDevice = static_cast<ID3D11Device*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_Device));
        const auto result = run_toksvig_test(nativeDevice, cs->data(), cs->size());
        logger().write("event=toksvig_result status=%s cases=%u mismatches=%u nonfinite=%u zero_power_nonfinite=%u max_error=%.8f hr=0x%08lX first_mismatch=%u expected=%.9f actual=%.9f",
                       result.error == 0 && result.cases == 33 && result.mismatches == 0 &&
                           result.nonfinite == 0 && result.zeroPowerNonfinite == 5 ? "pass" : "error",
                       result.cases, result.mismatches, result.nonfinite, result.zeroPowerNonfinite,
                       result.maxError, result.error, result.firstMismatch, result.firstExpected, result.firstActual);
        return;
    }
    const auto vs = shaders->GetBytecode(donut::engine::ShaderLocation::FRAMEWORK, "passes/gbuffer_vs.hlsl", "main");
    const auto ps = shaders->GetBytecode(donut::engine::ShaderLocation::FRAMEWORK, "passes/gbuffer_ps.hlsl", "main");
    if (!vs || !ps)
    {
        logger().write("event=gbuffer_reference_error stage=bytecode");
        return;
    }
    auto* nativeDevice = static_cast<ID3D11Device*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_Device));
    const bool texturedMaterials = setting == 2;
    const auto result = run_gbuffer_reference_test(nativeDevice, vs->data(), vs->size(), ps->data(), ps->size(), texturedMaterials);
    if (texturedMaterials)
    {
        logger().write("event=gbuffer_material_result status=%s cases=%u mismatches=%u hr=0x%08lX normal_map_rejected=%u roughness_rejected=%u",
                       result.error == 0 && result.cases == 7 && result.mismatches == 0 &&
                           result.normalMapRejected == 2 && result.roughnessRejected == 1 ? "pass" : "error",
                       result.cases, result.mismatches, result.error, result.normalMapRejected, result.roughnessRejected);
        logger().write("event=nonuniform_normal status=%s normal=%.6f,%.6f,%.6f tangent_dot=%.6f naive=%u mapped=%u mirrored=%u sheared=%u",
                       !result.nonUniformTested || (!result.nonUniformCorrect && !result.nonUniformNaive) ? "error" :
                          (result.nonUniformCorrect && result.nonUniformMapped && result.nonUniformMirrored && result.nonUniformSheared ? "pass" : "issue"),
                       result.nonUniformNormal[0], result.nonUniformNormal[1], result.nonUniformNormal[2],
                       result.nonUniformDot, result.nonUniformNaive ? 1u : 0u,
                       result.nonUniformMapped ? 1u : 0u, result.nonUniformMirrored ? 1u : 0u,
                       result.nonUniformSheared ? 1u : 0u);
    }
    else
    {
        logger().write("event=gbuffer_reference_result status=%s cases=%u mismatches=%u hr=0x%08lX local_rejected=%u view_rejected=%u",
                       result.error == 0 && result.cases == 4 && result.mismatches == 0 &&
                           result.localRejected == 3 && result.viewRejected == 2 ? "pass" : "error",
                       result.cases, result.mismatches, result.error, result.localRejected, result.viewRejected);
    }
    for (unsigned i = 0; i < result.cases; ++i)
        logger().write("event=%s index=%u mismatches=%u",
                       texturedMaterials ? "gbuffer_material_case" : "gbuffer_reference_case", i, result.caseMismatches[i]);
}

void capture_gbuffer_jitter(nvrhi::IDevice* device, nvrhi::IBuffer* viewBuffer, nvrhi::ITexture* diffuse,
                           donut::engine::ShaderFactory* shaders, uint64_t frame)
{
    const int setting = gbuffer_jitter_setting();
    if (frame < 2 || frame > 5 || setting == 0) return;
    auto& capture = gbufferJitterCapture;
    capture = {};
    capture.frame = frame;
    capture.shaders = shaders;
    if (setting != 1) { capture.error = "config"; return; }
    if (!device || !viewBuffer || !diffuse || !shaders) { capture.error = "arguments"; return; }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    auto* expectedBuffer = static_cast<ID3D11Buffer*>(viewBuffer->getNativeObject(nvrhi::ObjectTypes::D3D11_Buffer));
    if (!context || !expectedBuffer || !native(diffuse)) { capture.error = "native_objects"; return; }
    Microsoft::WRL::ComPtr<ID3D11Buffer> bound;
    Microsoft::WRL::ComPtr<ID3D11VertexShader> vertexShader;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> target;
    context->VSGetConstantBuffers(0, 1, &bound);
    context->VSGetShader(&vertexShader, nullptr, nullptr);
    context->OMGetRenderTargets(1, &target, nullptr);
    Microsoft::WRL::ComPtr<ID3D11Resource> targetResource;
    if (target) target->GetResource(&targetResource);
    if (bound.Get() != expectedBuffer || !vertexShader || targetResource.Get() != native(diffuse))
    {
        capture.error = "bindings";
        return;
    }
    D3D11_BUFFER_DESC desc {};
    bound->GetDesc(&desc);
    if (desc.ByteWidth != sizeof(GBufferFillConstants)) { capture.error = "buffer_size"; return; }
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0; desc.StructureByteStride = 0;
    Microsoft::WRL::ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    if (!nativeDevice) { capture.error = "device"; return; }
    Microsoft::WRL::ComPtr<ID3D11Buffer> staging;
    HRESULT hr = nativeDevice->CreateBuffer(&desc, nullptr, &staging);
    if (FAILED(hr)) { capture.error = "create_staging"; capture.hr = hr; return; }
    context->CopyResource(staging.Get(), bound.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr)) { capture.error = "map"; capture.hr = hr; return; }
    memcpy(&capture.constants, mapped.pData, sizeof(capture.constants));
    context->Unmap(staging.Get(), 0);
    capture.error = nullptr;
}

bool scene_jitter_test_enabled(uint64_t frame)
{
    return frame >= 120 && frame <= (scene_jitter_setting() == 2 ? 183u : 123u) && scene_jitter_setting() != 0;
}

bool scene_coverage_test_enabled()
{
    return scene_coverage_setting() == 1;
}

bool scene_reverse_view_enabled()
{
    static const bool enabled = [] {
        wchar_t value[8] {};
        return GetEnvironmentVariableW(L"OPTISCALER_DEMO_SCENE_REVERSE_VIEW", value, 8) == 1 && value[0] == L'1';
    }();
    return enabled;
}

bool scene_opaque_ceiling_enabled()
{
    static const bool enabled = [] {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_SCENE_OPAQUE_CEILING", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND) return true;
        return !(size == 1 && value[0] == L'0');
    }();
    return enabled;
}

bool scene_phase_sweep_enabled(uint64_t frame)
{
    return scene_jitter_setting() == 2 && frame >= 120 && frame <= 183;
}

void fail_scene_jitter(const char* stage)
{
    if (!sceneJitterCapture.error)
        sceneJitterCapture.error = stage;
}

void fail_scene_normals(const char* stage)
{
    if (!sceneNormalsCapture.error) sceneNormalsCapture.error = stage;
}

void begin_scene_subpixel()
{
    sceneMaterialIdCapture = {};
    sceneMaterialReferenceCapture = {};
}

void fail_scene_subpixel(const char* stage)
{
    if (!sceneMaterialIdCapture.error) sceneMaterialIdCapture.error = stage;
}

bool capture_scene_material_ids(nvrhi::IDevice* device, nvrhi::ITexture* texture, unsigned index,
                                unsigned width, unsigned height, unsigned scale,
                                const std::vector<donut::engine::Material*>& materials)
{
    auto& capture = sceneMaterialIdCapture;
    if (capture.error) return false;
    if (!device || !texture || index > 1 || width == 0 || height == 0 ||
        (index == 0 && scale != 1) || (index == 1 && (scale != 8 || capture.width != width || capture.height != height)) ||
        !capture.ids[index].empty())
    {
        fail_scene_subpixel("arguments");
        return false;
    }
    if (index == 0)
    {
        capture.width = width; capture.height = height;
        capture.names.resize(materials.size() + 1);
        capture.maps.resize(materials.size() + 1);
        for (const auto* material : materials)
        {
            if (!material || material->materialID <= 0 ||
                static_cast<size_t>(material->materialID) >= capture.names.size() ||
                !capture.names[material->materialID].empty())
            {
                fail_scene_subpixel("material_ids");
                return false;
            }
            const auto id = static_cast<size_t>(material->materialID);
            capture.names[id] = material->name;
            capture.maps[id] = (material->diffuseTexture && material->diffuseTexture->texture ? 1u : 0u) |
                               (material->specularTexture && material->specularTexture->texture && material->specularTextureType ? 2u : 0u) |
                               (material->normalsTexture && material->normalsTexture->texture ? 4u : 0u) |
                               (material->emissiveTexture && material->emissiveTexture->texture ? 8u : 0u);
        }
    }
    else capture.scale = scale;
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    ComPtr<ID3D11Texture2D> source;
    HRESULT hr = native(texture) ? native(texture)->QueryInterface(IID_PPV_ARGS(&source)) : E_POINTER;
    if (FAILED(hr) || !context)
    {
        fail_scene_subpixel("native_texture");
        return false;
    }
    D3D11_TEXTURE2D_DESC desc {};
    source->GetDesc(&desc);
    if (desc.Format != DXGI_FORMAT_R32_UINT || desc.Width < width * scale || desc.Height < height * scale ||
        desc.MipLevels != 1 || desc.ArraySize != 1 || desc.SampleDesc.Count != 1)
    {
        fail_scene_subpixel("texture_desc");
        return false;
    }
    ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; desc.MiscFlags = 0;
    ComPtr<ID3D11Texture2D> staging;
    hr = nativeDevice->CreateTexture2D(&desc, nullptr, &staging);
    if (FAILED(hr)) { fail_scene_subpixel("create_staging"); return false; }
    context->CopyResource(staging.Get(), source.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr)) { fail_scene_subpixel("map"); return false; }
    capture.ids[index].resize(static_cast<size_t>(width * scale) * height * scale);
    for (unsigned row = 0; row < height * scale; ++row)
        memcpy(capture.ids[index].data() + static_cast<size_t>(row) * width * scale,
               static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(row) * mapped.RowPitch,
               static_cast<size_t>(width * scale) * sizeof(uint32_t));
    context->Unmap(staging.Get(), 0);
    return true;
}

bool capture_scene_material_id_depth(nvrhi::IDevice* device, nvrhi::ITexture* depth, unsigned width, unsigned height)
{
    auto& capture = sceneMaterialIdCapture;
    if (!device || !depth || width != capture.width || height != capture.height || !capture.depth.empty())
    { fail_scene_subpixel("id_depth_arguments"); return false; }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    Stats stats;
    if (!context || !sample_texture(context, native(depth), true, width, height, 0, 0, "scene_id_depth", stats, &capture.depth))
    { fail_scene_subpixel("id_depth_readback"); return false; }
    return true;
}

void capture_scene_material_reference(nvrhi::IDevice* device, nvrhi::ITexture* const* textures, nvrhi::ITexture* depth,
                                      unsigned width, unsigned height,
                                      const std::vector<donut::engine::Material*>& materials)
{
    auto& result = sceneMaterialReferenceCapture;
    const auto& ids = sceneMaterialIdCapture.ids[0];
    const auto& original = sceneNormalsCapture;
    const size_t count = static_cast<size_t>(width) * height;
    if (!device || !textures || !depth || ids.size() != count || original.diffuse[0].size() != count * 4 ||
        original.other[0][0].size() != count * 4 || original.other[0][2].size() != count * 4 ||
        original.normals[0].size() != count * 8 || sceneMaterialIdCapture.depth.size() != count * 4)
    {
        result.error = "arguments";
        return;
    }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    if (!context) { result.error = "context"; return; }
    Stats depthStats;
    std::vector<uint8_t> referenceDepth;
    if (!sample_texture(context, native(depth), true, width, height, 0, 0, "scene_reference_depth", depthStats, &referenceDepth))
    { result.error = "depth_readback"; return; }
    uint64_t idVsOriginal = 0, referenceVsOriginal = 0, referenceVsId = 0;
    for (size_t p = 0; p < count; ++p)
    {
        uint32_t originalBits = 0, idBits = 0, referenceBits = 0;
        memcpy(&originalBits, &original.other[0][2][p * 4], sizeof(originalBits));
        memcpy(&idBits, &sceneMaterialIdCapture.depth[p * 4], sizeof(idBits));
        memcpy(&referenceBits, &referenceDepth[p * 4], sizeof(referenceBits));
        originalBits &= 0x00ffffffu; idBits &= 0x00ffffffu; referenceBits &= 0x00ffffffu;
        if (idBits != originalBits) ++idVsOriginal;
        if (referenceBits != originalBits) ++referenceVsOriginal;
        if (referenceBits != idBits) ++referenceVsId;
        if ((idBits != originalBits || referenceBits != originalBits) &&
            (idVsOriginal + referenceVsOriginal) <= 20)
            logger().write("event=scene_pass_depth_difference x=%u y=%u original=%06X id=%06X reference=%06X",
                           static_cast<unsigned>(p % width), static_cast<unsigned>(p / width), originalBits, idBits, referenceBits);
    }
    logger().write("event=scene_pass_depths status=pass pixels=%llu id_vs_original=%llu reference_vs_original=%llu reference_vs_id=%llu",
                   static_cast<unsigned long long>(count), static_cast<unsigned long long>(idVsOriginal),
                   static_cast<unsigned long long>(referenceVsOriginal), static_cast<unsigned long long>(referenceVsId));
    ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    std::vector<float> samples[8];
    for (unsigned target = 1; target < 8; ++target)
    {
        ComPtr<ID3D11Texture2D> source;
        HRESULT hr = textures[target] && native(textures[target])
            ? native(textures[target])->QueryInterface(IID_PPV_ARGS(&source)) : E_POINTER;
        if (FAILED(hr)) { result.error = "source"; return; }
        D3D11_TEXTURE2D_DESC desc {};
        source->GetDesc(&desc);
        if (desc.Format != DXGI_FORMAT_R32G32B32A32_FLOAT || desc.Width < width || desc.Height < height ||
            desc.MipLevels != 1 || desc.ArraySize != 1 || desc.SampleDesc.Count != 1)
        {
            result.error = "texture_desc";
            return;
        }
        desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; desc.MiscFlags = 0;
        ComPtr<ID3D11Texture2D> staging;
        hr = nativeDevice->CreateTexture2D(&desc, nullptr, &staging);
        if (FAILED(hr)) { result.error = "create_staging"; return; }
        context->CopyResource(staging.Get(), source.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr)) { result.error = "map"; return; }
        samples[target].resize(count * 4);
        for (unsigned row = 0; row < height; ++row)
            memcpy(samples[target].data() + static_cast<size_t>(row) * width * 4,
                   static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(row) * mapped.RowPitch,
                   static_cast<size_t>(width) * 4 * sizeof(float));
        context->Unmap(staging.Get(), 0);
    }
    std::vector<const donut::engine::Material*> byId(materials.size() + 1, nullptr);
    result.materials.resize(byId.size());
    if (scene_coverage_setting() == 1) result.selectedOpacity.resize(count);
    for (const auto* material : materials)
    {
        if (!material || material->materialID <= 0 ||
            static_cast<size_t>(material->materialID) >= byId.size() || byId[material->materialID])
        {
            result.error = "material_ids";
            return;
        }
        byId[material->materialID] = material;
    }
    if (scene_coverage_setting() < 0) { result.error = "coverage_config"; return; }
    if (scene_coverage_setting() == 1)
    {
        for (size_t id = 1; id < byId.size(); ++id)
            if (byId[id])
                logger().write("event=scene_coverage_material id=%u domain=%u opacity=%.9g name=%s",
                               static_cast<unsigned>(id), static_cast<unsigned>(byId[id]->domain),
                               byId[id]->opacity, byId[id]->name.c_str());
        std::string row;
        row.reserve(static_cast<size_t>(width) * 22);
        for (unsigned y = 0; y < height; ++y)
        {
            row.clear();
            for (unsigned x = 0; x < width; ++x)
            {
                const size_t p = static_cast<size_t>(y) * width + x;
                uint32_t depthBits = 0, alphaBits = 0;
                memcpy(&depthBits, &original.other[0][2][p * 4], sizeof(depthBits));
                memcpy(&alphaBits, &samples[2][p * 4 + 3], sizeof(alphaBits));
                char record[23] {};
                if (std::snprintf(record, sizeof(record), "%08X%06X%08X",
                                  ids[p], depthBits & 0x00ffffffu, alphaBits) != 22)
                { result.error = "coverage_row_format"; return; }
                row.append(record, 22);
            }
            logger().write("event=scene_coverage_row row=%u width=%u data=%s", y, width, row.c_str());
        }
    }
    const char* textureNames[] = { "arch", "bricks" };
    for (unsigned textureIndex = 0; textureIndex < std::size(textureNames); ++textureIndex)
    {
        const char* name = textureNames[textureIndex];
        const donut::engine::Material* selected = nullptr;
        for (const auto* material : materials)
            if (material->name == name)
            {
                if (selected) { result.error = "duplicate_texture_material"; return; }
                selected = material;
            }
        if (!selected || !selected->normalsTexture || !selected->normalsTexture->texture)
        { result.error = "missing_source_texture"; return; }
        ComPtr<ID3D11Texture2D> source;
        auto* resource = native(selected->normalsTexture->texture);
        HRESULT hr = resource ? resource->QueryInterface(IID_PPV_ARGS(&source)) : E_POINTER;
        if (FAILED(hr)) { result.error = "source_texture_native"; return; }
        std::vector<uint8_t> pixels;
        result.error = read_rgba_mip(context, source.Get(), 0, pixels,
                                     result.textureWidth[textureIndex], result.textureHeight[textureIndex]);
        if (result.error) return;
        if (!sha256_rgba(pixels, result.textureDigest[textureIndex]))
        { result.error = "source_texture_hash"; return; }
    }
    const auto saturate = [](float x) { return (std::min)(1.f, (std::max)(0.f, x)); };
    const auto srgb = [&](float x) {
        x = saturate(x);
        return x <= 0.0031308f ? 12.92f * x : 1.055f * std::pow(x, 1.f / 2.4f) - 0.055f;
    };
    const auto length = [](const float* v) { return std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]); };
    for (size_t p = 0; p < count; ++p)
    {
        const size_t offset = p * 4;
        const uint32_t id = ids[p];
        const float refId = samples[4][offset + 3];
        if (!std::isfinite(refId) || std::abs(refId - static_cast<float>(id)) > 0.001f || id >= byId.size() ||
            (id != 0 && !byId[id]))
        {
            ++result.idMismatch;
            if (result.idMismatch <= 10)
                logger().write("event=scene_material_id_mismatch x=%u y=%u id=%u ref_id=%.6f",
                               static_cast<unsigned>(p % width), static_cast<unsigned>(p / width), id, refId);
            continue;
        }
        if (id == 0) continue;
        ++result.pixels;
        bool finite = true;
        for (unsigned t = 1; t < 8; ++t)
            for (unsigned c = 0; c < 4; ++c)
                finite = finite && std::isfinite(samples[t][offset + c]);
        if (!finite) { ++result.nonfinite; continue; }
        auto& materialResult = result.materials[id];
        ++materialResult.checked;
        const auto& mat = *byId[id];
        if (scene_coverage_setting() == 1)
            result.selectedOpacity[p] = mat.opacity * samples[2][offset + 3];
        if (mat.normalsTexture && mat.normalsTexture->texture)
        {
            const float* sampling = &samples[7][offset];
            ++result.gradientPixels;
            ++materialResult.gradientPixels;
            result.gradientMaxError = (std::max)(result.gradientMaxError, sampling[0]);
            if (sampling[0] > 0.002f) ++result.gradientMismatch;
            if (sampling[1] > 0.02f) { ++result.gradientControl; ++materialResult.gradientControl; }
            result.minLod = (std::min)(result.minLod, sampling[2]);
            result.maxLod = (std::max)(result.maxLod, sampling[2]);
            if (sampling[2] > 0.01f) ++result.minified;
            if (std::abs(sampling[2] - std::round(sampling[2])) > 0.001f) ++result.fractionalLod;
            const auto mipLevels = mat.normalsTexture->texture->GetDesc().mipLevels;
            if (mipLevels == 0) { result.error = "normal_mip_levels"; return; }
            const float clamped = (std::min)(static_cast<float>(mipLevels - 1), (std::max)(0.f, sampling[3]));
            if (std::abs(sampling[2] - clamped) > 0.002f) ++result.lodClampMismatch;
            if (p % 61 == 0)
            {
                uint32_t depthBits = 0;
                memcpy(&depthBits, &original.other[0][2][offset], sizeof(depthBits));
                logger().write("event=scene_implicit_point index=%llu id=%u depth=%06X normal=%.9g,%.9g,%.9g lod=%.9g name=%s",
                               static_cast<unsigned long long>(p), id, depthBits & 0x00ffffffu, samples[2][offset],
                               samples[2][offset + 1], samples[2][offset + 2], sampling[2], mat.name.c_str());
            }
        }
        const float* s = &samples[1][offset];
        const float* n = &samples[2][offset];
        const float* e = &samples[3][offset];
        const float* geom = &samples[4][offset];
        const float* tangent = &samples[5][offset];
        const float* bitangent = &samples[6][offset];
        const float d[] = { e[3], tangent[3], bitangent[3], n[3] };
        float diffuse[3], diffuseWithoutMap[3], specular[3], emission[3];
        float roughness = 1.f - mat.shininess;
        for (unsigned c = 0; c < 3; ++c)
        {
            diffuse[c] = mat.diffuseColor[c] * d[c];
            diffuseWithoutMap[c] = mat.diffuseColor[c];
            specular[c] = mat.specularColor[c];
            emission[c] = mat.emissiveColor[c] * e[c];
        }
        if (mat.specularTextureType == SpecularType_Scalar || mat.specularTextureType == SpecularType_Color)
        {
            for (unsigned c = 0; c < 3; ++c)
            {
                specular[c] *= s[mat.specularTextureType == SpecularType_Scalar ? 0 : c];
                diffuse[c] *= 1.f - specular[c];
                diffuseWithoutMap[c] *= 1.f - specular[c];
            }
            if (mat.specularTextureType == SpecularType_Color && s[3] > 0.f)
                roughness = 1.f - s[3] * (1.f - roughness);
        }
        else if (mat.specularTextureType == SpecularType_MetalRough)
        {
            for (unsigned c = 0; c < 3; ++c)
            {
                specular[c] = 0.04f + (diffuse[c] - 0.04f) * s[2];
                diffuse[c] *= 1.f - s[2];
                diffuseWithoutMap[c] *= 1.f - s[2];
            }
            roughness = 1.f - (1.f - s[1]) * (1.f - roughness);
        }
        else if (mat.specularTextureType == SpecularType_None)
        {
            for (unsigned c = 0; c < 3; ++c)
            {
                diffuse[c] *= 1.f - specular[c];
                diffuseWithoutMap[c] *= 1.f - specular[c];
            }
        }
        else { result.error = "specular_type"; return; }
        const bool emitted = emission[0] > 0.f || emission[1] > 0.f || emission[2] > 0.f;
        bool diffuseBad = std::abs(saturate(mat.opacity * d[3]) * 255.f - original.diffuse[0][offset + 3]) > 1.5f;
        bool specularBad = original.other[0][0][offset + 3] != (emitted ? 255 : 0);
        bool wrongDiffuse = false, wrongSpecular = false;
        for (unsigned c = 0; c < 3; ++c)
        {
            diffuseBad = diffuseBad || std::abs(srgb(diffuse[c]) * 255.f - original.diffuse[0][offset + c]) > 2.5f;
            specularBad = specularBad || std::abs(srgb(emitted ? emission[c] : specular[c]) * 255.f -
                                                   original.other[0][0][offset + c]) > 2.5f;
            wrongDiffuse = wrongDiffuse || std::abs(srgb(diffuseWithoutMap[c]) * 255.f - original.diffuse[0][offset + c]) > 2.5f;
            wrongSpecular = wrongSpecular || std::abs(srgb(mat.specularColor[c]) * 255.f - original.other[0][0][offset + c]) > 2.5f;
        }
        if (diffuseBad) { ++result.diffuseMismatch; ++materialResult.diffuseMismatch; }
        if (specularBad) { ++result.specularMismatch; ++materialResult.specularMismatch; }
        if (!diffuseBad && mat.diffuseTexture && wrongDiffuse) ++result.diffuseControl;
        if (!specularBad && !emitted && mat.specularTextureType != SpecularType_None && wrongSpecular) ++result.specularControl;
        float expectedNormal[3] = { geom[0], geom[1], geom[2] };
        bool validNormal = length(expectedNormal) > 1e-10f;
        const float roughnessWithoutNormalMap = roughness;
        bool validRoughness = roughness >= 0.f;
        if (mat.normalsTexture)
        {
            float local[3] = { 2.f * n[0] - 1.f, 2.f * n[1] - 1.f, 2.f * n[2] - 1.f };
            if (n[2] <= 0.f) local[2] = std::sqrt(1.f - saturate(n[0] * n[0] + n[1] * n[1]));
            const float normalLength = length(local);
            if (normalLength > 0.f)
            {
                for (float& component : local) component /= normalLength;
                if (n[2] > 0.f && roughness > 0.f)
                {
                    const float shininess = (2.f / (roughness * roughness) - 2.f) * 2.f;
                    const float ft = (std::max)(normalLength / (shininess + (1.f - shininess) * normalLength), 0.01f);
                    roughness = std::sqrt(2.f / (ft * shininess / 2.f + 2.f));
                }
            }
            else if (n[2] <= 0.f) validNormal = false;
            local[1] = -local[1];
            for (unsigned c = 0; c < 3; ++c)
                expectedNormal[c] = tangent[c] * local[0] + bitangent[c] * local[1] + geom[c] * local[2];
            validNormal = validNormal && length(expectedNormal) > 1e-10f;
        }
        int16_t actual[4];
        memcpy(actual, original.normals[0].data() + p * 8, 8);
        bool normalBad = false, roughnessBad = false;
        if (validNormal)
        {
            const float inv = 1.f / length(expectedNormal);
            bool bad = false;
            bool wrong = false;
            const float geometryLength = length(geom);
            for (unsigned c = 0; c < 3; ++c)
            {
                bad = bad || std::abs(expectedNormal[c] * inv - (std::max)(-1.f, actual[c] / 32767.f)) > 0.003f;
                if (geometryLength > 1e-10f)
                    wrong = wrong || std::abs(geom[c] / geometryLength - (std::max)(-1.f, actual[c] / 32767.f)) > 0.003f;
            }
            normalBad = bad;
            if (bad) { ++result.normalMismatch; ++materialResult.normalMismatch; }
            if (!bad && mat.normalsTexture && wrong) ++result.normalControl;
        }
        else { ++result.normalSkipped; ++materialResult.normalSkipped; }
        if (validRoughness && std::isfinite(roughness))
        {
            if (std::abs(saturate(roughness) - (std::max)(-1.f, actual[3] / 32767.f)) > 0.003f)
            { roughnessBad = true; ++result.roughnessMismatch; ++materialResult.roughnessMismatch; }
            else if (mat.normalsTexture && std::abs(saturate(roughnessWithoutNormalMap) -
                        (std::max)(-1.f, actual[3] / 32767.f)) > 0.003f)
                ++result.roughnessControl;
        }
        else { ++result.roughnessSkipped; ++materialResult.roughnessSkipped; }
        if ((diffuseBad || specularBad || normalBad || roughnessBad) &&
            result.diffuseMismatch + result.specularMismatch + result.normalMismatch + result.roughnessMismatch <= 40)
        {
            uint32_t actualDepth = 0, expectedDepth = 0;
            memcpy(&actualDepth, &original.other[0][2][offset], sizeof(actualDepth));
            memcpy(&expectedDepth, &referenceDepth[offset], sizeof(expectedDepth));
            logger().write("event=scene_material_mismatch x=%u y=%u id=%u name=%s diffuse=%u specular=%u normal=%u roughness=%u "
                           "ref_diffuse=%.6f,%.6f,%.6f,%.6f actual_diffuse=%u,%u,%u,%u ref_normal=%.6f,%.6f,%.6f "
                           "actual_normal=%d,%d,%d,%d opacity=%.6f ref_depth=%06X actual_depth=%06X",
                           static_cast<unsigned>(p % width), static_cast<unsigned>(p / width), id, mat.name.c_str(),
                           diffuseBad ? 1u : 0u, specularBad ? 1u : 0u, normalBad ? 1u : 0u, roughnessBad ? 1u : 0u,
                           d[0], d[1], d[2], d[3], static_cast<unsigned>(original.diffuse[0][offset]),
                           static_cast<unsigned>(original.diffuse[0][offset + 1]), static_cast<unsigned>(original.diffuse[0][offset + 2]),
                           static_cast<unsigned>(original.diffuse[0][offset + 3]), n[0], n[1], n[2],
                           actual[0], actual[1], actual[2], actual[3], mat.opacity,
                           expectedDepth & 0x00ffffffu, actualDepth & 0x00ffffffu);
        }
    }
    result.error = nullptr;
}

// ---- E1.6: identity of the ORIGINAL G-buffer pass (see DemoMain.cpp DiagnosticGBufferIdentityPass) ----
bool gbuffer_identity_enabled()
{
    static const bool enabled = [] {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_GBUFFER_IDENTITY", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND) return true;
        return !(size == 1 && value[0] == L'0');
    }();
    return enabled;
}

// Reads the top-left width x height region of a texture (no format interpretation); every pixel must be bytesPerPixel wide.
static bool read_texture_bytes(ID3D11DeviceContext* context, ID3D11Resource* resource, unsigned width, unsigned height,
                               unsigned bytesPerPixel, std::vector<uint8_t>& bytes)
{
    ComPtr<ID3D11Texture2D> texture;
    if (!context || !resource || FAILED(resource->QueryInterface(IID_PPV_ARGS(&texture))) ||
        context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
        return false;
    D3D11_TEXTURE2D_DESC desc {};
    texture->GetDesc(&desc);
    if (desc.SampleDesc.Count != 1 || desc.ArraySize != 1 || desc.MipLevels != 1 || desc.Width < width ||
        desc.Height < height)
        return false;
    ComPtr<ID3D11Device> device;
    context->GetDevice(&device);
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0;
    ComPtr<ID3D11Texture2D> staging;
    if (FAILED(device->CreateTexture2D(&desc, nullptr, &staging)))
        return false;
    context->CopyResource(staging.Get(), texture.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    if (FAILED(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped)))
        return false;
    bytes.resize(static_cast<size_t>(width) * height * bytesPerPixel);
    for (unsigned y = 0; y < height; ++y)
        memcpy(bytes.data() + static_cast<size_t>(y) * width * bytesPerPixel,
               static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch,
               static_cast<size_t>(width) * bytesPerPixel);
    context->Unmap(staging.Get(), 0);
    return true;
}

// Slot-0 (diffuse) and depth(+stencil) SHA-256 of the whole G-buffer; used to prove the identity pass leaves the original untouched.
bool log_gbuffer_identity_hash(nvrhi::IDevice* device, nvrhi::ITexture* diffuse, nvrhi::ITexture* depth,
                               unsigned width, unsigned height, const char* stage, bool identityOn)
{
    auto* context = device ? static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext)) : nullptr;
    std::vector<uint8_t> slot0, depthBytes;
    char slot0Hex[65] {}, depthHex[65] {};
    if (!read_texture_bytes(context, native(diffuse), width, height, 4, slot0) ||
        !read_texture_bytes(context, native(depth), width, height, 4, depthBytes) ||
        !sha256_rgba(slot0, slot0Hex) || !sha256_rgba(depthBytes, depthHex))
    {
        logger().write("event=gbuffer_identity_error stage=hash_%s", stage);
        return false;
    }
    logger().write("event=gbuffer_identity_hash stage=%s identity_pass=%s pixels=%llu slot0_sha256=%s depth_stencil_sha256=%s",
                   stage, identityOn ? "on" : "off", static_cast<unsigned long long>(static_cast<size_t>(width) * height),
                   slot0Hex, depthHex);
    return true;
}

static uint32_t fold_hash32(uint64_t hash)
{
    const uint32_t folded = static_cast<uint32_t>(hash ^ (hash >> 32));
    return folded != 0 ? folded : 1u;
}

// Normalized draw hash (stable across runs and draw orders): FNV-1a 64 folded to 32 bits over
// materialID, SHA-256 of the buffer group's index/position/uv buffers, indexStart, vertexStart, indexCount and the
// SHA-256 of the draw's instance transform. Excludes the draw ordinal, the buffer-group ordinal and firstInstance.
static bool compute_draw_hashes(ID3D11DeviceContext* context, const std::vector<SceneAlphaDraw>& draws,
                                const std::vector<const donut::engine::BufferGroup*>& groups, std::vector<uint32_t>& hashes)
{
    hashes.assign(draws.size(), 0);
    auto fnv = [](uint64_t& hash, const void* data, size_t size) {
        const auto* bytes = static_cast<const uint8_t*>(data);
        for (size_t i = 0; i < size; ++i) { hash ^= bytes[i]; hash *= 1099511628211ull; }
    };
    std::vector<uint64_t> groupHash(groups.size(), 0);
    std::vector<std::vector<uint8_t>> groupTransforms(groups.size());
    std::set<uint32_t> used;
    for (const auto& draw : draws)
    {
        if (draw.bufferGroup == 0 || draw.bufferGroup > groups.size() || !groups[draw.bufferGroup - 1])
            return false;
        used.insert(draw.bufferGroup);
    }
    for (uint32_t groupId : used)
    {
        const auto* group = groups[groupId - 1];
        const auto position = group->vertexBuffers.find(donut::engine::VertexAttribute::POSITION);
        const auto uv = group->vertexBuffers.find(donut::engine::VertexAttribute::TEXCOORD1);
        const auto transform = group->vertexBuffers.find(donut::engine::VertexAttribute::TRANSFORM);
        char indexHash[65] {}, positionHash[65] {}, uvHash[65] {}, transformHash[65] {};
        if (position == group->vertexBuffers.end() || uv == group->vertexBuffers.end() ||
            transform == group->vertexBuffers.end() ||
            !sha256_buffer(context, group->indexBuffer, indexHash) ||
            !sha256_buffer(context, position->second, positionHash) ||
            !sha256_buffer(context, uv->second, uvHash) ||
            !sha256_buffer(context, transform->second, transformHash, &groupTransforms[groupId - 1]))
            return false;
        uint64_t hash = 14695981039346656037ull;
        fnv(hash, indexHash, 64); fnv(hash, positionHash, 64); fnv(hash, uvHash, 64);
        groupHash[groupId - 1] = hash;
    }
    for (size_t i = 0; i < draws.size(); ++i)
    {
        const auto& draw = draws[i];
        const auto& transforms = groupTransforms[draw.bufferGroup - 1];
        const size_t offset = static_cast<size_t>(draw.firstInstance) * sizeof(donut::math::float3x4) * 2;
        if (offset > transforms.size() || sizeof(donut::math::float3x4) > transforms.size() - offset)
            return false;
        std::vector<uint8_t> currentTransform(transforms.begin() + offset,
                                              transforms.begin() + offset + sizeof(donut::math::float3x4));
        char transformHex[65] {};
        if (!sha256_rgba(currentTransform, transformHex))
            return false;
        uint64_t hash = 14695981039346656037ull;
        const uint32_t fields[] = { draw.materialId, draw.indexStart, draw.vertexStart, draw.indexCount };
        fnv(hash, &fields[0], sizeof(uint32_t));
        fnv(hash, &groupHash[draw.bufferGroup - 1], sizeof(uint64_t));
        fnv(hash, &fields[1], 3 * sizeof(uint32_t));
        fnv(hash, transformHex, 64);
        hashes[i] = fold_hash32(hash);
    }
    return true;
}

struct GBufferIdentityPixel { char kind; uint32_t material, primitive, hash, count; };
static std::vector<GBufferIdentityPixel> gbufferIdentityMap;
static unsigned gbufferIdentityWidth = 0, gbufferIdentityHeight = 0;
// Second-pass (layer-0 alpha capture) identity, filled by capture_scene_front_alpha; flag = the layer-0 candidate is the
// fragment the original pass kept (same material id and same D24 depth).
struct AlphaIdentityPixel { bool flag; uint32_t material, primitive, hash; };
static std::vector<AlphaIdentityPixel> sceneAlphaIdentity;
static bool sceneAlphaIdentityValid = false;

// identity: RGBA32_UINT (material, primitive, draw ordinal, written); counts: RGBA32F additive (R = fragments passing EQUAL);
// depth: D24S8 of the original G-buffer. Logs event=gbuffer_identity and one event=gbuffer_identity_row per image row.
bool capture_gbuffer_identity(nvrhi::IDevice* device, nvrhi::ITexture* identity, nvrhi::ITexture* counts,
                              nvrhi::ITexture* depth, const std::vector<SceneAlphaDraw>& draws,
                              const std::vector<const donut::engine::BufferGroup*>& groups,
                              unsigned width, unsigned height,
                              const std::vector<donut::engine::Material*>& materials)
{
    auto fail = [](const char* stage) {
        logger().write("event=gbuffer_identity_error stage=%s", stage);
        return false;
    };
    const size_t count = static_cast<size_t>(width) * height;
    auto* context = device ? static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext)) : nullptr;
    std::vector<uint8_t> idBytes, countBytes, depthBytes;
    if (!context || draws.empty() || draws.size() > 16777216 ||
        !read_texture_bytes(context, native(identity), width, height, 16, idBytes) ||
        !read_texture_bytes(context, native(counts), width, height, 16, countBytes) ||
        !read_texture_bytes(context, native(depth), width, height, 4, depthBytes))
        return fail("readback");
    std::vector<uint32_t> drawHashes;
    if (!compute_draw_hashes(context, draws, groups, drawHashes))
        return fail("draw_hash");
    // The draw table must contain every draw once (hash collisions are reported, not hidden).
    std::set<uint32_t> distinctHashes(drawHashes.begin(), drawHashes.end());
    logger().write("event=gbuffer_identity_draws draws=%llu distinct_hashes=%llu",
                   static_cast<unsigned long long>(draws.size()), static_cast<unsigned long long>(distinctHashes.size()));
    std::vector<const donut::engine::Material*> byId(materials.size() + 1, nullptr);
    for (const auto* material : materials)
    {
        if (!material || material->materialID <= 0 || static_cast<size_t>(material->materialID) >= byId.size() ||
            byId[material->materialID])
            return fail("material_ids");
        byId[material->materialID] = material;
    }
    gbufferIdentityMap.assign(count, {});
    gbufferIdentityWidth = width;
    gbufferIdentityHeight = height;
    uint64_t identified = 0, ambiguous = 0, background = 0, unidentified = 0, fragments = 0;
    std::string row;
    row.reserve(static_cast<size_t>(width) * 29);
    for (unsigned y = 0; y < height; ++y)
    {
        row.clear();
        for (unsigned x = 0; x < width; ++x)
        {
            const size_t p = static_cast<size_t>(y) * width + x;
            uint32_t id[4] {}, depthBits = 0;
            float countValue[4] {};
            memcpy(id, &idBytes[p * 16], sizeof(id));
            memcpy(countValue, &countBytes[p * 16], sizeof(countValue));
            memcpy(&depthBits, &depthBytes[p * 4], sizeof(depthBits));
            if (!(countValue[0] >= 0.f) || countValue[0] != std::floor(countValue[0]) || countValue[0] > 65535.f ||
                countValue[1] != 0.f || countValue[2] != 0.f || countValue[3] != 0.f)
                return fail("count_value");
            const uint32_t n = static_cast<uint32_t>(countValue[0]);
            if ((id[3] == 1u) != (n != 0) || (id[3] != 0u && id[3] != 1u))
                return fail("count_identity_disagree");
            GBufferIdentityPixel pixel { 'U', 0, 0, 0, n };
            if (n != 0)
            {
                if (id[2] < 1 || id[2] > draws.size() || draws[id[2] - 1].materialId != id[0] || id[0] >= byId.size() ||
                    !byId[id[0]] || id[1] >= draws[id[2] - 1].indexCount / 3)
                    return fail("identity_draw_mapping");
                pixel.material = id[0];
                pixel.primitive = id[1];
                pixel.hash = drawHashes[id[2] - 1];
                pixel.kind = n == 1 ? 'I' : 'A';
                fragments += n;
                if (n == 1) ++identified; else ++ambiguous;
            }
            else if ((depthBits & 0x00ffffffu) == 0x00ffffffu)
            {
                pixel.kind = 'B';
                ++background;
            }
            else
                ++unidentified;
            gbufferIdentityMap[p] = pixel;
            char record[40] {};
            if (std::snprintf(record, sizeof(record), "%c%08X%08X%08X%04X", pixel.kind, pixel.material, pixel.primitive,
                              pixel.hash, pixel.count) != 29)
                return fail("row_format");
            row.append(record, 29);
        }
        logger().write("event=gbuffer_identity_row row=%u width=%u data=%s", y, width, row.c_str());
    }
    const bool sumOk = identified + ambiguous + background + unidentified == count;
    logger().write("event=gbuffer_identity pixels=%llu identified=%llu ambiguous=%llu background=%llu unidentified=%llu "
                   "fragments=%llu draws=%llu materials=%llu sum_ok=%u",
                   static_cast<unsigned long long>(count), static_cast<unsigned long long>(identified),
                   static_cast<unsigned long long>(ambiguous), static_cast<unsigned long long>(background),
                   static_cast<unsigned long long>(unidentified), static_cast<unsigned long long>(fragments),
                   static_cast<unsigned long long>(draws.size()), static_cast<unsigned long long>(materials.size()),
                   sumOk ? 1u : 0u);
    return sumOk;
}

// Compares the identity pass with the layer-0 alpha capture on the pixels where the alpha capture holds the fragment
// the original pass kept. Ambiguous identity pixels (count > 1) are reported separately, not compared.
void finish_gbuffer_identity_crosscheck()
{
    if (!sceneAlphaIdentityValid || sceneAlphaIdentity.size() != gbufferIdentityMap.size() || gbufferIdentityMap.empty())
    {
        logger().write("event=gbuffer_identity_error stage=crosscheck_inputs");
        return;
    }
    const unsigned width = gbufferIdentityWidth, height = gbufferIdentityHeight;
    uint64_t compared = 0, mismatches = 0, skippedAmbiguous = 0, notIdentified = 0, materialDiffers = 0, primitiveDiffers = 0, hashDiffers = 0;
    std::string row;
    row.reserve(static_cast<size_t>(width) * 25);
    for (unsigned y = 0; y < height; ++y)
    {
        row.clear();
        for (unsigned x = 0; x < width; ++x)
        {
            const size_t p = static_cast<size_t>(y) * width + x;
            const auto& a = sceneAlphaIdentity[p];
            const auto& g = gbufferIdentityMap[p];
            char record[40] {};
            if (std::snprintf(record, sizeof(record), "%c%08X%08X%08X", a.flag ? '1' : '0', a.material, a.primitive, a.hash) != 25)
            {
                logger().write("event=gbuffer_identity_error stage=alpha_row_format");
                return;
            }
            row.append(record, 25);
            if (!a.flag) continue;
            if (g.kind == 'A') { ++skippedAmbiguous; continue; }
            ++compared;
            if (g.kind != 'I') { ++mismatches; ++notIdentified; continue; }
            const bool m = g.material != a.material, pr = g.primitive != a.primitive, h = g.hash != a.hash;
            if (m || pr || h) ++mismatches;
            if (m) ++materialDiffers;
            if (pr) ++primitiveDiffers;
            if (h) ++hashDiffers;
        }
        logger().write("event=gbuffer_identity_alpha_row row=%u width=%u data=%s", y, width, row.c_str());
    }
    logger().write("event=gbuffer_identity_crosscheck compared=%llu mismatches=%llu skipped_ambiguous=%llu not_identified=%llu "
                   "material_differs=%llu primitive_differs=%llu hash_differs=%llu",
                   static_cast<unsigned long long>(compared), static_cast<unsigned long long>(mismatches),
                   static_cast<unsigned long long>(skippedAmbiguous), static_cast<unsigned long long>(notIdentified),
                   static_cast<unsigned long long>(materialDiffers), static_cast<unsigned long long>(primitiveDiffers),
                   static_cast<unsigned long long>(hashDiffers));
}

static uint64_t sceneAlphaCovered[8] {};
static bool sceneAlphaCoveredValid[8] {};
struct SceneAlphaTieBaseline { uint64_t same, distinct, tiePixels; bool valid; };
static SceneAlphaTieBaseline sceneAlphaTieBaseline[9] {};

uint64_t log_scene_alpha_draw_order(const char* pass, unsigned layer, const std::vector<SceneAlphaDraw>& draws)
{
    uint64_t hash = 1469598103934665603ull;
    auto mix = [&hash](uint64_t value) {
        for (int i = 0; i < 8; ++i)
        {
            hash ^= (value >> (i * 8)) & 0xffu;
            hash *= 1099511628211ull;
        }
    };
    for (size_t i = 0; i < draws.size(); ++i)
    {
        const auto& d = draws[i];
        mix(i + 1);
        mix(d.materialId);
        mix(d.bufferGroup);
        mix(d.indexStart);
        mix(d.indexCount);
        mix(d.vertexStart);
        mix(d.firstInstance);
        mix(d.instanceCount);
    }
    logger().write("event=scene_alpha_draw_order pass=%s layer=%u draws=%llu hash=%016llx", pass, layer,
                   static_cast<unsigned long long>(draws.size()), static_cast<unsigned long long>(hash));
    return hash;
}

void capture_scene_front_alpha(nvrhi::IDevice* device, nvrhi::ITexture* color, nvrhi::ITexture* depth,
                               nvrhi::ITexture* gradients, nvrhi::ITexture* positionPrimitive,
                               nvrhi::ITexture* drawId, const std::vector<SceneAlphaDraw>& draws,
                               const std::vector<const donut::engine::BufferGroup*>& groups,
                               unsigned width, unsigned height,
                               const std::vector<donut::engine::Material*>& materials,
                               nvrhi::ITexture* previousDepth, unsigned layer)
{
    auto fail = [layer](const char* stage) {
        logger().write("event=scene_alpha_layer_error layer=%u stage=%s", layer, stage);
    };
    const size_t count = static_cast<size_t>(width) * height;
    const auto& reference = sceneMaterialReferenceCapture;
    const auto& ids = sceneMaterialIdCapture.ids[0];
    const auto& originalDepth = sceneNormalsCapture.other[0][2];
    if (!device || !color || !depth || !gradients || !positionPrimitive || !drawId || draws.empty() ||
        draws.size() > 16777216 || (layer == 0) != (previousDepth == nullptr) ||
        reference.error || reference.selectedOpacity.size() != count ||
        ids.size() != count || originalDepth.size() != count * 4)
    { fail("arguments"); return; }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    ColorStats colorStats, gradientStats, identityStats, drawStats;
    Stats depthStats, previousDepthStats;
    std::vector<uint8_t> pixels, depths, previousDepths, gradientPixels, identityPixels, drawPixels;
    if (!sample_color(context, native(color), width, height, 0, 0, "scene_front_alpha",
                      colorStats, &pixels, false) || colorStats.nonfinite != 0 || pixels.size() != count * 16 ||
        !sample_texture(context, native(depth), true, width, height, 0, 0, "scene_front_alpha_depth", depthStats, &depths) ||
        depths.size() != count * 4 ||
        !sample_color(context, native(gradients), width, height, 0, 0, "scene_alpha_gradients",
                      gradientStats, &gradientPixels, false) || gradientStats.nonfinite != 0 ||
        gradientPixels.size() != count * 16 ||
        !sample_color(context, native(positionPrimitive), width, height, 0, 0, "scene_alpha_position_primitive",
                      identityStats, &identityPixels, false) || identityStats.nonfinite != 0 ||
        identityPixels.size() != count * 16 ||
        !sample_color(context, native(drawId), width, height, 0, 0, "scene_alpha_draw_id",
                      drawStats, &drawPixels, false) || drawStats.nonfinite != 0 || drawPixels.size() != count * 16)
    { fail("readback"); return; }
    if (previousDepth && (!sample_texture(context, native(previousDepth), true, width, height, 0, 0,
                                          "scene_previous_alpha_depth", previousDepthStats, &previousDepths) ||
                          previousDepths.size() != count * 4))
    { fail("previous_depth_readback"); return; }
    std::vector<const donut::engine::Material*> byId(materials.size() + 1, nullptr);
    for (const auto* material : materials)
    {
        if (!material || material->materialID <= 0 ||
            static_cast<size_t>(material->materialID) >= byId.size() || byId[material->materialID])
        { fail("material_ids"); return; }
        byId[material->materialID] = material;
    }
    std::set<std::tuple<uint32_t, uint32_t, uint32_t, uint32_t, uint32_t>> drawKeys;
    for (size_t i = 0; i < draws.size(); ++i)
    {
        const auto& draw = draws[i];
        if (draw.materialId == 0 || draw.materialId >= byId.size() || !byId[draw.materialId] ||
            byId[draw.materialId]->domain != donut::engine::MD_ALPHA_TESTED || draw.bufferGroup == 0 ||
            draw.bufferGroup > groups.size() || !groups[draw.bufferGroup - 1] ||
            draw.instanceCount != 1 || draw.indexCount == 0 || draw.indexCount % 3 != 0 ||
            !drawKeys.emplace(draw.bufferGroup, draw.indexStart, draw.vertexStart, draw.firstInstance, draw.indexCount).second)
        { fail("draw_mapping"); return; }
    }
    std::vector<std::vector<uint8_t>> groupTransforms(groups.size());
    {
        static_assert(sizeof(donut::math::float3x4) == 48, "Unexpected instance transform size");
        std::set<uint32_t> usedGroups;
        for (const auto& draw : draws) usedGroups.insert(draw.bufferGroup);
        for (uint32_t groupId : usedGroups)
        {
            const auto* group = groups[groupId - 1];
            const auto position = group->vertexBuffers.find(donut::engine::VertexAttribute::POSITION);
            const auto uv = group->vertexBuffers.find(donut::engine::VertexAttribute::TEXCOORD1);
            const auto transform = group->vertexBuffers.find(donut::engine::VertexAttribute::TRANSFORM);
            char indexHash[65] {}, positionHash[65] {}, uvHash[65] {}, transformHash[65] {};
            if (position == group->vertexBuffers.end() || uv == group->vertexBuffers.end() ||
                transform == group->vertexBuffers.end() ||
                (layer == 0 && (!sha256_buffer(context, group->indexBuffer, indexHash) ||
                                !sha256_buffer(context, position->second, positionHash) ||
                                !sha256_buffer(context, uv->second, uvHash))) ||
                !sha256_buffer(context, transform->second, transformHash, &groupTransforms[groupId - 1]))
            { fail("draw_buffer_hash"); return; }
            if (layer == 0)
                logger().write("event=scene_alpha_draw_group group=%u index_sha256=%s position_sha256=%s "
                               "uv_sha256=%s transform_sha256=%s",
                               groupId, indexHash, positionHash, uvHash, transformHash);
        }
        for (size_t i = 0; i < draws.size(); ++i)
        {
            const auto& draw = draws[i];
            const auto& transforms = groupTransforms[draw.bufferGroup - 1];
            const size_t offset = static_cast<size_t>(draw.firstInstance) * sizeof(donut::math::float3x4) * 2;
            if (offset > transforms.size() || sizeof(donut::math::float3x4) > transforms.size() - offset)
            { fail("draw_transform_bounds"); return; }
            std::vector<uint8_t> currentTransform(transforms.begin() + offset,
                                                  transforms.begin() + offset + sizeof(donut::math::float3x4));
            char currentHash[65] {};
            if (!sha256_rgba(currentTransform, currentHash)) { fail("draw_transform_hash"); return; }
            logger().write("event=scene_alpha_draw layer=%u draw=%u material=%u group=%u index_start=%u "
                           "vertex_start=%u instance=%u indices=%u transform_sha256=%s",
                           layer, static_cast<unsigned>(i + 1), draw.materialId, draw.bufferGroup,
                           draw.indexStart, draw.vertexStart, draw.firstInstance, draw.indexCount, currentHash);
        }
    }
    uint64_t covered = 0, below = 0, matched = 0, alphaMismatch = 0;
    uint64_t nonzeroGradient = 0, nonzeroPrimitive = 0;
    // E1.6: layer 0 also records, for every pixel where the capture holds the fragment the original pass kept, the same
    // (material, primitive, normalized draw hash) the identity pass reports, for the IDENTITY_CROSSCHECK.
    std::vector<uint32_t> alphaDrawHashes;
    if (layer == 0)
    {
        sceneAlphaIdentity.assign(count, {});
        sceneAlphaIdentityValid = false;
        if (!compute_draw_hashes(context, draws, groups, alphaDrawHashes))
        { fail("alpha_draw_hash"); return; }
    }
    std::string row, observationRow;
    row.reserve(static_cast<size_t>(width) * 38);
    observationRow.reserve(static_cast<size_t>(width) * 72);
    for (unsigned y = 0; y < height; ++y)
    {
        row.clear();
        observationRow.clear();
        for (unsigned x = 0; x < width; ++x)
        {
            const size_t p = static_cast<size_t>(y) * width + x;
            float value[4] {};
            uint32_t candidateDepth = 0, selectedDepth = 0, bits[3] {};
            memcpy(value, &pixels[p * 16], sizeof(value));
            memcpy(&candidateDepth, &depths[p * 4], sizeof(candidateDepth));
            memcpy(&selectedDepth, &originalDepth[p * 4], sizeof(selectedDepth));
            if (value[0] < 0.f || value[0] >= static_cast<float>(byId.size()) ||
                value[0] != std::floor(value[0]))
            { fail("candidate_id"); return; }
            const uint32_t id = static_cast<uint32_t>(value[0]);
            float observedGradient[4] {}, observedIdentity[4] {}, observedDraw[4] {};
            memcpy(observedGradient, &gradientPixels[p * 16], sizeof(observedGradient));
            memcpy(observedIdentity, &identityPixels[p * 16], sizeof(observedIdentity));
            memcpy(observedDraw, &drawPixels[p * 16], sizeof(observedDraw));
            if (id != 0)
            {
                if (!byId[id] || byId[id]->domain != donut::engine::MD_ALPHA_TESTED)
                { fail("candidate_material"); return; }
                if (observedIdentity[3] < 0.f || observedIdentity[3] > 16777216.f ||
                    observedIdentity[3] != std::floor(observedIdentity[3]))
                { fail("candidate_primitive"); return; }
                if (observedDraw[0] < 1.f || observedDraw[0] > static_cast<float>(draws.size()) ||
                    observedDraw[0] != std::floor(observedDraw[0]) ||
                    observedDraw[1] != 0.f || observedDraw[2] != 0.f || observedDraw[3] != 0.f)
                { fail("candidate_draw_id"); return; }
                const auto& draw = draws[static_cast<size_t>(observedDraw[0]) - 1];
                if (draw.materialId != id || observedIdentity[3] >= static_cast<float>(draw.indexCount / 3))
                { fail("candidate_draw_mapping"); return; }
                if (observedIdentity[3] != 0.f) ++nonzeroPrimitive;
                if (observedGradient[0] != 0.f || observedGradient[1] != 0.f ||
                    observedGradient[2] != 0.f || observedGradient[3] != 0.f)
                    ++nonzeroGradient;
                if (previousDepth)
                {
                    uint32_t previousBits = 0;
                    memcpy(&previousBits, &previousDepths[p * 4], sizeof(previousBits));
                    if ((candidateDepth & 0x00ffffffu) <= (previousBits & 0x00ffffffu))
                    { fail("peel_depth_order"); return; }
                }
                ++covered;
                if (value[1] < 0.5f) ++below;
                if (id == ids[p] && (candidateDepth & 0x00ffffffu) == (selectedDepth & 0x00ffffffu))
                {
                    ++matched;
                    if (layer == 0)
                        sceneAlphaIdentity[p] = { true, id, static_cast<uint32_t>(observedIdentity[3]),
                                                  alphaDrawHashes[static_cast<size_t>(observedDraw[0]) - 1] };
                    if (std::abs(value[1] - reference.selectedOpacity[p]) > 0.002f) ++alphaMismatch;
                }
            }
            else
            {
                for (unsigned c = 0; c < 4; ++c)
                    if (observedGradient[c] != 0.f || observedIdentity[c] != 0.f || observedDraw[c] != 0.f)
                    { fail("observation_without_candidate"); return; }
            }
            memcpy(&bits[0], &value[1], sizeof(uint32_t));
            memcpy(&bits[1], &value[2], sizeof(uint32_t));
            memcpy(&bits[2], &value[3], sizeof(uint32_t));
            char record[39] {};
            if (std::snprintf(record, sizeof(record), "%08X%06X%08X%08X%08X",
                              id, candidateDepth & 0x00ffffffu, bits[0], bits[1], bits[2]) != 38)
            { fail("row_format"); return; }
            row.append(record, 38);
            uint32_t observation[9] {};
            memcpy(observation, &gradientPixels[p * 16], 16);
            memcpy(observation + 4, &identityPixels[p * 16], 16);
            memcpy(observation + 8, &drawPixels[p * 16], sizeof(uint32_t));
            char observationRecord[73] {};
            if (std::snprintf(observationRecord, sizeof(observationRecord),
                              "%08X%08X%08X%08X%08X%08X%08X%08X%08X",
                              observation[0], observation[1], observation[2], observation[3],
                              observation[4], observation[5], observation[6], observation[7], observation[8]) != 72)
            { fail("observation_row_format"); return; }
            observationRow.append(observationRecord, 72);
        }
        if (layer == 0)
            logger().write("event=scene_front_alpha_row row=%u width=%u data=%s", y, width, row.c_str());
        else
            logger().write("event=scene_alpha_layer_row layer=%u row=%u width=%u data=%s", layer, y, width, row.c_str());
        logger().write("event=scene_alpha_observation_row layer=%u row=%u width=%u data=%s",
                       layer, y, width, observationRow.c_str());
    }
    if (layer == 0)
        sceneAlphaIdentityValid = true;
    if (layer < 8)
    {
        sceneAlphaCovered[layer] = covered;
        sceneAlphaCoveredValid[layer] = true;
    }
    const bool pass = alphaMismatch == 0 && (layer > 0 || (covered >= 1000 && below >= 100 && matched >= 100 &&
                                                           nonzeroGradient > 0 && nonzeroPrimitive > 0));
    logger().write("event=scene_alpha_observation_result layer=%u status=%s covered=%llu "
                   "nonzero_gradient=%llu nonzero_primitive=%llu",
                   layer, pass ? "pass" : "error", static_cast<unsigned long long>(covered),
                   static_cast<unsigned long long>(nonzeroGradient), static_cast<unsigned long long>(nonzeroPrimitive));
    if (layer == 0)
        logger().write("event=scene_front_alpha_result status=%s pixels=%llu covered=%llu below_cutoff=%llu "
                       "selected_matches=%llu opacity_mismatch=%llu tolerance=0.002000",
                       pass ? "pass" : "error", static_cast<unsigned long long>(count),
                       static_cast<unsigned long long>(covered), static_cast<unsigned long long>(below),
                       static_cast<unsigned long long>(matched), static_cast<unsigned long long>(alphaMismatch));
    else
        logger().write("event=scene_alpha_layer_result layer=%u status=%s pixels=%llu covered=%llu below_cutoff=%llu "
                       "selected_matches=%llu opacity_mismatch=%llu tolerance=0.002000",
                       layer, pass ? "pass" : "error", static_cast<unsigned long long>(count),
                       static_cast<unsigned long long>(covered), static_cast<unsigned long long>(below),
                       static_cast<unsigned long long>(matched), static_cast<unsigned long long>(alphaMismatch));
}

// Classifies the fragments that main_peel discards because their D24 depth equals the previous layer's depth.
// R = fragments identical (draw, primitive, material) to the previous layer's captured fragment, G = other fragments.
// Ties and remaining pixels are findings; status=error only means an internal failure.
bool capture_scene_alpha_ties(nvrhi::IDevice* device, nvrhi::ITexture* counts, unsigned width, unsigned height,
                              unsigned layer, const char* kind, uint64_t captureHash, uint64_t passHash)
{
    const bool control = kind != nullptr;
    const char* eventName = control ? "scene_alpha_tie_control" : "scene_alpha_tie_result";
    auto fail = [eventName, layer](const char* stage) {
        logger().write("event=%s layer=%u status=error stage=%s", eventName, layer, stage);
        return false;
    };
    const size_t count = static_cast<size_t>(width) * height;
    if (!device || !counts || layer == 0 || layer > 8 || !sceneAlphaCoveredValid[layer - 1])
        return fail("arguments");
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    ColorStats stats;
    std::vector<uint8_t> pixels;
    if (!sample_color(context, native(counts), width, height, 0, 0, "scene_alpha_ties", stats, &pixels, false) ||
        stats.nonfinite != 0 || pixels.size() != count * 16)
        return fail("readback");
    uint64_t ties = 0, same = 0, distinct = 0, tiePixels = 0, distinctPixels = 0;
    // Every pixel with at least one tie fragment is logged as a horizontal run (no cap); distinct pixels also individually.
    unsigned runX = 0, runY = 0, runLen = 0;
    for (size_t p = 0; p < count; ++p)
    {
        float value[4] {};
        memcpy(value, &pixels[p * 16], sizeof(value));
        if (value[0] < 0.f || value[1] < 0.f || value[2] < 0.f || value[0] != std::floor(value[0]) ||
            value[1] != std::floor(value[1]) || value[3] != 0.f)
            return fail("count_value");
        const uint64_t s = static_cast<uint64_t>(value[0]), d = static_cast<uint64_t>(value[1]);
        const unsigned px = static_cast<unsigned>(p % width), py = static_cast<unsigned>(p / width);
        const bool isTie = s != 0 || d != 0;
        if (isTie)
        {
            ++tiePixels;
            ties += s + d;
            same += s;
            distinct += d;
        }
        if (!control)
        {
            if (isTie)
            {
                if (runLen == 0) { runX = px; runY = py; }
                ++runLen;
            }
            if (runLen != 0 && (!isTie || px + 1 == width))
            {
                logger().write("event=scene_alpha_tie_run layer=%u y=%u x=%u len=%u", layer, runY, runX, runLen);
                runLen = 0;
            }
        }
        if (d != 0)
        {
            ++distinctPixels;
            if (!control)
            {
                logger().write("event=scene_alpha_tie_pixel layer=%u x=%u y=%u same_primitive=%llu distinct_primitive=%llu "
                               "distinct_draw_id_sum=%.0f", layer, static_cast<unsigned>(p % width),
                               static_cast<unsigned>(p / width), static_cast<unsigned long long>(s),
                               static_cast<unsigned long long>(d), value[2]);
            }
        }
    }
    const uint64_t previousCovered = sceneAlphaCovered[layer - 1];
    if (control)
    {
        const auto& base = sceneAlphaTieBaseline[layer];
        const bool positive = strcmp(kind, "positive") == 0;
        // Mutated-term controls: every baseline tie must become distinct. Positive control: reproduce the baseline.
        const bool counts_ok = base.valid && base.tiePixels == tiePixels &&
            (positive ? (same == base.same && distinct == base.distinct)
                      : (same == 0 && distinct == base.same + base.distinct && distinct != 0));
        const bool pass = counts_ok && captureHash != 0 && passHash == captureHash;
        logger().write("event=scene_alpha_tie_control layer=%u kind=%s baseline_same_primitive=%llu "
                       "baseline_distinct_primitive=%llu baseline_tie_pixels=%llu control_distinct=%llu control_same=%llu "
                       "control_tie_pixels=%llu capture_hash=%016llx control_hash=%016llx status=%s",
                       layer, kind, static_cast<unsigned long long>(base.same),
                       static_cast<unsigned long long>(base.distinct), static_cast<unsigned long long>(base.tiePixels),
                       static_cast<unsigned long long>(distinct), static_cast<unsigned long long>(same),
                       static_cast<unsigned long long>(tiePixels), static_cast<unsigned long long>(captureHash),
                       static_cast<unsigned long long>(passHash), pass ? "pass" : "error");
        return pass;
    }
    sceneAlphaTieBaseline[layer] = { same, distinct, tiePixels, true };
    logger().write("event=scene_alpha_tie_result layer=%u ties=%llu same_primitive=%llu distinct_primitive=%llu "
                   "tie_pixels=%llu distinct_pixels=%llu prev_covered=%llu pixels=%llu status=pass",
                   layer, static_cast<unsigned long long>(ties), static_cast<unsigned long long>(same),
                   static_cast<unsigned long long>(distinct), static_cast<unsigned long long>(tiePixels),
                   static_cast<unsigned long long>(distinctPixels), static_cast<unsigned long long>(previousCovered),
                   static_cast<unsigned long long>(count));
    return true;
}

// Measures what the 8-layer limit hides: fragments strictly deeper than the 8th layer's D24 depth.
// R = deeper fragments, G = deeper fragments with opacity >= 0.5.
bool capture_scene_alpha_limit(nvrhi::IDevice* device, nvrhi::ITexture* counts, unsigned width, unsigned height,
                               unsigned layers)
{
    auto fail = [layers](const char* stage) {
        logger().write("event=scene_alpha_limit_result layers=%u status=error stage=%s", layers, stage);
        return false;
    };
    const size_t count = static_cast<size_t>(width) * height;
    if (!device || !counts)
        return fail("arguments");
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    ColorStats stats;
    std::vector<uint8_t> pixels;
    if (!sample_color(context, native(counts), width, height, 0, 0, "scene_alpha_limit", stats, &pixels, false) ||
        stats.nonfinite != 0 || pixels.size() != count * 16)
        return fail("readback");
    uint64_t remainingPixels = 0, extraFragments = 0, remainingHalfPixels = 0, extraHalfFragments = 0;
    for (size_t p = 0; p < count; ++p)
    {
        float value[4] {};
        memcpy(value, &pixels[p * 16], sizeof(value));
        if (value[0] < 0.f || value[1] < 0.f || value[0] != std::floor(value[0]) ||
            value[1] != std::floor(value[1]) || value[1] > value[0])
            return fail("count_value");
        const uint64_t all = static_cast<uint64_t>(value[0]), half = static_cast<uint64_t>(value[1]);
        if (all == 0)
            continue;
        ++remainingPixels;
        extraFragments += all;
        if (half != 0) { ++remainingHalfPixels; extraHalfFragments += half; }
        {
            logger().write("event=scene_alpha_limit_pixel x=%u y=%u extra_fragments=%llu extra_opacity_ge_half=%llu",
                           static_cast<unsigned>(p % width), static_cast<unsigned>(p / width),
                           static_cast<unsigned long long>(all), static_cast<unsigned long long>(half));
        }
    }
    logger().write("event=scene_alpha_limit_result layers=%u status=pass remaining_after_limit=%llu extra_fragments=%llu "
                   "remaining_opacity_ge_half=%llu extra_opacity_ge_half=%llu pixels=%llu",
                   layers, static_cast<unsigned long long>(remainingPixels), static_cast<unsigned long long>(extraFragments),
                   static_cast<unsigned long long>(remainingHalfPixels), static_cast<unsigned long long>(extraHalfFragments),
                   static_cast<unsigned long long>(count));
    return true;
}

bool capture_scene_opaque_depth(nvrhi::IDevice* device, nvrhi::ITexture* depth, unsigned width, unsigned height,
                                bool ceilingOn)
{
    const size_t count = static_cast<size_t>(width) * height;
    auto* context = device ? static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext)) : nullptr;
    Stats stats;
    std::vector<uint8_t> bytes;
    if (!context || !depth || !sample_texture(context, native(depth), true, width, height, 0, 0,
                                              "scene_opaque_ceiling_depth", stats, &bytes) || bytes.size() != count * 4)
    {
        logger().write("event=scene_opaque_depth_result status=error stage=readback ceiling=%s view=%s", ceilingOn ? "on" : "off",
                       scene_reverse_view_enabled() ? "reverse" : "forward");
        return false;
    }
    uint64_t opaquePixels = 0;
    for (unsigned y = 0; y < height; ++y)
    {
        std::string row;
        row.reserve(static_cast<size_t>(width) * 6);
        for (unsigned x = 0; x < width; ++x)
        {
            uint32_t bits = 0;
            memcpy(&bits, &bytes[(static_cast<size_t>(y) * width + x) * 4], sizeof(bits));
            bits &= 0x00ffffffu;
            if (bits != 0x00ffffffu) ++opaquePixels;
            char cell[8];
            snprintf(cell, sizeof(cell), "%06X", bits);
            row += cell;
        }
        logger().write("event=scene_opaque_depth_row row=%u width=%u data=%s", y, width, row.c_str());
    }
    logger().write("event=scene_opaque_depth_result status=pass ceiling=%s view=%s pixels=%llu opaque_pixels=%llu",
                   ceilingOn ? "on" : "off", scene_reverse_view_enabled() ? "reverse" : "forward",
                   static_cast<unsigned long long>(count), static_cast<unsigned long long>(opaquePixels));
    return true;
}

// E1.5: same population as capture_scene_alpha_limit (fragments deeper than the 8th layer) restricted to fragments that are
// not strictly behind the opaque ceiling. Rows are logged only for pixels with at least one visible fragment.
bool capture_scene_alpha_limit_visible(nvrhi::IDevice* device, nvrhi::ITexture* counts, unsigned width, unsigned height,
                                       unsigned layers, bool ceilingOn)
{
    auto fail = [layers, ceilingOn](const char* stage) {
        logger().write("event=scene_alpha_limit_visible_result layers=%u status=error stage=%s ceiling=%s",
                       layers, stage, ceilingOn ? "on" : "off");
        return false;
    };
    const size_t count = static_cast<size_t>(width) * height;
    if (!device || !counts)
        return fail("arguments");
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    ColorStats stats;
    std::vector<uint8_t> pixels;
    if (!sample_color(context, native(counts), width, height, 0, 0, "scene_alpha_limit_visible", stats, &pixels, false) ||
        stats.nonfinite != 0 || pixels.size() != count * 16)
        return fail("readback");
    uint64_t visiblePixels = 0, visibleFragments = 0, visibleHalfPixels = 0;
    for (size_t p = 0; p < count; ++p)
    {
        float value[4] {};
        memcpy(value, &pixels[p * 16], sizeof(value));
        if (value[0] < 0.f || value[1] < 0.f || value[0] != std::floor(value[0]) ||
            value[1] != std::floor(value[1]) || value[1] > value[0])
            return fail("count_value");
        const uint64_t all = static_cast<uint64_t>(value[0]), half = static_cast<uint64_t>(value[1]);
        if (all == 0)
            continue;
        ++visiblePixels;
        visibleFragments += all;
        if (half != 0) ++visibleHalfPixels;
        logger().write("event=scene_alpha_limit_visible_pixel x=%u y=%u visible_fragments=%llu visible_opacity_ge_half=%llu",
                       static_cast<unsigned>(p % width), static_cast<unsigned>(p / width),
                       static_cast<unsigned long long>(all), static_cast<unsigned long long>(half));
    }
    logger().write("event=scene_alpha_limit_visible_result layers=%u status=pass ceiling=%s limit_visible=%llu "
                   "visible_fragments=%llu visible_opacity_ge_half_pixels=%llu pixels=%llu",
                   layers, ceilingOn ? "on" : "off", static_cast<unsigned long long>(visiblePixels),
                   static_cast<unsigned long long>(visibleFragments), static_cast<unsigned long long>(visibleHalfPixels),
                   static_cast<unsigned long long>(count));
    return true;
}

void capture_scene_no_alpha_coverage(nvrhi::IDevice* device, nvrhi::ITexture* depth, unsigned width, unsigned height)
{
    const size_t count = static_cast<size_t>(width) * height;
    const auto& original = sceneNormalsCapture.other[0][2];
    if (!device || !depth || original.size() != count * 4)
    { logger().write("event=scene_a2c_control status=error stage=arguments"); return; }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    Stats stats;
    std::vector<uint8_t> disabled;
    if (!context || !sample_texture(context, native(depth), true, width, height, 0, 0,
                                    "scene_a2c_disabled_depth", stats, &disabled) || disabled.size() != count * 4)
    { logger().write("event=scene_a2c_control status=error stage=readback"); return; }
    uint64_t changed = 0, farther = 0;
    for (size_t p = 0; p < count; ++p)
    {
        uint32_t enabledBits = 0, disabledBits = 0;
        memcpy(&enabledBits, &original[p * 4], sizeof(enabledBits));
        memcpy(&disabledBits, &disabled[p * 4], sizeof(disabledBits));
        enabledBits &= 0x00ffffffu;
        disabledBits &= 0x00ffffffu;
        if (enabledBits != disabledBits)
        {
            ++changed;
            if (disabledBits > enabledBits) ++farther;
            logger().write("event=scene_a2c_difference x=%u y=%u enabled_depth=%06X disabled_depth=%06X",
                           static_cast<unsigned>(p % width), static_cast<unsigned>(p / width), enabledBits, disabledBits);
        }
    }
    logger().write("event=scene_a2c_control status=%s pixels=%llu changed=%llu farther=%llu",
                   farther == 0 ? "pass" : "error", static_cast<unsigned long long>(count),
                   static_cast<unsigned long long>(changed), static_cast<unsigned long long>(farther));
}

void capture_scene_material_map(nvrhi::IDevice* device, nvrhi::ITexture* texture, unsigned map,
                                unsigned width, unsigned height, unsigned x, unsigned y, unsigned maps)
{
    auto& capture = sceneNormalsCapture;
    if (capture.error) return;
    if (!device || !texture || map >= 2 || width != capture.width || height != capture.height || capture.materialCaptured[map])
    {
        fail_scene_normals("material_map_arguments");
        return;
    }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    ColorStats stats;
    std::vector<uint8_t> pixels;
    const auto& original = map == 0 ? capture.diffuse[0] : capture.other[0][0];
    if (!sample_color(context, native(texture), width, height, x, y, "scene_material_map", stats, &pixels, false) ||
        pixels.size() != original.size() || pixels.size() != static_cast<size_t>(width) * height * 4)
    {
        fail_scene_normals("material_map_readback");
        return;
    }
    capture.materialChangedPixels[map].resize(pixels.size() / 4);
    for (size_t i = 0; i < pixels.size(); i += 4)
    {
        bool changed = false;
        for (unsigned c = 0; c < 4; ++c)
            changed = changed || std::abs(int(pixels[i + c]) - int(original[i + c])) > 2;
        if (changed) { ++capture.materialChanged[map]; capture.materialChangedPixels[map][i / 4] = 1; }
    }
    capture.materialMaps[map] = maps;
    capture.materialCaptured[map] = true;
}

bool capture_scene_normals(nvrhi::IDevice* device, nvrhi::ITexture* normals, nvrhi::ITexture* diffuse,
                           unsigned index, unsigned width, unsigned height, unsigned x, unsigned y,
                           nvrhi::ITexture* specular, nvrhi::ITexture* motion, nvrhi::ITexture* depth,
                           unsigned normalMaps)
{
    auto& capture = sceneNormalsCapture;
    if (index == 0) { capture = {}; capture.width = width; capture.height = height; }
    if (!device || !normals || !diffuse || !specular || !motion || !depth || index >= 4 || width != capture.width || height != capture.height)
        fail_scene_normals("arguments");
    if (!capture.error)
    {
        auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
        ColorStats normalStats, diffuseStats;
        if (!sample_color(context, native(normals), width, height, x, y, "scene_normals",
                          normalStats, &capture.normals[index], false) ||
            !sample_color(context, native(diffuse), width, height, x, y, "scene_normal_diffuse",
                          diffuseStats, &capture.diffuse[index], false))
            fail_scene_normals("readback");
        if (!capture.error && index == 1)
        {
            Stats repeatStats;
            if (!sample_texture(context, native(depth), true, width, height, x, y,
                                "scene_repeat_depth", repeatStats, &capture.repeatDepth))
                fail_scene_normals("repeat_depth_readback");
        }
        if (!capture.error && (index == 0 || index == 3))
        {
            const unsigned slot = index == 0 ? 0 : 1;
            ColorStats specularStats;
            Stats motionStats, depthStats;
            if (!sample_color(context, native(specular), width, height, x, y, "scene_integrity_specular",
                              specularStats, &capture.other[slot][0], false) ||
                !sample_texture(context, native(motion), false, width, height, x, y, "scene_integrity_motion",
                                motionStats, &capture.other[slot][1]) ||
                !sample_texture(context, native(depth), true, width, height, x, y, "scene_integrity_depth",
                                depthStats, &capture.other[slot][2]))
                fail_scene_normals("integrity_readback");
        }
    }
    if (index != 3) return !capture.error;
    const size_t count = static_cast<size_t>(width) * height;
    for (unsigned i = 0; i < 4; ++i)
        if (capture.normals[i].size() != count * 8 || capture.diffuse[i].size() != count * 4)
            fail_scene_normals("missing_capture");
    for (unsigned i = 0; i < 3; ++i)
        if (capture.other[0][i].size() != count * 4 || capture.other[1][i].size() != count * 4)
            fail_scene_normals("missing_integrity_capture");
    if (capture.repeatDepth.size() != count * 4)
        fail_scene_normals("missing_repeat_depth");
    if (!capture.materialCaptured[0] || !capture.materialCaptured[1])
        fail_scene_normals("missing_material_maps");
    if (capture.error)
        return false;
    uint64_t baselineMismatch = 0, originalChanged = 0, normalChanged = 0, diffuseChanged = 0, roughnessChanged = 0;
    uint64_t depthMismatch = 0;
    uint32_t maxDepthDifference = 0;
    capture.normalChangedPixels.resize(count);
    for (size_t i = 0; i < count; ++i)
    {
        const size_t n = i * 8, d = i * 4;
        if (memcmp(&capture.normals[0][n], &capture.normals[1][n], 8) != 0 ||
            memcmp(&capture.diffuse[0][d], &capture.diffuse[1][d], 4) != 0) ++baselineMismatch;
        if (memcmp(&capture.normals[0][n], &capture.normals[3][n], 8) != 0 ||
            memcmp(&capture.diffuse[0][d], &capture.diffuse[3][d], 4) != 0) ++originalChanged;
        if (memcmp(&capture.diffuse[0][d], &capture.diffuse[2][d], 4) != 0) ++diffuseChanged;
        int16_t original[4], disabled[4];
        memcpy(original, &capture.normals[0][n], 8);
        memcpy(disabled, &capture.normals[2][n], 8);
        bool different = false;
        for (unsigned c = 0; c < 3; ++c)
            different = different || std::abs(int(original[c]) - int(disabled[c])) > 64;
        if (different) { ++normalChanged; capture.normalChangedPixels[i] = 1; }
        if (std::abs(int(original[3]) - int(disabled[3])) > 64) ++roughnessChanged;
        uint32_t originalDepth = 0, repeatedDepth = 0;
        memcpy(&originalDepth, &capture.other[0][2][d], sizeof(originalDepth));
        memcpy(&repeatedDepth, &capture.repeatDepth[d], sizeof(repeatedDepth));
        originalDepth &= 0x00ffffffu; repeatedDepth &= 0x00ffffffu;
        if (originalDepth != repeatedDepth)
        {
            ++depthMismatch;
            const uint32_t difference = originalDepth > repeatedDepth ? originalDepth - repeatedDepth : repeatedDepth - originalDepth;
            maxDepthDifference = (std::max)(maxDepthDifference, difference);
            if (depthMismatch <= 10)
                logger().write("event=scene_repeat_depth_mismatch x=%u y=%u original=%06X repeated=%06X",
                               static_cast<unsigned>(i % width), static_cast<unsigned>(i / width), originalDepth, repeatedDepth);
        }
        for (unsigned target = 0; target < 3; ++target)
            if (memcmp(&capture.other[0][target][d], &capture.other[1][target][d], 4) != 0)
                ++capture.otherChanged;
    }
    logger().write("event=scene_repeat_depth status=pass pixels=%llu mismatches=%llu max_difference=%u",
                   static_cast<unsigned long long>(count), static_cast<unsigned long long>(depthMismatch), maxDepthDifference);
    capture.normalMaps = normalMaps;
    capture.normalChanged = normalChanged; capture.roughnessChanged = roughnessChanged;
    capture.baselineMismatch = baselineMismatch; capture.diffuseChanged = diffuseChanged;
    capture.originalChanged = originalChanged; capture.complete = true;
    capture.pass = normalMaps > 0 && normalChanged >= 100 && baselineMismatch == 0 &&
                   originalChanged == 0 && capture.otherChanged == 0 && diffuseChanged == 0;
    capture.materialPass = capture.materialMaps[0] > 0 && capture.materialMaps[1] > 0 &&
                           capture.materialChanged[0] >= 100 && capture.materialChanged[1] >= 100;
    return capture.pass && capture.materialPass;
}

bool capture_scene_jitter(nvrhi::IDevice* device, nvrhi::ITexture* texture, unsigned index,
                          unsigned width, unsigned height, unsigned x, unsigned y)
{
    auto& capture = sceneJitterCapture;
    if (index == 0)
    {
        capture = {};
        capture.width = width;
        capture.height = height;
        if (scene_jitter_setting() != 1 && scene_jitter_setting() != 2) fail_scene_jitter("config");
    }
    if (capture.error) return false;
    if (!device || !texture || index >= 6 || capture.width != width || capture.height != height ||
        !capture.pixels[index].empty())
    {
        fail_scene_jitter("arguments");
        return false;
    }
    auto* context = static_cast<ID3D11DeviceContext*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext));
    ColorStats stats;
    if (!sample_color(context, native(texture), width, height, x, y, "scene_jitter",
                      stats, &capture.pixels[index], false))
    {
        fail_scene_jitter("readback");
        return false;
    }
    return true;
}

void log_dlss_create_flags(unsigned flags, bool hdr)
{
    logger().write("event=ngx_dx11_create_flags flags=0x%X hdr=%u", flags, hdr ? 1u : 0u);
}

void log_jitter_projection(ID3D11DeviceContext* context, const donut::engine::IView* view, unsigned width, unsigned height,
                           float jitterX, float jitterY)
{
    auto& log = logger();
    if (!log.sampled)
        return;
    if (!view || width == 0 || height == 0 || !std::isfinite(jitterX) || !std::isfinite(jitterY))
    {
        log.write("event=jitter_projection status=error stage=arguments");
        return;
    }
    const auto viewportState = view->GetViewportState();
    if (viewportState.viewports.size() != 1 ||
        viewportState.viewports[0].width() != static_cast<float>(width) ||
        viewportState.viewports[0].height() != static_cast<float>(height))
    {
        log.write("event=jitter_projection status=error stage=viewport");
        return;
    }
    const auto base = view->GetProjectionMatrix(false);
    const auto jittered = view->GetProjectionMatrix(true);
    const float points[][4] = { { 0.f, 0.f, 1.f, 1.f }, { 0.3f, -0.2f, 2.f, 1.f },
                                { -1.f, 0.7f, 10.f, 1.f } };
    constexpr float tolerance = 0.001f;
    float maxError = 0.f, observedX = 0.f, observedY = 0.f;
    bool signXRejected = true, signYRejected = true, scaleXRejected = true, scaleYRejected = true;
    for (const auto& point : points)
    {
        float plain[4] = {}, shifted[4] = {};
        for (unsigned column = 0; column < 4; ++column)
            for (unsigned row = 0; row < 4; ++row)
            {
                plain[column] += point[row] * base[row][column];
                shifted[column] += point[row] * jittered[row][column];
            }
        if (!std::isfinite(plain[3]) || !std::isfinite(shifted[3]) ||
            std::abs(plain[3]) < 1e-6f || std::abs(shifted[3]) < 1e-6f)
        {
            log.write("event=jitter_projection status=error stage=projection_w");
            return;
        }
        observedX = (shifted[0] / shifted[3] - plain[0] / plain[3]) * 0.5f * width;
        observedY = (plain[1] / plain[3] - shifted[1] / shifted[3]) * 0.5f * height;
        if (!std::isfinite(observedX) || !std::isfinite(observedY))
        {
            log.write("event=jitter_projection status=error stage=projection_xy");
            return;
        }
        maxError = (std::max)(maxError, (std::max)(std::abs(observedX - jitterX), std::abs(observedY - jitterY)));
        signXRejected = signXRejected && std::abs(observedX + jitterX) > tolerance;
        signYRejected = signYRejected && std::abs(observedY + jitterY) > tolerance;
        scaleXRejected = scaleXRejected && std::abs(observedX - 2.f * jitterX) > tolerance;
        scaleYRejected = scaleYRejected && std::abs(observedY - 2.f * jitterY) > tolerance;
    }
    log.write("event=jitter_projection status=%s samples=3 render=%ux%u ngx=%.6f,%.6f projected=%.6f,%.6f "
              "max_error=%.8f tolerance=%.6f sign_x_rejected=%u sign_y_rejected=%u "
              "double_scale_x_rejected=%u double_scale_y_rejected=%u",
              maxError <= tolerance ? "pass" : "error", width, height, jitterX, jitterY,
              observedX, observedY, maxError, tolerance, signXRejected ? 1u : 0u, signYRejected ? 1u : 0u,
              scaleXRejected ? 1u : 0u, scaleYRejected ? 1u : 0u);

    if (scene_jitter_test_enabled(log.frame))
    {
        const auto& ids = sceneMaterialIdCapture;
        const auto& diffuse = sceneJitterCapture.pixels[0];
        const size_t count = static_cast<size_t>(width) * height;
        if (ids.error || ids.width != width || ids.height != height || ids.scale != 8 ||
            ids.ids[0].size() != count || ids.ids[1].size() != count * 64 || diffuse.size() != count * 4)
        {
            log.write("event=scene_subpixel status=error stage=%s", ids.error ? ids.error : "missing_capture");
        }
        else
        {
            const int hiWidth = static_cast<int>(width * ids.scale), hiHeight = static_cast<int>(height * ids.scale);
            const auto high = [&](int x, int y) { return ids.ids[1][static_cast<size_t>(y) * hiWidth + x]; };
            const auto coord = [&](float pixel, float offset) {
                return static_cast<int>(std::floor((pixel + 0.5f - offset) * ids.scale));
            };
            std::vector<uint64_t> coverage(ids.names.size(), 0);
            std::vector<uint64_t> changedDiffuse(ids.names.size(), 0), changedSpecular(ids.names.size(), 0), changedNormals(ids.names.size(), 0);
            uint64_t alphaMismatch = 0, invalidId = 0, invalidHighId = 0, stable = 0, stableMismatch = 0;
            uint64_t boundary = 0, boundaryMismatch = 0, signX = 0, signY = 0, doubleX = 0, doubleY = 0;
            for (const uint32_t id : ids.ids[1])
                if (id >= ids.names.size() || (id != 0 && ids.names[id].empty())) ++invalidHighId;
            for (unsigned y = 0; y < height; ++y)
                for (unsigned x = 0; x < width; ++x)
                {
                    const size_t p = static_cast<size_t>(y) * width + x;
                    const uint32_t id = ids.ids[0][p];
                    if ((id != 0) != (diffuse[p * 4 + 3] >= 128)) ++alphaMismatch;
                    if (id >= coverage.size() || (id != 0 && ids.names[id].empty())) ++invalidId;
                    else if (id != 0)
                    {
                        ++coverage[id];
                        if (log.frame == 120 && sceneNormalsCapture.complete &&
                            sceneNormalsCapture.materialChangedPixels[0].size() == count &&
                            sceneNormalsCapture.materialChangedPixels[1].size() == count &&
                            sceneNormalsCapture.normalChangedPixels.size() == count)
                        {
                            changedDiffuse[id] += sceneNormalsCapture.materialChangedPixels[0][p];
                            changedSpecular[id] += sceneNormalsCapture.materialChangedPixels[1][p];
                            changedNormals[id] += sceneNormalsCapture.normalChangedPixels[p];
                        }
                    }
                    const int sx = coord(static_cast<float>(x), jitterX), sy = coord(static_cast<float>(y), jitterY);
                    const int xWrong = coord(static_cast<float>(x), -jitterX), xDouble = coord(static_cast<float>(x), 2.f * jitterX);
                    const int yWrong = coord(static_cast<float>(y), -jitterY), yDouble = coord(static_cast<float>(y), 2.f * jitterY);
                    if (sx < 9 || sy < 9 || sx + 9 >= hiWidth || sy + 9 >= hiHeight ||
                        xWrong < 0 || xWrong >= hiWidth || xDouble < 0 || xDouble >= hiWidth ||
                        yWrong < 0 || yWrong >= hiHeight || yDouble < 0 || yDouble >= hiHeight) continue;
                    const uint32_t expected = high(sx, sy);
                    if (id == expected)
                    {
                        if (id != high(xWrong, sy)) ++signX;
                        if (id != high(xDouble, sy)) ++doubleX;
                        if (id != high(sx, yWrong)) ++signY;
                        if (id != high(sx, yDouble)) ++doubleY;
                    }
                    bool unambiguous = true;
                    for (int dy = -1; dy <= 1; ++dy)
                        for (int dx = -1; dx <= 1; ++dx)
                            unambiguous = unambiguous && high(sx + dx, sy + dy) == expected;
                    if (!unambiguous) continue;
                    ++stable;
                    if (id != expected) ++stableMismatch;
                    const bool edge = high(sx - 8, sy) != expected || high(sx + 8, sy) != expected ||
                                      high(sx, sy - 8) != expected || high(sx, sy + 8) != expected;
                    if (!edge) continue;
                    ++boundary;
                    if (id != expected) { ++boundaryMismatch; continue; }
                }
            unsigned visible = 0;
            for (size_t id = 1; id < coverage.size(); ++id)
                if (coverage[id])
                {
                    ++visible;
                    if (log.frame == 120 && scene_jitter_setting() == 1)
                    {
                        const auto& reference = sceneMaterialReferenceCapture;
                        if (reference.error || id >= reference.materials.size())
                        {
                            log.write("event=scene_visible_material_error id=%u stage=missing_reference", static_cast<unsigned>(id));
                            continue;
                        }
                        const auto& material = reference.materials[id];
                        log.write("event=scene_visible_material id=%u pixels=%llu maps=%u diffuse_changed=%llu specular_changed=%llu normal_changed=%llu "
                                  "ref_checked=%llu diffuse_bad=%llu specular_bad=%llu normal_bad=%llu roughness_bad=%llu "
                                  "normal_skipped=%llu roughness_skipped=%llu name=%s",
                                  static_cast<unsigned>(id), static_cast<unsigned long long>(coverage[id]),
                                  ids.maps[id], static_cast<unsigned long long>(changedDiffuse[id]),
                                  static_cast<unsigned long long>(changedSpecular[id]),
                                  static_cast<unsigned long long>(changedNormals[id]), static_cast<unsigned long long>(material.checked),
                                  static_cast<unsigned long long>(material.diffuseMismatch), static_cast<unsigned long long>(material.specularMismatch),
                                  static_cast<unsigned long long>(material.normalMismatch), static_cast<unsigned long long>(material.roughnessMismatch),
                                  static_cast<unsigned long long>(material.normalSkipped), static_cast<unsigned long long>(material.roughnessSkipped),
                                  ids.names[id].c_str());
                    }
                }
            const bool pass = alphaMismatch == 0 && invalidId == 0 && invalidHighId == 0 && visible > 0 && stable >= count / 2 &&
                              stableMismatch * 1000 <= stable && boundary >= 50 && boundaryMismatch * 100 <= boundary &&
                              (std::abs(jitterX) < 0.125f || (signX >= 50 && doubleX >= 50)) &&
                              (std::abs(jitterY) < 0.125f || (signY >= 50 && doubleY >= 50));
            log.write("event=scene_subpixel status=%s scale=8 materials=%u alpha_mismatch=%llu invalid_id=%llu invalid_high_id=%llu "
                      "stable=%llu mismatch=%llu boundary=%llu boundary_mismatch=%llu sign_x=%llu double_x=%llu sign_y=%llu double_y=%llu",
                      pass ? "pass" : "error", visible, static_cast<unsigned long long>(alphaMismatch),
                      static_cast<unsigned long long>(invalidId), static_cast<unsigned long long>(invalidHighId), static_cast<unsigned long long>(stable),
                      static_cast<unsigned long long>(stableMismatch), static_cast<unsigned long long>(boundary),
                      static_cast<unsigned long long>(boundaryMismatch), static_cast<unsigned long long>(signX),
                      static_cast<unsigned long long>(doubleX), static_cast<unsigned long long>(signY),
                      static_cast<unsigned long long>(doubleY));
        }
    }

    if (scene_jitter_setting() == 1 && log.frame == 120)
    {
        const auto& reference = sceneMaterialReferenceCapture;
        if (reference.error)
            log.write("event=scene_material_reference status=error stage=%s", reference.error);
        else
        {
            const char* textureNames[] = { "arch", "bricks" };
            for (unsigned i = 0; i < std::size(textureNames); ++i)
                log.write("event=scene_texture_digest name=%s width=%u height=%u mip=0 rgba_sha256=%s",
                          textureNames[i], reference.textureWidth[i], reference.textureHeight[i], reference.textureDigest[i]);
            const uint64_t checkedNormals = reference.pixels - reference.normalSkipped;
            const uint64_t checkedRoughness = reference.pixels - reference.roughnessSkipped;
            const bool pass = reference.pixels >= 1024 && reference.idMismatch == 0 && reference.nonfinite == 0 &&
                              reference.normalSkipped == 0 && reference.roughnessSkipped == 0 &&
                              checkedNormals >= 1024 && checkedRoughness >= 1024 &&
                              reference.diffuseMismatch == 0 && reference.specularMismatch == 0 &&
                              reference.normalMismatch == 0 && reference.roughnessMismatch == 0 &&
                              reference.diffuseControl >= 100 && reference.specularControl >= 100 &&
                              reference.normalControl >= 100 && reference.roughnessControl >= 100;
            log.write("event=scene_material_reference status=%s pixels=%llu id_mismatch=%llu nonfinite=%llu "
                      "diffuse_mismatch=%llu specular_mismatch=%llu normal_mismatch=%llu roughness_mismatch=%llu "
                      "normal_skipped=%llu roughness_skipped=%llu diffuse_control=%llu specular_control=%llu normal_control=%llu roughness_control=%llu",
                      pass ? "pass" : "error", static_cast<unsigned long long>(reference.pixels),
                      static_cast<unsigned long long>(reference.idMismatch), static_cast<unsigned long long>(reference.nonfinite),
                      static_cast<unsigned long long>(reference.diffuseMismatch), static_cast<unsigned long long>(reference.specularMismatch),
                      static_cast<unsigned long long>(reference.normalMismatch), static_cast<unsigned long long>(reference.roughnessMismatch),
                      static_cast<unsigned long long>(reference.normalSkipped), static_cast<unsigned long long>(reference.roughnessSkipped),
                      static_cast<unsigned long long>(reference.diffuseControl), static_cast<unsigned long long>(reference.specularControl),
                      static_cast<unsigned long long>(reference.normalControl), static_cast<unsigned long long>(reference.roughnessControl));
            const bool samplingPass = reference.gradientPixels >= 1000 && reference.gradientMismatch == 0 && reference.lodClampMismatch == 0 &&
                                      reference.gradientControl >= 100 && reference.minified >= 100 &&
                                      reference.nonfinite == 0;
            log.write("event=scene_implicit_sampling status=%s pixels=%llu mismatch=%llu wrong_gradient_rejected=%llu minified=%llu fractional_lod=%llu lod_clamp_mismatch=%llu "
                      "max_error=%.6f min_lod=%.6f max_lod=%.6f",
                      samplingPass ? "pass" : "error", static_cast<unsigned long long>(reference.gradientPixels),
                      static_cast<unsigned long long>(reference.gradientMismatch), static_cast<unsigned long long>(reference.gradientControl),
                      static_cast<unsigned long long>(reference.minified), static_cast<unsigned long long>(reference.fractionalLod),
                      static_cast<unsigned long long>(reference.lodClampMismatch), reference.gradientMaxError, reference.minLod, reference.maxLod);
            for (unsigned id = 1; id < reference.materials.size(); ++id)
                if (reference.materials[id].gradientPixels)
                    log.write("event=scene_implicit_sampling_material id=%u pixels=%llu wrong_gradient_rejected=%llu name=%s",
                              id, static_cast<unsigned long long>(reference.materials[id].gradientPixels),
                              static_cast<unsigned long long>(reference.materials[id].gradientControl),
                              sceneMaterialIdCapture.names[id].c_str());
        }
        const auto& normals = sceneNormalsCapture;
        if (!normals.complete || normals.error)
            log.write("event=scene_normal_maps status=error stage=%s", normals.error ? normals.error : "missing_capture");
        else
            log.write("event=scene_normal_maps status=%s maps=%u pixels=%llu normal_changed=%llu roughness_changed=%llu "
                      "baseline_mismatch=%llu diffuse_changed=%llu original_changed=%llu other_changed=%llu",
                      normals.pass ? "pass" : "error", normals.normalMaps,
                      static_cast<unsigned long long>(static_cast<uint64_t>(normals.width) * normals.height),
                      static_cast<unsigned long long>(normals.normalChanged), static_cast<unsigned long long>(normals.roughnessChanged),
                      static_cast<unsigned long long>(normals.baselineMismatch), static_cast<unsigned long long>(normals.diffuseChanged),
                      static_cast<unsigned long long>(normals.originalChanged), static_cast<unsigned long long>(normals.otherChanged));
        if (normals.complete && !normals.error)
            log.write("event=scene_material_maps status=%s diffuse_maps=%u diffuse_changed=%llu specular_maps=%u specular_changed=%llu",
                      normals.materialPass ? "pass" : "error", normals.materialMaps[0],
                      static_cast<unsigned long long>(normals.materialChanged[0]), normals.materialMaps[1],
                      static_cast<unsigned long long>(normals.materialChanged[1]));
    }

    if (scene_jitter_test_enabled(log.frame))
    {
        const auto& capture = sceneJitterCapture;
        const size_t expectedSize = static_cast<size_t>(width) * height * 4;
        bool complete = !capture.error && capture.width == width && capture.height == height && width > 4 && height > 4;
        for (const auto& pixels : capture.pixels) complete = complete && pixels.size() == expectedSize;
        if (!complete)
        {
            log.write("event=scene_jitter_result status=error stage=%s", capture.error ? capture.error : "missing_capture");
        }
        else
        {
            const auto similar = [](const uint8_t* a, const uint8_t* b) {
                for (unsigned c = 0; c < 4; ++c)
                    if (std::abs(static_cast<int>(a[c]) - static_cast<int>(b[c])) > 2) return false;
                return true;
            };
            const auto pixel = [&](unsigned image, unsigned x, unsigned y) {
                return &capture.pixels[image][(static_cast<size_t>(y) * width + x) * 4];
            };
            uint64_t sameMismatch = 0, restoreMismatch = 0, changed = 0, geometry = 0, edges = 0, edgesChanged = 0;
            uint64_t xGood = 0, xWrong = 0, xDouble = 0, yGood = 0, yWrong = 0, yDouble = 0, compared = 0;
            for (unsigned y = 0; y < height; ++y)
                for (unsigned x = 0; x < width; ++x)
                {
                    const auto* original = pixel(0, x, y);
                    if (original[3] != 0) ++geometry;
                    if (!similar(original, pixel(1, x, y))) ++sameMismatch;
                    if (memcmp(original, pixel(5, x, y), 4) != 0) ++restoreMismatch;
                    if (!similar(original, pixel(4, x, y))) ++changed;
                    if (x > 0 && y > 0 && original[3] != 0)
                    {
                        const auto* left = pixel(0, x - 1, y);
                        const auto* above = pixel(0, x, y - 1);
                        bool edge = false;
                        for (unsigned c = 0; c < 3; ++c)
                            edge = edge || std::abs(static_cast<int>(original[c]) - static_cast<int>(left[c])) > 16 ||
                                           std::abs(static_cast<int>(original[c]) - static_cast<int>(above[c])) > 16;
                        if (edge)
                        {
                            ++edges;
                            if (!similar(original, pixel(4, x, y))) ++edgesChanged;
                        }
                    }
                    if (x < 2 || y < 2 || x + 2 >= width || y + 2 >= height) continue;
                    if (similar(pixel(2, x, y), pixel(0, x - 1, y))) ++xGood;
                    if (similar(pixel(2, x, y), pixel(0, x + 1, y))) ++xWrong;
                    if (similar(pixel(2, x, y), pixel(0, x - 2, y))) ++xDouble;
                    if (similar(pixel(3, x, y), pixel(0, x, y - 1))) ++yGood;
                    if (similar(pixel(3, x, y), pixel(0, x, y + 1))) ++yWrong;
                    if (similar(pixel(3, x, y), pixel(0, x, y - 2))) ++yDouble;
                    ++compared;
                }
            const bool pass = geometry >= 1024 && edges >= 100 && edgesChanged >= 100 &&
                sameMismatch * 1000 <= compared && restoreMismatch == 0 &&
                changed >= 100 && xGood * 100 >= compared * 95 && yGood * 100 >= compared * 95 &&
                (xGood - (std::min)(xGood, xWrong)) * 100 > compared &&
                (yGood - (std::min)(yGood, yWrong)) * 100 > compared &&
                (xGood - (std::min)(xGood, xDouble)) * 100 > compared &&
                (yGood - (std::min)(yGood, yDouble)) * 100 > compared;
            log.write("event=scene_jitter_result status=%s render=%ux%u ngx=%.6f,%.6f pixels=%llu geometry=%llu "
                      "same_mismatch=%llu primary_changed=%llu opposite_changed=%llu edges=%llu edges_changed=%llu x_match=%llu x_wrong=%llu x_double=%llu "
                      "y_match=%llu y_wrong=%llu y_double=%llu tolerance=2",
                      pass ? "pass" : "error", width, height, jitterX, jitterY,
                      static_cast<unsigned long long>(compared), static_cast<unsigned long long>(geometry),
                      static_cast<unsigned long long>(sameMismatch), static_cast<unsigned long long>(restoreMismatch),
                      static_cast<unsigned long long>(changed), static_cast<unsigned long long>(edges),
                      static_cast<unsigned long long>(edgesChanged), static_cast<unsigned long long>(xGood),
                      static_cast<unsigned long long>(xWrong), static_cast<unsigned long long>(xDouble),
                      static_cast<unsigned long long>(yGood), static_cast<unsigned long long>(yWrong),
                      static_cast<unsigned long long>(yDouble));
        }
    }

    if (gbuffer_jitter_setting() != 0 && log.frame >= 2 && log.frame <= 5)
    {
        const auto& capture = gbufferJitterCapture;
        if (capture.frame != log.frame || capture.error)
        {
            log.write("event=gbuffer_jitter_binding status=error stage=%s captured_frame=%llu hr=0x%08lX",
                      capture.frame != log.frame ? "missing_capture" : capture.error,
                      static_cast<unsigned long long>(capture.frame), capture.hr);
        }
        else
        {
            float matrixError = 0.f;
            bool finite = true;
            for (unsigned row = 0; row < 4; ++row)
                for (unsigned col = 0; col < 4; ++col)
                {
                    const float value = capture.constants.leftView.matViewToClip[row][col];
                    finite = finite && std::isfinite(value) && std::isfinite(jittered[row][col]);
                    matrixError = (std::max)(matrixError, std::abs(value - jittered[row][col]));
                }
            const auto& constants = capture.constants.leftView;
            const bool match = finite && matrixError == 0.f &&
                std::abs(constants.pixelOffset.x - jitterX) <= 0.000001f &&
                std::abs(constants.pixelOffset.y - jitterY) <= 0.000001f &&
                constants.viewportSize.x == static_cast<float>(width) &&
                constants.viewportSize.y == static_cast<float>(height);
            log.write("event=gbuffer_jitter_binding status=%s render=%ux%u ngx=%.6f,%.6f "
                      "matrix_max_error=%.8f vs_b0=pass diffuse_rtv=pass vertex_shader=bound",
                      match ? "pass" : "error", width, height, jitterX, jitterY, matrixError);
            if (match)
            {
                const auto vs = capture.shaders->GetBytecode(donut::engine::ShaderLocation::FRAMEWORK, "passes/gbuffer_vs.hlsl", "main");
                if (!vs || !context)
                {
                    log.write("event=gbuffer_jitter_raster status=error stage=shader_or_context");
                }
                else
                {
                    Microsoft::WRL::ComPtr<ID3D11Device> device;
                    context->GetDevice(&device);
                    const auto inverseBase = donut::math::inverse(base);
                    const auto result = run_jitter_raster_test(device.Get(), &inverseBase[0][0], &base[0][0],
                        &constants.matViewToClip[0][0], width, height, jitterX, jitterY,
                        vs->data(), vs->size(), &capture.constants);
                    log.write("event=gbuffer_jitter_raster status=%s render=%ux%u ngx=%.6f,%.6f coverage=%u,%u,%u,%u "
                              "mismatches=%u cross_axis_mismatches=%u sign_rejected=%u double_scale_rejected=%u hr=0x%08lX",
                              result.error == 0 && result.mismatches == 0 && result.crossAxisMismatches == 0 && result.signRejected == 2 &&
                                  result.doubleScaleRejected == 2 ? "pass" : "error",
                              width, height, jitterX, jitterY, result.coverage[0], result.coverage[1], result.coverage[2],
                              result.coverage[3], result.mismatches, result.crossAxisMismatches, result.signRejected, result.doubleScaleRejected, result.error);
                }
            }
        }
    }

    static const int rasterTest = [] {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_JITTER_RASTER_TEST", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND) return 0;
        if (size == 1 && value[0] == L'1') return 1;
        logger().write("event=jitter_raster status=error stage=config");
        return -1;
    }();
    if (rasterTest != 1 || log.frame < 2 || log.frame > 5)
        return;
    if (!context)
    {
        log.write("event=jitter_raster status=error stage=context");
        return;
    }
    Microsoft::WRL::ComPtr<ID3D11Device> device;
    context->GetDevice(&device);
    const auto inverseBase = donut::math::inverse(base);
    const auto result = run_jitter_raster_test(device.Get(), &inverseBase[0][0], &base[0][0], &jittered[0][0],
                                                width, height, jitterX, jitterY);
    log.write("event=jitter_raster status=%s render=%ux%u ngx=%.6f,%.6f coverage=%u,%u,%u,%u "
              "mismatches=%u cross_axis_mismatches=%u sign_rejected=%u double_scale_rejected=%u hr=0x%08lX",
              result.error == 0 && result.mismatches == 0 && result.crossAxisMismatches == 0 && result.signRejected == 2 &&
                  result.doubleScaleRejected == 2 ? "pass" : "error",
              width, height, jitterX, jitterY, result.coverage[0], result.coverage[1], result.coverage[2],
              result.coverage[3], result.mismatches, result.crossAxisMismatches, result.signRejected, result.doubleScaleRejected, result.error);
}

void log_taa(nvrhi::IDevice* device, nvrhi::ITexture* color, nvrhi::ITexture* output,
             nvrhi::ITexture* depth, nvrhi::ITexture* motion, nvrhi::ITexture* feedback1,
             nvrhi::ITexture* feedback2, unsigned width, unsigned height, unsigned offsetX, unsigned offsetY,
             bool feedbackValid)
{
    auto& log = logger();
    if (!log.sampled)
        return;
    log.write("event=taa_inputs ngx_evaluate=0 resolve_color=%p output=%p motion=%p motion_pass_depth=%p "
                  "feedback1=%p feedback2=%p feedback_direction=alternates feedback_valid=%u",
                  static_cast<void*>(native(color)), static_cast<void*>(native(output)),
                  static_cast<void*>(native(motion)), static_cast<void*>(native(depth)),
                  static_cast<void*>(native(feedback1)), static_cast<void*>(native(feedback2)), feedbackValid ? 1u : 0u);
    log_contract_selftest();
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    log_resource_contract(context, "taa", "color", native(color), true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "taa", "depth", native(depth), true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "taa", "motion", native(motion), true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "taa", "output", native(output), true, false, width, height, offsetX, offsetY);
    log_resource_contract(context, "taa", "feedback1", native(feedback1), true, false, width, height, offsetX, offsetY);
    log_resource_contract(context, "taa", "feedback2", native(feedback2), true, false, width, height, offsetX, offsetY);
}

void verify_taa_gpu_completion(nvrhi::IDevice* device)
{
    auto& log = logger();
    if (!log.sampled || log.frame != 120)
        return;
    wchar_t setting[8] {};
    const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_GPU_SYNC_TEST", setting, 8);
    if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
        return;
    if (size != 1 || setting[0] != L'1')
    {
        log.write("event=gpu_sync_error stage=config error=expected_1");
        return;
    }
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=gpu_sync_error stage=context error=missing_or_non_immediate");
        return;
    }
    ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    D3D11_QUERY_DESC desc { D3D11_QUERY_EVENT, 0 };
    ComPtr<ID3D11Query> query;
    HRESULT hr = nativeDevice->CreateQuery(&desc, &query);
    if (FAILED(hr))
    {
        log.write("event=gpu_sync_error stage=create_query hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    log.write("event=gpu_sync_marker scope=taa_after_dispatch");
    context->End(query.Get());
    context->Flush();
    const ULONGLONG start = GetTickCount64();
    BOOL complete = FALSE;
    do
    {
        hr = context->GetData(query.Get(), &complete, sizeof(complete), D3D11_ASYNC_GETDATA_DONOTFLUSH);
        if (hr == S_OK && complete)
        {
            log.write("event=gpu_sync_complete scope=taa_after_dispatch wait_ms=%llu",
                      static_cast<unsigned long long>(GetTickCount64() - start));
            return;
        }
        if (hr != S_FALSE)
        {
            log.write("event=gpu_sync_error stage=get_data hr=0x%08X complete=%u",
                      static_cast<unsigned>(hr), complete ? 1u : 0u);
            return;
        }
        Sleep(1);
    } while (GetTickCount64() - start < 5000);
    log.write("event=gpu_sync_error stage=timeout timeout_ms=5000");
}

namespace
{
void verify_gpu_pipeline(ID3D11DeviceContext* context, ID3D11Resource* output, bool isDlss, bool evaluationSucceeded)
{
    auto& log = logger();
    if (gpu_pipeline_setting() != 1 || log.frame < 120 || log.frame > 128)
        return;

    struct PendingQuery { ComPtr<ID3D11Query> query; ComPtr<ID3D11Resource> output; uint64_t frame; bool isDlss; };
    static std::vector<PendingQuery> pending;
    static unsigned submitted = 0, completed = 0, maxOutstanding = 0;
    static unsigned pendingPolls = 0, completePolls = 0, unretired = 0;
    static bool failed = false;
    if (failed)
        return;
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=gpu_sync_error stage=pipeline_context error=missing_or_non_immediate");
        failed = true;
        return;
    }
    if (isDlss && (!output || !evaluationSucceeded))
    {
        log.write("event=gpu_sync_error stage=pipeline_dlss_evaluation output=%p success=%u",
                  static_cast<void*>(output), evaluationSucceeded ? 1u : 0u);
        failed = true;
        return;
    }
    if (isDlss)
    {
        ComPtr<ID3D11Device> contextDevice, outputDevice;
        context->GetDevice(&contextDevice);
        output->GetDevice(&outputDevice);
        if (!contextDevice || outputDevice.Get() != contextDevice.Get())
        {
            log.write("event=gpu_sync_error stage=pipeline_output_device");
            failed = true;
            return;
        }
    }
    if (log.frame <= 127)
    {
        ComPtr<ID3D11Device> nativeDevice;
        context->GetDevice(&nativeDevice);
        D3D11_QUERY_DESC desc { D3D11_QUERY_EVENT, 0 };
        PendingQuery item {};
        const HRESULT hr = nativeDevice->CreateQuery(&desc, &item.query);
        if (FAILED(hr))
        {
            log.write("event=gpu_sync_error stage=pipeline_create hr=0x%08X", static_cast<unsigned>(hr));
            failed = true;
            return;
        }
        item.frame = log.frame;
        item.isDlss = isDlss;
        item.output = output;
        context->End(item.query.Get());
        pending.push_back(item);
        ++submitted;
        maxOutstanding = (std::max)(maxOutstanding, static_cast<unsigned>(pending.size()));
        log.write("event=gpu_pipeline_submit submitted_frame=%llu outstanding=%u path=%s output=%p",
                  static_cast<unsigned long long>(item.frame), static_cast<unsigned>(pending.size()),
                  isDlss ? "dlss" : "taa", static_cast<void*>(item.output.Get()));
        BOOL immediateComplete = FALSE;
        const HRESULT immediateHr = context->GetData(item.query.Get(), &immediateComplete, sizeof(immediateComplete),
                                                      D3D11_ASYNC_GETDATA_DONOTFLUSH);
        if (immediateHr == S_FALSE)
            ++pendingPolls;
        else if (immediateHr == S_OK && immediateComplete)
            ++completePolls;
        else
        {
            log.write("event=gpu_sync_error stage=pipeline_immediate_poll hr=0x%08X complete=%u",
                      static_cast<unsigned>(immediateHr), immediateComplete ? 1u : 0u);
            failed = true;
            return;
        }
        log.write("event=gpu_pipeline_immediate submitted_frame=%llu status=%s",
                  static_cast<unsigned long long>(item.frame), immediateHr == S_FALSE ? "not_ready" : "complete");
    }
    if (log.frame < 122)
    {
        unretired = static_cast<unsigned>(pending.size());
        return;
    }
    if (log.frame == 128)
        context->Flush();
    const ULONGLONG start = GetTickCount64();
    do
    {
        while (!pending.empty())
        {
            BOOL complete = FALSE;
            const HRESULT hr = context->GetData(pending.front().query.Get(), &complete, sizeof(complete),
                                                D3D11_ASYNC_GETDATA_DONOTFLUSH);
            if (hr == S_FALSE)
                break;
            if (hr != S_OK || !complete)
            {
                log.write("event=gpu_sync_error stage=pipeline_get_data hr=0x%08X complete=%u",
                          static_cast<unsigned>(hr), complete ? 1u : 0u);
                failed = true;
                return;
            }
            log.write("event=gpu_pipeline_complete submitted_frame=%llu observed_frame=%llu outstanding_before=%u path=%s output=%p",
                      static_cast<unsigned long long>(pending.front().frame),
                      static_cast<unsigned long long>(log.frame), static_cast<unsigned>(pending.size()),
                      pending.front().isDlss ? "dlss" : "taa", static_cast<void*>(pending.front().output.Get()));
            pending.erase(pending.begin());
            ++completed;
        }
        if (log.frame != 128 || pending.empty())
            break;
        Sleep(1);
    } while (GetTickCount64() - start < 5000);
    if (log.frame == 128)
    {
        if (!pending.empty())
        {
            log.write("event=gpu_sync_error stage=pipeline_timeout pending=%u", static_cast<unsigned>(pending.size()));
            failed = true;
        }
        else
            log.write("event=gpu_pipeline_result submitted=%u completed=%u max_outstanding=%u",
                      submitted, completed, maxOutstanding);
        if (pending.empty())
            log.write("event=gpu_pipeline_immediate_summary not_ready=%u complete=%u unretired_before_first_drain=%u",
                      pendingPolls, completePolls, unretired);
    }
}
}

void verify_taa_gpu_pipeline(nvrhi::IDevice* device)
{
    verify_gpu_pipeline(device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext), nullptr, false, true);
}

void verify_dlss_gpu_pipeline(ID3D11DeviceContext* context, ID3D11Resource* output, bool evaluationSucceeded)
{
    verify_gpu_pipeline(context, output, true, evaluationSucceeded);
}

void verify_dlss_resize_gpu(ID3D11DeviceContext* context, ID3D11Resource* output, bool evaluationSucceeded)
{
    static const int setting = [] {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_DLSS_RESIZE_SYNC_TEST", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
            return 0;
        if (size == 1 && value[0] == L'1')
            return 1;
        logger().write("event=gpu_sync_error stage=resize_config error=expected_1");
        return -1;
    }();
    auto& log = logger();
    if (setting != 1 || log.frame < 120 || log.frame > 260)
        return;
    struct PendingResize
    {
        ComPtr<ID3D11Query> query;
        ComPtr<ID3D11Resource> output;
        uint64_t frame = 0;
        unsigned step = 0, width = 0, height = 0;
    };
    static PendingResize pending;
    static bool failed = false;
    if (failed)
        return;
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE || !output || !evaluationSucceeded)
    {
        log.write("event=gpu_sync_error stage=resize_context_or_evaluation success=%u", evaluationSucceeded ? 1u : 0u);
        failed = true;
        return;
    }
    ComPtr<ID3D11Device> contextDevice, outputDevice;
    context->GetDevice(&contextDevice);
    output->GetDevice(&outputDevice);
    ComPtr<ID3D11Texture2D> texture;
    HRESULT hr = output->QueryInterface(IID_PPV_ARGS(&texture));
    if (!contextDevice || outputDevice.Get() != contextDevice.Get() || FAILED(hr))
    {
        log.write("event=gpu_sync_error stage=resize_output hr=0x%08X", static_cast<unsigned>(hr));
        failed = true;
        return;
    }
    D3D11_TEXTURE2D_DESC desc {};
    texture->GetDesc(&desc);
    if (pending.query && pending.output.Get() != output)
    {
        if (desc.Width == pending.width && desc.Height == pending.height)
        {
            log.write("event=gpu_sync_error stage=resize_same_dimensions step=%u", pending.step);
            failed = true;
            return;
        }
        context->Flush();
        const ULONGLONG start = GetTickCount64();
        BOOL complete = FALSE;
        do
        {
            hr = context->GetData(pending.query.Get(), &complete, sizeof(complete), D3D11_ASYNC_GETDATA_DONOTFLUSH);
            if (hr == S_OK && complete)
                break;
            if (hr != S_FALSE)
            {
                log.write("event=gpu_sync_error stage=resize_get_data hr=0x%08X complete=%u",
                          static_cast<unsigned>(hr), complete ? 1u : 0u);
                failed = true;
                return;
            }
            Sleep(1);
        } while (GetTickCount64() - start < 5000);
        if (hr != S_OK || !complete)
        {
            log.write("event=gpu_sync_error stage=resize_timeout step=%u timeout_ms=5000", pending.step);
            failed = true;
            return;
        }
        log.write("event=resize_gpu_complete step=%u submitted_frame=%llu observed_frame=%llu "
                  "old_output=%p new_output=%p old_size=%ux%u new_size=%ux%u wait_ms=%llu",
                  pending.step, static_cast<unsigned long long>(pending.frame), static_cast<unsigned long long>(log.frame),
                  static_cast<void*>(pending.output.Get()), static_cast<void*>(output),
                  pending.width, pending.height, desc.Width, desc.Height,
                  static_cast<unsigned long long>(GetTickCount64() - start));
        pending.query.Reset();
        pending.output.Reset();
    }
    if (log.frame == 120 || log.frame == 240)
    {
        if (pending.query)
        {
            log.write("event=gpu_sync_error stage=resize_previous_pending step=%u", pending.step);
            failed = true;
            return;
        }
        D3D11_QUERY_DESC queryDesc { D3D11_QUERY_EVENT, 0 };
        hr = contextDevice->CreateQuery(&queryDesc, &pending.query);
        if (FAILED(hr))
        {
            log.write("event=gpu_sync_error stage=resize_create_query hr=0x%08X", static_cast<unsigned>(hr));
            failed = true;
            return;
        }
        pending.output = output;
        pending.frame = log.frame;
        pending.step = log.frame == 120 ? 1u : 2u;
        pending.width = desc.Width;
        pending.height = desc.Height;
        context->End(pending.query.Get());
        log.write("event=resize_gpu_submit step=%u submitted_frame=%llu output=%p size=%ux%u",
                  pending.step, static_cast<unsigned long long>(pending.frame), static_cast<void*>(output),
                  desc.Width, desc.Height);
    }
}

void verify_late_addon_resource(nvrhi::IDevice* device)
{
    auto& log = logger();
    if (log.frame != 120)
        return;
    wchar_t path[32768] {};
    const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_LATE_ADDON_PATH", path, _countof(path));
    if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
        return;
    if (size == 0 || size >= _countof(path))
    {
        log.write("event=late_addon_error stage=path");
        return;
    }
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=late_addon_error stage=context");
        return;
    }
    ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    D3D11_TEXTURE2D_DESC desc {};
    desc.Width = 32; desc.Height = 32; desc.MipLevels = 1; desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM; desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Texture2D> texture;
    HRESULT hr = nativeDevice->CreateTexture2D(&desc, nullptr, &texture);
    if (FAILED(hr))
    {
        log.write("event=late_addon_error stage=create_texture hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    ComPtr<ID3D11RenderTargetView> view;
    hr = nativeDevice->CreateRenderTargetView(texture.Get(), nullptr, &view);
    if (FAILED(hr))
    {
        log.write("event=late_addon_error stage=create_view hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    log.write("event=late_addon_texture_created resource=%p", static_cast<void*>(texture.Get()));
    HMODULE reshadeModule = GetModuleHandleW(L"dxgi.dll");
    HMODULE addon = LoadLibraryW(path);
    if (!reshadeModule || !addon)
    {
        log.write("event=late_addon_error stage=load error=%lu", GetLastError());
        if (addon) FreeLibrary(addon);
        return;
    }
    using Init = bool (*)(HMODULE, HMODULE);
    using Uninit = void (*)(HMODULE, HMODULE);
    const auto init = reinterpret_cast<Init>(GetProcAddress(addon, "AddonInit"));
    const auto uninit = reinterpret_cast<Uninit>(GetProcAddress(addon, "AddonUninit"));
    auto* name = reinterpret_cast<const char**>(GetProcAddress(addon, "NAME"));
    if (!init || !uninit || !name)
    {
        log.write("event=late_addon_error stage=missing_exports");
        FreeLibrary(addon);
        return;
    }
    *name = "OptiScaler Late Registration Diagnostic";
    if (!init(addon, reshadeModule))
    {
        log.write("event=late_addon_error stage=registration");
        FreeLibrary(addon);
        return;
    }
    log.write("event=late_addon_registered resource=%p", static_cast<void*>(texture.Get()));
    ComPtr<ID3D11Texture2D> control;
    ComPtr<ID3D11RenderTargetView> controlView;
    hr = nativeDevice->CreateTexture2D(&desc, nullptr, &control);
    if (SUCCEEDED(hr))
        hr = nativeDevice->CreateRenderTargetView(control.Get(), nullptr, &controlView);
    if (FAILED(hr))
    {
        log.write("event=late_addon_error stage=control_create hr=0x%08X", static_cast<unsigned>(hr));
        uninit(addon, reshadeModule);
        FreeLibrary(addon);
        return;
    }
    log.write("event=late_addon_control_created resource=%p", static_cast<void*>(control.Get()));
    ComPtr<ID3D11RenderTargetView> previous[D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT];
    ID3D11RenderTargetView* saved[D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT] {};
    ComPtr<ID3D11DepthStencilView> depth;
    context->OMGetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, saved, &depth);
    for (unsigned i = 0; i < D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT; ++i)
        previous[i].Attach(saved[i]);
    ID3D11RenderTargetView* target = view.Get();
    context->OMSetRenderTargets(1, &target, nullptr);
    log.write("event=late_addon_bound resource=%p", static_cast<void*>(texture.Get()));
    target = controlView.Get();
    context->OMSetRenderTargets(1, &target, nullptr);
    log.write("event=late_addon_control_bound resource=%p", static_cast<void*>(control.Get()));
    context->OMSetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, saved, depth.Get());
    controlView.Reset();
    control.Reset();
    uninit(addon, reshadeModule);
    FreeLibrary(addon);
    log.write("event=late_addon_result status=complete");
}

void verify_multiple_swapchains(nvrhi::IDevice* device)
{
    auto& log = logger();
    if (log.frame != 120)
        return;
    wchar_t setting[8] {};
    const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_MULTISWAP_TEST", setting, 8);
    if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
        return;
    if (size != 1 || setting[0] != L'1')
    {
        log.write("event=multiswap_error stage=config");
        return;
    }

    struct TestWindows
    {
        HWND windows[2] {};
        ~TestWindows() { for (HWND window : windows) if (window) DestroyWindow(window); }
    } windows;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=multiswap_error stage=context");
        return;
    }
    ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    ComPtr<IDXGIFactory1> factory;
    HRESULT hr = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
    if (FAILED(hr))
    {
        log.write("event=multiswap_error stage=factory hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    ComPtr<IDXGISwapChain> chains[2];
    for (unsigned i = 0; i < 2; ++i)
    {
        windows.windows[i] = CreateWindowExW(0, L"STATIC", L"OptiScaler diagnostic swapchain",
                                             WS_OVERLAPPEDWINDOW, 0, 0, 64, 64, nullptr, nullptr,
                                             GetModuleHandleW(nullptr), nullptr);
        if (!windows.windows[i])
        {
            log.write("event=multiswap_error stage=window index=%u error=%lu", i, GetLastError());
            return;
        }
        DXGI_SWAP_CHAIN_DESC desc {};
        desc.BufferDesc.Width = 64;
        desc.BufferDesc.Height = 64;
        desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.BufferCount = 1;
        desc.OutputWindow = windows.windows[i];
        desc.Windowed = TRUE;
        desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
        hr = factory->CreateSwapChain(nativeDevice.Get(), &desc, &chains[i]);
        if (FAILED(hr))
        {
            log.write("event=multiswap_error stage=create index=%u hr=0x%08X", i, static_cast<unsigned>(hr));
            return;
        }
        log.write("event=multiswap_created index=%u chain=%p hwnd=%p", i,
                  static_cast<void*>(chains[i].Get()), static_cast<void*>(windows.windows[i]));
    }
    if (chains[0].Get() == chains[1].Get())
    {
        log.write("event=multiswap_error stage=duplicate_chain");
        return;
    }
    hr = chains[0]->ResizeBuffers(1, 96, 64, DXGI_FORMAT_R8G8B8A8_UNORM, 0);
    if (FAILED(hr))
    {
        log.write("event=multiswap_error stage=resize hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    DXGI_SWAP_CHAIN_DESC desc[2] {};
    for (unsigned i = 0; i < 2; ++i)
    {
        hr = chains[i]->GetDesc(&desc[i]);
        if (FAILED(hr))
        {
            log.write("event=multiswap_error stage=description index=%u hr=0x%08X", i, static_cast<unsigned>(hr));
            return;
        }
    }
    if (desc[0].BufferDesc.Width != 96 || desc[0].BufferDesc.Height != 64 ||
        desc[1].BufferDesc.Width != 64 || desc[1].BufferDesc.Height != 64)
    {
        log.write("event=multiswap_error stage=dimensions first=%ux%u second=%ux%u",
                  desc[0].BufferDesc.Width, desc[0].BufferDesc.Height,
                  desc[1].BufferDesc.Width, desc[1].BufferDesc.Height);
        return;
    }
    log.write("event=multiswap_result status=pass chains=2 first=96x64 second=64x64");
}

void capture_temporal(nvrhi::IDevice* device, nvrhi::ITexture* depth, nvrhi::ITexture* motion,
                      unsigned width, unsigned height, unsigned offsetX, unsigned offsetY,
                      const donut::engine::IView* view, const donut::engine::IView* previousView,
                      bool previousValid, const donut::math::float3* objectDelta0,
                      const donut::math::float3* objectDelta1, bool objectIds)
{
    auto& log = logger();
    if (!log.sampled || !readback_enabled())
        return;
    static unsigned captures = 0;
    static bool tested = false;
    static bool selftestPassed = false;
    if (captures >= 8)
        return;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (context == nullptr || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=readback_error stage=context error=missing_or_non_immediate");
        captures = 8;
        return;
    }
    if (!tested)
    {
        tested = true;
        selftestPassed = synthetic_readback_test(context);
    }
    if (!selftestPassed)
    {
        log.write("event=readback_error stage=selftest error=disabled_after_failure");
        captures = 8;
        return;
    }
    ++captures;
    LARGE_INTEGER start {}, end {}, frequency {};
    const bool timing = QueryPerformanceFrequency(&frequency) && frequency.QuadPart > 0 &&
                        QueryPerformanceCounter(&start);
    Stats mv, z;
    const bool motionOk = sample_texture(context, native(motion), false, width, height, offsetX, offsetY, "motion", mv);
    const bool depthOk = sample_texture(context, native(depth), true, width, height, offsetX, offsetY, "depth", z);
    if (motionOk && depthOk && previousValid && view != nullptr && previousView != nullptr &&
        previousView->GetViewportState().viewports.size() == 1)
    {
        using namespace donut::math;
        const auto reprojection = inverse(view->GetProjectionMatrix(false)) *
            affineToHomogeneous(inverse(view->GetViewMatrix()) * previousView->GetViewMatrix()) *
            previousView->GetProjectionMatrix(false);
        const float3 deltas[] = { objectDelta0 ? *objectDelta0 : float3(0.f),
                                  objectDelta1 ? *objectDelta1 : float3(0.f) };
        const auto reprojection0 = inverse(view->GetProjectionMatrix(false)) *
            affineToHomogeneous(inverse(view->GetViewMatrix()) * translation(-deltas[0]) * previousView->GetViewMatrix()) *
            previousView->GetProjectionMatrix(false);
        const auto reprojection1 = inverse(view->GetProjectionMatrix(false)) *
            affineToHomogeneous(inverse(view->GetViewMatrix()) * translation(-deltas[1]) * previousView->GetViewMatrix()) *
            previousView->GetProjectionMatrix(false);
        const auto previousViewport = previousView->GetViewportState().viewports[0];
        const unsigned gridX = (std::min)(width, 16u), gridY = (std::min)(height, 16u);
        unsigned compared = 0, stencilSet = 0, stencilUnset = 0, invalidProjection = 0, mismatches = 0;
        unsigned informative = 0, reversedRejected = 0, normalizedRejected = 0;
        unsigned stencilSetMismatches = 0, stencilUnsetMismatches = 0;
        unsigned objectMatches[2] = {}, objectDistinct[2] = {};
        unsigned idCompared[2] = {}, idMatches[2] = {}, idMismatch[2] = {}, idDistinct[2] = {};
        unsigned idAmbiguous = 0, idUnmarked = 0;
        float maxError = 0.f, maxExpected = 0.f;
        for (unsigned gy = 0; gy < gridY; ++gy)
            for (unsigned gx = 0; gx < gridX; ++gx)
            {
                const unsigned i = gy * gridX + gx;
                const bool marked = (z.stencil[i] & 1u) != 0;
                marked ? ++stencilSet : ++stencilUnset;
                const unsigned ids = objectIds ? (z.stencil[i] & 6u) : 0;
                if (ids == 6u) ++idAmbiguous;
                if (ids != 0 && !marked) ++idUnmarked;
                const unsigned px = offsetX + static_cast<unsigned>((static_cast<uint64_t>(2 * gx + 1) * width) / (2 * gridX));
                const unsigned py = offsetY + static_cast<unsigned>((static_cast<uint64_t>(2 * gy + 1) * height) / (2 * gridY));
                const float positionX = static_cast<float>(px) + 0.5f;
                const float positionY = static_cast<float>(py) + 0.5f;
                const float clip[4] = {
                    2.f * (positionX - static_cast<float>(offsetX)) / static_cast<float>(width) - 1.f,
                    1.f - 2.f * (positionY - static_cast<float>(offsetY)) / static_cast<float>(height),
                    z.x[i], 1.f
                };
                float prev[4] = {};
                for (unsigned col = 0; col < 4; ++col)
                    for (unsigned row = 0; row < 4; ++row)
                        prev[col] += clip[row] * reprojection[row][col];
                if (prev[3] <= 0.f || !std::isfinite(prev[0]) || !std::isfinite(prev[1]) || !std::isfinite(prev[3]) ||
                    !std::isfinite(mv.x[i]) || !std::isfinite(mv.y[i]))
                {
                    ++invalidProjection;
                    continue;
                }
                const float expectedX = (0.5f + 0.5f * prev[0] / prev[3]) *
                    previousViewport.width() + previousViewport.minX - positionX;
                const float expectedY = (0.5f - 0.5f * prev[1] / prev[3]) *
                    previousViewport.height() + previousViewport.minY - positionY;
                const float error = (std::max)(std::abs(expectedX - mv.x[i]), std::abs(expectedY - mv.y[i]));
                const float magnitude = (std::max)(std::abs(expectedX), std::abs(expectedY));
                const float tolerance = 0.02f + 0.002f * magnitude;
                if (magnitude > 2.f * tolerance)
                {
                    ++informative;
                    const float reversedError = (std::max)(std::abs(-expectedX - mv.x[i]),
                                                           std::abs(-expectedY - mv.y[i]));
                    const float normalizedError = (std::max)(std::abs(expectedX / static_cast<float>(width) - mv.x[i]),
                                                             std::abs(expectedY / static_cast<float>(height) - mv.y[i]));
                    if (reversedError > tolerance)
                        ++reversedRejected;
                    if (normalizedError > tolerance)
                        ++normalizedRejected;
                }
                if (marked && objectDelta0 && objectDelta1)
                {
                    const float4x4 matrices[] = { reprojection0, reprojection1 };
                    for (unsigned j = 0; j < 2; ++j)
                    {
                        float objPrev[4] = {};
                        for (unsigned col = 0; col < 4; ++col)
                            for (unsigned row = 0; row < 4; ++row)
                                objPrev[col] += clip[row] * matrices[j][row][col];
                        if (objPrev[3] <= 0.f || !std::isfinite(objPrev[3]))
                            continue;
                        const float ox = (0.5f + 0.5f * objPrev[0] / objPrev[3]) *
                            previousViewport.width() + previousViewport.minX - positionX;
                        const float oy = (0.5f - 0.5f * objPrev[1] / objPrev[3]) *
                            previousViewport.height() + previousViewport.minY - positionY;
                        const float objectError = (std::max)(std::abs(ox - mv.x[i]), std::abs(oy - mv.y[i]));
                        const float separation = (std::max)(std::abs(ox - expectedX), std::abs(oy - expectedY));
                        if (ids == (2u << j))
                        {
                            ++idCompared[j];
                            if (std::isfinite(objectError) && objectError <= tolerance)
                            {
                                ++idMatches[j];
                                if (separation > 2.f * tolerance && error > tolerance)
                                    ++idDistinct[j];
                            }
                            else
                                ++idMismatch[j];
                        }
                        if (std::isfinite(objectError) && separation > 2.f * tolerance)
                        {
                            ++objectDistinct[j];
                            if (objectError <= tolerance && error > tolerance)
                                ++objectMatches[j];
                        }
                    }
                }
                ++compared;
                if (!std::isfinite(error) || error > tolerance)
                {
                    ++mismatches;
                    marked ? ++stencilSetMismatches : ++stencilUnsetMismatches;
                }
                maxError = (std::max)(maxError, error);
                maxExpected = (std::max)(maxExpected, magnitude);
            }
        log.write("event=motion_reprojection_check scope=static_geometry_assumption tolerance=0.02_plus_0.002_abs "
                  "compared=%u stencil_set=%u stencil_unset=%u invalid_projection=%u mismatches=%u "
                  "set_mismatches=%u unset_mismatches=%u max_error=%.8g max_expected=%.8g",
                  compared, stencilSet, stencilUnset, invalidProjection, mismatches, stencilSetMismatches,
                  stencilUnsetMismatches, maxError, maxExpected);
        log.write("event=motion_convention_controls scope=static_geometry_assumption informative=%u reversed_rejected=%u normalized_rejected=%u",
                  informative, reversedRejected, normalizedRejected);
        if (objectDelta0 && objectDelta1)
            log.write("event=object_motion_models scope=unsegmented_grid tolerance=0.02_plus_0.002_abs "
                      "delta0=%.6f,%.6f,%.6f delta1=%.6f,%.6f,%.6f distinct0=%u matches0=%u distinct1=%u matches1=%u",
                      deltas[0].x, deltas[0].y, deltas[0].z, deltas[1].x, deltas[1].y, deltas[1].z,
                      objectDistinct[0], objectMatches[0], objectDistinct[1], objectMatches[1]);
        if (objectIds && objectDelta0 && objectDelta1)
            log.write("event=object_id_motion_check scope=depth_equal_stencil_grid "
            "compared0=%u matches0=%u mismatches0=%u distinct0=%u "
            "compared1=%u matches1=%u mismatches1=%u distinct1=%u "
            "ambiguous=%u id_without_motion_stencil=%u invalid_projection=%u",
            idCompared[0], idMatches[0], idMismatch[0], idDistinct[0],
            idCompared[1], idMatches[1], idMismatch[1], idDistinct[1],
                      idAmbiguous, idUnmarked, invalidProjection);
    }
    else
        log.write("event=motion_reprojection_check status=unavailable previous_valid=%u motion_ok=%u depth_ok=%u",
                  previousValid ? 1u : 0u, motionOk ? 1u : 0u, depthOk ? 1u : 0u);
    const bool timingOk = timing && QueryPerformanceCounter(&end);
    const double durationMs = timingOk ? 1000. * static_cast<double>(end.QuadPart - start.QuadPart) /
                                           static_cast<double>(frequency.QuadPart) : -1.;
    log.write("event=readback_complete stage=after_motion_before_temporal capture=%u motion_ok=%u depth_ok=%u duration_ms=%.3f",
              captures, motionOk ? 1u : 0u, depthOk ? 1u : 0u, durationMs);
}

void log_taa_bindings(nvrhi::IDevice* device, nvrhi::ITexture* motion,
                      nvrhi::ITexture* feedback1, nvrhi::ITexture* feedback2)
{
    auto& log = logger();
    if (!log.sampled)
        return;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (context == nullptr || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=taa_binding_error error=missing_or_non_immediate_context");
        return;
    }
    ComPtr<ID3D11ShaderResourceView> motionView, feedbackView;
    ComPtr<ID3D11UnorderedAccessView> outputView;
    context->CSGetShaderResources(1, 1, &motionView);
    context->CSGetShaderResources(2, 1, &feedbackView);
    context->CSGetUnorderedAccessViews(1, 1, &outputView);
    ComPtr<ID3D11Resource> motionResource, inputResource, outputResource;
    if (motionView) motionView->GetResource(&motionResource);
    if (feedbackView) feedbackView->GetResource(&inputResource);
    if (outputView) outputView->GetResource(&outputResource);
    ID3D11Resource* feedbackA = native(feedback1);
    ID3D11Resource* feedbackB = native(feedback2);
    const bool valid = motionResource.Get() == native(motion) &&
        ((inputResource.Get() == feedbackA && outputResource.Get() == feedbackB) ||
         (inputResource.Get() == feedbackB && outputResource.Get() == feedbackA)) &&
        feedbackA != nullptr && feedbackB != nullptr && feedbackA != feedbackB;
    log.write("event=taa_bindings stage=after_dispatch cs_t1_motion=%p cs_t2_feedback_input=%p "
              "cs_u1_feedback_output=%p feedback1=%p feedback2=%p identity_valid=%u",
              static_cast<void*>(motionResource.Get()), static_cast<void*>(inputResource.Get()),
              static_cast<void*>(outputResource.Get()), static_cast<void*>(feedbackA),
              static_cast<void*>(feedbackB), valid ? 1u : 0u);
    if (!valid)
        log.write("event=taa_binding_error error=unexpected_or_missing_bindings");
}

namespace
{
    struct TaaHistoryTest
    {
        ComPtr<ID3D11Resource> resources[2], previousOutput;
        std::vector<uint8_t> before[2], previousPixels;
        unsigned width = 0, height = 0;
        uint64_t previousFrame = 0;
        bool started = false;
    };

    TaaHistoryTest& taa_history_test()
    {
        static TaaHistoryTest test;
        return test;
    }

    bool taa_history_enabled()
    {
        static const bool result = [] {
            wchar_t value[8] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_TAA_HISTORY_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
                return false;
            if (size != 1 || value[0] != L'1')
            {
                donut::log::error("Temporal diagnostics: OPTISCALER_DEMO_TAA_HISTORY_TEST must be 1");
                return false;
            }
            return true;
        }();
        return result;
    }

    bool taa_history_frame()
    {
        const auto frame = logger().frame;
        return taa_history_enabled() && (frame == 120 || frame == 121 || frame == 240 || frame == 241);
    }

    bool synthetic_snorm_test(ID3D11DeviceContext* context)
    {
        int16_t pixels[4][4][4] = {};
        for (unsigned y = 0; y < 4; ++y)
            for (unsigned x = 0; x < 4; ++x)
            {
                pixels[y][x][0] = -32768;
                pixels[y][x][1] = static_cast<int16_t>(x + 4 * y);
                pixels[y][x][2] = 16384;
                pixels[y][x][3] = 32767;
            }
        D3D11_TEXTURE2D_DESC desc {};
        desc.Width = 4; desc.Height = 4; desc.MipLevels = 1; desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_R16G16B16A16_SNORM;
        desc.SampleDesc.Count = 1; desc.Usage = D3D11_USAGE_DEFAULT;
        D3D11_SUBRESOURCE_DATA data {};
        data.pSysMem = pixels; data.SysMemPitch = sizeof(pixels[0]);
        ComPtr<ID3D11Device> owner;
        context->GetDevice(&owner);
        ComPtr<ID3D11Texture2D> texture;
        const HRESULT hr = owner ? owner->CreateTexture2D(&desc, &data, &texture) : E_POINTER;
        if (FAILED(hr))
        {
            logger().write("event=taa_history_error stage=selftest_create hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        std::vector<uint8_t> raw, expected;
        for (unsigned y = 1; y < 3; ++y)
            for (unsigned x = 1; x < 3; ++x)
            {
                const auto* begin = reinterpret_cast<const uint8_t*>(pixels[y][x]);
                expected.insert(expected.end(), begin, begin + sizeof(pixels[y][x]));
            }
        ColorStats stats;
        const bool valid = sample_color(context, texture.Get(), 2, 2, 1, 1, "taa_history_synthetic", stats, &raw) &&
            raw == expected && stats.count == 4 && stats.nonfinite == 0 &&
            stats.minimum[0] == -1.f && stats.minimum[3] == 1.f && stats.maximum[3] == 1.f;
        logger().write("event=taa_history_selftest status=%s format=rgba16_snorm region=1,1,2,2",
                       valid ? "pass" : "error");
        return valid;
    }
}

void begin_taa_history_test(nvrhi::IDevice* device, nvrhi::ITexture* feedback1, nvrhi::ITexture* feedback2)
{
    if (!taa_history_frame())
        return;
    auto& test = taa_history_test();
    test.started = false;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        logger().write("event=taa_history_error stage=context");
        return;
    }
    static const bool selftest = synthetic_snorm_test(context);
    if (!selftest)
    {
        logger().write("event=taa_history_error stage=selftest");
        return;
    }
    test.resources[0] = native(feedback1);
    test.resources[1] = native(feedback2);
    for (unsigned i = 0; i < 2; ++i)
    {
        ComPtr<ID3D11Texture2D> texture;
        const HRESULT hr = test.resources[i] ? test.resources[i].As(&texture) : E_POINTER;
        if (FAILED(hr))
        {
            logger().write("event=taa_history_error stage=resource index=%u hr=0x%08X", i, static_cast<unsigned>(hr));
            return;
        }
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        if (desc.Format != DXGI_FORMAT_R16G16B16A16_SNORM || desc.Width == 0 || desc.Height == 0 ||
            (i == 1 && (desc.Width != test.width || desc.Height != test.height)))
        {
            logger().write("event=taa_history_error stage=description index=%u format=%u size=%ux%u",
                           i, static_cast<unsigned>(desc.Format), desc.Width, desc.Height);
            return;
        }
        test.width = desc.Width; test.height = desc.Height;
        ColorStats stats;
        if (!sample_color(context, texture.Get(), test.width, test.height, 0, 0,
                          i == 0 ? "taa_before_1" : "taa_before_2", stats, &test.before[i]) ||
            stats.nonfinite != 0)
        {
            logger().write("event=taa_history_error stage=before index=%u", i);
            return;
        }
    }
    if (test.resources[0].Get() == test.resources[1].Get())
    {
        logger().write("event=taa_history_error stage=alias");
        return;
    }
    test.started = true;
}

void finish_taa_history_test(nvrhi::IDevice* device)
{
    if (!taa_history_frame())
        return;
    auto& test = taa_history_test();
    if (!test.started)
    {
        logger().write("event=taa_history_error stage=not_started");
        return;
    }
    test.started = false;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    ComPtr<ID3D11ShaderResourceView> inputView;
    ComPtr<ID3D11UnorderedAccessView> outputView;
    context->CSGetShaderResources(2, 1, &inputView);
    context->CSGetUnorderedAccessViews(1, 1, &outputView);
    ComPtr<ID3D11Resource> input, output;
    if (inputView) inputView->GetResource(&input);
    if (outputView) outputView->GetResource(&output);
    const int inputIndex = input.Get() == test.resources[0].Get() ? 0 : input.Get() == test.resources[1].Get() ? 1 : -1;
    const int outputIndex = output.Get() == test.resources[0].Get() ? 0 : output.Get() == test.resources[1].Get() ? 1 : -1;
    if (inputIndex < 0 || outputIndex < 0 || inputIndex == outputIndex)
    {
        logger().write("event=taa_history_error stage=bindings");
        return;
    }
    std::vector<uint8_t> inputPixels, outputPixels;
    ColorStats inputStats, outputStats;
    if (!sample_color(context, input.Get(), test.width, test.height, 0, 0, "taa_input_after", inputStats, &inputPixels) ||
        !sample_color(context, output.Get(), test.width, test.height, 0, 0, "taa_output_after", outputStats, &outputPixels))
    {
        logger().write("event=taa_history_error stage=after");
        return;
    }
    uint64_t changed = 0;
    for (size_t i = 0; i < outputPixels.size(); i += 8)
        if (memcmp(outputPixels.data() + i, test.before[outputIndex].data() + i, 8) != 0)
            ++changed;
    const bool consecutive = test.previousFrame + 1 == logger().frame;
    const bool previousMatches = consecutive && test.previousOutput.Get() == input.Get() && test.previousPixels == inputPixels;
    const bool valid = inputPixels == test.before[inputIndex] && outputStats.nonfinite == 0 &&
        outputStats.nonzero > 0 && changed > 0 && (!consecutive || previousMatches);
    logger().write("event=taa_history_content input=%p output=%p size=%ux%u pixels=%llu output_changed=%llu "
                   "output_nonzero=%llu input_unchanged=%u consecutive=%u previous_exact=%u status=%s",
                   static_cast<void*>(input.Get()), static_cast<void*>(output.Get()), test.width, test.height,
                   static_cast<unsigned long long>(outputStats.count), static_cast<unsigned long long>(changed),
                   static_cast<unsigned long long>(outputStats.nonzero), inputPixels == test.before[inputIndex] ? 1u : 0u,
                   consecutive ? 1u : 0u, previousMatches ? 1u : 0u, valid ? "pass" : "error");
    test.previousFrame = logger().frame;
    test.previousOutput = output;
    test.previousPixels = std::move(outputPixels);
}

namespace
{
    struct TaaInfluenceTest
    {
        ComPtr<ID3D11Resource> resources[3];
        ComPtr<ID3D11Texture2D> backups[3];
        std::vector<uint8_t> original[3];
        unsigned width = 0, height = 0;
        bool feedbackValid = false;
    };

    TaaInfluenceTest& taa_influence_test()
    {
        static TaaInfluenceTest test;
        return test;
    }

    bool taa_influence_frame()
    {
        static const bool enabled = [] {
            wchar_t value[8] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_TAA_INFLUENCE_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
                return false;
            if (size != 1 || value[0] != L'1')
            {
                donut::log::error("Temporal diagnostics: OPTISCALER_DEMO_TAA_INFLUENCE_TEST must be 1");
                return false;
            }
            return true;
        }();
        const auto frame = logger().frame;
        return enabled && (frame == 120 || frame == 121 || frame == 240 || frame == 241);
    }
}

bool begin_taa_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* resolved, bool feedbackValid)
{
    if (!taa_influence_frame())
        return false;
    auto& test = taa_influence_test();
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        logger().write("event=taa_influence_error stage=context");
        return false;
    }
    ComPtr<ID3D11ShaderResourceView> inputView;
    ComPtr<ID3D11UnorderedAccessView> outputViews[2];
    for (auto& resource : test.resources)
        resource.Reset();
    context->CSGetShaderResources(2, 1, &inputView);
    context->CSGetUnorderedAccessViews(0, 1, &outputViews[0]);
    context->CSGetUnorderedAccessViews(1, 1, &outputViews[1]);
    if (inputView) inputView->GetResource(&test.resources[0]);
    if (outputViews[1]) outputViews[1]->GetResource(&test.resources[1]);
    if (outputViews[0]) outputViews[0]->GetResource(&test.resources[2]);
    if (!test.resources[0] || !test.resources[1] || !test.resources[2] ||
        test.resources[0].Get() == test.resources[1].Get() ||
        test.resources[0].Get() == test.resources[2].Get() ||
        test.resources[1].Get() == test.resources[2].Get() ||
        test.resources[2].Get() != native(resolved))
    {
        logger().write("event=taa_influence_error stage=bindings");
        return false;
    }
    ComPtr<ID3D11Device> owner;
    context->GetDevice(&owner);
    for (unsigned i = 0; i < 3; ++i)
    {
        ComPtr<ID3D11Texture2D> texture;
        HRESULT hr = test.resources[i].As(&texture);
        if (FAILED(hr) || !owner)
        {
            logger().write("event=taa_influence_error stage=resource index=%u hr=0x%08X", i, static_cast<unsigned>(hr));
            return false;
        }
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        const DXGI_FORMAT expected = i == 2 ? DXGI_FORMAT_R16G16B16A16_FLOAT : DXGI_FORMAT_R16G16B16A16_SNORM;
        if (desc.Format != expected || desc.Usage != D3D11_USAGE_DEFAULT || desc.MipLevels != 1 ||
            desc.ArraySize != 1 || desc.SampleDesc.Count != 1 || desc.Width == 0 || desc.Height == 0 ||
            (i > 0 && (desc.Width != test.width || desc.Height != test.height)) ||
            (i == 0 && !(desc.BindFlags & D3D11_BIND_UNORDERED_ACCESS)))
        {
            logger().write("event=taa_influence_error stage=description index=%u format=%u size=%ux%u",
                           i, static_cast<unsigned>(desc.Format), desc.Width, desc.Height);
            return false;
        }
        test.width = desc.Width; test.height = desc.Height;
        ColorStats stats;
        if (!sample_color(context, texture.Get(), test.width, test.height, 0, 0, "taa_influence_original", stats, &test.original[i]) ||
            stats.nonfinite != 0 || (i == 0 && stats.nonzero == 0))
        {
            logger().write("event=taa_influence_error stage=original index=%u", i);
            return false;
        }
        desc.BindFlags = 0; desc.MiscFlags = 0;
        test.backups[i].Reset();
        hr = owner->CreateTexture2D(&desc, nullptr, &test.backups[i]);
        if (FAILED(hr))
        {
            logger().write("event=taa_influence_error stage=backup index=%u hr=0x%08X", i, static_cast<unsigned>(hr));
            return false;
        }
        context->CopyResource(test.backups[i].Get(), texture.Get());
    }
    ComPtr<ID3D11UnorderedAccessView> inputUav;
    const HRESULT hr = owner->CreateUnorderedAccessView(test.resources[0].Get(), nullptr, &inputUav);
    if (FAILED(hr))
    {
        logger().write("event=taa_influence_error stage=uav hr=0x%08X", static_cast<unsigned>(hr));
        return false;
    }
    const float black[4] = { 0.f, 0.f, 0.f, 0.f };
    context->ClearUnorderedAccessViewFloat(inputUav.Get(), black);
    ColorStats cleared;
    if (!sample_color(context, test.resources[0].Get(), test.width, test.height, 0, 0, "taa_influence_black", cleared) ||
        cleared.nonzero != 0 || cleared.count != static_cast<uint64_t>(test.width) * test.height)
    {
        context->CopyResource(test.resources[0].Get(), test.backups[0].Get());
        logger().write("event=taa_influence_error stage=black_control");
        return false;
    }
    test.feedbackValid = feedbackValid;
    logger().write("event=taa_influence_begin input=%p feedback_output=%p resolved=%p pixels=%llu black_rgb=0 feedback_valid=%u",
                   static_cast<void*>(test.resources[0].Get()), static_cast<void*>(test.resources[1].Get()),
                   static_cast<void*>(test.resources[2].Get()), static_cast<unsigned long long>(cleared.count),
                   feedbackValid ? 1u : 0u);
    return true;
}

void finish_taa_influence_test(nvrhi::IDevice* device)
{
    auto& test = taa_influence_test();
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    ComPtr<ID3D11ShaderResourceView> inputView;
    ComPtr<ID3D11UnorderedAccessView> outputViews[2];
    context->CSGetShaderResources(2, 1, &inputView);
    context->CSGetUnorderedAccessViews(0, 1, &outputViews[0]);
    context->CSGetUnorderedAccessViews(1, 1, &outputViews[1]);
    ComPtr<ID3D11Resource> bound[3];
    if (inputView) inputView->GetResource(&bound[0]);
    if (outputViews[1]) outputViews[1]->GetResource(&bound[1]);
    if (outputViews[0]) outputViews[0]->GetResource(&bound[2]);
    const bool bindingsValid = bound[0].Get() == test.resources[0].Get() &&
        bound[1].Get() == test.resources[1].Get() && bound[2].Get() == test.resources[2].Get();
    std::vector<uint8_t> altered;
    ColorStats stats;
    const bool read = sample_color(context, test.resources[2].Get(), test.width, test.height, 0, 0,
                                   "taa_influence_altered", stats, &altered);
    uint64_t changed = 0;
    if (read && altered.size() == test.original[2].size())
        for (size_t i = 0; i < altered.size(); i += 8)
            if (memcmp(altered.data() + i, test.original[2].data() + i, 6) != 0)
                ++changed;
    for (unsigned i = 0; i < 3; ++i)
        context->CopyResource(test.resources[i].Get(), test.backups[i].Get());
    bool restored = true;
    for (unsigned i = 0; i < 3; ++i)
    {
        std::vector<uint8_t> pixels;
        ColorStats restoredStats;
        if (!sample_color(context, test.resources[i].Get(), test.width, test.height, 0, 0,
                          "taa_influence_restored", restoredStats, &pixels) || pixels != test.original[i])
            restored = false;
    }
    const uint64_t total = static_cast<uint64_t>(test.width) * test.height;
    const bool valid = bindingsValid && read && altered.size() == test.original[2].size() && stats.nonfinite == 0 && restored &&
        (test.feedbackValid ? changed * 100 >= total : changed == 0);
    logger().write("event=taa_influence_result input=%p feedback_output=%p resolved=%p size=%ux%u pixels=%llu "
                   "feedback_valid=%u changed_rgb=%llu restored=%u bindings=%u status=%s",
                   static_cast<void*>(test.resources[0].Get()), static_cast<void*>(test.resources[1].Get()),
                   static_cast<void*>(test.resources[2].Get()), test.width, test.height,
                   static_cast<unsigned long long>(total), test.feedbackValid ? 1u : 0u,
                   static_cast<unsigned long long>(changed), restored ? 1u : 0u, bindingsValid ? 1u : 0u,
                   valid ? "pass" : "error");
}

void log_dlss_eval_contract(const DlssEvalContract& contract, const donut::engine::IView* view)
{
    auto& log = logger();
    if (!log.sampled)
        return;
    // Row-vector convention (point * matrix), as log_jitter_projection uses it. For a perspective matrix
    // ndc_z = (z * m22 + m32) / (z * m23 + m33); the planes below are where ndc_z reaches 0 and 1.
    float m00 = 0.f, m11 = 0.f, m22 = 0.f, m23 = 0.f, m32 = 0.f, m33 = 0.f;
    bool viewValid = view != nullptr;
    if (viewValid)
    {
        const auto projection = view->GetProjectionMatrix(false);
        m00 = projection[0][0]; m11 = projection[1][1]; m22 = projection[2][2];
        m23 = projection[2][3]; m32 = projection[3][2]; m33 = projection[3][3];
    }
    const bool perspective = viewValid && std::abs(m23 - 1.f) < 1e-6f && std::abs(m33) < 1e-6f &&
                             std::isfinite(m00) && std::isfinite(m11) && m00 > 0.f && m11 > 0.f;
    const float radiansToDegrees = 57.29577951308232f;
    const float fovY = perspective ? 2.f * std::atan(1.f / m11) * radiansToDegrees : 0.f;
    const float fovX = perspective ? 2.f * std::atan(1.f / m00) * radiansToDegrees : 0.f;
    const float aspect = perspective ? m11 / m00 : 0.f;
    // z where ndc_z == 0 and == 1; INFINITY when the matrix has no finite plane there (infinite or reversed-Z far plane).
    const float planeNdc0 = (perspective && m22 != 0.f) ? -m32 / m22 : INFINITY;
    const float planeNdc1 = (perspective && (1.f - m22) != 0.f) ? m32 / (1.f - m22) : INFINITY;
    const bool scalarsFinite = std::isfinite(contract.preExposure) && std::isfinite(contract.exposureScale) &&
                               std::isfinite(contract.frameTimeDeltaMs) && std::isfinite(contract.jitter[0]) &&
                               std::isfinite(contract.jitter[1]) && std::isfinite(contract.motionScale[0]) &&
                               std::isfinite(contract.motionScale[1]);
    const bool valid = perspective && scalarsFinite && fovY > 1.f && fovY < 179.f && fovX > 1.f && fovX < 179.f &&
                       contract.renderWidth > 0 && contract.renderHeight > 0;
    log.write("event=ngx_dx11_eval_contract render=%ux%u color_base=%u,%u depth_base=%u,%u mv_base=%u,%u "
              "translucency_base=%u,%u bias_color_base=%u,%u output_base=%u,%u jitter=%.6f,%.6f motion_scale=%.6f,%.6f "
              "reset=%d pre_exposure=%.6f exposure_scale=%.6f frame_time_delta_ms=%.6f indicator_invert=%d,%d "
              "tonemapper=%d transparency_mask=%p reactive_mask=%p particle_mask=%p animated_texture_mask=%p "
              "motion_vectors_3d=%p depth_high_res=%p position_view_space=%p hit_distance=%p mv_reflections=%p "
              "proj_m00=%.6f proj_m11=%.6f proj_m22=%.8f proj_m23=%.6f proj_m32=%.8f proj_m33=%.6f "
              "projection=%s fov_y_deg=%.4f fov_x_deg=%.4f aspect=%.6f plane_ndc0=%.6f plane_ndc1=%.6f status=%s",
              contract.renderWidth, contract.renderHeight, contract.colorBase[0], contract.colorBase[1],
              contract.depthBase[0], contract.depthBase[1], contract.motionBase[0], contract.motionBase[1],
              contract.translucencyBase[0], contract.translucencyBase[1], contract.biasColorBase[0], contract.biasColorBase[1],
              contract.outputBase[0], contract.outputBase[1], contract.jitter[0], contract.jitter[1],
              contract.motionScale[0], contract.motionScale[1], contract.reset, contract.preExposure, contract.exposureScale,
              contract.frameTimeDeltaMs, contract.indicatorInvertX, contract.indicatorInvertY, contract.toneMapperType,
              contract.transparencyMask, contract.biasCurrentColorMask, contract.particleMask, contract.animatedTextureMask,
              contract.motionVectors3D, contract.depthHighRes, contract.positionViewSpace, contract.rayTracingHitDistance,
              contract.motionVectorsReflections, m00, m11, m22, m23, m32, m33, perspective ? "perspective" : "other",
              fovY, fovX, aspect, planeNdc0, planeNdc1, valid ? "pass" : "error");
}

namespace
{
    // Motion-vector sanity classification (idea from GITC-Uplift's motion pass: non-finite -> no motion, clamp at
    // +/-2 canvases; here the same limits are only counted, never applied). Original code.
    struct MvSanityCounts
    {
        uint64_t pixels = 0, nonfinite = 0, outOfRange = 0;
        float maxAbs = 0.f;
    };

    // xy holds interleaved (x, y) raw vectors. A vector is non-finite when either raw component is; otherwise it is scaled
    // (DLSS MV scale) and counted out of range when a scaled component exceeds twice the render size in pixels.
    void classify_motion(const float* xy, size_t pixels, float scaleX, float scaleY, float renderWidth, float renderHeight,
                         MvSanityCounts& counts)
    {
        const float limitX = 2.f * renderWidth, limitY = 2.f * renderHeight;
        for (size_t i = 0; i < pixels; ++i)
        {
            const float x = xy[2 * i], y = xy[2 * i + 1];
            ++counts.pixels;
            if (!std::isfinite(x) || !std::isfinite(y))
            {
                ++counts.nonfinite;
                continue;
            }
            const float sx = x * scaleX, sy = y * scaleY;
            const float magnitude = (std::max)(std::abs(sx), std::abs(sy));
            if (!std::isfinite(magnitude))
            {
                ++counts.outOfRange;
                continue;
            }
            counts.maxAbs = (std::max)(counts.maxAbs, magnitude);
            if (std::abs(sx) > limitX || std::abs(sy) > limitY)
                ++counts.outOfRange;
        }
    }

    void log_mv_sanity_selftest_once()
    {
        static bool done = false;
        if (done)
            return;
        done = true;
        const float nan = std::numeric_limits<float>::quiet_NaN();
        const float inf = std::numeric_limits<float>::infinity();
        // 9 pixels: 3 non-finite (NaN, +Inf, -Inf), 2 out of range (65504, -5000 > 2*1920), 4 normal (3840 is exactly the limit).
        const float values[] = { 1.f, -2.f, 0.f, 0.f, nan, 0.f, 0.f, inf, -inf, 5.f, 65504.f, 0.f, -5000.f, 3.f, 3840.f, 0.f, 100.f, -100.f };
        MvSanityCounts counts;
        classify_motion(values, 9, 1.f, 1.f, 1920.f, 1080.f, counts);
        // Scale case: 2000 * 2 = 4000 > 3840 -> out of range only because the scale is applied.
        const float scaled[] = { 2000.f, 0.f };
        MvSanityCounts scaledCounts;
        classify_motion(scaled, 1, 2.f, 1.f, 1920.f, 1080.f, scaledCounts);
        const bool pass = counts.pixels == 9 && counts.nonfinite == 3 && counts.outOfRange == 2 && counts.maxAbs == 65504.f &&
                          scaledCounts.nonfinite == 0 && scaledCounts.outOfRange == 1;
        logger().write("event=mv_sanity_selftest pixels=9 nonfinite=%llu expected_nonfinite=3 out_of_range=%llu "
                       "expected_out_of_range=2 scaled_out_of_range=%llu expected_scaled_out_of_range=1 status=%s",
                       static_cast<unsigned long long>(counts.nonfinite), static_cast<unsigned long long>(counts.outOfRange),
                       static_cast<unsigned long long>(scaledCounts.outOfRange), pass ? "pass" : "error");
    }

    bool same_float(double a, float b)
    {
        const float fa = static_cast<float>(a);
        return fa == b || (std::isnan(fa) && std::isnan(b));
    }
}

void log_ngx_param_readback(const NVSDK_NGX_Parameter* params, const DlssEvalContract& contract, ID3D11Resource* color,
                            ID3D11Resource* output, ID3D11Resource* depth, ID3D11Resource* motion)
{
    auto& log = logger();
    if (!log.sampled)
        return;
    using namespace ngx_param_reader;
    // Model of what NGX_D3D11_EVALUATE_DLSS_EXT stores (nvsdk_ngx_helpers_d3d.h): MV scale, pre-exposure and exposure
    // scale are substituted by 1.0 when the eval param is 0; everything else is stored verbatim.
    const float expectedMvX = contract.motionScale[0] == 0.f ? 1.f : contract.motionScale[0];
    const float expectedMvY = contract.motionScale[1] == 0.f ? 1.f : contract.motionScale[1];
    const float expectedPre = contract.preExposure == 0.f ? 1.f : contract.preExposure;
    const float expectedScale = contract.exposureScale == 0.f ? 1.f : contract.exposureScale;
    unsigned mismatches = 0;
    std::string keys;
    auto note = [&](const char* name) { ++mismatches; if (!keys.empty()) keys += ','; keys += name; };
    auto check_float = [&](const char* name, const char* key, float expected) {
        const FloatRead r = read_float(params, key);
        if (!r.found || !same_float(r.value, expected))
            note(name);
        return r;
    };
    auto check_uint = [&](const char* name, const char* key, unsigned long long expected) {
        const UIntRead r = read_uint(params, key);
        if (!r.found || r.value != expected)
            note(name);
        return r;
    };
    auto check_resource = [&](const char* name, const char* key, ID3D11Resource* expected) {
        const ResourceRead r = read_resource(params, key);
        if (!r.found || r.value != static_cast<void*>(expected))
            note(name);
        return r;
    };
    const FloatRead jx = check_float("jitter_x", NVSDK_NGX_Parameter_Jitter_Offset_X, contract.jitter[0]);
    const FloatRead jy = check_float("jitter_y", NVSDK_NGX_Parameter_Jitter_Offset_Y, contract.jitter[1]);
    const FloatRead mx = check_float("mv_scale_x", NVSDK_NGX_Parameter_MV_Scale_X, expectedMvX);
    const FloatRead my = check_float("mv_scale_y", NVSDK_NGX_Parameter_MV_Scale_Y, expectedMvY);
    const UIntRead reset = check_uint("reset", NVSDK_NGX_Parameter_Reset,
                                      static_cast<unsigned long long>(static_cast<long long>(contract.reset)));
    const FloatRead pre = check_float("pre_exposure", NVSDK_NGX_Parameter_DLSS_Pre_Exposure, expectedPre);
    const FloatRead scale = check_float("exposure_scale", NVSDK_NGX_Parameter_DLSS_Exposure_Scale, expectedScale);
    const UIntRead rw = check_uint("render_width", NVSDK_NGX_Parameter_DLSS_Render_Subrect_Dimensions_Width, contract.renderWidth);
    const UIntRead rh = check_uint("render_height", NVSDK_NGX_Parameter_DLSS_Render_Subrect_Dimensions_Height, contract.renderHeight);
    const ResourceRead rc = check_resource("color", NVSDK_NGX_Parameter_Color, color);
    const ResourceRead ro = check_resource("output", NVSDK_NGX_Parameter_Output, output);
    const ResourceRead rd = check_resource("depth", NVSDK_NGX_Parameter_Depth, depth);
    const ResourceRead rm = check_resource("motion", NVSDK_NGX_Parameter_MotionVectors, motion);
    // Negative control: a key nobody ever Set must read as not found through every reader.
    const char* neverSet = "Optiscaler.Demo.NeverSet.Key";
    const UIntRead cu = read_uint(params, neverSet);
    const FloatRead cf = read_float(params, neverSet);
    const ResourceRead cr = read_resource(params, neverSet);
    const bool controlOk = !cu.found && !cf.found && !cr.found;
    const char* control = controlOk ? "not_found" : (cu.found ? "found_uint" : (cf.found ? "found_float" : "found_resource"));
    const bool pass = mismatches == 0 && controlOk;
    log.write("event=ngx_param_readback jitter=%.6f,%.6f jitter_type=%s,%s mv_scale=%.6f,%.6f mv_scale_type=%s,%s "
              "expected_mv_scale=%.6f,%.6f reset=%d reset_type=%s pre_exposure=%.6f pre_exposure_type=%s expected_pre_exposure=%.6f "
              "exposure_scale=%.6f exposure_scale_type=%s expected_exposure_scale=%.6f render=%llux%llu render_type=%s,%s "
              "color=%p output=%p depth=%p motion=%p resource_type=%s,%s,%s,%s mismatches=%u mismatch_keys=%s "
              "missing_key_control=%s status=%s",
              jx.value, jy.value, type_name(jx.type), type_name(jy.type), mx.value, my.value, type_name(mx.type),
              type_name(my.type), expectedMvX, expectedMvY, static_cast<int>(static_cast<long long>(reset.value)),
              type_name(reset.type), pre.value, type_name(pre.type), expectedPre, scale.value, type_name(scale.type),
              expectedScale, rw.value, rh.value, type_name(rw.type), type_name(rh.type), rc.value, ro.value, rd.value,
              rm.value, type_name(rc.type), type_name(ro.type), type_name(rd.type), type_name(rm.type), mismatches,
              keys.empty() ? "none" : keys.c_str(), control, pass ? "pass" : "error");
}

static void log_mv_sanity_impl(ID3D11DeviceContext* context, ID3D11Resource* motion, unsigned width, unsigned height,
                               unsigned offsetX, unsigned offsetY, float motionScaleX, float motionScaleY, const char* stageLabel)
{
    auto& log = logger();
    if (!log.sampled)
        return;
    log_mv_sanity_selftest_once();
    // The helper stores 1.0 for a 0 MV scale, so that is the scale DLSS actually applies.
    const float scaleX = motionScaleX == 0.f ? 1.f : motionScaleX;
    const float scaleY = motionScaleY == 0.f ? 1.f : motionScaleY;
    auto fail = [&](const char* stage, unsigned format, unsigned hr) {
        log.write("event=mv_sanity render=%ux%u offset=%u,%u format=%u stage=%s hr=0x%08X status=error",
                  width, height, offsetX, offsetY, format, stage, hr);
    };
    ComPtr<ID3D11Texture2D> texture;
    HRESULT hr = motion ? motion->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
    if (FAILED(hr) || !context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        fail("resource_or_context", 0, static_cast<unsigned>(hr));
        return;
    }
    D3D11_TEXTURE2D_DESC desc {};
    texture->GetDesc(&desc);
    if (desc.Format != DXGI_FORMAT_R16G16_FLOAT || desc.SampleDesc.Count != 1 || desc.ArraySize != 1 || desc.MipLevels != 1 ||
        width == 0 || height == 0 || offsetX > desc.Width || width > desc.Width - offsetX ||
        offsetY > desc.Height || height > desc.Height - offsetY)
    {
        fail("unsupported_desc", static_cast<unsigned>(desc.Format), 0);
        return;
    }
    ComPtr<ID3D11Device> device;
    context->GetDevice(&device);
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0;
    ComPtr<ID3D11Texture2D> staging;
    hr = device->CreateTexture2D(&desc, nullptr, &staging);
    if (FAILED(hr))
    {
        fail("create_staging", static_cast<unsigned>(desc.Format), static_cast<unsigned>(hr));
        return;
    }
    context->CopyResource(staging.Get(), texture.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr))
    {
        fail("map", static_cast<unsigned>(desc.Format), static_cast<unsigned>(hr));
        return;
    }
    std::vector<float> xy(static_cast<size_t>(width) * height * 2);
    for (unsigned y = 0; y < height; ++y)
    {
        const auto* row = static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(y + offsetY) * mapped.RowPitch + offsetX * 4;
        for (unsigned x = 0; x < width; ++x)
        {
            uint32_t bits;
            memcpy(&bits, row + x * 4, sizeof(bits));
            xy[(static_cast<size_t>(y) * width + x) * 2] = half_to_float(static_cast<uint16_t>(bits));
            xy[(static_cast<size_t>(y) * width + x) * 2 + 1] = half_to_float(static_cast<uint16_t>(bits >> 16));
        }
    }
    context->Unmap(staging.Get(), 0);
    MvSanityCounts counts;
    classify_motion(xy.data(), static_cast<size_t>(width) * height, scaleX, scaleY, static_cast<float>(width),
                    static_cast<float>(height), counts);
    if (stageLabel)
    {
        log.write("event=mv_sanity stage=%s render=%ux%u offset=%u,%u format=%u pixels=%llu scale=%.6f,%.6f nonfinite=%llu "
                  "out_of_range=%llu max_abs=%.6f limit=%.1f,%.1f status=%s", stageLabel, width, height, offsetX, offsetY,
                  static_cast<unsigned>(desc.Format), static_cast<unsigned long long>(counts.pixels), scaleX, scaleY,
                  static_cast<unsigned long long>(counts.nonfinite), static_cast<unsigned long long>(counts.outOfRange),
                  counts.maxAbs, 2.f * width, 2.f * height, counts.nonfinite == 0 && counts.outOfRange == 0 ? "pass" : "error");
        return;
    }
    log.write("event=mv_sanity render=%ux%u offset=%u,%u format=%u pixels=%llu scale=%.6f,%.6f nonfinite=%llu "
              "out_of_range=%llu max_abs=%.6f limit=%.1f,%.1f status=%s", width, height, offsetX, offsetY,
              static_cast<unsigned>(desc.Format), static_cast<unsigned long long>(counts.pixels), scaleX, scaleY,
              static_cast<unsigned long long>(counts.nonfinite), static_cast<unsigned long long>(counts.outOfRange),
              counts.maxAbs, 2.f * width, 2.f * height, counts.nonfinite == 0 && counts.outOfRange == 0 ? "pass" : "error");
}

void log_mv_sanity(ID3D11DeviceContext* context, ID3D11Resource* motion, unsigned width, unsigned height,
                   unsigned offsetX, unsigned offsetY, float motionScaleX, float motionScaleY)
{
    log_mv_sanity_impl(context, motion, width, height, offsetX, offsetY, motionScaleX, motionScaleY, nullptr);
}

void log_mv_sanity_stage(nvrhi::IDevice* device, nvrhi::ITexture* motion, unsigned width, unsigned height,
                         unsigned offsetX, unsigned offsetY, const char* stage)
{
    if (!logger().sampled)
        return;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    log_mv_sanity_impl(context, native(motion), width, height, offsetX, offsetY, 1.f, 1.f, stage);
}

void track_dlss_jitter(unsigned width, unsigned height, float jitterX, float jitterY, bool reset)
{
    // Idea from GITC-Uplift's MotionJitterTracker: the jitter step between consecutive evaluates, in render-size units.
    // State advances on every evaluate; only the logging is limited to sampled frames.
    static bool havePrevious = false;
    static float previousX = 0.f, previousY = 0.f;
    static unsigned previousWidth = 0, previousHeight = 0;
    const char* reason = "ok";
    if (!havePrevious)
        reason = "first";
    else if (previousWidth != width || previousHeight != height)
        reason = "size_change";
    else if (reset)
        reason = "reset";
    const bool valid = reason[0] == 'o' && width != 0 && height != 0;
    const float deltaX = valid ? (jitterX - previousX) / static_cast<float>(width) : 0.f;
    const float deltaY = valid ? (jitterY - previousY) / static_cast<float>(height) : 0.f;
    auto& log = logger();
    if (log.sampled)
        log.write("event=jitter_delta jitter=%.6f,%.6f prev_jitter=%.6f,%.6f render=%ux%u delta_norm=%.8f,%.8f valid=%u reason=%s",
                  jitterX, jitterY, havePrevious ? previousX : 0.f, havePrevious ? previousY : 0.f, width, height,
                  deltaX, deltaY, valid ? 1u : 0u, reason);
    havePrevious = true;
    previousX = jitterX; previousY = jitterY;
    previousWidth = width; previousHeight = height;
}

void log_dlss_inputs(ID3D11DeviceContext* context, ID3D11Resource* color, ID3D11Resource* output, ID3D11Resource* depth,
                     ID3D11Resource* motion, ID3D11Resource* exposure, unsigned width, unsigned height,
                     unsigned offsetX, unsigned offsetY, float jitterX, float jitterY,
                     float motionScaleX, float motionScaleY, bool reset)
{
    auto& log = logger();
    if (!log.sampled)
        return;
    log.write("event=ngx_dx11_evaluate_inputs color=%p output=%p depth=%p motion=%p exposure=%p "
                  "render=%ux%u offset=%u,%u jitter=%.6f,%.6f motion_scale=%.6f,%.6f reset=%u",
                  static_cast<void*>(color), static_cast<void*>(output), static_cast<void*>(depth),
                  static_cast<void*>(motion), static_cast<void*>(exposure), width, height, offsetX, offsetY,
                  jitterX, jitterY, motionScaleX, motionScaleY, reset ? 1u : 0u);
    if (!std::isfinite(jitterX) || !std::isfinite(jitterY) ||
        !std::isfinite(motionScaleX) || !std::isfinite(motionScaleY))
        log.write("event=temporal_parameter_error path=dlss error=non_finite_jitter_or_motion_scale");
    log_contract_selftest();
    log_resource_contract(context, "dlss", "color", color, true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "dlss", "depth", depth, true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "dlss", "motion", motion, true, true, width, height, offsetX, offsetY);
    log_resource_contract(context, "dlss", "output", output, true, false, width, height, offsetX, offsetY);
    log_resource_contract(context, "dlss", "exposure", exposure, false, false, width, height, offsetX, offsetY);
    if (readback_enabled())
    {
        static bool tested[2] = {};
        static bool passed[2] = {};
        static unsigned captures = 0;
        ComPtr<ID3D11Texture2D> inputTexture;
        const HRESULT query = color ? color->QueryInterface(IID_PPV_ARGS(&inputTexture)) : E_POINTER;
        D3D11_TEXTURE2D_DESC inputDesc {};
        if (SUCCEEDED(query))
            inputTexture->GetDesc(&inputDesc);
        const bool supported = SUCCEEDED(query) && (inputDesc.Format == DXGI_FORMAT_R8G8B8A8_UNORM ||
            inputDesc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT);
        const unsigned testIndex = inputDesc.Format == DXGI_FORMAT_R8G8B8A8_UNORM ? 1u : 0u;
        if (supported && !tested[testIndex] && context && context->GetType() == D3D11_DEVICE_CONTEXT_IMMEDIATE)
        {
            tested[testIndex] = true;
            passed[testIndex] = synthetic_color_test(context, inputDesc.Format);
        }
        if (!supported || !passed[testIndex])
            log.write("event=color_readback_error label=dlss_color stage=selftest_or_context format=%u hr=0x%08X",
                      static_cast<unsigned>(inputDesc.Format), static_cast<unsigned>(query));
        else if (captures < 8)
        {
            ColorStats stats;
            if (sample_color(context, color, width, height, offsetX, offsetY, "dlss_color", stats))
                ++captures;
        }
        if (exposure)
        {
            static bool exposureTested = false;
            static bool exposurePassed = false;
            static unsigned exposureCaptures = 0;
            if (!exposureTested && context && context->GetType() == D3D11_DEVICE_CONTEXT_IMMEDIATE)
            {
                exposureTested = true;
                exposurePassed = synthetic_exposure_test(context);
            }
            if (!exposurePassed)
                log.write("event=exposure_readback_error label=dlss_exposure stage=selftest_or_context");
            else if (exposureCaptures < 8)
            {
                float value = 0.f;
                if (sample_exposure(context, exposure, "dlss_exposure", value))
                    ++exposureCaptures;
            }
        }
    }
}

bool output_test_enabled()
{
    static const bool result = [] {
        wchar_t value[8] = {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_OUTPUT_TEST", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
            return false;
        if (size != 1 || value[0] != L'1')
        {
            donut::log::error("Temporal diagnostics: OPTISCALER_DEMO_OUTPUT_TEST must be 1");
            return false;
        }
        return true;
    }();
    return result;
}

bool prepare_dlss_output_test(ID3D11DeviceContext* context, ID3D11Resource* output)
{
    auto& log = logger();
    static unsigned captures = 0;
    if (!log.sampled || !output_test_enabled() || captures >= 8)
        return false;
    ++captures;
    ComPtr<ID3D11Texture2D> texture;
    const HRESULT query = output ? output->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
    if (FAILED(query) || !context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=output_test_error stage=resource_or_context hr=0x%08X", static_cast<unsigned>(query));
        return false;
    }
    D3D11_TEXTURE2D_DESC desc {};
    texture->GetDesc(&desc);
    ComPtr<ID3D11Device> device, owner;
    context->GetDevice(&device);
    texture->GetDevice(&owner);
    if (!device || owner.Get() != device.Get() ||
        (desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT && desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM) ||
        desc.MipLevels != 1 || desc.ArraySize != 1 || desc.SampleDesc.Count != 1 ||
        !(desc.BindFlags & D3D11_BIND_UNORDERED_ACCESS))
    {
        log.write("event=output_test_error stage=unsupported_desc format=%u size=%ux%u bind=0x%X",
                  static_cast<unsigned>(desc.Format), desc.Width, desc.Height, desc.BindFlags);
        return false;
    }
    ComPtr<ID3D11UnorderedAccessView> uav;
    const HRESULT hr = device->CreateUnorderedAccessView(texture.Get(), nullptr, &uav);
    if (FAILED(hr))
    {
        log.write("event=output_test_error stage=create_uav hr=0x%08X", static_cast<unsigned>(hr));
        return false;
    }
    float sentinel[4] = { -32.f, -32.f, -32.f, -32.f };
    if (desc.Format == DXGI_FORMAT_R8G8B8A8_UNORM)
        for (unsigned c = 0; c < 4; ++c)
            sentinel[c] = static_cast<float>(ldrSentinel[c]) / 255.f;
    context->ClearUnorderedAccessViewFloat(uav.Get(), sentinel);
    ColorStats before;
    if (!sample_color(context, output, desc.Width, desc.Height, 0, 0, "output_sentinel", before) ||
        before.sentinel != before.count || before.count != static_cast<uint64_t>(desc.Width) * desc.Height)
    {
        log.write("event=output_test_error stage=sentinel_control pixels=%llu sentinel=%llu",
                  static_cast<unsigned long long>(before.count), static_cast<unsigned long long>(before.sentinel));
        return false;
    }
    log.write("event=output_test_control resource=%p pixels=%llu sentinel=%llu",
              static_cast<void*>(output), static_cast<unsigned long long>(before.count),
              static_cast<unsigned long long>(before.sentinel));
    return true;
}

void verify_dlss_output_test(ID3D11DeviceContext* context, ID3D11Resource* output, bool evaluationSucceeded)
{
    auto& log = logger();
    ComPtr<ID3D11Texture2D> texture;
    const HRESULT hr = output ? output->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
    if (FAILED(hr) || !evaluationSucceeded)
    {
        log.write("event=output_test_error stage=evaluate_or_resource hr=0x%08X success=%u",
                  static_cast<unsigned>(hr), evaluationSucceeded ? 1u : 0u);
        return;
    }
    D3D11_TEXTURE2D_DESC desc {};
    texture->GetDesc(&desc);
    ColorStats after;
    if (!sample_color(context, output, desc.Width, desc.Height, 0, 0, "dlss_output", after))
    {
        log.write("event=output_test_error stage=readback");
        return;
    }
    const bool valid = after.count == static_cast<uint64_t>(desc.Width) * desc.Height &&
        after.nonfinite == 0 && after.nonzero != 0 && after.sentinel == 0 &&
        (desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM || after.sentinelRgb <= after.count / 1000);
    log.write("event=output_test_result resource=%p size=%ux%u pixels=%llu sentinel=%llu nonfinite=%llu nonzero=%llu status=%s sentinel_rgb=%llu",
              static_cast<void*>(output), desc.Width, desc.Height, static_cast<unsigned long long>(after.count),
              static_cast<unsigned long long>(after.sentinel), static_cast<unsigned long long>(after.nonfinite),
              static_cast<unsigned long long>(after.nonzero), valid ? "pass" : "error",
              static_cast<unsigned long long>(after.sentinelRgb));
}

void verify_dlss_consumer(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target)
{
    auto& log = logger();
    static const int resizeBindingSetting = [] {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_RESIZE_BINDING_TEST", value, 8);
        if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
            return 0;
        if (size == 1 && value[0] == L'1')
            return 1;
        logger().write("event=output_test_error stage=resize_binding_config error=expected_1");
        return -1;
    }();
    const bool outputTest = output_test_enabled();
    if (!log.sampled || (!outputTest && resizeBindingSetting != 1))
        return;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=output_test_error stage=consumer_context");
        return;
    }
    ComPtr<ID3D11ShaderResourceView> sourceView;
    ComPtr<ID3D11RenderTargetView> targetView;
    context->PSGetShaderResources(0, 1, &sourceView);
    context->OMGetRenderTargets(1, &targetView, nullptr);
    ComPtr<ID3D11Resource> boundSource, boundTarget;
    if (sourceView) sourceView->GetResource(&boundSource);
    if (targetView) targetView->GetResource(&boundTarget);
    const bool valid = native(source) && native(target) &&
        boundSource.Get() == native(source) && boundTarget.Get() == native(target);
    log.write("event=%s source=%p ps_t0=%p target=%p om_rtv0=%p status=%s",
              outputTest ? "output_test_consumer" : "resize_backbuffer_consumer",
              static_cast<void*>(native(source)), static_cast<void*>(boundSource.Get()),
              static_cast<void*>(native(target)), static_cast<void*>(boundTarget.Get()), valid ? "pass" : "error");
    if (!valid)
        log.write("event=output_test_error stage=consumer_binding");
}

namespace
{
    struct InfluenceTest
    {
        ComPtr<ID3D11Texture2D> original;
        std::vector<uint8_t> before, black;
        unsigned width = 0, height = 0;
        bool blackRead = false;
    };

    InfluenceTest& influence_test()
    {
        static InfluenceTest test;
        return test;
    }

    bool influence_enabled()
    {
        static const bool result = [] {
            wchar_t value[8] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_INFLUENCE_TEST", value, 8);
            if (size == 0 && GetLastError() == ERROR_ENVVAR_NOT_FOUND)
                return false;
            if (size != 1 || value[0] != L'1')
            {
                donut::log::error("Temporal diagnostics: OPTISCALER_DEMO_INFLUENCE_TEST must be 1");
                return false;
            }
            return true;
        }();
        return result;
    }

    bool read_ldr(ID3D11DeviceContext* context, ID3D11Resource* resource, std::vector<uint8_t>& pixels,
                  unsigned& width, unsigned& height)
    {
        ComPtr<ID3D11Texture2D> texture;
        HRESULT hr = resource ? resource->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
        if (FAILED(hr) || !context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
        {
            logger().write("event=influence_error stage=ldr_resource hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        ComPtr<ID3D11Device> device, owner;
        context->GetDevice(&device);
        texture->GetDevice(&owner);
        if (!device || owner.Get() != device.Get() || desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM ||
            desc.MipLevels != 1 || desc.ArraySize != 1 || desc.SampleDesc.Count != 1)
        {
            logger().write("event=influence_error stage=ldr_desc format=%u size=%ux%u", static_cast<unsigned>(desc.Format), desc.Width, desc.Height);
            return false;
        }
        width = desc.Width; height = desc.Height;
        desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; desc.MiscFlags = 0;
        ComPtr<ID3D11Texture2D> staging;
        hr = device->CreateTexture2D(&desc, nullptr, &staging);
        if (FAILED(hr))
        {
            logger().write("event=influence_error stage=ldr_staging hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        context->CopyResource(staging.Get(), texture.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        hr = context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped);
        if (FAILED(hr))
        {
            logger().write("event=influence_error stage=ldr_map hr=0x%08X", static_cast<unsigned>(hr));
            return false;
        }
        pixels.resize(static_cast<size_t>(width) * height * 4);
        for (unsigned y = 0; y < height; ++y)
            memcpy(pixels.data() + static_cast<size_t>(y) * width * 4,
                   static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch,
                   static_cast<size_t>(width) * 4);
        context->Unmap(staging.Get(), 0);
        return true;
    }
}

bool begin_output_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target)
{
    auto& log = logger();
    if (!influence_enabled() || log.frame != 120)
        return false;
    auto& test = influence_test();
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!read_ldr(context, native(target), test.before, test.width, test.height))
        return false;
    ComPtr<ID3D11Texture2D> texture;
    HRESULT hr = native(source) ? native(source)->QueryInterface(IID_PPV_ARGS(&texture)) : E_POINTER;
    if (FAILED(hr) || !context)
    {
        log.write("event=influence_error stage=source hr=0x%08X", static_cast<unsigned>(hr));
        return false;
    }
    D3D11_TEXTURE2D_DESC desc {};
    texture->GetDesc(&desc);
    ComPtr<ID3D11Device> owner, contextDevice;
    texture->GetDevice(&owner); context->GetDevice(&contextDevice);
    if (!owner || owner.Get() != contextDevice.Get() ||
        (desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT && desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM) ||
        desc.MipLevels != 1 || desc.ArraySize != 1 || desc.SampleDesc.Count != 1 ||
        !(desc.BindFlags & D3D11_BIND_UNORDERED_ACCESS))
    {
        log.write("event=influence_error stage=source_desc format=%u bind=0x%X", static_cast<unsigned>(desc.Format), desc.BindFlags);
        return false;
    }
    ComPtr<ID3D11UnorderedAccessView> uav;
    hr = owner->CreateUnorderedAccessView(texture.Get(), nullptr, &uav);
    if (FAILED(hr))
    {
        log.write("event=influence_error stage=uav hr=0x%08X", static_cast<unsigned>(hr));
        return false;
    }
    desc.BindFlags = 0; desc.MiscFlags = 0;
    hr = owner->CreateTexture2D(&desc, nullptr, &test.original);
    if (FAILED(hr))
    {
        log.write("event=influence_error stage=backup hr=0x%08X", static_cast<unsigned>(hr));
        return false;
    }
    context->CopyResource(test.original.Get(), texture.Get());
    const float black[4] = { 0.f, 0.f, 0.f, 0.f };
    context->ClearUnorderedAccessViewFloat(uav.Get(), black);
    ColorStats cleared;
    if (!sample_color(context, texture.Get(), desc.Width, desc.Height, 0, 0, "influence_black", cleared) ||
        cleared.nonzero != 0 || cleared.nonfinite != 0 ||
        cleared.count != static_cast<uint64_t>(desc.Width) * desc.Height)
    {
        context->CopyResource(texture.Get(), test.original.Get());
        test.original.Reset();
        log.write("event=influence_error stage=black_control");
        return false;
    }
    log.write("event=influence_begin source=%p target=%p pixels=%llu black_rgb=%llu",
              static_cast<void*>(texture.Get()), static_cast<void*>(native(target)),
              static_cast<unsigned long long>(cleared.count), static_cast<unsigned long long>(cleared.nonzero));
    return true;
}

void restore_output_influence_source(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* target)
{
    auto& test = influence_test();
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    unsigned width = 0, height = 0;
    test.blackRead = read_ldr(context, native(target), test.black, width, height) &&
        width == test.width && height == test.height;
    if (!test.blackRead)
        logger().write("event=influence_error stage=black_target");
    context->CopyResource(native(source), test.original.Get());
    test.original.Reset();
}

void finish_output_influence_test(nvrhi::IDevice* device, nvrhi::ITexture* target)
{
    auto& test = influence_test();
    auto& log = logger();
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    std::vector<uint8_t> restored;
    unsigned width = 0, height = 0;
    if (!test.blackRead || !read_ldr(context, native(target), restored, width, height) ||
        width != test.width || height != test.height || restored.size() != test.before.size() ||
        test.black.size() != test.before.size())
    {
        log.write("event=influence_error stage=restored_target");
        return;
    }
    uint64_t changed = 0, restorationMismatch = 0;
    for (size_t i = 0; i < restored.size(); i += 4)
    {
        if (test.before[i] != test.black[i] || test.before[i + 1] != test.black[i + 1] ||
            test.before[i + 2] != test.black[i + 2])
            ++changed;
        if (test.before[i] != restored[i] || test.before[i + 1] != restored[i + 1] ||
            test.before[i + 2] != restored[i + 2] || test.before[i + 3] != restored[i + 3])
            ++restorationMismatch;
    }
    const uint64_t total = static_cast<uint64_t>(width) * height;
    const bool valid = changed * 100 >= total && restorationMismatch == 0;
    log.write("event=influence_result target=%p size=%ux%u pixels=%llu changed_rgb=%llu restore_mismatch=%llu status=%s",
              static_cast<void*>(native(target)), width, height, static_cast<unsigned long long>(total),
              static_cast<unsigned long long>(changed), static_cast<unsigned long long>(restorationMismatch),
              valid ? "pass" : "error");
}

void verify_combined_diagnostics(nvrhi::IDevice* device, nvrhi::ITexture* source, nvrhi::ITexture* backBuffer)
{
    auto& log = logger();
    if (!influence_enabled() || !output_test_enabled() || log.frame != 120)
        return;
    ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
    if (!context || context->GetType() != D3D11_DEVICE_CONTEXT_IMMEDIATE)
    {
        log.write("event=combined_error stage=context");
        return;
    }
    ComPtr<ID3D11Device> nativeDevice;
    context->GetDevice(&nativeDevice);
    ComPtr<ID3D11ShaderResourceView> sourceView;
    ComPtr<ID3D11RenderTargetView> targetView;
    context->PSGetShaderResources(0, 1, &sourceView);
    context->OMGetRenderTargets(1, &targetView, nullptr);
    ComPtr<ID3D11Resource> boundSource, boundTarget;
    if (sourceView) sourceView->GetResource(&boundSource);
    if (targetView) targetView->GetResource(&boundTarget);
    std::vector<uint8_t> pixels;
    unsigned width = 0, height = 0;
    if (!nativeDevice || !native(source) || !native(backBuffer) ||
        boundSource.Get() != native(source) || boundTarget.Get() != native(backBuffer) ||
        !read_ldr(context, native(backBuffer), pixels, width, height))
    {
        log.write("event=combined_error stage=backbuffer_or_binding");
        return;
    }
    uint64_t nonblack = 0;
    for (size_t i = 0; i < pixels.size(); i += 4)
        if (pixels[i] || pixels[i + 1] || pixels[i + 2]) ++nonblack;
    log.write("event=combined_backbuffer source=%p ps_t0=%p target=%p om_rtv0=%p size=%ux%u pixels=%llu nonblack=%llu status=%s",
              static_cast<void*>(native(source)), static_cast<void*>(boundSource.Get()),
              static_cast<void*>(native(backBuffer)), static_cast<void*>(boundTarget.Get()), width, height,
              static_cast<unsigned long long>(static_cast<uint64_t>(width) * height),
              static_cast<unsigned long long>(nonblack), nonblack ? "pass" : "error");

    D3D11_TEXTURE2D_DESC desc {};
    desc.Width = 16; desc.Height = 16; desc.MipLevels = 1; desc.ArraySize = 1;
    desc.SampleDesc.Count = 1; desc.Usage = D3D11_USAGE_DEFAULT;
    desc.Format = DXGI_FORMAT_R24G8_TYPELESS;
    desc.BindFlags = D3D11_BIND_DEPTH_STENCIL | D3D11_BIND_SHADER_RESOURCE;
    ComPtr<ID3D11Texture2D> texture;
    HRESULT hr = nativeDevice->CreateTexture2D(&desc, nullptr, &texture);
    D3D11_DEPTH_STENCIL_VIEW_DESC dsvDesc {};
    dsvDesc.Format = DXGI_FORMAT_D24_UNORM_S8_UINT;
    dsvDesc.ViewDimension = D3D11_DSV_DIMENSION_TEXTURE2D;
    ComPtr<ID3D11DepthStencilView> dsv;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateDepthStencilView(texture.Get(), &dsvDesc, &dsv);
    D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc {};
    srvDesc.Format = DXGI_FORMAT_R24_UNORM_X8_TYPELESS;
    srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    srvDesc.Texture2D.MipLevels = 1;
    ComPtr<ID3D11ShaderResourceView> srv;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateShaderResourceView(texture.Get(), &srvDesc, &srv);
    if (FAILED(hr))
    {
        log.write("event=combined_error stage=depth_views hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    ComPtr<ID3D11Resource> dsvResource, srvResource;
    dsv->GetResource(&dsvResource); srv->GetResource(&srvResource);
    context->ClearDepthStencilView(dsv.Get(), D3D11_CLEAR_DEPTH | D3D11_CLEAR_STENCIL, 0.25f, 73);
    context->ClearDepthStencilView(dsv.Get(), D3D11_CLEAR_DEPTH, 0.75f, 0);
    Stats stats;
    const bool read = sample_texture(context, texture.Get(), true, 16, 16, 0, 0, "combined_depth", stats);
    bool valid = read && dsvResource.Get() == texture.Get() && srvResource.Get() == texture.Get() &&
        stats.count == 256 && stats.nonfinite == 0;
    for (unsigned i = 0; i < stats.count; ++i)
        valid = valid && std::fabs(stats.x[i] - 0.75f) < 0.000001f && stats.stencil[i] == 73;
    log.write("event=combined_depth format=d24s8 views=dsv,srv depth=0.75 stencil=73 samples=%u status=%s",
              stats.count, valid ? "pass" : "error");
    context->ClearDepthStencilView(dsv.Get(), D3D11_CLEAR_STENCIL, 0.f, 19);
    Stats stencilStats;
    const bool stencilRead = sample_texture(context, texture.Get(), true, 16, 16, 0, 0, "combined_stencil", stencilStats);
    valid = stencilRead && stencilStats.count == 256 && stencilStats.nonfinite == 0;
    for (unsigned i = 0; i < stencilStats.count; ++i)
        valid = valid && std::fabs(stencilStats.x[i] - 0.75f) < 0.000001f && stencilStats.stencil[i] == 19;
    log.write("event=combined_stencil depth=0.75 stencil=19 samples=%u status=%s",
              stencilStats.count, valid ? "pass" : "error");
    desc.Format = DXGI_FORMAT_R32_TYPELESS;
    ComPtr<ID3D11Texture2D> depth32;
    hr = nativeDevice->CreateTexture2D(&desc, nullptr, &depth32);
    dsvDesc.Format = DXGI_FORMAT_D32_FLOAT;
    ComPtr<ID3D11DepthStencilView> dsv32;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateDepthStencilView(depth32.Get(), &dsvDesc, &dsv32);
    srvDesc.Format = DXGI_FORMAT_R32_FLOAT;
    ComPtr<ID3D11ShaderResourceView> srv32;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateShaderResourceView(depth32.Get(), &srvDesc, &srv32);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ComPtr<ID3D11Texture2D> stage32;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateTexture2D(&desc, nullptr, &stage32);
    if (FAILED(hr))
    {
        log.write("event=combined_error stage=depth32_setup hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    dsvResource.Reset(); srvResource.Reset();
    dsv32->GetResource(&dsvResource); srv32->GetResource(&srvResource);
    context->ClearDepthStencilView(dsv32.Get(), D3D11_CLEAR_DEPTH, 0.125f, 0);
    context->CopyResource(stage32.Get(), depth32.Get());
    D3D11_MAPPED_SUBRESOURCE mapped {};
    hr = context->Map(stage32.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr))
    {
        log.write("event=combined_error stage=depth32_map hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    valid = dsvResource.Get() == depth32.Get() && srvResource.Get() == depth32.Get();
    for (unsigned y = 0; y < 16; ++y)
        for (unsigned x = 0; x < 16; ++x)
        {
            float value;
            memcpy(&value, static_cast<const uint8_t*>(mapped.pData) + y * mapped.RowPitch + x * sizeof(float), sizeof(value));
            valid = valid && value == 0.125f;
        }
    context->Unmap(stage32.Get(), 0);
    log.write("event=combined_depth format=d32 views=dsv,srv depth=0.125 samples=256 status=%s", valid ? "pass" : "error");

    desc.Usage = D3D11_USAGE_DEFAULT; desc.BindFlags = D3D11_BIND_DEPTH_STENCIL | D3D11_BIND_SHADER_RESOURCE;
    desc.CPUAccessFlags = 0; desc.Format = DXGI_FORMAT_R16_TYPELESS;
    ComPtr<ID3D11Texture2D> depth16;
    hr = nativeDevice->CreateTexture2D(&desc, nullptr, &depth16);
    dsvDesc.Format = DXGI_FORMAT_D16_UNORM;
    ComPtr<ID3D11DepthStencilView> dsv16;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateDepthStencilView(depth16.Get(), &dsvDesc, &dsv16);
    srvDesc.Format = DXGI_FORMAT_R16_UNORM;
    ComPtr<ID3D11ShaderResourceView> srv16;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateShaderResourceView(depth16.Get(), &srvDesc, &srv16);
    desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0; desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ComPtr<ID3D11Texture2D> stage16;
    if (SUCCEEDED(hr)) hr = nativeDevice->CreateTexture2D(&desc, nullptr, &stage16);
    if (FAILED(hr))
    {
        log.write("event=combined_error stage=depth16_setup hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    dsvResource.Reset(); srvResource.Reset();
    dsv16->GetResource(&dsvResource); srv16->GetResource(&srvResource);
    context->ClearDepthStencilView(dsv16.Get(), D3D11_CLEAR_DEPTH, 0.5f, 0);
    context->CopyResource(stage16.Get(), depth16.Get());
    hr = context->Map(stage16.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(hr))
    {
        log.write("event=combined_error stage=depth16_map hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    valid = dsvResource.Get() == depth16.Get() && srvResource.Get() == depth16.Get();
    for (unsigned y = 0; y < 16; ++y)
        for (unsigned x = 0; x < 16; ++x)
        {
            uint16_t value;
            memcpy(&value, static_cast<const uint8_t*>(mapped.pData) + y * mapped.RowPitch + x * sizeof(value), sizeof(value));
            valid = valid && (value == 32767 || value == 32768);
        }
    context->Unmap(stage16.Get(), 0);
    log.write("event=combined_depth format=d16 views=dsv,srv depth=0.5 samples=256 status=%s", valid ? "pass" : "error");

    uint8_t values[2][4] {};
    hr = static_cast<HRESULT>(run_srgb_selftest(nativeDevice.Get(), values));
    if (FAILED(hr))
    {
        log.write("event=combined_error stage=srgb_draw hr=0x%08X", static_cast<unsigned>(hr));
        return;
    }
    valid = true;
    for (unsigned c = 0; c < 3; ++c)
        valid = valid && std::abs(static_cast<int>(values[0][c]) - 64) <= 1 &&
            std::abs(static_cast<int>(values[1][c]) - 137) <= 1;
    valid = valid && std::abs(static_cast<int>(values[0][3]) - 128) <= 1 &&
        std::abs(static_cast<int>(values[1][3]) - 128) <= 1;
    log.write("event=combined_srgb linear=%u,%u,%u,%u srgb=%u,%u,%u,%u status=%s",
              values[0][0], values[0][1], values[0][2], values[0][3],
              values[1][0], values[1][1], values[1][2], values[1][3], valid ? "pass" : "error");
}

void log_dlss_result(unsigned result)
{
    auto& log = logger();
    if (log.sampled)
        log.write("event=ngx_dx11_evaluate_result result=0x%08X", result);
}

namespace
{
    // Synthetic HUD geometry in normalized target coordinates (origin top-left). The two rectangles are disjoint.
    const donut::math::box2 kHudOpaqueBox(donut::math::float2(0.05f, 0.86f), donut::math::float2(0.35f, 0.94f));
    const donut::math::box2 kHudTranslucentBox(donut::math::float2(0.40f, 0.78f), donut::math::float2(0.70f, 0.94f));
    constexpr uint8_t kHudOpaqueColor[4] = { 200, 40, 40, 255 };
    constexpr uint8_t kHudTranslucentColor[4] = { 40, 120, 220, 128 };

    struct HudState
    {
        nvrhi::TextureHandle hudless, mask, opaqueColor, translucentColor, maskHalf;
        nvrhi::FramebufferHandle maskFramebuffer;
        nvrhi::BindingSetHandle opaqueSet, translucentSet, whiteSet, halfSet;
        std::unordered_map<nvrhi::FramebufferInfo, nvrhi::GraphicsPipelineHandle> opaquePso, blendPso;
        unsigned width = 0, height = 0;
    };
    HudState hudState;

    // The backbuffer may be an sRGB format; constant textures use the same format so the stored bytes equal the HUD color.
    nvrhi::TextureHandle make_hud_constant_texture(nvrhi::IDevice* device, nvrhi::ICommandList* commandList,
                                                   nvrhi::Format format, const uint8_t (&rgba)[4], const char* name)
    {
        nvrhi::TextureDesc desc;
        desc.width = 1; desc.height = 1;
        desc.format = format;
        desc.debugName = name;
        desc.initialState = nvrhi::ResourceStates::SHADER_RESOURCE;
        desc.keepInitialState = true;
        nvrhi::TextureHandle texture = device->createTexture(desc);
        commandList->writeTexture(texture, 0, 0, rgba, 4);
        return texture;
    }

    void draw_hud_rect(nvrhi::ICommandList* commandList, donut::engine::CommonRenderPasses* passes,
                       nvrhi::IFramebuffer* target, const nvrhi::Viewport& viewport, nvrhi::IGraphicsPipeline* pso,
                       nvrhi::IBindingSet* source, const donut::math::box2& box)
    {
        nvrhi::GraphicsState state;
        state.pipeline = pso;
        state.framebuffer = target;
        state.bindings = { source };
        state.viewport.addViewport(viewport);
        state.viewport.addScissorRect(nvrhi::Rect(viewport));
        BlitConstants constants = {};
        constants.sourceOrigin = donut::math::float2(0.f, 0.f);
        constants.sourceSize = donut::math::float2(1.f, 1.f);
        constants.targetOrigin = donut::math::float2(box.m_mins);
        constants.targetSize = box.diagonal();
        commandList->writeBuffer(passes->m_BlitCB, &constants, sizeof(constants));
        commandList->setGraphicsState(state);
        nvrhi::DrawArguments args;
        args.instanceCount = 1;
        args.vertexCount = 4;
        commandList->draw(args);
    }

    nvrhi::IGraphicsPipeline* hud_pipeline(nvrhi::IDevice* device, donut::engine::CommonRenderPasses* passes,
                                           std::unordered_map<nvrhi::FramebufferInfo, nvrhi::GraphicsPipelineHandle>& cache,
                                           nvrhi::IFramebuffer* target, bool blend)
    {
        nvrhi::GraphicsPipelineHandle& pso = cache[target->GetFramebufferInfo()];
        if (!pso)
        {
            nvrhi::GraphicsPipelineDesc desc;
            desc.bindingLayouts = { passes->m_BlitBindingLayout };
            desc.VS = passes->m_RectVS;
            desc.PS = passes->m_BlitPS;
            desc.primType = nvrhi::PrimitiveType::TRIANGLE_STRIP;
            desc.renderState.rasterState.cullMode = nvrhi::RasterState::CULL_NONE;
            desc.renderState.depthStencilState.depthEnable = false;
            desc.renderState.depthStencilState.stencilEnable = false;
            if (blend)
            {
                auto& blendState = desc.renderState.blendState;
                blendState.blendEnable[0] = true;
                blendState.srcBlend[0] = nvrhi::BlendState::BLEND_SRC_ALPHA;
                blendState.destBlend[0] = nvrhi::BlendState::BLEND_INV_SRC_ALPHA;
                blendState.blendOp[0] = nvrhi::BlendState::BLEND_OP_ADD;
                blendState.srcBlendAlpha[0] = nvrhi::BlendState::BLEND_ZERO;
                blendState.destBlendAlpha[0] = nvrhi::BlendState::BLEND_ONE;
                blendState.blendOpAlpha[0] = nvrhi::BlendState::BLEND_OP_ADD;
            }
            pso = device->createGraphicsPipeline(desc, target);
        }
        return pso;
    }

    bool hud_diff_exceeds(const uint8_t* a, const uint8_t* b, int tolerance)
    {
        for (int c = 0; c < 3; ++c)
            if (std::abs(static_cast<int>(a[c]) - static_cast<int>(b[c])) > tolerance)
                return true;
        return false;
    }

    float hud_srgb_decode(float v)
    {
        return v <= 0.04045f ? v / 12.92f : std::pow((v + 0.055f) / 1.055f, 2.4f);
    }

    float hud_srgb_encode(float v)
    {
        return v <= 0.0031308f ? v * 12.92f : 1.055f * std::pow(v, 1.f / 2.4f) - 0.055f;
    }

    // Raw byte readback of an RGBA8 UNORM / UNORM_SRGB / TYPELESS texture (read_ldr only accepts plain UNORM).
    // Whether the render target view is sRGB is taken from the nvrhi format by the caller, not from the native resource.
    bool read_hud_rgba8(ID3D11DeviceContext* context, ID3D11Resource* resource, std::vector<uint8_t>& pixels,
                        unsigned& width, unsigned& height)
    {
        ComPtr<ID3D11Texture2D> texture;
        if (!context || !resource || FAILED(resource->QueryInterface(IID_PPV_ARGS(&texture))))
            return false;
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        if (desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM_SRGB && desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM &&
            desc.Format != DXGI_FORMAT_R8G8B8A8_TYPELESS)
            return false;
        if (desc.MipLevels != 1 || desc.ArraySize != 1 ||
            desc.SampleDesc.Count != 1)
            return false;
        width = desc.Width; height = desc.Height;
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; desc.MiscFlags = 0;
        ComPtr<ID3D11Texture2D> staging;
        if (FAILED(device->CreateTexture2D(&desc, nullptr, &staging)))
            return false;
        context->CopyResource(staging.Get(), texture.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        if (FAILED(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped)))
            return false;
        pixels.resize(static_cast<size_t>(width) * height * 4);
        for (unsigned y = 0; y < height; ++y)
            memcpy(pixels.data() + static_cast<size_t>(y) * width * 4,
                   static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch,
                   static_cast<size_t>(width) * 4);
        context->Unmap(staging.Get(), 0);
        return true;
    }

    void verify_diagnostic_hud(nvrhi::IDevice* device, nvrhi::ITexture* backBuffer)
    {
        auto& log = logger();
        ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
        std::vector<uint8_t> finalPixels, hudlessPixels, maskPixels;
        unsigned width = 0, height = 0, hudlessWidth = 0, hudlessHeight = 0, maskWidth = 0, maskHeight = 0;
        const bool finalSrgb = backBuffer->GetDesc().format == nvrhi::Format::SRGBA8_UNORM;
        if (!read_hud_rgba8(context, native(backBuffer), finalPixels, width, height) ||
            !read_hud_rgba8(context, native(hudState.hudless), hudlessPixels, hudlessWidth, hudlessHeight) ||
            !read_hud_rgba8(context, native(hudState.mask), maskPixels, maskWidth, maskHeight) ||
            hudlessWidth != width || hudlessHeight != height || maskWidth != width || maskHeight != height)
        {
            log.write("event=hud_resources status=error stage=readback");
            return;
        }
        // Blend rounding allowance for the 50%-alpha rectangle (8-bit UNORM, alpha 128/255).
        constexpr int kOpaqueTolerance = 1, kTranslucentTolerance = 2;
        uint64_t opaquePixels = 0, translucentPixels = 0, outsideMismatch = 0, opaqueMismatch = 0,
                 translucentMismatch = 0, changedInHud = 0, maskInvalid = 0;
        const float alpha = static_cast<float>(kHudTranslucentColor[3]) / 255.f;
        for (size_t i = 0; i < finalPixels.size(); i += 4)
        {
            const uint8_t* f = &finalPixels[i];
            const uint8_t* h = &hudlessPixels[i];
            const uint8_t m = maskPixels[i];
            if (m == 0)
            {
                if (hud_diff_exceeds(f, h, 0))
                    ++outsideMismatch;
            }
            else if (m >= 250)
            {
                ++opaquePixels;
                if (hud_diff_exceeds(f, kHudOpaqueColor, kOpaqueTolerance))
                    ++opaqueMismatch;
                if (hud_diff_exceeds(f, h, 0))
                    ++changedInHud;
            }
            else if (m >= 120 && m <= 136)
            {
                ++translucentPixels;
                uint8_t expected[3];
                for (int c = 0; c < 3; ++c)
                {
                    // Blending happens in linear space when the render target view is sRGB.
                    float background = h[c] / 255.f, color = kHudTranslucentColor[c] / 255.f;
                    if (finalSrgb) { background = hud_srgb_decode(background); color = hud_srgb_decode(color); }
                    float blended = background + (color - background) * alpha;
                    if (finalSrgb) blended = hud_srgb_encode(blended);
                    expected[c] = static_cast<uint8_t>((std::min)(255.f, (std::max)(0.f, blended * 255.f + 0.5f)));
                }
                if (hud_diff_exceeds(f, expected, kTranslucentTolerance))
                    ++translucentMismatch;
                if (hud_diff_exceeds(f, h, 0))
                    ++changedInHud;
            }
            else
                ++maskInvalid;
        }
        const uint64_t hudPixels = opaquePixels + translucentPixels;
        const bool pass = hudPixels > 0 && opaquePixels > 0 && translucentPixels > 0 && outsideMismatch == 0 &&
                          opaqueMismatch == 0 && translucentMismatch == 0 && maskInvalid == 0 && changedInHud > 0;
        D3D11_TEXTURE2D_DESC hudlessDesc {}, maskDesc {};
        ComPtr<ID3D11Texture2D> hudlessTexture, maskTexture;
        native(hudState.hudless)->QueryInterface(IID_PPV_ARGS(&hudlessTexture));
        native(hudState.mask)->QueryInterface(IID_PPV_ARGS(&maskTexture));
        if (hudlessTexture) hudlessTexture->GetDesc(&hudlessDesc);
        if (maskTexture) maskTexture->GetDesc(&maskDesc);
        log.write("event=hud_resources frame=%llu hudless=%p hudless_format=%u mask=%p mask_format=%u size=%ux%u "
                  "hud_pixels=%llu opaque_pixels=%llu translucent_pixels=%llu outside_mismatch=%llu opaque_mismatch=%llu "
                  "translucent_mismatch=%llu translucent_tolerance=%d mask_invalid=%llu changed_in_hud=%llu status=%s",
                  static_cast<unsigned long long>(log.frame), static_cast<void*>(native(hudState.hudless)),
                  static_cast<unsigned>(hudlessDesc.Format), static_cast<void*>(native(hudState.mask)),
                  static_cast<unsigned>(maskDesc.Format), width, height,
                  static_cast<unsigned long long>(hudPixels), static_cast<unsigned long long>(opaquePixels),
                  static_cast<unsigned long long>(translucentPixels), static_cast<unsigned long long>(outsideMismatch),
                  static_cast<unsigned long long>(opaqueMismatch), static_cast<unsigned long long>(translucentMismatch),
                  kTranslucentTolerance, static_cast<unsigned long long>(maskInvalid),
                  static_cast<unsigned long long>(changedInHud), pass ? "pass" : "error");
    }
}

void draw_diagnostic_hud(nvrhi::IDevice* device, nvrhi::ICommandList* commandList,
                         donut::engine::CommonRenderPasses* passes, nvrhi::IFramebuffer* framebuffer,
                         const nvrhi::Viewport& viewport)
{
    auto& log = logger();
    nvrhi::ITexture* backBuffer = framebuffer->GetDesc().colorAttachments[0].texture;
    const nvrhi::TextureDesc& backDesc = backBuffer->GetDesc();
    auto& hud = hudState;
    if (!hud.opaqueColor)
    {
        hud.opaqueColor = make_hud_constant_texture(device, commandList, backDesc.format, kHudOpaqueColor, "HudOpaqueColor");
        hud.translucentColor = make_hud_constant_texture(device, commandList, backDesc.format, kHudTranslucentColor, "HudTranslucentColor");
        hud.opaqueSet = passes->CreateBlitBindingSet(hud.opaqueColor, 0, 0);
        hud.translucentSet = passes->CreateBlitBindingSet(hud.translucentColor, 0, 0);
        hud.whiteSet = passes->CreateBlitBindingSet(passes->m_WhiteTexture, 0, 0);
        hud.halfSet = passes->CreateBlitBindingSet(passes->m_GrayTexture, 0, 0);
    }
    if (!hud.hudless || hud.width != backDesc.width || hud.height != backDesc.height)
    {
        nvrhi::TextureDesc desc = backDesc;
        desc.isRenderTarget = false;
        desc.isUAV = false;
        desc.debugName = "HudlessColor";
        desc.initialState = nvrhi::ResourceStates::SHADER_RESOURCE;
        desc.keepInitialState = true;
        hud.hudless = device->createTexture(desc);
        desc.isRenderTarget = true;
        desc.format = nvrhi::Format::RGBA8_UNORM;
        desc.debugName = "HudOpacityMask";
        desc.initialState = nvrhi::ResourceStates::RENDER_TARGET;
        hud.mask = device->createTexture(desc);
        hud.maskFramebuffer = device->createFramebuffer(nvrhi::FramebufferDesc().addColorAttachment(hud.mask));
        hud.width = backDesc.width;
        hud.height = backDesc.height;
    }
    // 1. HUD-less copy: the backbuffer exactly as the final scene blit left it.
    commandList->copyTexture(hud.hudless, nvrhi::TextureSlice(), backBuffer, nvrhi::TextureSlice());
    // 2. HUD opacity mask: 0 outside the HUD, 1.0 in the opaque element, 0.5 in the translucent element.
    commandList->clearTextureFloat(hud.mask, nvrhi::AllSubresources, nvrhi::Color(0.f));
    nvrhi::IGraphicsPipeline* maskPso = hud_pipeline(device, passes, hudState.opaquePso, hud.maskFramebuffer, false);
    draw_hud_rect(commandList, passes, hud.maskFramebuffer, viewport, maskPso, hud.whiteSet, kHudOpaqueBox);
    draw_hud_rect(commandList, passes, hud.maskFramebuffer, viewport, maskPso, hud.halfSet, kHudTranslucentBox);
    // 3. HUD into the backbuffer: opaque rectangle, then 50%-alpha rectangle.
    draw_hud_rect(commandList, passes, framebuffer, viewport,
                  hud_pipeline(device, passes, hudState.opaquePso, framebuffer, false), hud.opaqueSet, kHudOpaqueBox);
    draw_hud_rect(commandList, passes, framebuffer, viewport,
                  hud_pipeline(device, passes, hudState.blendPso, framebuffer, true), hud.translucentSet, kHudTranslucentBox);
    if (log.frame >= 30 && log.frame <= 120 && log.frame % 30 == 0)
        verify_diagnostic_hud(device, backBuffer);
}
// ---------------------------------------------------------------------------------------------------------------------
// E1.7a: in-process RenderDoc capture of one frame (no ReShade involved). Everything is inert unless the command line has
// -diagnostic-renderdoc-capture-frame <N>.
namespace
{
    struct RenderDocState
    {
        long long requested = -1;
        RENDERDOC_API_1_6_0* api = nullptr;
        bool started = false;
        bool finished = false;
        bool notReachedLogged = false;
        uint64_t lastFrame = 0;
    };
    RenderDocState& renderdoc_state()
    {
        static RenderDocState instance;
        return instance;
    }
    long long renderdoc_parse_requested_frame()
    {
        const wchar_t* flag = L"-diagnostic-renderdoc-capture-frame";
        const wchar_t* command = GetCommandLineW();
        const wchar_t* at = command ? wcsstr(command, flag) : nullptr;
        if (!at) return -1;
        at += wcslen(flag);
        while (*at == L' ' || *at == L'\t') ++at;
        wchar_t* end = nullptr;
        const long long value = wcstoll(at, &end, 10);
        if (end == at || value < 0) return -1;
        return value;
    }
}

void renderdoc_init()
{
    RenderDocState& state = renderdoc_state();
    state.requested = renderdoc_parse_requested_frame();
    if (state.requested < 0) return;
    const char* source = "already_loaded";
    HMODULE module = GetModuleHandleW(L"renderdoc.dll");
    if (!module)
    {
        wchar_t path[1024] = {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_RENDERDOC_DLL", path, static_cast<DWORD>(std::size(path)));
        if (size == 0 || size >= std::size(path))
            wcscpy_s(path, L"C:\\Program Files\\RenderDoc\\renderdoc.dll");
        module = LoadLibraryW(path);
        source = "loaded";
        if (!module)
        {
            logger().write("event=renderdoc_init requested=%lld status=error reason=dll_load_failed win32=%lu",
                           state.requested, GetLastError());
            return;
        }
    }
    auto getApi = reinterpret_cast<pRENDERDOC_GetAPI>(GetProcAddress(module, "RENDERDOC_GetAPI"));
    void* api = nullptr;
    if (!getApi || getApi(eRENDERDOC_API_Version_1_6_0, &api) != 1 || !api)
    {
        logger().write("event=renderdoc_init requested=%lld status=error reason=api_unavailable", state.requested);
        return;
    }
    state.api = static_cast<RENDERDOC_API_1_6_0*>(api);
    wchar_t wideTemplate[1024] = {};
    const DWORD templateSize = GetEnvironmentVariableW(L"OPTISCALER_RENDERDOC_CAPTURE_TEMPLATE", wideTemplate,
                                                       static_cast<DWORD>(std::size(wideTemplate)));
    if (templateSize > 0 && templateSize < std::size(wideTemplate))
    {
        char narrow[2048] = {};
        if (WideCharToMultiByte(CP_ACP, 0, wideTemplate, -1, narrow, static_cast<int>(sizeof(narrow)), nullptr, nullptr) > 0)
            state.api->SetCaptureFilePathTemplate(narrow);
    }
    state.api->MaskOverlayBits(eRENDERDOC_Overlay_None, eRENDERDOC_Overlay_None);
    int major = 0, minor = 0, patch = 0;
    state.api->GetAPIVersion(&major, &minor, &patch);
    logger().write("event=renderdoc_init requested=%lld status=ready source=%s api=%d.%d.%d",
                   state.requested, source, major, minor, patch);
}

void renderdoc_frame_begin(uint64_t frame)
{
    RenderDocState& state = renderdoc_state();
    if (!state.api || state.finished) return;
    state.lastFrame = frame;
    if (state.started)
    {
        // The previous Render call's frame (including its Present) is complete: end the capture.
        const uint32_t endOk = state.api->EndFrameCapture(nullptr, nullptr);
        state.finished = true;
        const uint32_t count = state.api->GetNumCaptures();
        char path[1024] = {};
        uint32_t length = static_cast<uint32_t>(sizeof(path));
        uint64_t timestamp = 0;
        if (count > 0)
            state.api->GetCapture(count - 1, path, &length, &timestamp);
        logger().write("event=renderdoc_capture_end requested=%lld status=%s end_ok=%u captures=%u path=%s",
                       state.requested, (endOk == 1 && count > 0 && path[0]) ? "ok" : "error", endOk, count, path);
        return;
    }
    if (static_cast<long long>(frame) == state.requested)
    {
        state.api->StartFrameCapture(nullptr, nullptr);
        state.started = true;
        logger().write("event=renderdoc_capture_start requested=%lld", state.requested);
    }
}

void renderdoc_finish()
{
    RenderDocState& state = renderdoc_state();
    if (!state.api || state.notReachedLogged) return;
    state.notReachedLogged = true;
    if (state.started && !state.finished)
    {
        const uint32_t endOk = state.api->EndFrameCapture(nullptr, nullptr);
        state.finished = true;
        const uint32_t count = state.api->GetNumCaptures();
        char path[1024] = {};
        uint32_t length = static_cast<uint32_t>(sizeof(path));
        uint64_t timestamp = 0;
        if (count > 0)
            state.api->GetCapture(count - 1, path, &length, &timestamp);
        logger().write("event=renderdoc_capture_end requested=%lld status=%s end_ok=%u captures=%u path=%s",
                       state.requested, (endOk == 1 && count > 0 && path[0]) ? "ok" : "error", endOk, count, path);
    }
    else if (!state.started)
    {
        logger().write("event=renderdoc_capture_end requested=%lld status=not_reached last_frame=%llu captures=0 path=",
                       state.requested, static_cast<unsigned long long>(state.lastFrame));
    }
}
// E1.7a-fix: -diagnostic-lod-bias-like-dlss <displayWidth>. In non-DLSS (TAA) captures the demo's sampler mip bias is 0; DLSS mode
// uses the programming-guide formula log2(renderWidth / displayWidth) - 1. With this flag the TAA path computes exactly that value
// from its own render width and the DLSS reference display width, so the G-buffer samples the same mips as the DLSS run.
bool diagnostic_lod_bias_like_dlss(int renderWidth, float& bias)
{
    static const double displayWidth = [] {
        const wchar_t* flag = L"-diagnostic-lod-bias-like-dlss";
        const wchar_t* command = GetCommandLineW();
        const wchar_t* at = command ? wcsstr(command, flag) : nullptr;
        if (!at) return 0.0;
        at += wcslen(flag);
        while (*at == L' ' || *at == L'\t') ++at;
        wchar_t* end = nullptr;
        const double value = wcstod(at, &end);
        return (end == at || !(value >= 1.0)) ? -1.0 : value;
    }();
    if (displayWidth == 0.0) return false;
    static bool logged = false;
    if (displayWidth < 0.0)
    {
        if (!logged) { logged = true; logger().write("event=diagnostic_lod_bias like_dlss=1 status=error reason=bad_display_width"); }
        return false;
    }
    bias = std::log2f(static_cast<float>(renderWidth) / static_cast<float>(displayWidth)) - 1.0f;
    if (!logged)
    {
        logged = true;
        logger().write("event=diagnostic_lod_bias like_dlss=1 status=ok render_width=%d display_width=%.9g bias=%.9g",
                       renderWidth, displayWidth, static_cast<double>(bias));
    }
    return true;
}
}
#endif
