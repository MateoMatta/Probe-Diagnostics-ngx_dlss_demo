#pragma once
// TD_Internal.h - E1.12: declarations shared by the TemporalDiagnostics translation units (TD_*.cpp).
// Moved as-is from the anonymous namespace of TemporalDiagnostics.cpp and made inline, so there is still exactly ONE Logger
// instance (function-local static of an inline function) and one trace file per process.
#include "TemporalDiagnostics.h"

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
    using Microsoft::WRL::ComPtr;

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

    inline Logger& logger()
    {
        static Logger instance;
        return instance;
    }

    inline ID3D11Resource* native(nvrhi::ITexture* texture)
    {
        return texture ? texture->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource) : nullptr;
    }
}
#endif
