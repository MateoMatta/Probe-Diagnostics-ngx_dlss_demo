#include "DebugLayers.h"

#include <windows.h>
#include <d3d11.h>
#include <d3d12.h>
#include <d3d12sdklayers.h>
#include <dxgi1_6.h>
#include <dxgidebug.h>
#include <wrl/client.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <tuple>

using Microsoft::WRL::ComPtr;

namespace
{
    // Every debug layer of this process writes its messages to the debugger output, whoever created the device. A vectored
    // handler sees that output, so devices the application has no pointer to (the add-on's D3D12 bridge) are covered too.
    SRWLOCK s_lock = SRWLOCK_INIT;
    FILE* s_file = nullptr;
    bool s_liveReport = false;
    std::map<std::tuple<std::string, std::string, int>, unsigned long long> s_counts;
    ComPtr<IDXGIAdapter> s_adapter;
    ComPtr<ID3D12DebugDevice> s_debugDevice; // obtained while the application's device exists
    thread_local bool s_inside = false;
    ID3D11DeviceContext* s_context = nullptr; // immediate context of the application's device, kept for the process lifetime

    // The compute bindings at the moment a resource type mismatch is reported: which resources, formats and sizes they are.
    void describe(const char* kind, unsigned slot, ID3D11View* view, int viewFormat)
    {
        ComPtr<ID3D11Resource> resource;
        view->GetResource(&resource);
        D3D11_TEXTURE2D_DESC desc = {};
        ComPtr<ID3D11Texture2D> texture;
        if (resource != nullptr && SUCCEEDED(resource.As(&texture)))
            texture->GetDesc(&desc);
        wchar_t name[128] = {};
        UINT size = sizeof(name) - sizeof(wchar_t);
        if (resource == nullptr || FAILED(resource->GetPrivateData(WKPDID_D3DDebugObjectNameW, &size, name)))
            name[0] = 0;
        std::fprintf(s_file, "binding %s=%u view_format=%d resource=%p resource_format=%d size=%ux%u bind_flags=0x%X name=%ls\n",
            kind, slot, viewFormat, static_cast<void*>(resource.Get()), static_cast<int>(desc.Format), desc.Width, desc.Height,
            desc.BindFlags, name);
    }

    void dump_compute_bindings()
    {
        if (s_context == nullptr)
            return;
        for (unsigned slot = 0; slot < 12; ++slot)
        {
            ComPtr<ID3D11ShaderResourceView> srv;
            s_context->CSGetShaderResources(slot, 1, &srv);
            if (srv != nullptr)
            {
                D3D11_SHADER_RESOURCE_VIEW_DESC desc = {};
                srv->GetDesc(&desc);
                describe("cs_srv", slot, srv.Get(), static_cast<int>(desc.Format));
            }
        }
        for (unsigned slot = 0; slot < 8; ++slot)
        {
            ComPtr<ID3D11UnorderedAccessView> uav;
            s_context->CSGetUnorderedAccessViews(slot, 1, &uav);
            if (uav != nullptr)
            {
                D3D11_UNORDERED_ACCESS_VIEW_DESC desc = {};
                uav->GetDesc(&desc);
                describe("cs_uav", slot, uav.Get(), static_cast<int>(desc.Format));
            }
        }
    }

    void record(const char* text)
    {
        std::string api;
        for (const char* name : { "D3D11 ", "D3D12 ", "DXGI " })
            if (std::strncmp(text, name, std::strlen(name)) == 0)
                api.assign(name, std::strlen(name) - 1);
        if (api.empty())
            return;
        std::string line(text);
        for (char& c : line)
            if (c == '\r' || c == '\n' || c == '\t')
                c = ' ';
        const size_t start = api.size() + 1, colon = line.find(':', start);
        const std::string severity = colon == std::string::npos ? std::string() : line.substr(start, colon - start);
        int id = -1;
        const size_t hash = line.rfind('#');
        if (hash != std::string::npos)
            id = std::atoi(line.c_str() + hash + 1);

        AcquireSRWLockExclusive(&s_lock);
        if (s_file != nullptr)
        {
            if (s_liveReport)
                std::fprintf(s_file, "live %s\n", line.c_str());
            else if (severity == "CORRUPTION" || severity == "ERROR" || severity == "WARNING")
            {
                const unsigned long long count = ++s_counts[{ api, severity, id }];
                if (count == 1)
                    std::fprintf(s_file, "message api=%s severity=%s id=%d text=%s\n", api.c_str(), severity.c_str(), id, line.c_str());
                // Occurrences 1, 100 and 101: the first frames and the steady state (a pipeline alternates its history textures).
                if (api == "D3D11" && id == 361 && (count == 1 || count == 100 || count == 101))
                    dump_compute_bindings();
            }
            std::fflush(s_file);
        }
        ReleaseSRWLockExclusive(&s_lock);
    }

    LONG CALLBACK on_debug_output(EXCEPTION_POINTERS* info)
    {
        const EXCEPTION_RECORD* exception = info->ExceptionRecord;
        // Only the ANSI form: an unhandled wide form is raised again as this one.
        if (exception->ExceptionCode == DBG_PRINTEXCEPTION_C && exception->NumberParameters >= 2 && !s_inside)
        {
            s_inside = true;
            record(reinterpret_cast<const char*>(exception->ExceptionInformation[1]));
            s_inside = false;
        }
        return EXCEPTION_CONTINUE_SEARCH;
    }

    std::wstring variable(const wchar_t* name)
    {
        wchar_t value[MAX_PATH] = {};
        const DWORD size = GetEnvironmentVariableW(name, value, MAX_PATH);
        return size != 0 && size < MAX_PATH ? std::wstring(value) : std::wstring();
    }

    void note(const char* text)
    {
        AcquireSRWLockExclusive(&s_lock);
        if (s_file != nullptr)
        {
            std::fprintf(s_file, "%s\n", text);
            std::fflush(s_file);
        }
        ReleaseSRWLockExclusive(&s_lock);
    }

    ComPtr<ID3D12Device> d3d12_device()
    {
        ComPtr<ID3D12Device> device;
        const auto create = reinterpret_cast<PFN_D3D12_CREATE_DEVICE>(GetProcAddress(LoadLibraryW(L"d3d12.dll"), "D3D12CreateDevice"));
        if (create != nullptr && s_adapter != nullptr)
            create(s_adapter.Get(), D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device));
        return device;
    }
}

namespace debug_layers
{
    bool requested() { return !variable(L"OPTISCALER_DEMO_DEBUG_LAYERS").empty(); }

    void enable()
    {
        if (!requested() || _wfopen_s(&s_file, variable(L"OPTISCALER_DEMO_DEBUG_LAYERS").c_str(), L"w") != 0)
            return;
        AddVectoredExceptionHandler(1, on_debug_output);
        ComPtr<ID3D12Debug> debug;
        const auto get = reinterpret_cast<PFN_D3D12_GET_DEBUG_INTERFACE>(GetProcAddress(LoadLibraryW(L"d3d12.dll"), "D3D12GetDebugInterface"));
        const HRESULT result = get != nullptr ? get(IID_PPV_ARGS(&debug)) : E_NOINTERFACE;
        if (SUCCEEDED(result))
            debug->EnableDebugLayer();
        char line[64];
        std::snprintf(line, sizeof(line), "init d3d12_debug=%d hr=0x%08lX", SUCCEEDED(result) ? 1 : 0, static_cast<unsigned long>(result));
        note(line);
    }

    void keep_adapter(ID3D11Device* device)
    {
        ComPtr<IDXGIDevice> dxgi;
        if (s_adapter == nullptr && device != nullptr && SUCCEEDED(device->QueryInterface(IID_PPV_ARGS(&dxgi))))
            dxgi->GetAdapter(&s_adapter);
    }

    void prepare_report(ID3D11Device* device)
    {
        if (s_file == nullptr)
            return;
        // One D3D12 device exists per adapter: this is the add-on's when it has one, an empty new one otherwise. Created now
        // and not at the end: a device created after the application's would make ReShade load the add-on a second time.
        // The context kept for the binding dump would keep the device, and with it the add-on, loaded.
        if (s_context != nullptr)
        {
            s_context->Release();
            s_context = nullptr;
        }
        keep_adapter(device);
        const ComPtr<ID3D12Device> d3d12 = d3d12_device();
        if (d3d12 != nullptr)
            d3d12.As(&s_debugDevice);
        note(s_debugDevice != nullptr ? "d3d12_debug_device=1" : "d3d12_debug_device=0");
    }

    void run_control(ID3D11Device* device)
    {
        if (s_file != nullptr && s_context == nullptr && device != nullptr)
            device->GetImmediateContext(&s_context);
        const std::wstring control = variable(L"OPTISCALER_DEMO_DEBUG_CONTROL");
        if (control == L"verifier")
        {
            CloseHandle(reinterpret_cast<HANDLE>(static_cast<uintptr_t>(0xBAD0))); // a handle that was never opened
        }
        else if (control == L"d3d11")
        {
            const D3D11_BUFFER_DESC desc = {}; // zero bytes
            ComPtr<ID3D11Buffer> buffer;
            device->CreateBuffer(&desc, nullptr, &buffer);
        }
        else if (control == L"d3d12")
        {
            // A device of our own: nothing but the process output connects it to the result file.
            keep_adapter(device);
            const ComPtr<ID3D12Device> own = d3d12_device();
            ComPtr<ID3D12CommandAllocator> allocator;
            ComPtr<ID3D12GraphicsCommandList> list;
            if (own != nullptr && SUCCEEDED(own->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&allocator))) &&
                SUCCEEDED(own->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator.Get(), nullptr, IID_PPV_ARGS(&list))))
            {
                list->Close();
                list->Close(); // already closed
            }
        }
        else if (control == L"d3d12twice")
        {
            // A second creation on an adapter that already has a D3D12 device (they are one object): no vendor code at all.
            keep_adapter(device);
            const ComPtr<ID3D12Device> first = d3d12_device();
            note("control d3d12twice=first_created");
            const ComPtr<ID3D12Device> second = d3d12_device();
            note(first != nullptr && second != nullptr ? "control d3d12twice=second_created" : "control d3d12twice=no_device");
        }
        else if (control == L"amdext")
        {
            // The AMD driver's extension query on the AMD adapter, as OptiScaler's GPU identification does it: nothing of
            // the add-on's own takes part.
            ComPtr<IDXGIFactory1> factory;
            ComPtr<IDXGIAdapter1> adapter;
            if (SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))))
                for (UINT i = 0; factory->EnumAdapters1(i, &adapter) == S_OK; ++i, adapter.Reset())
                {
                    DXGI_ADAPTER_DESC1 desc = {};
                    adapter->GetDesc1(&desc);
                    if (desc.VendorId == 0x1002)
                        break;
                }
            const auto create = reinterpret_cast<PFN_D3D12_CREATE_DEVICE>(GetProcAddress(LoadLibraryW(L"d3d12.dll"), "D3D12CreateDevice"));
            ComPtr<ID3D12Device> amd;
            if (adapter == nullptr || create == nullptr || FAILED(create(adapter.Get(), D3D_FEATURE_LEVEL_12_0, IID_PPV_ARGS(&amd))))
                return note("control amdext=no_amd_device");
            note("control amdext=device_created");
            using Query = HRESULT(__cdecl*)(IUnknown*, REFIID, void**);
            const auto query = reinterpret_cast<Query>(GetProcAddress(LoadLibraryW(L"amdxc64.dll"), "AmdExtD3DCreateInterface"));
            const GUID factoryId = { 0x014937EC, 0x9288, 0x446F, { 0xA9, 0xAC, 0xD7, 0x5A, 0x8E, 0x3A, 0x98, 0x4F } };
            ComPtr<IUnknown> extension;
            if (query == nullptr)
                return note("control amdext=no_export");
            const HRESULT result = query(amd.Get(), factoryId, reinterpret_cast<void**>(extension.GetAddressOf()));
            char line[64];
            std::snprintf(line, sizeof(line), "control amdext=queried hr=0x%08lX", static_cast<unsigned long>(result));
            note(line);
        }
        else
            return;
        note("control done");
    }

    void finish()
    {
        if (s_file == nullptr)
            return;
        ComPtr<IDXGIDebug1> dxgiDebug;
        using GetDebug = HRESULT(WINAPI*)(UINT, REFIID, void**);
        if (const auto get = reinterpret_cast<GetDebug>(GetProcAddress(GetModuleHandleW(L"dxgi.dll"), "DXGIGetDebugInterface1")))
            get(0, IID_PPV_ARGS(&dxgiDebug));
        note("live_report begin d3d12");
        s_liveReport = true;
        if (s_debugDevice != nullptr)
            s_debugDevice->ReportLiveDeviceObjects(static_cast<D3D12_RLDO_FLAGS>(D3D12_RLDO_DETAIL | D3D12_RLDO_IGNORE_INTERNAL));
        s_liveReport = false;
        s_debugDevice.Reset();
        note("live_report begin dxgi");
        s_liveReport = true;
        if (dxgiDebug != nullptr)
            dxgiDebug->ReportLiveObjects(DXGI_DEBUG_ALL, static_cast<DXGI_DEBUG_RLO_FLAGS>(DXGI_DEBUG_RLO_DETAIL | DXGI_DEBUG_RLO_IGNORE_INTERNAL));
        s_liveReport = false;
        note(dxgiDebug != nullptr ? "live_report end dxgi_debug=1" : "live_report end dxgi_debug=0");
        AcquireSRWLockExclusive(&s_lock);
        for (const auto& [key, count] : s_counts)
            std::fprintf(s_file, "count api=%s severity=%s id=%d count=%llu\n", std::get<0>(key).c_str(), std::get<1>(key).c_str(),
                std::get<2>(key), count);
        std::fprintf(s_file, "finish keys=%zu\n", s_counts.size());
        std::fclose(s_file);
        s_file = nullptr;
        ReleaseSRWLockExclusive(&s_lock);
    }
}
