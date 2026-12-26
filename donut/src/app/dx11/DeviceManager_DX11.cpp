/*
 * SPDX-FileCopyrightText: Copyright (c) 2018-2023 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: LicenseRef-NvidiaProprietary
 *
 * NVIDIA CORPORATION, its affiliates and licensors retain all intellectual
 * property and proprietary rights in and to this material, related
 * documentation and any modifications thereto. Any use, reproduction,
 * disclosure or distribution of this material and related documentation
 * without an express license agreement from NVIDIA CORPORATION or
 * its affiliates is strictly prohibited.
 */
#include <stdio.h>
#include <assert.h>

#include <string>
#include <atomic>
#include <functional>
#include <thread>
#include <d3d11_4.h>
#include <algorithm>
#include <locale>
#include <codecvt>

#include <donut/app/DeviceManager.h>
#include <donut/core/log.h>

#include <windows.h>
#include <DXGI1_3.h>
#include <dxgidebug.h>

#include <GLFW/glfw3.h>

#include <nvrhi/d3d11/d3d11.h>
#include <nvrhi/validation/validation.h>

using nvrhi::RefCountPtr;

using namespace donut::app;

// E1.14f1, opt-in OPTISCALER_DEMO_SR_TEST (semicolon separated, off by default): a game that renders at a fixed size whatever
// its window is. bb=WxH (back buffer), style=borderless (window covers the monitor), create_fs (swapchain created in
// exclusive fullscreen at bb), ui=0 (DemoMain: no demo UI). The game's own view of its window is printed as sr_state lines.
// tearing: the swapchain allows tearing and presents with it when V-sync is off (else a windowed flip swapchain is held
// to twice the refresh rate).
static std::wstring SrTestSetting()
{
    wchar_t value[256] = {};
    const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_SR_TEST", value, 256);
    return size != 0 && size < 256 ? L";" + std::wstring(value) + L";" : std::wstring();
}

// bbcycle=N (OPTISCALER_DEMO_FG_TEST): the game picks another resolution every N presented frames, 100 times.
static int s_srSizeStep = -1;
// modeA@N / modeB@N: the size the swapchain took after ResizeBuffers(0,0); the game follows it.
static int s_srTakenWidth = 0, s_srTakenHeight = 0;
static std::atomic<bool> s_srInPresent { false }; // mt: the other thread touches the context only meanwhile
// wmresize: the game resizes its buffers with size 0 inside its own WM_SIZE, synchronously.
static std::function<void()> s_srOnSize;
static WNDPROC s_srPrevious = nullptr;
static IDXGISwapChain* s_srReleasing = nullptr; // release@N: the game's pointer while Release runs
static LRESULT CALLBACK SrSizeProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
    static bool inside = false;
    if (message == WM_SIZE && wparam != SIZE_MINIMIZED && s_srOnSize && !inside)
    {
        inside = true;
        s_srOnSize();
        inside = false;
    }
    return CallWindowProcW(s_srPrevious, window, message, wparam, lparam);
}

bool SrTestSize(int& width, int& height)
{
    static constexpr int sizes[][2] = { { 960, 540 }, { 1600, 900 }, { 1024, 768 }, { 800, 600 }, { 1366, 768 }, { 1280, 720 } };
    if (s_srSizeStep >= 0)
    {
        width = sizes[s_srSizeStep % 6][0];
        height = sizes[s_srSizeStep % 6][1];
        return true;
    }
    if (s_srTakenWidth != 0)
    {
        width = s_srTakenWidth;
        height = s_srTakenHeight;
        return true;
    }
    static const std::wstring setting = SrTestSetting();
    const size_t at = setting.find(L";bb=");
    int w = 0, h = 0;
    if (at == std::wstring::npos || swscanf_s(setting.c_str() + at + 4, L"%dx%d", &w, &h) != 2)
        return false;
    width = w;
    height = h;
    return true;
}

static void SrTestState(IDXGISwapChain* swapchain, HWND window, unsigned frame)
{
    static std::string last;
    DXGI_SWAP_CHAIN_DESC desc = {};
    BOOL fullscreen = FALSE;
    RECT client = {}, rect = {};
    swapchain->GetDesc(&desc);
    swapchain->GetFullscreenState(&fullscreen, nullptr);
    GetClientRect(window, &client);
    GetWindowRect(window, &rect);
    DEVMODEW mode = {};
    mode.dmSize = sizeof(mode);
    EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &mode);
    char text[256];
    sprintf_s(text, "windowed=%d fullscreen=%d desc=%ux%u client=%ldx%ld window=%ld,%ld,%ld,%ld style=0x%08lX exstyle=0x%08lX mode=%lux%lu",
              desc.Windowed, fullscreen, desc.BufferDesc.Width, desc.BufferDesc.Height, client.right, client.bottom, rect.left,
              rect.top, rect.right, rect.bottom, static_cast<unsigned long>(GetWindowLongW(window, GWL_STYLE)),
              static_cast<unsigned long>(GetWindowLongW(window, GWL_EXSTYLE)), mode.dmPelsWidth, mode.dmPelsHeight);
    if (last != text)
    {
        last = text;
        printf("sr_state frame=%u %s\n", frame, text);
        fflush(stdout);
    }
}

// E1.14b2, opt-in OPTISCALER_DEMO_FG_TEST: comma separated actions, off by default. device_before creates a second D3D11 device
// between the application's device and its swapchain; <action>@<frame> acts on that presented frame: resize, restoresize,
// minimise (restored 1.5 s later), fullscreen, windowed, recreate (the swapchain is released and created again),
// second (a second swapchain for the same window while the first one is alive).
namespace
{
    std::wstring FgTestSetting()
    {
        wchar_t value[256] = {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_FG_TEST", value, 256);
        return size != 0 && size < 256 ? L"," + std::wstring(value) + L"," : std::wstring();
    }

    void FgTestLog(const char* action, long result)
    {
        printf("fg_test action=%s result=0x%08lX\n", action, static_cast<unsigned long>(result));
        fflush(stdout);
    }

    // S4. A third party's hook over the factory's CreateSwapChain (vtable slot 10): it only forwards.
    using FgTestCreateSwapChain = HRESULT(STDMETHODCALLTYPE*)(IDXGIFactory*, IUnknown*, DXGI_SWAP_CHAIN_DESC*, IDXGISwapChain**);
    FgTestCreateSwapChain fgTestChained = nullptr;
    HRESULT STDMETHODCALLTYPE FgTestChainHook(IDXGIFactory* self, IUnknown* device, DXGI_SWAP_CHAIN_DESC* desc, IDXGISwapChain** out)
    {
        static int depth = 0;
        if (++depth > 64) // a cycle: said so instead of a stack overflow
        {
            FgTestLog("chain_recursion", E_FAIL);
            ExitProcess(77);
        }
        const HRESULT result = fgTestChained(self, device, desc, out);
        --depth;
        return result;
    }

    // Keeps the message pump of the calling thread alive while a worker creates a swapchain for one of its windows.
    void FgTestPumpUntil(HANDLE thread)
    {
        while (MsgWaitForMultipleObjects(1, &thread, FALSE, 30000, QS_ALLINPUT) == WAIT_OBJECT_0 + 1)
        {
            MSG message;
            while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE))
                DispatchMessageW(&message);
        }
    }

    HWND FgTestWindow(int width, int height)
    {
        return CreateWindowExW(0, L"STATIC", L"OptiScaler diagnostic test", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 0, 0, width, height,
                               nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
    }

    HRESULT FgTestSwapChain(ID3D11Device* device, HWND window, IDXGISwapChain** out)
    {
        nvrhi::RefCountPtr<IDXGIFactory1> factory;
        HRESULT result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        DXGI_SWAP_CHAIN_DESC desc = {};
        desc.BufferCount = 2;
        desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.OutputWindow = window;
        desc.SampleDesc.Count = 1;
        desc.Windowed = TRUE;
        desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        if (SUCCEEDED(result))
            result = factory->CreateSwapChain(device, &desc, out);
        return result;
    }

    // Actions that run once, before the application's own device exists.
    void FgTestBeforeDevice(const std::wstring& setting, IDXGIAdapter* adapter, D3D_FEATURE_LEVEL level)
    {
        const auto has = [&](const wchar_t* action) { return setting.find(L"," + std::wstring(action) + L",") != std::wstring::npos; };
        const auto create = [&](ID3D11Device** device)
        {
            return D3D11CreateDevice(adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, 0, &level, 1, D3D11_SDK_VERSION, device, NULL, NULL);
        };
        if (has(L"chain_hook"))
        {
            // Another component hooks slot 10 over whatever is there, and the last device goes (ReShade unloads add-ons).
            nvrhi::RefCountPtr<ID3D11Device> device;
            HRESULT result = create(&device);
            {
                // The factory of the system's dxgi.dll: the table the add-on patches (the program's own factories are
                // ReShade's proxies).
                nvrhi::RefCountPtr<IDXGIFactory1> factory;
                wchar_t path[MAX_PATH] = {};
                GetSystemDirectoryW(path, MAX_PATH);
                wcscat_s(path, L"\\dxgi.dll");
                using CreateFactory = HRESULT(WINAPI*)(REFIID, void**);
                const auto createFactory = reinterpret_cast<CreateFactory>(GetProcAddress(LoadLibraryW(path), "CreateDXGIFactory1"));
                if (SUCCEEDED(result))
                    result = createFactory ? createFactory(IID_PPV_ARGS(&factory)) : E_FAIL;
                if (SUCCEEDED(result))
                {
                    void** slot = &(*reinterpret_cast<void***>(factory.Get()))[10];
                    DWORD protection = 0;
                    VirtualProtect(slot, sizeof(void*), PAGE_READWRITE, &protection);
                    fgTestChained = reinterpret_cast<FgTestCreateSwapChain>(*slot);
                    *slot = reinterpret_cast<void*>(&FgTestChainHook);
                    VirtualProtect(slot, sizeof(void*), protection, &protection);
                    wchar_t name[MAX_PATH] = {};
                    HMODULE owner = nullptr;
                    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                       reinterpret_cast<LPCWSTR>(fgTestChained), &owner);
                    GetModuleFileNameW(owner, name, MAX_PATH);
                    printf("fg_test chained_over=%ls\n", name);
                }
            }
            device = nullptr;
            FgTestLog("chain_hook", result);
        }
        if (has(L"two_devices"))
        {
            // Two threads create the process's first devices at once; the devices are kept.
            static nvrhi::RefCountPtr<ID3D11Device> devices[2];
            HRESULT results[2] = { E_FAIL, E_FAIL };
            std::thread first([&] { results[0] = create(&devices[0]); });
            std::thread second([&] { results[1] = create(&devices[1]); });
            first.join();
            second.join();
            FgTestLog("two_devices", SUCCEEDED(results[0]) ? results[1] : results[0]);
        }
        if (has(L"small_first"))
        {
            // A small visible window gets a swapchain before the game window does.
            static nvrhi::RefCountPtr<ID3D11Device> device;
            static nvrhi::RefCountPtr<IDXGISwapChain> chain;
            HRESULT result = create(&device);
            if (SUCCEEDED(result))
                result = FgTestSwapChain(device, FgTestWindow(220, 140), &chain);
            FgTestLog("small_first", result);
        }
        const bool reuseMsaa = has(L"reuse_msaa");
        if (has(L"reuse_blt") || reuseMsaa)
        {
            // One window, blt model swapchains: the first is presented, released and replaced by a second one (with MSAA
            // for reuse_msaa). What the screen shows after each is read back.
            nvrhi::RefCountPtr<ID3D11Device> device;
            nvrhi::RefCountPtr<ID3D11DeviceContext> context;
            HRESULT result = create(&device);
            if (SUCCEEDED(result))
                device->GetImmediateContext(&context);
            const HWND window = FgTestWindow(640, 400);
            SetWindowPos(window, HWND_TOPMOST, 40, 40, 640, 400, SWP_NOACTIVATE);
            for (int pass = 0; SUCCEEDED(result) && pass < 2; ++pass)
            {
                nvrhi::RefCountPtr<IDXGIFactory1> factory;
                result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
                DXGI_SWAP_CHAIN_DESC desc = {};
                desc.BufferCount = 1;
                desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
                desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
                desc.OutputWindow = window;
                desc.SampleDesc.Count = pass == 1 && reuseMsaa ? 4 : 1;
                desc.Windowed = TRUE;
                desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
                nvrhi::RefCountPtr<IDXGISwapChain> chain;
                if (SUCCEEDED(result))
                    result = factory->CreateSwapChain(device, &desc, &chain);
                FgTestLog(pass == 0 ? "reuse_first" : "reuse_second", result);
                const float color[4] = { pass == 0 ? 1.f : 0.f, pass == 0 ? 0.f : 1.f, 0.f, 1.f };
                HRESULT presented = result;
                for (int frame = 0; SUCCEEDED(presented) && frame < 120; ++frame)
                {
                    nvrhi::RefCountPtr<ID3D11Texture2D> back;
                    nvrhi::RefCountPtr<ID3D11RenderTargetView> view;
                    presented = chain->GetBuffer(0, IID_PPV_ARGS(&back));
                    if (SUCCEEDED(presented))
                        presented = device->CreateRenderTargetView(back, nullptr, &view);
                    if (SUCCEEDED(presented))
                    {
                        context->ClearRenderTargetView(view, color);
                        presented = chain->Present(1, 0);
                    }
                    MSG message;
                    while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE))
                        DispatchMessageW(&message);
                }
                RECT client = {};
                GetClientRect(window, &client);
                POINT centre = { client.right / 2, client.bottom / 2 };
                ClientToScreen(window, &centre);
                const HDC screen = GetDC(nullptr);
                const COLORREF pixel = GetPixel(screen, centre.x, centre.y);
                ReleaseDC(nullptr, screen);
                printf("fg_test pass=%d present=0x%08lX screen_r=%u screen_g=%u screen_b=%u\n", pass,
                       static_cast<unsigned long>(presented), GetRValue(pixel), GetGValue(pixel), GetBValue(pixel));
                fflush(stdout);
                chain = nullptr;
                context->ClearState();
                context->Flush();
            }
            DestroyWindow(window);
        }
        if (has(L"two_windows"))
        {
            // Two threads create the swapchains of two windows at once.
            static nvrhi::RefCountPtr<ID3D11Device> device;
            static nvrhi::RefCountPtr<IDXGISwapChain> chains[2];
            const HRESULT created = create(&device);
            static HRESULT results[2];
            static HWND windows[2];
            windows[0] = FgTestWindow(640, 400);
            windows[1] = FgTestWindow(660, 420);
            static ID3D11Device* raw;
            raw = device;
            HANDLE threads[2];
            for (INT_PTR i = 0; i < 2; ++i)
                threads[i] = CreateThread(nullptr, 0, [](void* index) -> DWORD
                    {
                        const INT_PTR n = reinterpret_cast<INT_PTR>(index);
                        results[n] = SUCCEEDED(raw ? S_OK : E_FAIL) ? FgTestSwapChain(raw, windows[n], &chains[n]) : E_FAIL;
                        return 0;
                    }, reinterpret_cast<void*>(i), 0, nullptr);
            FgTestPumpUntil(threads[0]);
            FgTestPumpUntil(threads[1]);
            CloseHandle(threads[0]);
            CloseHandle(threads[1]);
            FgTestLog("two_windows_a", SUCCEEDED(created) ? results[0] : created);
            FgTestLog("two_windows_b", SUCCEEDED(created) ? results[1] : created);
        }
    }
}

class DeviceManager_DX11 : public DeviceManager
{
    RefCountPtr<ID3D11Device> m_Device;
    RefCountPtr<ID3D11DeviceContext> m_ImmediateContext;
    RefCountPtr<IDXGISwapChain> m_SwapChain;
    DXGI_SWAP_CHAIN_DESC    m_SwapChainDesc;
    HWND                    m_hWnd;

    nvrhi::DeviceHandle m_NvrhiDevice;
    nvrhi::TextureHandle m_rhiBackBuffer;
    RefCountPtr<ID3D11Texture2D> m_D3D11BackBuffer;

    std::string                     m_rendererString = "";

public:
    virtual const char *GetRendererString() override
    {
        return m_rendererString.c_str();
    }

    virtual nvrhi::IDevice *GetDevice() override
    {
        return m_NvrhiDevice;
    }

	virtual void BeginFrame() override;

    virtual void ReportLiveObjects() override;

    virtual nvrhi::GraphicsAPI GetGraphicsAPI() const override
    {
        return nvrhi::GraphicsAPI::D3D11;
    }
protected:
    virtual bool CreateDeviceAndSwapChain() override;
    virtual void DestroyDeviceAndSwapChain() override;
    virtual void ResizeSwapChain() override;

    virtual nvrhi::ITexture* GetCurrentBackBuffer() override
    {
        return m_rhiBackBuffer;
    }

    virtual nvrhi::ITexture* GetBackBuffer(uint32_t index) override
    {
        if (index == 0)
            return m_rhiBackBuffer;

        return nullptr;
    }

    virtual uint32_t GetCurrentBackBufferIndex() override
    {
        return 0;
    }

    virtual uint32_t GetBackBufferCount() override
    {
        return 1;
    }

    virtual void Present() override;


private:
    bool CreateRenderTarget();
    void ReleaseRenderTarget();
};

static bool IsNvDeviceID(UINT id)
{
    return id == 0x10DE;
}


// Adjust window rect so that it is centred on the given adapter.  Clamps to fit if it's too big.
static bool MoveWindowOntoAdapter(IDXGIAdapter* targetAdapter, RECT& rect)
{
    assert(targetAdapter != NULL);

    HRESULT hres = S_OK;
    unsigned int outputNo = 0;
    while (SUCCEEDED(hres))
    {
        IDXGIOutput* pOutput = NULL;
        hres = targetAdapter->EnumOutputs(outputNo++, &pOutput);

        if (SUCCEEDED(hres) && pOutput)
        {
            DXGI_OUTPUT_DESC OutputDesc;
            pOutput->GetDesc(&OutputDesc);
            const RECT desktop = OutputDesc.DesktopCoordinates;
            const int centreX = (int)desktop.left + (int)(desktop.right - desktop.left) / 2;
            const int centreY = (int)desktop.top + (int)(desktop.bottom - desktop.top) / 2;
            const int winW = rect.right - rect.left;
            const int winH = rect.bottom - rect.top;
            int left = centreX - winW / 2;
            int right = left + winW;
            int top = centreY - winH / 2;
            int bottom = top + winH;
            rect.left = std::max(left, (int)desktop.left);
            rect.right = std::min(right, (int)desktop.right);
            rect.bottom = std::min(bottom, (int)desktop.bottom);
            rect.top = std::max(top, (int)desktop.top);

            // If there is more than one output, go with the first found.  Multi-monitor support could go here.
            return true;
        }
    }

    return false;
}

void DeviceManager_DX11::BeginFrame()
{
	DXGI_SWAP_CHAIN_DESC newSwapChainDesc;
	if (SUCCEEDED(m_SwapChain->GetDesc(&newSwapChainDesc)))
	{
		if (m_SwapChainDesc.Windowed != newSwapChainDesc.Windowed)
		{
			BackBufferResizing();

			m_SwapChainDesc = newSwapChainDesc;
			m_DeviceParams.backBufferWidth = newSwapChainDesc.BufferDesc.Width;
			m_DeviceParams.backBufferHeight = newSwapChainDesc.BufferDesc.Height;

			int srWidth = 0, srHeight = 0;
			if (newSwapChainDesc.Windowed && !SrTestSize(srWidth, srHeight))
				glfwSetWindowMonitor(m_Window, nullptr, 50, 50, newSwapChainDesc.BufferDesc.Width, newSwapChainDesc.BufferDesc.Height, 0);

			ResizeSwapChain();
			BackBufferResized();
		}

	}
}

void DeviceManager_DX11::ReportLiveObjects()
{
    nvrhi::RefCountPtr<IDXGIDebug> pDebug;
    DXGIGetDebugInterface1(0, IID_PPV_ARGS(&pDebug));

    if (pDebug)
        pDebug->ReportLiveObjects(DXGI_DEBUG_ALL, DXGI_DEBUG_RLO_DETAIL);
}

bool DeviceManager_DX11::CreateDeviceAndSwapChain()
{
    UINT windowStyle = m_DeviceParams.startFullscreen
        ? (WS_POPUP | WS_SYSMENU | WS_VISIBLE)
        : m_DeviceParams.startMaximized
            ? (WS_OVERLAPPEDWINDOW | WS_VISIBLE | WS_MAXIMIZE)
            : (WS_OVERLAPPEDWINDOW | WS_VISIBLE);

    RECT rect = { 0, 0, LONG(m_DeviceParams.backBufferWidth), LONG(m_DeviceParams.backBufferHeight) };
    AdjustWindowRect(&rect, windowStyle, FALSE);


    RefCountPtr<IDXGIAdapter> targetAdapter;
    
    if (m_DeviceParams.adapter)
    {
        targetAdapter = m_DeviceParams.adapter;
    }
    else
    {
        targetAdapter = FindAdapter(m_DeviceParams.adapterNameSubstring);

        if (!targetAdapter)
        {
            std::string adapterNameStr(m_DeviceParams.adapterNameSubstring.begin(), m_DeviceParams.adapterNameSubstring.end());

            donut::log::error("Could not find an adapter matching %s\n", adapterNameStr.c_str());
            return false;
        }
    }

    {
        DXGI_ADAPTER_DESC aDesc;
        targetAdapter->GetDesc(&aDesc);

        std::wstring adapterName = aDesc.Description;
        m_rendererString = std::string(adapterName.begin(), adapterName.end());

        m_IsNvidia = IsNvDeviceID(aDesc.VendorId);
    }


    int widthBefore;
    int heightBefore;
    glfwGetWindowSize(m_Window, &widthBefore, &heightBefore);

    if (MoveWindowOntoAdapter(targetAdapter, rect))
    {
        glfwSetWindowPos(m_Window, rect.left, rect.top);
    }

    int widthAfter;
    int heightAfter;
    glfwGetWindowSize(m_Window, &widthAfter, &heightAfter);
    if ((widthBefore != widthAfter) || (heightBefore != heightAfter))
    {
        glfwSetWindowSize(m_Window, widthBefore, heightBefore);
    }

    m_hWnd = glfwGetWin32Window(m_Window);

    HRESULT hr = E_FAIL;

    RECT clientRect;
    GetClientRect(m_hWnd, &clientRect);
    UINT width = clientRect.right - clientRect.left;
    UINT height = clientRect.bottom - clientRect.top;
    const std::wstring srTest = SrTestSetting();
    if (srTest.find(L";style=borderless;") != std::wstring::npos)
    {
        MONITORINFO monitor = { sizeof(monitor) };
        GetMonitorInfoW(MonitorFromWindow(m_hWnd, MONITOR_DEFAULTTONEAREST), &monitor);
        SetWindowLongPtrW(m_hWnd, GWL_STYLE, WS_POPUP | WS_VISIBLE);
        SetWindowPos(m_hWnd, HWND_TOP, monitor.rcMonitor.left, monitor.rcMonitor.top,
                     monitor.rcMonitor.right - monitor.rcMonitor.left, monitor.rcMonitor.bottom - monitor.rcMonitor.top,
                     SWP_FRAMECHANGED);
        GetClientRect(m_hWnd, &clientRect);
        width = clientRect.right;
        height = clientRect.bottom;
    }
    int srWidth = 0, srHeight = 0;
    if (SrTestSize(srWidth, srHeight))
    {
        width = srWidth;
        height = srHeight;
    }

    ZeroMemory(&m_SwapChainDesc, sizeof(m_SwapChainDesc));
    m_SwapChainDesc.BufferCount = m_DeviceParams.swapChainBufferCount;
    m_SwapChainDesc.BufferDesc.Width = width;
    m_SwapChainDesc.BufferDesc.Height = height;
    m_SwapChainDesc.BufferDesc.RefreshRate.Numerator = m_DeviceParams.refreshRate;
    m_SwapChainDesc.BufferDesc.RefreshRate.Denominator = 0;
    m_SwapChainDesc.BufferUsage = m_DeviceParams.swapChainUsage;
    m_SwapChainDesc.OutputWindow = m_hWnd;
    m_SwapChainDesc.SampleDesc.Count = m_DeviceParams.swapChainSampleCount;
    m_SwapChainDesc.SampleDesc.Quality = m_DeviceParams.swapChainSampleQuality;
    m_SwapChainDesc.Windowed = !m_DeviceParams.startFullscreen;
    m_SwapChainDesc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    m_SwapChainDesc.Flags = m_DeviceParams.allowModeSwitch ? DXGI_SWAP_CHAIN_FLAG_ALLOW_MODE_SWITCH : 0;
    if (srTest.find(L";create_fs;") != std::wstring::npos)
    {
        m_SwapChainDesc.Windowed = FALSE;
        m_SwapChainDesc.Flags = DXGI_SWAP_CHAIN_FLAG_ALLOW_MODE_SWITCH;
    }

    // swap=blt (a classic blt model swapchain), buffers=N, format=bgra | srgb (srgb needs swap=blt).
    if (srTest.find(L";swap=blt;") != std::wstring::npos)
        m_SwapChainDesc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
    if (const size_t at = srTest.find(L";buffers="); at != std::wstring::npos)
    {
        m_DeviceParams.swapChainBufferCount = static_cast<uint32_t>(_wtoi(srTest.c_str() + at + 9));
        m_SwapChainDesc.BufferCount = m_DeviceParams.swapChainBufferCount;
    }
    if (srTest.find(L";format=bgra;") != std::wstring::npos)
        m_DeviceParams.swapChainFormat = nvrhi::Format::SBGRA8_UNORM;

    // Special processing for sRGB swap chain formats.
    // DXGI will not create a swap chain with an sRGB format, but its contents will be interpreted as sRGB.
    // So we need to use a non-sRGB format here, but store the true sRGB format for later framebuffer creation.
    switch (m_DeviceParams.swapChainFormat)
    {
    case nvrhi::Format::SRGBA8_UNORM:
        m_SwapChainDesc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        break;
    case nvrhi::Format::SBGRA8_UNORM:
        m_SwapChainDesc.BufferDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        break;
    default:
        m_SwapChainDesc.BufferDesc.Format = nvrhi::d3d11::GetFormatMapping(m_DeviceParams.swapChainFormat).srvFormat;
        break;
    }

    if (srTest.find(L";format=srgb;") != std::wstring::npos)
        m_SwapChainDesc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM_SRGB;
    if (srTest.find(L";tearing;") != std::wstring::npos)
        m_SwapChainDesc.Flags |= DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING;

    UINT createFlags = 0;
    if (m_DeviceParams.enableDebugRuntime)
        createFlags |= D3D11_CREATE_DEVICE_DEBUG;

    FgTestBeforeDevice(FgTestSetting(), targetAdapter, m_DeviceParams.featureLevel);
    if (FgTestSetting().find(L",worker_first,") != std::wstring::npos)
    {
        // The first swapchain is created by a thread that ends; this one keeps pumping its window's messages meanwhile.
        hr = D3D11CreateDevice(targetAdapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, createFlags, &m_DeviceParams.featureLevel, 1,
                               D3D11_SDK_VERSION, &m_Device, NULL, &m_ImmediateContext);
        if (SUCCEEDED(hr))
        {
            struct Job { ID3D11Device* device; DXGI_SWAP_CHAIN_DESC* desc; IDXGISwapChain** out; HRESULT result; };
            Job job { m_Device, &m_SwapChainDesc, &m_SwapChain, E_FAIL };
            HANDLE thread = CreateThread(nullptr, 0, [](void* data) -> DWORD
                {
                    Job* work = static_cast<Job*>(data);
                    nvrhi::RefCountPtr<IDXGIFactory1> factory;
                    work->result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
                    if (SUCCEEDED(work->result))
                        work->result = factory->CreateSwapChain(work->device, work->desc, work->out);
                    return 0;
                }, &job, 0, nullptr);
            FgTestPumpUntil(thread);
            CloseHandle(thread);
            hr = job.result;
        }
        FgTestLog("worker_first", hr);
    }
    else if (FgTestSetting().find(L",device_before,") != std::wstring::npos)
    {
        static nvrhi::RefCountPtr<ID3D11Device> helper; // kept until the process ends
        hr = D3D11CreateDevice(targetAdapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, createFlags, &m_DeviceParams.featureLevel, 1,
                               D3D11_SDK_VERSION, &m_Device, NULL, &m_ImmediateContext);
        if (SUCCEEDED(hr))
            hr = D3D11CreateDevice(targetAdapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, 0, &m_DeviceParams.featureLevel, 1,
                                   D3D11_SDK_VERSION, &helper, NULL, NULL);
        nvrhi::RefCountPtr<IDXGIFactory1> factory;
        if (SUCCEEDED(hr))
            hr = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        if (SUCCEEDED(hr))
            hr = factory->CreateSwapChain(m_Device, &m_SwapChainDesc, &m_SwapChain);
        FgTestLog("device_before", hr);
    }
    else
    hr = D3D11CreateDeviceAndSwapChain(
        targetAdapter,          // pAdapter
        D3D_DRIVER_TYPE_UNKNOWN,// DriverType
        NULL,                   // Software
        createFlags,            // Flags
        &m_DeviceParams.featureLevel,   // pFeatureLevels
        1,                      // FeatureLevels
        D3D11_SDK_VERSION,      // SDKVersion
        &m_SwapChainDesc,       // pSwapChainDesc
        &m_SwapChain,           // ppSwapChain
        &m_Device,              // ppDevice
        NULL,                   // pFeatureLevel
        &m_ImmediateContext     // ppImmediateContext
    );
    
    if(FAILED(hr))
    {
        return false;
    }

    m_NvrhiDevice = nvrhi::DeviceHandle::Create(new nvrhi::d3d11::Device(&DefaultMessageCallback::GetInstance(), m_ImmediateContext));

    if (m_DeviceParams.enableNvrhiValidationLayer)
    {
        m_NvrhiDevice = nvrhi::DeviceHandle::Create(new nvrhi::validation::DeviceWrapper(m_NvrhiDevice));
    }

    bool ret = CreateRenderTarget();

    if(!ret)
    {
        return false;
    }

    return true;
}

void DeviceManager_DX11::DestroyDeviceAndSwapChain()
{
    s_srOnSize = nullptr; // wmresize: no handler while the game tears down
    m_rhiBackBuffer = nullptr;
    m_NvrhiDevice = nullptr;

    if (m_SwapChain)
    {
        m_SwapChain->SetFullscreenState(false, nullptr);
    }

    ReleaseRenderTarget();

    m_SwapChain = nullptr;
    m_ImmediateContext = nullptr;
    m_Device = nullptr;
}

bool DeviceManager_DX11::CreateRenderTarget()
{
    ReleaseRenderTarget();

    HRESULT hr;

    hr = m_SwapChain->GetBuffer(0, __uuidof(ID3D11Texture2D), (LPVOID*)&m_D3D11BackBuffer);
    if (FAILED(hr))
    {
        return false;
    }

    nvrhi::TextureDesc textureDesc;
    textureDesc.width = m_DeviceParams.backBufferWidth;
    textureDesc.height = m_DeviceParams.backBufferHeight;
    textureDesc.sampleCount = m_DeviceParams.swapChainSampleCount;
    textureDesc.sampleQuality = m_DeviceParams.swapChainSampleQuality;
    textureDesc.format = m_DeviceParams.swapChainFormat;
    textureDesc.debugName = "SwapChainBuffer";
    textureDesc.isRenderTarget = true;
    textureDesc.isUAV = false;

    m_rhiBackBuffer = m_NvrhiDevice->createHandleForNativeTexture(nvrhi::ObjectTypes::D3D11_Resource, static_cast<ID3D11Resource*>(m_D3D11BackBuffer.Get()), textureDesc);

    if (FAILED(hr))
    {
        return false;
    }

    return true;
}

void DeviceManager_DX11::ReleaseRenderTarget()
{
    m_rhiBackBuffer = nullptr;
    m_D3D11BackBuffer = nullptr;
}

void DeviceManager_DX11::ResizeSwapChain()
{
    ReleaseRenderTarget();

    if (!m_SwapChain)
        return;

    HRESULT hr;
    hr = m_SwapChain->ResizeBuffers(m_DeviceParams.swapChainBufferCount,
                                    m_DeviceParams.backBufferWidth,
                                    m_DeviceParams.backBufferHeight,
                                    m_SwapChainDesc.BufferDesc.Format,
                                    m_SwapChainDesc.Flags);

    if (FAILED(hr))
    {
        donut::log::fatal("ResizeBuffers failed");
    }

    bool ret = CreateRenderTarget();
    if (!ret)
    {
        donut::log::fatal("CreateRenderTarget failed");
    }
}

void DeviceManager_DX11::Present()
{
    // load=N (OPTISCALER_DEMO_FG_TEST): N copies of the back buffer before every present, GPU work that grows with the
    // game's resolution, for measurements with the GPU as the limit.
    static const int load = [] {
        const std::wstring text = FgTestSetting();
        const size_t at = text.find(L",load=");
        return at == std::wstring::npos ? 0 : _wtoi(text.c_str() + at + 6);
    }();
    if (load > 0 && m_D3D11BackBuffer)
    {
        static nvrhi::RefCountPtr<ID3D11Texture2D> scratch;
        static D3D11_TEXTURE2D_DESC held = {};
        D3D11_TEXTURE2D_DESC desc = {};
        m_D3D11BackBuffer->GetDesc(&desc);
        if (!scratch || desc.Width != held.Width || desc.Height != held.Height)
        {
            held = desc;
            desc.BindFlags = 0;
            desc.MiscFlags = 0;
            scratch = nullptr;
            m_Device->CreateTexture2D(&desc, nullptr, &scratch);
        }
        for (int i = 0; scratch && i < load; ++i)
        {
            m_ImmediateContext->CopyResource(scratch.Get(), m_D3D11BackBuffer.Get());
            m_ImmediateContext->CopyResource(m_D3D11BackBuffer.Get(), scratch.Get());
        }
    }
    static const bool mt = SrTestSetting().find(L";mt;") != std::wstring::npos;
    if (mt)
    {
        static bool started = false;
        if (!started)
        {
            started = true;
            nvrhi::RefCountPtr<ID3D11Multithread> protect;
            if (SUCCEEDED(m_ImmediateContext->QueryInterface(IID_PPV_ARGS(&protect))))
                protect->SetMultithreadProtected(TRUE);
            ID3D11DeviceContext* context = m_ImmediateContext.Get();
            std::thread([context] {
                for (;;)
                {
                    if (!s_srInPresent)
                    {
                        Sleep(0);
                        continue;
                    }
                    ID3D11ShaderResourceView* none = nullptr;
                    context->CSSetShaderResources(0, 1, &none);
                }
            }).detach();
            printf("sr_mt protected=1\n");
            fflush(stdout);
        }
        s_srInPresent = true;
    }
    static const bool wmResize = FgTestSetting().find(L",wmresize,") != std::wstring::npos;
    if (wmResize && !s_srPrevious)
    {
        s_srOnSize = [this] {
            IDXGISwapChain* chain = s_srReleasing ? s_srReleasing : m_SwapChain.Get();
            if (!chain)
                return;
            DXGI_SWAP_CHAIN_DESC now = {};
            if (s_srReleasing)
            {
                // What a handler with a pointer that is not yet null does.
                chain->AddRef();
                const HRESULT result = chain->ResizeBuffers(0, 0, 0, DXGI_FORMAT_UNKNOWN, m_SwapChainDesc.Flags);
                chain->Release();
                printf("sr_wmsize_releasing result=0x%08lX\n", result);
                fflush(stdout);
                return;
            }
            BackBufferResizing();
            ReleaseRenderTarget();
            m_ImmediateContext->ClearState();
            m_ImmediateContext->Flush();
            const HRESULT result = chain->ResizeBuffers(0, 0, 0, DXGI_FORMAT_UNKNOWN, m_SwapChainDesc.Flags);
            chain->GetDesc(&now);
            s_srTakenWidth = static_cast<int>(now.BufferDesc.Width);
            s_srTakenHeight = static_cast<int>(now.BufferDesc.Height);
            m_DeviceParams.backBufferWidth = now.BufferDesc.Width;
            m_DeviceParams.backBufferHeight = now.BufferDesc.Height;
            printf("sr_wmsize size=%dx%d result=0x%08lX\n", s_srTakenWidth, s_srTakenHeight, result);
            fflush(stdout);
            if (CreateRenderTarget())
                BackBufferResized();
        };
        s_srPrevious = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(m_hWnd, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(&SrSizeProc)));
    }
    // Tearing is refused in exclusive fullscreen (DXGI_ERROR_INVALID_CALL: nothing would be shown), so it is asked then.
    UINT presentFlags = 0;
    if (!m_DeviceParams.vsyncEnabled && (m_SwapChainDesc.Flags & DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING))
    {
        BOOL exclusive = FALSE;
        if (FAILED(m_SwapChain->GetFullscreenState(&exclusive, nullptr)) || !exclusive)
            presentFlags = DXGI_PRESENT_ALLOW_TEARING;
    }
    const HRESULT presented = m_SwapChain->Present(m_DeviceParams.vsyncEnabled ? 1 : 0, presentFlags);
    s_srInPresent = false;
    // A refused present shows nothing and changes no figure of the demo: said once under SR_TEST.
    static bool presentFailureSaid = false;
    if (FAILED(presented) && !presentFailureSaid && !SrTestSetting().empty())
    {
        presentFailureSaid = true;
        printf("sr_present_failed hr=0x%08lX\n", presented);
        fflush(stdout);
    }

    static const bool srState = !SrTestSetting().empty();
    static unsigned frame = 0;
    ++frame;
    if (srState)
        SrTestState(m_SwapChain.Get(), m_hWnd, frame);

    static const std::wstring setting = FgTestSetting();
    if (setting.empty())
        return;
    const auto due = [&](const wchar_t* action)
    { return setting.find(L"," + std::wstring(action) + L"@" + std::to_wstring(frame) + L",") != std::wstring::npos; };
    static int originalWidth = 0, originalHeight = 0;
    static const unsigned cycle = [] {
        const size_t at = setting.find(L",bbcycle=");
        return at == std::wstring::npos ? 0u : static_cast<unsigned>(_wtoi(setting.c_str() + at + 9));
    }();
    if (cycle != 0 && frame % cycle == 0 && s_srSizeStep < 99)
    {
        ++s_srSizeStep;
        int width = 0, height = 0;
        SrTestSize(width, height);
        printf("sr_cycle n=%d frame=%u size=%dx%d\n", s_srSizeStep + 1, frame, width, height);
        fflush(stdout);
    }
    if (due(L"resize"))
    {
        glfwGetWindowSize(m_Window, &originalWidth, &originalHeight);
        glfwSetWindowSize(m_Window, originalWidth + 160, originalHeight + 90);
        FgTestLog("resize", 0);
    }
    if (due(L"restoresize") && originalWidth != 0)
    {
        glfwSetWindowSize(m_Window, originalWidth, originalHeight);
        FgTestLog("restoresize", 0);
    }
    if (due(L"minimise"))
    {
        // Nothing is rendered while minimised, so another thread restores the window.
        const HWND window = m_hWnd;
        std::thread([window] { Sleep(1500); ShowWindowAsync(window, SW_RESTORE); FgTestLog("restore", 0); }).detach();
        glfwIconifyWindow(m_Window);
        FgTestLog("minimise", 0);
    }
    if (due(L"keepalive")) // one reference that is never given back: the swapchain outlives the device manager
    {
        m_SwapChain->AddRef();
        FgTestLog("keepalive", 0);
    }
    if (due(L"exit")) // the process ends with the frame generator running and nothing released
    {
        FgTestLog("exit", 0);
        fflush(stdout);
        ExitProcess(0);
    }
    if (due(L"modefs")) // the classic sequence of a game that picks a lower mode for exclusive fullscreen
    {
        DXGI_MODE_DESC mode = m_SwapChainDesc.BufferDesc;
        int width = static_cast<int>(mode.Width), height = static_cast<int>(mode.Height);
        SrTestSize(width, height);
        mode.Width = width;
        mode.Height = height;
        mode.RefreshRate = {};
        FgTestLog("resizetarget", m_SwapChain->ResizeTarget(&mode));
        if (srState)
            SrTestState(m_SwapChain.Get(), m_hWnd, frame); // the window as it is just before going fullscreen
        FgTestLog("fullscreen", m_SwapChain->SetFullscreenState(TRUE, nullptr));
    }
    // poll: another thread asks for the cursor and the window without pause.
    static bool polling = false;
    if (!polling && setting.find(L",poll,") != std::wstring::npos)
    {
        polling = true;
        const HWND window = m_hWnd;
        std::thread([window] {
            for (;;)
            {
                POINT at;
                RECT area;
                GetCursorPos(&at);
                GetClientRect(window, &area);
                GetWindowRect(window, &area);
                GetClipCursor(&area);
                ScreenToClient(window, &at);
            }
        }).detach();
    }
    // fscycle=N: fullscreen on / off every N frames, 400 changes.
    static const unsigned fsCycle = [] {
        const size_t at = setting.find(L",fscycle=");
        return at == std::wstring::npos ? 0u : static_cast<unsigned>(_wtoi(setting.c_str() + at + 9));
    }();
    static unsigned fsChanges = 0;
    if (fsCycle != 0 && frame % fsCycle == 0 && fsChanges < 400)
    {
        m_SwapChain->SetFullscreenState(fsChanges % 2 == 0, nullptr);
        if (++fsChanges % 50 == 0)
        {
            printf("sr_fscycle changes=%u\n", fsChanges);
            fflush(stdout);
        }
    }
    // The two usual orders of a mode change followed by ResizeBuffers(0,0).
    const bool modeA = due(L"modeA"), modeB = due(L"modeB");
    if (modeA || modeB)
    {
        DXGI_MODE_DESC mode = m_SwapChainDesc.BufferDesc;
        mode.Width = 960;
        mode.Height = 540;
        mode.RefreshRate = {};
        if (modeA)
        {
            FgTestLog("fullscreen", m_SwapChain->SetFullscreenState(TRUE, nullptr));
            FgTestLog("resizetarget", m_SwapChain->ResizeTarget(&mode));
        }
        else
        {
            FgTestLog("resizetarget", m_SwapChain->ResizeTarget(&mode));
            FgTestLog("fullscreen", m_SwapChain->SetFullscreenState(TRUE, nullptr));
        }
        BackBufferResizing();
        ReleaseRenderTarget();
        m_ImmediateContext->ClearState();
        m_ImmediateContext->Flush();
        FgTestLog("resizebuffers0", m_SwapChain->ResizeBuffers(0, 0, 0, DXGI_FORMAT_UNKNOWN, m_SwapChainDesc.Flags));
        DXGI_SWAP_CHAIN_DESC now = {};
        m_SwapChain->GetDesc(&now);
        s_srTakenWidth = static_cast<int>(now.BufferDesc.Width);
        s_srTakenHeight = static_cast<int>(now.BufferDesc.Height);
        m_DeviceParams.backBufferWidth = now.BufferDesc.Width;
        m_DeviceParams.backBufferHeight = now.BufferDesc.Height;
        printf("sr_taken size=%dx%d\n", s_srTakenWidth, s_srTakenHeight);
        fflush(stdout);
        if (CreateRenderTarget())
            BackBufferResized();
    }
    // A new swapchain of the game's window on the game's device, as recreate does it.
    const auto createAgain = [this](const char* action) {
        nvrhi::RefCountPtr<IDXGIFactory1> factory;
        HRESULT result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        DXGI_SWAP_CHAIN_DESC desc = m_SwapChainDesc;
        desc.BufferDesc.Width = m_DeviceParams.backBufferWidth;
        desc.BufferDesc.Height = m_DeviceParams.backBufferHeight;
        if (SUCCEEDED(result))
            result = factory->CreateSwapChain(m_Device, &desc, &m_SwapChain);
        FgTestLog(action, result);
        if (SUCCEEDED(result) && CreateRenderTarget())
            BackBufferResized();
    };
    const auto releaseTargets = [this] {
        BackBufferResizing();
        ReleaseRenderTarget();
        m_ImmediateContext->ClearState();
        m_ImmediateContext->Flush();
    };
    const auto pumpFor = [](DWORD milliseconds) {
        const DWORD end = GetTickCount() + milliseconds;
        MSG message;
        do
        {
            while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE))
                DispatchMessageW(&message);
            Sleep(5);
        } while (static_cast<int>(end - GetTickCount()) > 0);
    };
    // release_thread@N: another thread releases the swapchain while the window's thread waits for it.
    if (due(L"release_thread"))
    {
        releaseTargets();
        IDXGISwapChain* raw = m_SwapChain.Detach();
        const HANDLE thread = CreateThread(nullptr, 0, [](void* chain) -> DWORD {
            return static_cast<IDXGISwapChain*>(chain)->Release();
        }, raw, 0, nullptr);
        const DWORD start = GetTickCount();
        const DWORD waited = WaitForSingleObject(thread, 8000);
        const DWORD ms = GetTickCount() - start;
        DWORD left = 0xFFFFFFFF;
        GetExitCodeThread(thread, &left);
        printf("sr_release_thread result=%s ms=%lu references_left=%ld\n", waited == WAIT_OBJECT_0 ? "ok" : "deadlock", ms,
               waited == WAIT_OBJECT_0 ? static_cast<long>(left) : -1L);
        fflush(stdout);
        while (WaitForSingleObject(thread, 0) != WAIT_OBJECT_0)
            pumpFor(50);
        CloseHandle(thread);
        createAgain("release_thread_recreate");
    }
    // other_window@N: something subclasses the window above whoever was there, the game leaves fullscreen, and a second
    // window of its own goes fullscreen; the first window's messages must still reach the game's procedure.
    static WNDPROC bottomPrevious = nullptr, topPrevious = nullptr;
    static unsigned reached = 0;
    if (!bottomPrevious && setting.find(L",other_window@") != std::wstring::npos)
        bottomPrevious = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(m_hWnd, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(
            static_cast<WNDPROC>([](HWND window, UINT message, WPARAM wparam, LPARAM lparam) -> LRESULT {
                if (message == WM_APP + 7)
                    ++reached;
                return CallWindowProcW(bottomPrevious, window, message, wparam, lparam);
            }))));
    if (due(L"other_window"))
    {
        topPrevious = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(m_hWnd, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(
            static_cast<WNDPROC>([](HWND window, UINT message, WPARAM wparam, LPARAM lparam) -> LRESULT {
                return CallWindowProcW(topPrevious, window, message, wparam, lparam);
            }))));
        m_SwapChain->SetFullscreenState(FALSE, nullptr);
        releaseTargets();
        m_SwapChain = nullptr;
        const HWND other = CreateWindowExW(0, L"STATIC", L"OptiScaler diagnostic second window",
                                           WS_OVERLAPPEDWINDOW | WS_VISIBLE, 50, 50, 800, 600, nullptr, nullptr,
                                           GetModuleHandleW(nullptr), nullptr);
        {
            nvrhi::RefCountPtr<IDXGIFactory1> factory;
            nvrhi::RefCountPtr<IDXGISwapChain> chain;
            DXGI_SWAP_CHAIN_DESC desc = m_SwapChainDesc;
            desc.OutputWindow = other;
            desc.Windowed = TRUE;
            HRESULT result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
            if (SUCCEEDED(result))
                result = factory->CreateSwapChain(m_Device, &desc, &chain);
            if (SUCCEEDED(result))
                result = chain->SetFullscreenState(TRUE, nullptr);
            FgTestLog("other_window", result);
            pumpFor(300);
            const unsigned before = reached;
            SendMessageW(m_hWnd, WM_APP + 7, 0, 0);
            printf("sr_first_window reached=%u\n", reached - before);
            fflush(stdout);
            if (chain)
                chain->SetFullscreenState(FALSE, nullptr);
        }
        m_ImmediateContext->ClearState();
        m_ImmediateContext->Flush();
        DestroyWindow(other);
        createAgain("other_window_recreate");
    }
    // redevice@N: a new device with its own swapchain on the game's window shows one colour for a while.
    if (due(L"redevice"))
    {
        releaseTargets();
        m_SwapChain = nullptr;
        {
            nvrhi::RefCountPtr<ID3D11Device> device;
            nvrhi::RefCountPtr<ID3D11DeviceContext> context;
            nvrhi::RefCountPtr<IDXGISwapChain> chain;
            DXGI_SWAP_CHAIN_DESC desc = m_SwapChainDesc;
            desc.BufferDesc.Width = m_DeviceParams.backBufferWidth;
            desc.BufferDesc.Height = m_DeviceParams.backBufferHeight;
            HRESULT result = D3D11CreateDeviceAndSwapChain(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, nullptr, 0,
                                                           D3D11_SDK_VERSION, &desc, &chain, &device, nullptr, &context);
            FgTestLog("redevice", result);
            for (int i = 0; SUCCEEDED(result) && i < 300; ++i)
            {
                nvrhi::RefCountPtr<ID3D11Texture2D> back;
                nvrhi::RefCountPtr<ID3D11RenderTargetView> target;
                if (FAILED(chain->GetBuffer(0, IID_PPV_ARGS(&back))) ||
                    FAILED(device->CreateRenderTargetView(back.Get(), nullptr, &target)))
                    break;
                const float colour[4] = { 0.1f, 0.6f, 0.2f, 1.0f };
                context->ClearRenderTargetView(target.Get(), colour);
                chain->Present(0, 0);
                if (i == 100)
                {
                    printf("sr_redevice showing=1\n");
                    fflush(stdout);
                }
                pumpFor(10);
            }
            if (context)
            {
                context->ClearState();
                context->Flush();
            }
        }
        createAgain("redevice_back");
    }
    // movewin@N: the game moves and resizes its own window. retarget@N: ResizeTarget only.
    if (due(L"movewin"))
        FgTestLog("movewin", SetWindowPos(m_hWnd, nullptr, 100, 100, 800, 600, SWP_NOZORDER) ? 0 : -1);
    if (due(L"retarget"))
    {
        DXGI_MODE_DESC mode = m_SwapChainDesc.BufferDesc;
        mode.Width = 960;
        mode.Height = 540;
        mode.RefreshRate = {};
        FgTestLog("retarget", m_SwapChain->ResizeTarget(&mode));
    }
    // waitflag@N: ResizeBuffers adds the latency waitable flag, which a swapchain cannot gain.
    if (due(L"waitflag"))
    {
        releaseTargets();
        FgTestLog("waitflag", m_SwapChain->ResizeBuffers(0, m_DeviceParams.backBufferWidth, m_DeviceParams.backBufferHeight,
                                                          DXGI_FORMAT_UNKNOWN,
                                                          m_SwapChainDesc.Flags ^ DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT));
        if (CreateRenderTarget())
            BackBufferResized();
    }
    // release@N: Release() with the pointer still set while it runs.
    if (due(L"release"))
    {
        releaseTargets();
        s_srReleasing = m_SwapChain.Detach();
        printf("sr_release left=%lu\n", s_srReleasing->Release());
        fflush(stdout);
        s_srReleasing = nullptr;
        pumpFor(500);
        createAgain("release_recreate");
    }
    // msaa4@N: the old swapchain goes, a multisampled one comes on the window. overlap@N: the new one is created before the
    // old one is released. Each shows one colour for a while.
    const bool multisampled = due(L"msaa4"), overlap = due(L"overlap");
    if (multisampled || overlap)
    {
        releaseTargets();
        nvrhi::RefCountPtr<IDXGISwapChain> old = m_SwapChain;
        m_SwapChain = nullptr;
        if (multisampled)
            old = nullptr;
        m_ImmediateContext->Flush();
        {
            nvrhi::RefCountPtr<IDXGIFactory1> factory;
            nvrhi::RefCountPtr<IDXGISwapChain> chain;
            DXGI_SWAP_CHAIN_DESC desc = m_SwapChainDesc;
            desc.BufferDesc.Width = m_DeviceParams.backBufferWidth;
            desc.BufferDesc.Height = m_DeviceParams.backBufferHeight;
            desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
            desc.BufferCount = 1;
            desc.Flags = 0;
            desc.SampleDesc.Count = multisampled ? 4 : 1;
            HRESULT result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
            if (SUCCEEDED(result))
                result = factory->CreateSwapChain(m_Device, &desc, &chain);
            FgTestLog(multisampled ? "msaa4" : "overlap", result);
            old = nullptr;
            m_ImmediateContext->Flush();
            for (int i = 0; SUCCEEDED(result) && i < 250; ++i)
            {
                nvrhi::RefCountPtr<ID3D11Texture2D> back;
                nvrhi::RefCountPtr<ID3D11RenderTargetView> target;
                if (FAILED(chain->GetBuffer(0, IID_PPV_ARGS(&back))) ||
                    FAILED(m_Device->CreateRenderTargetView(back, nullptr, &target)))
                    break;
                const float colour[4] = { 0.1f, 0.6f, 0.2f, 1.0f };
                m_ImmediateContext->ClearRenderTargetView(target, colour);
                const HRESULT presented = chain->Present(0, 0);
                if (i == 60)
                {
                    printf("sr_other showing=1 present=0x%08lX\n", presented);
                    fflush(stdout);
                }
                pumpFor(10);
            }
            m_ImmediateContext->Flush(); // nothing of it is bound; ClearState would desync the renderer's state cache
        }
        createAgain("other_back");
    }
    // minfull@N: fullscreen entered while minimised, then left.
    if (due(L"minfull"))
    {
        RECT before = {}, after = {};
        GetWindowRect(m_hWnd, &before);
        ShowWindow(m_hWnd, SW_MINIMIZE);
        pumpFor(300);
        FgTestLog("fullscreen", m_SwapChain->SetFullscreenState(TRUE, nullptr));
        pumpFor(300);
        ShowWindow(m_hWnd, SW_RESTORE); // the player comes back to the game while it is "fullscreen"
        pumpFor(300);
        FgTestLog("windowed", m_SwapChain->SetFullscreenState(FALSE, nullptr));
        pumpFor(300);
        GetWindowRect(m_hWnd, &after);
        printf("sr_minfull iconic=%d before=%ld,%ld,%ld,%ld after=%ld,%ld,%ld,%ld\n", IsIconic(m_hWnd) ? 1 : 0, before.left, before.top, before.right, before.bottom,
               after.left, after.top, after.right, after.bottom);
        fflush(stdout);
    }
    // badhandle@N: a deliberate mistake, to see that Application Verifier watches the run.
    if (due(L"badhandle"))
        FgTestLog("badhandle", CloseHandle(reinterpret_cast<HANDLE>(static_cast<uintptr_t>(0x12344))) ? 0 : -1);
    // assoc0@N: the game gives DXGI its Alt+Enter back after creating the swapchain.
    if (due(L"assoc0"))
    {
        nvrhi::RefCountPtr<IDXGIFactory> factory;
        HRESULT result = m_SwapChain->GetParent(IID_PPV_ARGS(&factory));
        if (SUCCEEDED(result))
            result = factory->MakeWindowAssociation(m_hWnd, 0);
        FgTestLog("assoc0", result);
    }
    if (due(L"fullscreen"))
        FgTestLog("fullscreen", m_SwapChain->SetFullscreenState(TRUE, nullptr));
    if (due(L"windowed"))
        FgTestLog("windowed", m_SwapChain->SetFullscreenState(FALSE, nullptr));
    if (due(L"second"))
    {
        nvrhi::RefCountPtr<IDXGIFactory1> factory;
        nvrhi::RefCountPtr<IDXGISwapChain> other;
        HRESULT result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        DXGI_SWAP_CHAIN_DESC desc = m_SwapChainDesc;
        if (SUCCEEDED(result))
            result = factory->CreateSwapChain(m_Device, &desc, &other);
        FgTestLog("second", result);
    }
    if (due(L"restrict"))
    {
        // A swapchain restricted to one output, on a window of its own.
        const HWND window = CreateWindowExW(0, L"STATIC", L"OptiScaler diagnostic restricted", WS_OVERLAPPEDWINDOW, 0, 0, 640, 360,
                                            nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
        HRESULT result = E_FAIL;
        {
            nvrhi::RefCountPtr<IDXGIFactory2> factory;
            nvrhi::RefCountPtr<IDXGIDevice> dxgiDevice;
            nvrhi::RefCountPtr<IDXGIAdapter> adapter;
            nvrhi::RefCountPtr<IDXGIOutput> output;
            nvrhi::RefCountPtr<IDXGISwapChain1> other;
            result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
            if (SUCCEEDED(result))
                result = m_Device->QueryInterface(IID_PPV_ARGS(&dxgiDevice));
            if (SUCCEEDED(result))
                result = dxgiDevice->GetAdapter(&adapter);
            if (SUCCEEDED(result))
                result = adapter->EnumOutputs(0, &output);
            DXGI_SWAP_CHAIN_DESC1 desc = {};
            desc.Width = 640;
            desc.Height = 360;
            desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
            desc.SampleDesc.Count = 1;
            desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
            desc.BufferCount = 2;
            desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
            if (SUCCEEDED(result))
                result = factory->CreateSwapChainForHwnd(m_Device, window, &desc, nullptr, output, &other);
        }
        m_ImmediateContext->Flush();
        DestroyWindow(window);
        FgTestLog("restrict", result);
    }
    if (due(L"recreate"))
    {
        BackBufferResizing();
        ReleaseRenderTarget();
        m_SwapChain = nullptr;
        m_ImmediateContext->ClearState();
        m_ImmediateContext->Flush();
        nvrhi::RefCountPtr<IDXGIFactory1> factory;
        HRESULT result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        DXGI_SWAP_CHAIN_DESC desc = m_SwapChainDesc;
        desc.BufferDesc.Width = m_DeviceParams.backBufferWidth;
        desc.BufferDesc.Height = m_DeviceParams.backBufferHeight;
        if (SUCCEEDED(result))
            result = factory->CreateSwapChain(m_Device, &desc, &m_SwapChain);
        FgTestLog("recreate", result);
        if (SUCCEEDED(result) && CreateRenderTarget())
            BackBufferResized();
    }
    // S4: the game window's swapchain is released and created again with a description of another kind.
    const bool blt = due(L"recreate_blt"), msaa = due(L"recreate_msaa"), scaling = due(L"hwnd_scaling"),
               alpha = due(L"hwnd_alpha"), stereo = due(L"hwnd_stereo");
    if (blt || msaa || scaling || alpha || stereo)
    {
        BackBufferResizing();
        ReleaseRenderTarget();
        m_SwapChain = nullptr;
        m_ImmediateContext->ClearState();
        m_ImmediateContext->Flush();
        nvrhi::RefCountPtr<IDXGIFactory2> factory;
        HRESULT result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        DXGI_SWAP_CHAIN_DESC desc = m_SwapChainDesc;
        desc.BufferDesc.Width = m_DeviceParams.backBufferWidth;
        desc.BufferDesc.Height = m_DeviceParams.backBufferHeight;
        if (SUCCEEDED(result) && (blt || msaa))
        {
            desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
            desc.SampleDesc.Count = msaa ? 4 : 1;
            desc.BufferCount = 1;
            result = factory->CreateSwapChain(m_Device, &desc, &m_SwapChain);
        }
        else if (SUCCEEDED(result))
        {
            DXGI_SWAP_CHAIN_DESC1 desc1 = {};
            desc1.Width = desc.BufferDesc.Width;
            desc1.Height = desc.BufferDesc.Height;
            desc1.Format = desc.BufferDesc.Format;
            desc1.SampleDesc.Count = 1;
            desc1.BufferUsage = desc.BufferUsage;
            desc1.BufferCount = desc.BufferCount;
            desc1.SwapEffect = desc.SwapEffect;
            desc1.Flags = desc.Flags;
            desc1.Scaling = scaling ? DXGI_SCALING_NONE : DXGI_SCALING_STRETCH;
            desc1.AlphaMode = alpha ? DXGI_ALPHA_MODE_PREMULTIPLIED : DXGI_ALPHA_MODE_UNSPECIFIED;
            desc1.Stereo = stereo;
            nvrhi::RefCountPtr<IDXGISwapChain1> created;
            result = factory->CreateSwapChainForHwnd(m_Device, m_hWnd, &desc1, nullptr, nullptr, &created);
            if (SUCCEEDED(result))
            {
                DXGI_SWAP_CHAIN_DESC1 seen = {};
                created->GetDesc1(&seen);
                printf("fg_test seen_scaling=%u seen_alpha=%u seen_stereo=%u\n", static_cast<unsigned>(seen.Scaling),
                       static_cast<unsigned>(seen.AlphaMode), static_cast<unsigned>(seen.Stereo));
                result = created->QueryInterface(IID_PPV_ARGS(&m_SwapChain));
            }
        }
        FgTestLog(blt ? "recreate_blt" : msaa ? "recreate_msaa" : scaling ? "hwnd_scaling" : alpha ? "hwnd_alpha" : "hwnd_stereo",
                  result);
        if (FAILED(result))
        {
            // The application goes on with the swapchain it had.
            result = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
            if (SUCCEEDED(result))
                result = factory->CreateSwapChain(m_Device, &desc, &m_SwapChain);
            FgTestLog("fallback_recreate", result);
        }
        if (SUCCEEDED(result) && CreateRenderTarget())
            BackBufferResized();
    }
}

DeviceManager *DeviceManager::CreateD3D11(void)
{
    return new DeviceManager_DX11();
}
