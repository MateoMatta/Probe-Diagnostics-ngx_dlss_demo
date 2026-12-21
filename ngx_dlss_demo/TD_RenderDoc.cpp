// TD_RenderDoc.cpp - E1.12 mechanical extraction from TemporalDiagnostics.cpp (in-process RenderDoc one-frame capture and the lod-bias-like-DLSS flag).
// Code moved as-is; shared helpers come from TD_Internal.h.
#include "TD_Internal.h"
#include "renderdoc_app.h"

#if USE_DX11

namespace temporal_diagnostics
{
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
