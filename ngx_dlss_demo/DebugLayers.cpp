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
#include <vector>

using Microsoft::WRL::ComPtr;

namespace
{
    // Every debug layer of this process writes its messages to the debugger output, whoever created the device. A vectored
    // handler sees that output, so devices the application has no pointer to (the add-on's D3D12 bridge) are covered too.
    SRWLOCK s_lock = SRWLOCK_INIT;
    FILE* s_file = nullptr;
    bool s_liveReport = false;
    std::map<std::tuple<std::string, std::string, int>, unsigned long long> s_counts;
    // D3D12 errors also by the names of the resources in the text, so that one id on another resource is a message of its own.
    constexpr size_t kResourceKeys = 256;
    std::map<std::tuple<std::string, int, std::string>, unsigned long long> s_resourceCounts; // severity, id, names
    bool s_resourceCapped = false;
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

    // Who called: module and offset of each frame. The message is raised on the thread of the offending call.
    void stack()
    {
        void* frames[62] = {};
        const USHORT count = CaptureStackBackTrace(0, 62, frames, nullptr);
        for (USHORT i = 0; i < count; ++i)
        {
            HMODULE module = nullptr;
            wchar_t path[MAX_PATH] = L"?";
            if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                   static_cast<const wchar_t*>(frames[i]), &module))
                GetModuleFileNameW(module, path, MAX_PATH);
            std::fprintf(s_file, "stack %u %ls+0x%llX\n", i, path,
                         static_cast<unsigned long long>(static_cast<char*>(frames[i]) - reinterpret_cast<char*>(module)));
        }
    }

    // The quoted names in "of resource (0x<address>:'name')", in order, never the address (a command list or queue named
    // elsewhere in the text is not the resource). A message without that phrase takes every quoted name after an address.
    std::string resource_names(const std::string& line)
    {
        const char* marker = line.find("of resource (0x") != std::string::npos ? "of resource (0x" : "(0x";
        std::string names;
        for (size_t at = line.find(marker); at != std::string::npos; at = line.find(marker, at + 3))
        {
            const size_t paren = line.find("(0x", at), open = line.find(":'", paren);
            const size_t end = open == std::string::npos ? std::string::npos : line.find("')", open + 2);
            if (end == std::string::npos || line.find(')', paren) < open)
                continue;
            names += (names.empty() ? "'" : ",'") + line.substr(open + 2, end - open - 2) + "'";
        }
        return names.empty() ? std::string("none") : names;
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
                bool newResource = false;
                if (api == "D3D12" && severity != "WARNING")
                {
                    const auto key = std::make_tuple(severity, id, resource_names(line));
                    const auto known = s_resourceCounts.find(key);
                    if (known != s_resourceCounts.end())
                        ++known->second;
                    else if (s_resourceCounts.size() < kResourceKeys)
                        newResource = s_resourceCounts.emplace(key, 1).second;
                    else
                        s_resourceCapped = true;
                }
                if (count == 1 || newResource)
                {
                    std::fprintf(s_file, "message api=%s severity=%s id=%d text=%s\n", api.c_str(), severity.c_str(), id, line.c_str());
                    if (api == "D3D12" && severity == "ERROR")
                        stack();
                }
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

    void note_frame(const char* what, unsigned index, const wchar_t* module, unsigned long long offset)
    {
        AcquireSRWLockExclusive(&s_lock);
        if (s_file != nullptr)
        {
            std::fprintf(s_file, "watch_%s %u %ls+0x%llX\n", what, index, module, offset);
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

    // Control "d3d12watch" (E1.14b2): which call submits a command list whose allocator was reset after the recording, and who
    // reset it. The vtables of the layer's own objects are patched, so every user of the process's D3D12 device is seen.
    namespace watch
    {
        SRWLOCK lock = SRWLOCK_INIT;
        std::map<void*, std::vector<void*>> resetStacks;   // allocator -> who reset it last
        std::map<void*, unsigned long long> resets;        // allocator -> number of resets
        std::map<void*, std::pair<void*, unsigned long long>> recorded; // list -> allocator, its reset count at the recording
        unsigned reports = 0;
        // A fence of our own per queue, signalled after each submission: an allocator reset before it is reached is in flight.
        std::map<ID3D12CommandQueue*, std::pair<ComPtr<ID3D12Fence>, UINT64>> fences;
        std::map<void*, std::pair<ID3D12Fence*, UINT64>> submitted; // allocator -> its last submission
        unsigned inflight = 0;
        unsigned long long executed = 0, unknown = 0; // lists submitted, and those never seen being recorded

        using AllocatorReset = HRESULT(STDMETHODCALLTYPE*)(ID3D12CommandAllocator*);
        using ListReset = HRESULT(STDMETHODCALLTYPE*)(ID3D12GraphicsCommandList*, ID3D12CommandAllocator*, ID3D12PipelineState*);
        using CreateList = HRESULT(STDMETHODCALLTYPE*)(ID3D12Device*, UINT, D3D12_COMMAND_LIST_TYPE, ID3D12CommandAllocator*,
                                                       ID3D12PipelineState*, REFIID, void**);
        using Execute = void(STDMETHODCALLTYPE*)(ID3D12CommandQueue*, UINT, ID3D12CommandList* const*);
        AllocatorReset allocatorReset;
        ListReset listReset;
        CreateList createList;
        Execute execute;

        std::vector<void*> here()
        {
            std::vector<void*> frames(40);
            frames.resize(CaptureStackBackTrace(1, 40, frames.data(), nullptr));
            return frames;
        }

        void print(const char* what, const std::vector<void*>& frames)
        {
            for (size_t i = 0; i < frames.size(); ++i)
            {
                HMODULE module = nullptr;
                wchar_t path[MAX_PATH] = L"?";
                if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                       static_cast<const wchar_t*>(frames[i]), &module))
                    GetModuleFileNameW(module, path, MAX_PATH);
                const wchar_t* name = wcsrchr(path, L'\\');
                note_frame(what, static_cast<unsigned>(i), name ? name + 1 : path,
                           static_cast<unsigned long long>(static_cast<char*>(frames[i]) - reinterpret_cast<char*>(module)));
            }
        }

        void record(void* list, void* allocator)
        {
            AcquireSRWLockExclusive(&lock);
            recorded[list] = { allocator, resets[allocator] };
            ReleaseSRWLockExclusive(&lock);
        }

        HRESULT STDMETHODCALLTYPE onAllocatorReset(ID3D12CommandAllocator* self)
        {
            const auto frames = here();
            AcquireSRWLockExclusive(&lock);
            ++resets[self];
            const auto use = submitted.find(self);
            const bool early = use != submitted.end() && use->second.first->GetCompletedValue() < use->second.second && inflight < 3;
            if (early)
                ++inflight;
            resetStacks[self] = frames;
            ReleaseSRWLockExclusive(&lock);
            if (early)
                print("inflight_reset", frames);
            return allocatorReset(self);
        }

        HRESULT STDMETHODCALLTYPE onListReset(ID3D12GraphicsCommandList* self, ID3D12CommandAllocator* allocator, ID3D12PipelineState* state)
        {
            record(self, allocator);
            return listReset(self, allocator, state);
        }

        HRESULT STDMETHODCALLTYPE onCreateList(ID3D12Device* self, UINT node, D3D12_COMMAND_LIST_TYPE type, ID3D12CommandAllocator* allocator,
                                               ID3D12PipelineState* state, REFIID riid, void** out)
        {
            const HRESULT result = createList(self, node, type, allocator, state, riid, out);
            if (SUCCEEDED(result) && out != nullptr && *out != nullptr)
                record(*out, allocator);
            return result;
        }

        void STDMETHODCALLTYPE onExecute(ID3D12CommandQueue* self, UINT count, ID3D12CommandList* const* lists)
        {
            for (UINT i = 0; i < count; ++i)
            {
                AcquireSRWLockExclusive(&lock);
                const auto found = recorded.find(lists[i]);
                ++executed;
                if (found == recorded.end() && ++unknown <= 3)
                {
                    ReleaseSRWLockExclusive(&lock);
                    print("unknown_list", here());
                    AcquireSRWLockExclusive(&lock);
                }
                const bool stale = found != recorded.end() && resets[found->second.first] != found->second.second && reports < 3;
                std::vector<void*> reset;
                if (stale)
                {
                    ++reports;
                    reset = resetStacks[found->second.first];
                }
                ReleaseSRWLockExclusive(&lock);
                if (stale)
                {
                    print("execute", here());
                    print("reset", reset);
                }
            }
            execute(self, count, lists);
            AcquireSRWLockExclusive(&lock);
            auto& own = fences[self];
            if (own.first == nullptr)
            {
                ComPtr<ID3D12Device> device;
                if (SUCCEEDED(self->GetDevice(IID_PPV_ARGS(&device))))
                    device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&own.first));
            }
            if (own.first != nullptr && SUCCEEDED(self->Signal(own.first.Get(), ++own.second)))
                for (UINT i = 0; i < count; ++i)
                    if (const auto found = recorded.find(lists[i]); found != recorded.end())
                        submitted[found->second.first] = { own.first.Get(), own.second };
            ReleaseSRWLockExclusive(&lock);
            if (executed % 200 < count)
            {
                char line[96];
                std::snprintf(line, sizeof(line), "watch_count executed=%llu unknown=%llu stale=%u", executed, unknown, reports);
                note(line);
            }
        }

        template <typename F> bool patch(void* object, size_t slot, F replacement, F& original)
        {
            void** entry = &(*static_cast<void***>(object))[slot];
            DWORD protection = 0;
            if (!VirtualProtect(entry, sizeof(void*), PAGE_READWRITE, &protection))
                return false;
            original = reinterpret_cast<F>(*entry);
            *entry = reinterpret_cast<void*>(replacement);
            VirtualProtect(entry, sizeof(void*), protection, &protection);
            return true;
        }

        void install()
        {
            static ComPtr<ID3D12Device> device = d3d12_device();
            // ReShade hands out proxies: its IID_UnwrappedObject gives the object that every user ends in.
            const GUID unwrapped = { 0x7f2c9a11, 0x3b4e, 0x4d6a, { 0x81, 0x2f, 0x5e, 0x9c, 0xd3, 0x7a, 0x1b, 0x42 } };
            if (ID3D12Device* native = nullptr; device != nullptr && SUCCEEDED(device->QueryInterface(unwrapped, reinterpret_cast<void**>(&native))))
            {
                device.Attach(native);
                note("control d3d12watch=native_device");
            }
            ComPtr<ID3D12CommandAllocator> allocator;
            ComPtr<ID3D12GraphicsCommandList> list;
            ComPtr<ID3D12CommandQueue> queue;
            const D3D12_COMMAND_QUEUE_DESC desc = {};
            bool ok = device != nullptr &&
                SUCCEEDED(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&allocator))) &&
                SUCCEEDED(device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator.Get(), nullptr, IID_PPV_ARGS(&list))) &&
                SUCCEEDED(device->CreateCommandQueue(&desc, IID_PPV_ARGS(&queue)));
            if (ok)
            {
                list->Close();
                ok = patch(allocator.Get(), 8, &onAllocatorReset, allocatorReset) && patch(list.Get(), 10, &onListReset, listReset) &&
                     patch(device.Get(), 12, &onCreateList, createList) && patch(queue.Get(), 10, &onExecute, execute);
            }
            note(ok ? "control d3d12watch=installed" : "control d3d12watch=failed");
        }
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
        else if (control == L"d3d12watch")
        {
            static bool installed = false; // run_control is called again later
            if (!installed)
            {
                installed = true;
                keep_adapter(device);
                watch::install();
            }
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
        for (const auto& [key, count] : s_resourceCounts)
            std::fprintf(s_file, "count_resource api=D3D12 severity=%s id=%d count=%llu resources=%s\n", std::get<0>(key).c_str(),
                std::get<1>(key), count, std::get<2>(key).c_str());
        std::fprintf(s_file, "resource_keys n=%zu capped=%u\n", s_resourceCounts.size(), s_resourceCapped ? 1u : 0u);
        std::fprintf(s_file, "finish keys=%zu\n", s_counts.size());
        std::fclose(s_file);
        s_file = nullptr;
        ReleaseSRWLockExclusive(&s_lock);
    }
}
