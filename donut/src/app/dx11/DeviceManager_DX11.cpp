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
#include <thread>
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

			if (newSwapChainDesc.Windowed)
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
    m_SwapChain->Present(m_DeviceParams.vsyncEnabled ? 1 : 0, 0);

    static const std::wstring setting = FgTestSetting();
    if (setting.empty())
        return;
    static unsigned frame = 0;
    ++frame;
    const auto due = [&](const wchar_t* action)
    { return setting.find(L"," + std::wstring(action) + L"@" + std::to_wstring(frame) + L",") != std::wstring::npos; };
    static int originalWidth = 0, originalHeight = 0;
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
