//----------------------------------------------------------------------------------
// File:        NGXWrapper.cpp
// SDK Version: 1.1
// Email:       DLSS_support@nvidia.com
// Site:        http://developer.nvidia.com/
//
// Copyright (c) 2019, NVIDIA CORPORATION. All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
//  * Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
//  * Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//  * Neither the name of NVIDIA CORPORATION nor the names of its
//    contributors may be used to endorse or promote products derived
//    from this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS ``AS IS'' AND ANY
// EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE COPYRIGHT OWNER OR
// CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
// EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
// PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
// PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
// OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//
//----------------------------------------------------------------------------------

#ifndef DONUT_WITH_NGX
#error This sample is to demonstrate NGX DLSS.  Please configure Donut via Cmake to use NGX by setting DONUT_WITH_NGX option to ON
#endif

#include <NGXWrapper.h>
#include "TemporalDiagnostics.h"
#if USE_DX11
#include "DebugLayers.h"
#endif
#include <donut/engine/View.h>
#include <donut/core/log.h>
#include <assert.h>
#include <string>
#include <thread>

#include <nvsdk_ngx.h>
#include <nvsdk_ngx_helpers.h>
#if USE_DX11
#include <d3d11.h>
#include <nvrhi/d3d11/d3d11.h>
#endif
#if USE_DX12
#include <d3d12.h>
#include <nvrhi/d3d12/d3d12.h>
#endif
#if USE_VK
#include <vulkan/vulkan.h>
#include <nvsdk_ngx_vk.h>
#include <nvrhi/vulkan.h>
#include <nvsdk_ngx_helpers_vk.h>
#endif

using namespace donut::math;
using namespace donut::engine;
using namespace donut::render;

#if USE_DX11
namespace
{
    // E1.14e1 test modes, one per run, off by default (OPTISCALER_DEMO_TEST_MODE). The switching ones act on evaluate 200.
    constexpr unsigned kTestEvaluate = 200;
    NVSDK_NGX_DLSS_Create_Params s_createParams;
    NVSDK_NGX_Handle* s_secondFeature = nullptr;
    unsigned s_testEvaluate = 0;

    bool testMode(const wchar_t* name)
    {
        static const std::wstring mode = []
        {
            wchar_t value[64] = {};
            const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_TEST_MODE", value, 64);
            return size != 0 && size < 64 ? L"," + std::wstring(value) + L"," : std::wstring();
        }();
        // A comma separated list: two modes can be combined (exit_process after another one).
        return mode.find(L"," + std::wstring(name) + L",") != std::wstring::npos;
    }
}
#endif

#if USE_DX11
#include <d3d12.h>
namespace
{
    constexpr const wchar_t* rwForeignPath = L".";

    // Test mode foreign_ngx: a module that is not Streamline starts NGX on D3D12 through the add-on's export, on a device
    // of its own, and shuts that device down again. Frame generation must go on as before.
    void CallAddonD3D12Ngx(const wchar_t* dataPath)
    {
        using InitExt = NVSDK_NGX_Result(NVSDK_CONV*)(unsigned long long, const wchar_t*, ID3D12Device*, NVSDK_NGX_Version,
                                                      const NVSDK_NGX_FeatureCommonInfo*);
        using Shutdown1 = NVSDK_NGX_Result(NVSDK_CONV*)(ID3D12Device*);
        const HMODULE addon = GetModuleHandleW(L"OptiScaler.addon64");
        const HMODULE d3d12 = LoadLibraryW(L"d3d12.dll");
        const auto create = d3d12 ? reinterpret_cast<PFN_D3D12_CREATE_DEVICE>(GetProcAddress(d3d12, "D3D12CreateDevice")) : nullptr;
        const auto init = addon ? reinterpret_cast<InitExt>(GetProcAddress(addon, "NVSDK_NGX_D3D12_Init_Ext")) : nullptr;
        const auto shutdown = addon ? reinterpret_cast<Shutdown1>(GetProcAddress(addon, "NVSDK_NGX_D3D12_Shutdown1")) : nullptr;
        ID3D12Device* device = nullptr;
        if (create == nullptr || init == nullptr || shutdown == nullptr ||
            FAILED(create(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device))))
        {
            donut::log::error("foreign_ngx: not possible (addon %p)", static_cast<void*>(addon));
            return;
        }
        const NVSDK_NGX_Result started = init(APP_ID, dataPath, device, NVSDK_NGX_Version_API, nullptr);
        const NVSDK_NGX_Result stopped = shutdown(device);
        donut::log::info("foreign_ngx: init = 0x%08x, shutdown1 = 0x%08x", started, stopped);
        device->Release();
    }
}
#endif

void NGXWrapper::InitializeNGX(nvrhi::IDevice* device, const wchar_t* rwLogsFolder)
{
    NVSDK_NGX_Result Result = NVSDK_NGX_Result_Fail;
#if USE_DX11
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
    {
        ID3D11Device* d3ddevice = m_Device->getNativeObject(nvrhi::ObjectTypes::D3D11_Device);
        Result = NVSDK_NGX_D3D11_Init(APP_ID, rwLogsFolder, d3ddevice);
    }
#endif

#if USE_DX12
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D12)
    {
        ID3D12Device* d3ddevice = m_Device->getNativeObject(nvrhi::ObjectTypes::D3D12_Device);
        Result = NVSDK_NGX_D3D12_Init(APP_ID, rwLogsFolder, d3ddevice);
    }
#endif

#if USE_VK
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::VULKAN)
    {
        VkDevice vkdevice = m_Device->getNativeObject(nvrhi::ObjectTypes::VK_Device);
        VkPhysicalDevice vkphysicaldevice = m_Device->getNativeObject(nvrhi::ObjectTypes::VK_PhysicalDevice);
        VkInstance vkinstance = m_Device->getNativeObject(nvrhi::ObjectTypes::VK_Instance);
         Result = NVSDK_NGX_VULKAN_Init(APP_ID, rwLogsFolder, vkinstance, vkphysicaldevice, vkdevice);
    }
#endif

    m_ngxInitialized = !NVSDK_NGX_FAILED(Result);
    if (!IsNGXInitialized())
    {
        if (Result == NVSDK_NGX_Result_FAIL_FeatureNotSupported || Result == NVSDK_NGX_Result_FAIL_PlatformError)
            log::info("NVIDIA NGX not available on this hardware/platform., code = 0x%08x, info: %ls", Result, GetNGXResultAsString(Result));
        else
            log::error("Failed to initialize NGX, error code = 0x%08x, info: %ls", Result, GetNGXResultAsString(Result));

        return;
    }

#if USE_DX11
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
    {
        Result = NVSDK_NGX_D3D11_GetCapabilityParameters(&m_ngxParameters);
    }
#endif

#if USE_DX12
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D12)
    {
        Result = NVSDK_NGX_D3D12_GetCapabilityParameters(&m_ngxParameters);
    }
#endif

#if USE_VK
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::VULKAN)
    {
        Result = NVSDK_NGX_VULKAN_GetCapabilityParameters(&m_ngxParameters);
    }
#endif

    if (NVSDK_NGX_FAILED(Result))
    {
        log::error("NVSDK_NGX_GetCapabilityParameters failed, code = 0x%08x, info: %ls", Result, GetNGXResultAsString(Result));
        ShutdownNGX();
        return;
    }

// Currently, the SDK and this sample are not in sync.  The sample is a bit forward looking,
// in this case.  This will likely be resolved very shortly, and therefore, the code below
// should be thought of as needed for a smooth user experience.
#if defined(NVSDK_NGX_Parameter_SuperSampling_NeedsUpdatedDriver)        \
    && defined (NVSDK_NGX_Parameter_SuperSampling_MinDriverVersionMajor) \
    && defined (NVSDK_NGX_Parameter_SuperSampling_MinDriverVersionMinor)

    // If NGX Successfully initialized then it should set those flags in return
    int needsUpdatedDriver = 0;
    unsigned int minDriverVersionMajor = 0;
    unsigned int minDriverVersionMinor = 0;
    NVSDK_NGX_Result ResultUpdatedDriver         = m_ngxParameters->Get(NVSDK_NGX_Parameter_SuperSampling_NeedsUpdatedDriver,    &needsUpdatedDriver);
    NVSDK_NGX_Result ResultMinDriverVersionMajor = m_ngxParameters->Get(NVSDK_NGX_Parameter_SuperSampling_MinDriverVersionMajor, &minDriverVersionMajor);
    NVSDK_NGX_Result ResultMinDriverVersionMinor = m_ngxParameters->Get(NVSDK_NGX_Parameter_SuperSampling_MinDriverVersionMinor, &minDriverVersionMinor);
    if (ResultUpdatedDriver == NVSDK_NGX_Result_Success &&
        ResultMinDriverVersionMajor == NVSDK_NGX_Result_Success &&
        ResultMinDriverVersionMinor == NVSDK_NGX_Result_Success)
    {
        if (needsUpdatedDriver)
        {
            log::error("NVIDIA DLSS cannot be loaded due to outdated driver. Minimum Driver Version required : %u.%u", minDriverVersionMajor, minDriverVersionMinor);

            ShutdownNGX();
            return;
        }
        else
        {
            log::info("NVIDIA DLSS Minimum driver version was reported as : %u.%u", minDriverVersionMajor, minDriverVersionMinor);
        }
    }
    else
    {
        log::info("NVIDIA DLSS Minimum driver version was not reported.");
    }

#endif

    int dlssAvailable  = 0;
    NVSDK_NGX_Result ResultDLSS = m_ngxParameters->Get(NVSDK_NGX_Parameter_SuperSampling_Available, &dlssAvailable);
    if (ResultDLSS != NVSDK_NGX_Result_Success || !dlssAvailable)
    {
        NVSDK_NGX_Result FeatureInitResult = NVSDK_NGX_Result_Fail;
        NVSDK_NGX_Parameter_GetI(m_ngxParameters, NVSDK_NGX_Parameter_SuperSampling_FeatureInitResult, (int*)&FeatureInitResult);
        log::error("NVIDIA DLSS not available on this hardward/platform., FeatureInitResult = 0x%08x, info: %ls", FeatureInitResult, GetNGXResultAsString(FeatureInitResult));
    }
    else
    {
        m_bDlssAvailable = true;
    }

    if (!m_bDlssAvailable)
    {
        log::error("DLSS not available. Shutting down NGX.");
        ShutdownNGX();
        return;
    }

    // Setup some debug filtering
#if USE_DX11 
    // E1.14e1 detector runs record every message themselves: no break on error (without a debugger it ends the process) and
    // no hidden message.
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11 && !debug_layers::requested())
    {
        ID3D11Debug* d3dDebug = nullptr;
        const auto pD3D11Device = static_cast<ID3D11Device*>(device->getNativeObject(nvrhi::ObjectTypes::D3D11_Device));
        if (SUCCEEDED(pD3D11Device->QueryInterface(__uuidof(ID3D11Debug), (void**)& d3dDebug)))
        {
            ID3D11InfoQueue* d3dInfoQueue = nullptr;
            if (SUCCEEDED(d3dDebug->QueryInterface(__uuidof(ID3D11InfoQueue), (void**)& d3dInfoQueue)))
            {
                d3dInfoQueue->SetBreakOnSeverity(D3D11_MESSAGE_SEVERITY_CORRUPTION, true);
                d3dInfoQueue->SetBreakOnSeverity(D3D11_MESSAGE_SEVERITY_ERROR, true);

                D3D11_MESSAGE_ID hide[] =
                {
                D3D11_MESSAGE_ID_DEVICE_OMSETRENDERTARGETS_HAZARD,
                D3D11_MESSAGE_ID_DEVICE_CSSETSHADERRESOURCES_HAZARD,
                // Add more message IDs here as needed
                };

                D3D11_INFO_QUEUE_FILTER filter;
                memset(&filter, 0, sizeof(filter));
                filter.DenyList.NumIDs = _countof(hide);
                filter.DenyList.pIDList = hide;
                d3dInfoQueue->AddStorageFilterEntries(&filter);

                d3dInfoQueue->Release();
            }
            d3dDebug->Release();
        }
    }
#endif

}

void NGXWrapper::ShutdownNGX()
{
    if (IsNGXInitialized())
    {
        m_Device->waitForIdle();

        if (m_dlssFeature != nullptr)
        {
            log::warning("Attempt to release NGX library before features have been released!  Releasing now but should check your code.");
            ReleaseDLSSFeatures();
        }

#if USE_DX11
        if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
        {
            NVSDK_NGX_D3D11_DestroyParameters(m_ngxParameters);
            NVSDK_NGX_D3D11_Shutdown1(nullptr);
        }
#endif
#if USE_DX12
        if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D12)
        {
            NVSDK_NGX_D3D12_DestroyParameters(m_ngxParameters);
            NVSDK_NGX_D3D12_Shutdown1(nullptr);
        }
#endif
#if USE_VK
        if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::VULKAN)
        {
            NVSDK_NGX_VULKAN_DestroyParameters(m_ngxParameters);
            NVSDK_NGX_VULKAN_Shutdown1(nullptr);
        }
#endif

        m_ngxInitialized = false;
    }
}

#ifdef _WIN32
bool NGXWrapper::FindAdapter(const std::wstring& targetName)
{
    if (m_Adapter != nullptr)
        return true;

    IDXGIFactory1*            DXGIFactory;
    HRESULT hres = CreateDXGIFactory1(IID_PPV_ARGS(&DXGIFactory));
    if (hres != S_OK)
    {
        donut::log::error("ERROR in CreateDXGIFactory.\n"
            "For more info, get log from debug D3D runtime: (1) Install DX SDK, and enable Debug D3D from DX Control Panel Utility. (2) Install and start DbgView. (3) Try running the program again.\n");
        return false;
    }

    unsigned int adapterNo = 0;
    while (SUCCEEDED(hres))
    {
        IDXGIAdapter* pAdapter;
        hres = DXGIFactory->EnumAdapters(adapterNo, &pAdapter);

        if (SUCCEEDED(hres))
        {
            DXGI_ADAPTER_DESC aDesc;
            pAdapter->GetDesc(&aDesc);

            // If no name is specified, return the first adapater.  This is the same behaviour as the
            // default specified for D3D11CreateDevice when no adapter is specified.
            if (targetName.length() == 0)
            {
                m_Adapter = pAdapter;
                return true;
            }

            std::wstring aName = aDesc.Description;

            if (aName.find(targetName) != std::string::npos)
            {
                m_Adapter = pAdapter;
                return true;
            }
        }

        adapterNo++;
    }

    return false;

}
#endif


bool NGXWrapper::InitializeDLSSFeatures(dm::int2 optimalRenderSize, dm::int2 displayOutSize, int isContentHDR, bool depthInverted, float depthScale, bool enableSharpening, bool enableAutoExposure, NVSDK_NGX_PerfQuality_Value qualValue, NVSDK_NGX_DLSS_Hint_Render_Preset renderPreset)
{
    if (!IsNGXInitialized() || !IsDLSSAvailable())
    {
        log::error("Attempt to InitializeDLSSFeature without NGX/DLSS being available.");
        return false;
    }

    unsigned int CreationNodeMask = 1;
    unsigned int VisibilityNodeMask = 1;
    NVSDK_NGX_Result ResultDLSS = NVSDK_NGX_Result_Fail;

    int MotionVectorResolutionLow = 1; // we let the Snippet do the upsampling of the motion vector
    // Next create features	
    int DlssCreateFeatureFlags = NVSDK_NGX_DLSS_Feature_Flags_None;
    DlssCreateFeatureFlags |= MotionVectorResolutionLow ? NVSDK_NGX_DLSS_Feature_Flags_MVLowRes : 0;
    DlssCreateFeatureFlags |= isContentHDR ? NVSDK_NGX_DLSS_Feature_Flags_IsHDR : 0;
    DlssCreateFeatureFlags |= depthInverted ? NVSDK_NGX_DLSS_Feature_Flags_DepthInverted : 0;
    DlssCreateFeatureFlags |= enableSharpening ? NVSDK_NGX_DLSS_Feature_Flags_DoSharpening : 0;
    DlssCreateFeatureFlags |= enableAutoExposure ? NVSDK_NGX_DLSS_Feature_Flags_AutoExposure : 0;

    NVSDK_NGX_DLSS_Create_Params DlssCreateParams;

    memset(&DlssCreateParams, 0, sizeof(DlssCreateParams));

    DlssCreateParams.Feature.InWidth = optimalRenderSize.x;
    DlssCreateParams.Feature.InHeight = optimalRenderSize.y;
    DlssCreateParams.Feature.InTargetWidth = displayOutSize.x;
    DlssCreateParams.Feature.InTargetHeight = displayOutSize.y;
    DlssCreateParams.Feature.InPerfQualityValue = qualValue;
    DlssCreateParams.InFeatureCreateFlags = DlssCreateFeatureFlags;

    // Select render preset (DL weights)
    NVSDK_NGX_Parameter_SetUI(m_ngxParameters, NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_DLAA, renderPreset);              // will remain the chosen weights after OTA
    NVSDK_NGX_Parameter_SetUI(m_ngxParameters, NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_Quality, renderPreset);           // ^
    NVSDK_NGX_Parameter_SetUI(m_ngxParameters, NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_Balanced, renderPreset);          // ^
    NVSDK_NGX_Parameter_SetUI(m_ngxParameters, NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_Performance, renderPreset);       // ^
    NVSDK_NGX_Parameter_SetUI(m_ngxParameters, NVSDK_NGX_Parameter_DLSS_Hint_Render_Preset_UltraPerformance, renderPreset);  // ^

#if USE_DX11
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
    {
        ID3D11DeviceContext* deviceContext = m_Device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);

        temporal_diagnostics::log_dlss_create_flags(static_cast<unsigned>(DlssCreateParams.InFeatureCreateFlags),
            (DlssCreateParams.InFeatureCreateFlags & NVSDK_NGX_DLSS_Feature_Flags_IsHDR) != 0);
        // render_vary needs it too: this DLSS refuses a render size below half the output.
        if (testMode(L"output_subrect") || testMode(L"render_vary"))
        {
            // The feature writes a region smaller than the output texture, at an offset.
            DlssCreateParams.Feature.InTargetWidth -= 128;
            DlssCreateParams.Feature.InTargetHeight -= 72;
            DlssCreateParams.InEnableOutputSubrects = true;
        }
        s_createParams = DlssCreateParams;
        // Actually create the features
        ResultDLSS = NGX_D3D11_CREATE_DLSS_EXT(deviceContext, &m_dlssFeature, m_ngxParameters, &DlssCreateParams);

        if (NVSDK_NGX_FAILED(ResultDLSS))
        {
            log::error("Failed to create DLSS Features = 0x%08x, info: %ls", ResultDLSS, GetNGXResultAsString(ResultDLSS));
            return false;
        }
    }
#endif
#if USE_DX12
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D12)
    {
        nvrhi::CommandListHandle commandList = m_Device->createCommandList();
        commandList->open();

        ID3D12GraphicsCommandList* d3d12CommandList = commandList->getNativeObject(nvrhi::ObjectTypes::D3D12_GraphicsCommandList);

        ResultDLSS = NGX_D3D12_CREATE_DLSS_EXT(d3d12CommandList, CreationNodeMask, VisibilityNodeMask, &m_dlssFeature, m_ngxParameters, &DlssCreateParams);

        commandList->close();

        if (NVSDK_NGX_FAILED(ResultDLSS))
        {
            log::error("Failed to create DLSS Features = 0x%08x, info: %ls", ResultDLSS, GetNGXResultAsString(ResultDLSS));
            return false;
        }

        m_Device->executeCommandList(commandList);
    }
#endif
#if USE_VK
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::VULKAN)
    {
        nvrhi::CommandListHandle commandList = m_Device->createCommandList();
        commandList->open();

        VkCommandBuffer vkCommandBuffer = commandList->getNativeObject(nvrhi::ObjectTypes::VK_CommandBuffer);

        ResultDLSS = NGX_VULKAN_CREATE_DLSS_EXT(vkCommandBuffer, CreationNodeMask, VisibilityNodeMask, &m_dlssFeature, m_ngxParameters, &DlssCreateParams);

        commandList->close();

        if (NVSDK_NGX_FAILED(ResultDLSS))
        {
            log::error("Failed to create DLSS Features = 0x%08x, info: %ls", ResultDLSS, GetNGXResultAsString(ResultDLSS));
            return false;
        }

        m_Device->executeCommandList(commandList);
    }
#endif

    m_bDlssAvailable = true;

    return m_bDlssAvailable;
}

void NGXWrapper::ReleaseDLSSFeatures()
{
    if (!IsNGXInitialized())
    {
        log::error("Attempt to ReleaseDLSSFeatures without NGX being initialized.");
        return;
    }

    m_Device->waitForIdle();

#if USE_DX11
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
    {
        if (s_secondFeature != nullptr)
        {
            NVSDK_NGX_D3D11_ReleaseFeature(s_secondFeature);
            s_secondFeature = nullptr;
        }
        NVSDK_NGX_Result ResultDLSS = (m_dlssFeature != nullptr) ? NVSDK_NGX_D3D11_ReleaseFeature(m_dlssFeature) : NVSDK_NGX_Result_Success;
        if (NVSDK_NGX_FAILED(ResultDLSS))
        {
                log::error("Failed to NVSDK_NGX_D3D11_ReleaseFeature, code = 0x%08x, info: %ls", ResultDLSS, GetNGXResultAsString(ResultDLSS));
        }
    }
#endif

#if USE_DX12
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D12)
    {
        NVSDK_NGX_Result ResultDLSS = (m_dlssFeature != nullptr) ? NVSDK_NGX_D3D12_ReleaseFeature(m_dlssFeature) : NVSDK_NGX_Result_Success;
        if (NVSDK_NGX_FAILED(ResultDLSS))
        {
            log::error("Failed to NVSDK_NGX_D3D12_ReleaseFeature, code = 0x%08x, info: %ls", ResultDLSS, GetNGXResultAsString(ResultDLSS));
        }

    }
#endif

#if USE_VK
    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::VULKAN)
    {
        NVSDK_NGX_Result ResultDLSS = (m_dlssFeature != nullptr) ? NVSDK_NGX_VULKAN_ReleaseFeature(m_dlssFeature) : NVSDK_NGX_Result_Success;
        if (NVSDK_NGX_FAILED(ResultDLSS))
        {
            log::error("Failed to NVSDK_NGX_D3D12_ReleaseFeature, code = 0x%08x, info: %ls", ResultDLSS, GetNGXResultAsString(ResultDLSS));
        }
    }
#endif

    m_dlssFeature = nullptr;    
}

// Not everything is returned from GET_OPTIMAL_SETTINGS as it is unneeded for this sample.  However, everything is 
// saved off for future use, since this sample should be updated as needed.
bool NGXWrapper::QueryOptimalSettings(uint2 inDisplaySize, NVSDK_NGX_PerfQuality_Value inQualValue, DlssRecommendedSettings *outRecommendedSettings)
{
    if (!IsNGXInitialized())
    {
        outRecommendedSettings->m_ngxRecommendedOptimalRenderSize = inDisplaySize;
        outRecommendedSettings->m_ngxDynamicMaximumRenderSize     = inDisplaySize;
        outRecommendedSettings->m_ngxDynamicMinimumRenderSize     = inDisplaySize;

        log::info("NGX was not initialized when querying Optimal Settings");
        return false;
    }

    NVSDK_NGX_Result Result = NGX_DLSS_GET_OPTIMAL_SETTINGS(m_ngxParameters,
        inDisplaySize.x, inDisplaySize.y, inQualValue,
        &outRecommendedSettings->m_ngxRecommendedOptimalRenderSize.x, &outRecommendedSettings->m_ngxRecommendedOptimalRenderSize.y,
        &outRecommendedSettings->m_ngxDynamicMaximumRenderSize.x, &outRecommendedSettings->m_ngxDynamicMaximumRenderSize.y,
        &outRecommendedSettings->m_ngxDynamicMinimumRenderSize.x, &outRecommendedSettings->m_ngxDynamicMinimumRenderSize.y,
        &outRecommendedSettings->m_ngxRecommendedSharpness);

    if (NVSDK_NGX_FAILED(Result))
    {
        outRecommendedSettings->m_ngxRecommendedOptimalRenderSize   = inDisplaySize;
        outRecommendedSettings->m_ngxDynamicMaximumRenderSize       = inDisplaySize;
        outRecommendedSettings->m_ngxDynamicMinimumRenderSize       = inDisplaySize;
        outRecommendedSettings->m_ngxRecommendedSharpness           = 0.0f;

        log::warning("Querying Optimal Settings failed! code = 0x%08x, info: %ls", Result, GetNGXResultAsString(Result));
        return false;
    }

    return true;
}

bool NGXWrapper::IsFeatureSupported(NVSDK_NGX_FeatureDiscoveryInfo* dis)
{
    NVSDK_NGX_Result             res;
    NVSDK_NGX_FeatureRequirement req;

#ifdef _WIN32
    if (!FindAdapter(L""))
    {
        return false;
    }

    res = NVSDK_NGX_UpdateFeature(&dis->Identifier, dis->FeatureID);
    // expect to fail for now. Don't check the return value until it's implemented.
    log::info("NVSDK_NGX_UpdateFeature returned 0x%08x info: %ls", res, GetNGXResultAsString(res));

    if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D12)
    {
        res = NVSDK_NGX_D3D12_GetFeatureRequirements(m_Adapter, dis, &req);
    }
    else if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
    {
        res = NVSDK_NGX_D3D11_GetFeatureRequirements(m_Adapter, dis, &req);
    }
    else
#endif
#if USE_VK
    {        
        VkDevice vkdevice = m_Device->getNativeObject(nvrhi::ObjectTypes::VK_Device);
        VkPhysicalDevice vkphysicaldevice = m_Device->getNativeObject(nvrhi::ObjectTypes::VK_PhysicalDevice);
        VkInstance vkinstance = m_Device->getNativeObject(nvrhi::ObjectTypes::VK_Instance);

        uint32_t nDeviceExtensions;
        VkExtensionProperties* deviceExtensions;
        res = NVSDK_NGX_VULKAN_GetFeatureDeviceExtensionRequirements(vkinstance, vkphysicaldevice, dis, &nDeviceExtensions, &deviceExtensions);
        if (res != NVSDK_NGX_Result_Success)
        {
            log::error("GetFeatureRequirements error: NVSDK_NGX_VULKAN_GetFeatureDeviceExtensionRequirements returned 0x%08x info: %ls\n", res, GetNGXResultAsString(res));
            return false;
        }
        else
        {
            log::info("NVSDK_NGX_VULKAN_GetFeatureDeviceExtensionRequirements returned %d device extension requirements: ", nDeviceExtensions);
            for (uint32_t i = 0; i < nDeviceExtensions; i++)
            {
                log::info("%s, ", deviceExtensions[i].extensionName);
            }
            log::info("\n");
        }

        uint32_t nInstanceExtensions;
        VkExtensionProperties* instanceExtensions;
        res = NVSDK_NGX_VULKAN_GetFeatureInstanceExtensionRequirements(dis, &nInstanceExtensions, &instanceExtensions);
        if (res != NVSDK_NGX_Result_Success)
        {
            log::info("GetFeatureRequirements error: NVSDK_NGX_VULKAN_GetFeatureInstanceExtensionRequirements returned 0x%08x info: %ls\n", res, GetNGXResultAsString(res));
            return 1;
        }
        else
        {
            log::info("NVSDK_NGX_VULKAN_GetFeatureInstanceExtensionRequirements returned %d instance extension requirements: ", nInstanceExtensions);
            for (uint32_t i = 0; i < nInstanceExtensions; i++)
            {
                log::info("%s, ", instanceExtensions[i].extensionName);
            }
            log::info("\n");
        }

        res = NVSDK_NGX_VULKAN_GetFeatureRequirements(vkinstance, vkphysicaldevice, dis, &req);
    }
#endif
    if (res != NVSDK_NGX_Result_Success && res != NVSDK_NGX_Result_FAIL_NotImplemented)
    {
        log::error("GetFeatureRequirements error: 0x%08x info: %ls\n", res, GetNGXResultAsString(res));
        return false;
    }
    
    log::info("GetFeatureRequirements returned 0x%08x: Min GPU Arch: 0x%08x MinOS: %s\n", req.FeatureSupported, req.MinHWArchitecture, req.MinOSVersion);
    
    return true;
}

#if USE_VK
NVSDK_NGX_Resource_VK TextureToResourceVK(nvrhi::ITexture * tex, nvrhi::TextureSubresourceSet subresources)
{
    nvrhi::TextureDesc desc = tex->GetDesc();
    NVSDK_NGX_Resource_VK resourceVK = {};


    bool isDepthTexture = (desc.format == nvrhi::Format::D16 ||
                           desc.format == nvrhi::Format::D24S8 ||
                           desc.format == nvrhi::Format::D32 ||
                           desc.format == nvrhi::Format::D32S8);

    // DLSS reads the depth texture as a shader resource so it has to be a read only view
    VkImageView imageView = tex->getNativeView(nvrhi::ObjectTypes::VK_ImageView, nvrhi::Format::UNKNOWN, subresources, isDepthTexture);
    VkFormat format = (VkFormat)nvrhi::vulkan::convertFormat(desc.format);
    VkImage image = tex->getNativeObject(nvrhi::ObjectTypes::VK_Image);

    // We need to pass the correct aspect mask to the SDK
    uint32_t aspectMask = isDepthTexture ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT;
    VkImageSubresourceRange subresourceRange = { aspectMask, subresources.baseMipLevel, subresources.numMipLevels, subresources.baseArraySlice, subresources.numArraySlices };

    return NVSDK_NGX_Create_ImageView_Resource_VK(imageView, image, subresourceRange, format, desc.width, desc.height, desc.isUAV);
}
#endif

// E1.14a (D12), opt-in by OPTISCALER_DEMO_DLSSD_GUIDES=1: the demo's real G-buffer of this frame, under the key names that
// NVIDIA's DLSS-RR helper uses (nvsdk_ngx_helpers_dlssd_d3d.h). Roughness is packed in normals.w. Specular holds F0 (emissive
// on emissive texels), not the EnvBRDF albedo the DLSS-RR guide asks for. Matrices: row major, row vectors, no jitter.
void NGXWrapper::PublishRayReconstructionGuides(nvrhi::ITexture* diffuseAlbedo, nvrhi::ITexture* specularAlbedo,
            nvrhi::ITexture* normalsRoughness, unsigned int baseX, unsigned int baseY, const dm::float4x4& worldToView,
            const dm::float4x4& viewToClip)
{
#if USE_DX11
    if (m_ngxParameters == nullptr || m_Device->getGraphicsAPI() != nvrhi::GraphicsAPI::D3D11)
        return;
    const auto resource = [](nvrhi::ITexture* texture) -> ID3D11Resource*
    {
        return texture->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource);
    };
    m_rrWorldToView = worldToView;
    m_rrViewToClip = viewToClip;
    m_ngxParameters->Set("DLSS.Input.DiffuseAlbedo", resource(diffuseAlbedo));
    m_ngxParameters->Set("DLSS.Input.SpecularAlbedo", resource(specularAlbedo));
    // Not set here: NVIDIA's DLSS evaluate helper rewrites every "GBuffer.*" key, so the normals go in through its parameters.
    m_rrNormals = resource(normalsRoughness);
    m_ngxParameters->Set("DLSS.Input.DiffuseAlbedo.Subrect.Base.X", baseX);
    m_ngxParameters->Set("DLSS.Input.DiffuseAlbedo.Subrect.Base.Y", baseY);
    m_ngxParameters->Set("DLSS.Input.SpecularAlbedo.Subrect.Base.X", baseX);
    m_ngxParameters->Set("DLSS.Input.SpecularAlbedo.Subrect.Base.Y", baseY);
    m_ngxParameters->Set("DLSS.Input.Normals.Subrect.Base.X", baseX);
    m_ngxParameters->Set("DLSS.Input.Normals.Subrect.Base.Y", baseY);
    m_ngxParameters->Set("WorldToViewMatrix", static_cast<void*>(&m_rrWorldToView));
    m_ngxParameters->Set("ViewToClipMatrix", static_cast<void*>(&m_rrViewToClip));
#endif
}

void NGXWrapper::EvaluateSuperSampling(nvrhi::ICommandList* commandList,
            nvrhi::ITexture* unresolvedColor,
            nvrhi::ITexture* resolvedColor,
            nvrhi::ITexture* motionVectors,
            nvrhi::ITexture* depth,
            nvrhi::ITexture* exposure,
            const ICompositeView& compositeView,
            bool bResetAccumulation,
            bool bUseNgxSdkExtApi,
            donut::math::float2 jitterOffset,
            donut::math::float2 mVScale)
{
    if (!IsDLSSAvailable())
    {
        log::error("DLSS is not available - could not evaluate SuperSampling");
        return;
    }

    assert(compositeView.GetNumChildViews(ViewType::PLANAR) == 1); // DLSS is simple?

    commandList->beginMarker("DLSS::DLSS");

    for (uint viewIndex = 0; viewIndex < compositeView.GetNumChildViews(ViewType::PLANAR); viewIndex++)
    {
        const IView* view = compositeView.GetChildView(ViewType::PLANAR, viewIndex);

        nvrhi::ViewportState viewportState = view->GetViewportState();

        for (uint viewportIndex = 0; viewportIndex < viewportState.viewports.size(); viewportIndex++)
        {
            int Reset = bResetAccumulation ? 1 : 0;

            NVSDK_NGX_Coordinates renderingOffset = {(unsigned int)viewportState.viewports[viewportIndex].minX,
                                                     (unsigned int)viewportState.viewports[viewportIndex].minY};
            NVSDK_NGX_Dimensions  renderingSize   = {(unsigned int)(viewportState.viewports[viewportIndex].maxX - viewportState.viewports[viewportIndex].minX),
                                                     (unsigned int)(viewportState.viewports[viewportIndex].maxY - viewportState.viewports[viewportIndex].minY)};

#if USE_DX11
            if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D11)
            {
                NVSDK_NGX_Result Result;

                ID3D11DeviceContext* d3dcontext = m_Device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
                ID3D11Resource* unresolvedColorResource = unresolvedColor->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource);
                ID3D11Resource* motionVectorsResource = motionVectors->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource);
                ID3D11Resource* resolvedColorResource = resolvedColor->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource);
                ID3D11Resource* depthResource = depth->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource);
                ID3D11Resource* exposureResource = exposure->getNativeObject(nvrhi::ObjectTypes::D3D11_Resource);

                const bool pauseReleased = testMode(L"eval_pause_released"); // the feature is released meanwhile: DLSS turned off
                if ((pauseReleased || testMode(L"eval_pause")) && s_testEvaluate == kTestEvaluate)
                {
                    // As a game does while a menu or the inventory is open: frames are presented for 1.5 s without any evaluate.
                    static ULONGLONG pausedAt = 0;
                    if (pausedAt == 0)
                    {
                        pausedAt = GetTickCount64();
                        if (pauseReleased)
                            NVSDK_NGX_D3D11_ReleaseFeature(m_dlssFeature);
                    }
                    if (GetTickCount64() - pausedAt < 1500)
                        continue;
                    if (pauseReleased)
                    {
                        const NVSDK_NGX_Result created = NGX_D3D11_CREATE_DLSS_EXT(d3dcontext, &m_dlssFeature, m_ngxParameters, &s_createParams);
                        log::info("DLSS feature created again after the pause, result = 0x%08x", created);
                    }
                }
                if (testMode(L"shutdown_present") && s_testEvaluate == kTestEvaluate)
                {
                    // A loading screen: frames are presented without any evaluate while another thread shuts NGX down,
                    // which is then started again (the application changed its settings).
                    static ULONGLONG shutdownAt = 0;
                    static std::thread shutdown;
                    if (shutdownAt == 0)
                    {
                        shutdownAt = GetTickCount64();
                        shutdown = std::thread([] { Sleep(300); NVSDK_NGX_D3D11_Shutdown1(nullptr); log::info("shutdown_present: NGX shut down"); });
                    }
                    if (GetTickCount64() - shutdownAt < 4000)
                        continue;
                    shutdown.join();
                    m_dlssFeature = nullptr;
                    InitializeNGX(m_Device, L".");
                    const int again = s_createParams.InFeatureCreateFlags;
                    InitializeDLSSFeatures(dm::int2(s_createParams.Feature.InWidth, s_createParams.Feature.InHeight),
                        dm::int2(s_createParams.Feature.InTargetWidth, s_createParams.Feature.InTargetHeight),
                        (again & NVSDK_NGX_DLSS_Feature_Flags_IsHDR) != 0, (again & NVSDK_NGX_DLSS_Feature_Flags_DepthInverted) != 0,
                        1.0f, (again & NVSDK_NGX_DLSS_Feature_Flags_DoSharpening) != 0,
                        (again & NVSDK_NGX_DLSS_Feature_Flags_AutoExposure) != 0, s_createParams.Feature.InPerfQualityValue);
                    log::info("shutdown_present: NGX started again");
                }
                ++s_testEvaluate;
                if (testMode(L"render_vary"))
                {
                    // A render size that changes every frame, never above the creation size, with the viewport's aspect.
                    renderingSize.Width -= (s_testEvaluate % 4) * 16;
                    renderingSize.Height -= (s_testEvaluate % 4) * 9;
                }
                NVSDK_NGX_D3D11_DLSS_Eval_Params D3D11DlssEvalParams;

                memset(&D3D11DlssEvalParams, 0, sizeof(D3D11DlssEvalParams));

                D3D11DlssEvalParams.Feature.pInColor = unresolvedColorResource;
                D3D11DlssEvalParams.Feature.pInOutput = resolvedColorResource;
                D3D11DlssEvalParams.pInDepth = depthResource;
                D3D11DlssEvalParams.pInMotionVectors = motionVectorsResource;
                D3D11DlssEvalParams.pInExposureTexture = exposureResource;
                D3D11DlssEvalParams.InJitterOffsetX = jitterOffset.x;
                D3D11DlssEvalParams.InJitterOffsetY = jitterOffset.y;
                D3D11DlssEvalParams.InReset = Reset;
                D3D11DlssEvalParams.InMVScaleX = mVScale.x;
                D3D11DlssEvalParams.InMVScaleY = mVScale.y;
                D3D11DlssEvalParams.InColorSubrectBase        = renderingOffset;
                D3D11DlssEvalParams.InDepthSubrectBase        = renderingOffset;
                D3D11DlssEvalParams.InTranslucencySubrectBase = renderingOffset;
                D3D11DlssEvalParams.InMVSubrectBase           = renderingOffset;
                D3D11DlssEvalParams.InRenderSubrectDimensions = renderingSize;
                // E1.14a: null unless PublishRayReconstructionGuides ran (the key "GBuffer.Normals").
                D3D11DlssEvalParams.GBufferSurface.pInAttrib[NVSDK_NGX_GBUFFER_NORMALS] = m_rrNormals;

                temporal_diagnostics::log_dlss_inputs(d3dcontext, unresolvedColorResource, resolvedColorResource, depthResource,
                    motionVectorsResource, exposureResource, renderingSize.Width, renderingSize.Height,
                    renderingOffset.X, renderingOffset.Y, D3D11DlssEvalParams.InJitterOffsetX,
                    D3D11DlssEvalParams.InJitterOffsetY, mVScale.x, mVScale.y,
                    Reset != 0);
                temporal_diagnostics::track_dlss_jitter(renderingSize.Width, renderingSize.Height, D3D11DlssEvalParams.InJitterOffsetX,
                    D3D11DlssEvalParams.InJitterOffsetY, Reset != 0);
                temporal_diagnostics::log_mv_sanity(d3dcontext, motionVectorsResource, renderingSize.Width, renderingSize.Height,
                    renderingOffset.X, renderingOffset.Y, mVScale.x, mVScale.y);
                temporal_diagnostics::log_jitter_projection(d3dcontext, view, renderingSize.Width, renderingSize.Height,
                    D3D11DlssEvalParams.InJitterOffsetX, D3D11DlssEvalParams.InJitterOffsetY);
                temporal_diagnostics::DlssEvalContract contract;
                {
                    const auto& p = D3D11DlssEvalParams;
                    contract.renderWidth = p.InRenderSubrectDimensions.Width;
                    contract.renderHeight = p.InRenderSubrectDimensions.Height;
                    const NVSDK_NGX_Coordinates* bases[] = { &p.InColorSubrectBase, &p.InDepthSubrectBase, &p.InMVSubrectBase,
                        &p.InTranslucencySubrectBase, &p.InBiasCurrentColorSubrectBase, &p.InOutputSubrectBase };
                    unsigned* targets[] = { contract.colorBase, contract.depthBase, contract.motionBase,
                        contract.translucencyBase, contract.biasColorBase, contract.outputBase };
                    for (size_t i = 0; i < 6; ++i) { targets[i][0] = bases[i]->X; targets[i][1] = bases[i]->Y; }
                    contract.jitter[0] = p.InJitterOffsetX; contract.jitter[1] = p.InJitterOffsetY;
                    contract.motionScale[0] = p.InMVScaleX; contract.motionScale[1] = p.InMVScaleY;
                    contract.reset = p.InReset;
                    contract.preExposure = p.InPreExposure;
                    contract.exposureScale = p.InExposureScale;
                    contract.frameTimeDeltaMs = p.InFrameTimeDeltaInMsec;
                    contract.indicatorInvertX = p.InIndicatorInvertXAxis;
                    contract.indicatorInvertY = p.InIndicatorInvertYAxis;
                    contract.toneMapperType = static_cast<int>(p.InToneMapperType);
                    contract.transparencyMask = p.pInTransparencyMask;
                    contract.biasCurrentColorMask = p.pInBiasCurrentColorMask;
                    contract.particleMask = p.pInIsParticleMask;
                    contract.animatedTextureMask = p.pInAnimatedTextureMask;
                    contract.motionVectors3D = p.pInMotionVectors3D;
                    contract.depthHighRes = p.pInDepthHighRes;
                    contract.positionViewSpace = p.pInPositionViewSpace;
                    contract.rayTracingHitDistance = p.pInRayTracingHitDistance;
                    contract.motionVectorsReflections = p.pInMotionVectorsReflections;
                    temporal_diagnostics::log_dlss_eval_contract(contract, view);
                }
                const bool outputTest = temporal_diagnostics::prepare_dlss_output_test(d3dcontext, resolvedColorResource);
                // E1.14e1 (test mode): evaluate with a block that never carried the creation parameters, as games may do.
                static const bool separateEvalParams = []
                {
                    wchar_t value[8] = {};
                    return GetEnvironmentVariableW(L"OPTISCALER_DEMO_EVAL_SEPARATE_PARAMS", value, 8) == 1 && value[0] == L'1';
                }();
                static NVSDK_NGX_Parameter* separateParams = nullptr;
                if (separateEvalParams && separateParams == nullptr)
                {
                    const NVSDK_NGX_Result allocated = NVSDK_NGX_D3D11_AllocateParameters(&separateParams);
                    log::info("Separate DLSS evaluate parameter block requested, result = 0x%08x", allocated);
                }
                NVSDK_NGX_Parameter* evalParams = separateParams != nullptr ? separateParams : m_ngxParameters;
                const bool smallerOutput = testMode(L"output_subrect") || testMode(L"render_vary");
                if (smallerOutput)
                    D3D11DlssEvalParams.InOutputSubrectBase = { 32, 18 };
                if (testMode(L"flags_change") && s_testEvaluate == kTestEvaluate)
                {
                    // The application's creation flags change while its handle stays.
                    NVSDK_NGX_Parameter_SetI(evalParams, NVSDK_NGX_Parameter_DLSS_Feature_Create_Flags,
                        s_createParams.InFeatureCreateFlags | NVSDK_NGX_DLSS_Feature_Flags_AutoExposure);
                }
                const bool queryOther = testMode(L"optimal_query_other"); // another quality mode than the created one
                if ((queryOther || testMode(L"optimal_query")) && s_testEvaluate == kTestEvaluate)
                {
                    // As a real game does: the optimal settings are asked for on the evaluate block. The answer is the RENDER size,
                    // left in OutWidth / OutHeight, the keys that held the output size at creation.
                    unsigned query[6] = {};
                    float sharpness = 0.0f;
                    unsigned before[3] = {}, after[3] = {};
                    int qualityBefore = -1, qualityAfter = -1;
                    const auto readBlock = [&](unsigned (&size)[3], int& mode)
                    {
                        NVSDK_NGX_Parameter_GetUI(evalParams, NVSDK_NGX_Parameter_Width, &size[0]);
                        NVSDK_NGX_Parameter_GetUI(evalParams, NVSDK_NGX_Parameter_OutWidth, &size[1]);
                        NVSDK_NGX_Parameter_GetUI(evalParams, NVSDK_NGX_Parameter_OutHeight, &size[2]);
                        NVSDK_NGX_Parameter_GetI(evalParams, NVSDK_NGX_Parameter_PerfQualityValue, &mode);
                    };
                    readBlock(before, qualityBefore);
                    const NVSDK_NGX_Result queried = NGX_DLSS_GET_OPTIMAL_SETTINGS(evalParams, s_createParams.Feature.InTargetWidth,
                        s_createParams.Feature.InTargetHeight,
                        queryOther ? NVSDK_NGX_PerfQuality_Value_Balanced : s_createParams.Feature.InPerfQualityValue, &query[0], &query[1], &query[2],
                        &query[3], &query[4], &query[5], &sharpness);
                    readBlock(after, qualityAfter);
                    temporal_diagnostics::log_dlss_optimal_query(static_cast<unsigned>(queried), before, after, qualityBefore, qualityAfter);
                    log::info("Optimal settings asked on the evaluate block, result = 0x%08x, size = %ux%u", queried, query[0], query[1]);
                }
                const bool secondKeep = testMode(L"second_feature"), secondAlternate = testMode(L"second_alternate"),
                           secondRelease = testMode(L"second_release");
                if ((secondKeep || secondAlternate || secondRelease) && s_testEvaluate == kTestEvaluate)
                {
                    // A second feature of the same size while the first one is still alive.
                    const NVSDK_NGX_Result created = NGX_D3D11_CREATE_DLSS_EXT(d3dcontext, &s_secondFeature, m_ngxParameters, &s_createParams);
                    log::info("Second DLSS feature requested, result = 0x%08x", created);
                    if (secondRelease && s_secondFeature != nullptr)
                    {
                        // The first one is released from another thread, then the new one takes its place.
                        std::thread([this] { NVSDK_NGX_D3D11_ReleaseFeature(m_dlssFeature); }).join();
                        m_dlssFeature = s_secondFeature;
                        s_secondFeature = nullptr;
                    }
                }
                NVSDK_NGX_Handle* evaluated = m_dlssFeature;
                if (s_secondFeature != nullptr && (secondKeep || (secondAlternate && (s_testEvaluate & 1) != 0)))
                    evaluated = s_secondFeature;
                if (testMode(L"exposure_alternate") && (s_testEvaluate & 1) != 0)
                    D3D11DlssEvalParams.pInExposureTexture = nullptr; // an application that binds exposure only on some frames
                if (testMode(L"exposure_scale"))
                    D3D11DlssEvalParams.InExposureScale = contract.exposureScale = 0.5f;
                std::thread ngxShutdown;
                if (testMode(L"shutdown_thread") && s_testEvaluate == kTestEvaluate)
                    ngxShutdown = std::thread([] { Sleep(50); NVSDK_NGX_D3D11_Shutdown1(nullptr); });
                Result = NGX_D3D11_EVALUATE_DLSS_EXT(d3dcontext, evaluated, evalParams, &D3D11DlssEvalParams);
                if (testMode(L"exit_process") && s_testEvaluate == 300)
                {
                    log::info("exit_process: ExitProcess with everything alive");
                    ExitProcess(0);
                }
                if (testMode(L"deferred_context") && s_testEvaluate == kTestEvaluate)
                {
                    ID3D11Device* d3ddevice = nullptr;
                    d3dcontext->GetDevice(&d3ddevice);
                    ID3D11DeviceContext* deferred = nullptr;
                    if (SUCCEEDED(d3ddevice->CreateDeferredContext(0, &deferred)))
                    {
                        const NVSDK_NGX_Result second = NGX_D3D11_EVALUATE_DLSS_EXT(deferred, evaluated, evalParams, &D3D11DlssEvalParams);
                        log::info("Deferred context evaluate, result = 0x%08x", second);
                        ID3D11CommandList* discarded = nullptr;
                        if (SUCCEEDED(deferred->FinishCommandList(FALSE, &discarded)))
                            discarded->Release(); // never executed
                        deferred->Release();
                    }
                    d3ddevice->Release();
                }
                if (s_testEvaluate == kTestEvaluate && (testMode(L"shutdown_thread") || testMode(L"shutdown_inline")))
                {
                    // The application shuts NGX down (on a second thread, or right after its evaluate) and starts it again.
                    if (ngxShutdown.joinable())
                        ngxShutdown.join();
                    else
                        NVSDK_NGX_D3D11_Shutdown1(nullptr);
                    m_dlssFeature = nullptr;
                    InitializeNGX(m_Device, L".");
                    const int flags = s_createParams.InFeatureCreateFlags;
                    InitializeDLSSFeatures(dm::int2(s_createParams.Feature.InWidth, s_createParams.Feature.InHeight),
                        dm::int2(s_createParams.Feature.InTargetWidth, s_createParams.Feature.InTargetHeight),
                        (flags & NVSDK_NGX_DLSS_Feature_Flags_IsHDR) != 0, (flags & NVSDK_NGX_DLSS_Feature_Flags_DepthInverted) != 0,
                        1.0f, (flags & NVSDK_NGX_DLSS_Feature_Flags_DoSharpening) != 0,
                        (flags & NVSDK_NGX_DLSS_Feature_Flags_AutoExposure) != 0, s_createParams.Feature.InPerfQualityValue);
                    evalParams = m_ngxParameters;
                }
                if (testMode(L"foreign_ngx") && s_testEvaluate == kTestEvaluate)
                    CallAddonD3D12Ngx(rwForeignPath);
                temporal_diagnostics::log_dlss_result(static_cast<unsigned>(Result));
                temporal_diagnostics::log_ngx_param_readback(evalParams, contract, unresolvedColorResource, resolvedColorResource,
                    depthResource, motionVectorsResource);
                if (smallerOutput)
                    temporal_diagnostics::log_dlss_output_hash(d3dcontext, resolvedColorResource, 32, 18,
                        s_createParams.Feature.InTargetWidth, s_createParams.Feature.InTargetHeight);
                else
                    temporal_diagnostics::log_dlss_output_hash(d3dcontext, resolvedColorResource);
                temporal_diagnostics::verify_dlss_gpu_pipeline(d3dcontext, resolvedColorResource, !NVSDK_NGX_FAILED(Result));
                temporal_diagnostics::verify_dlss_resize_gpu(d3dcontext, resolvedColorResource, !NVSDK_NGX_FAILED(Result));
                if (outputTest)
                    temporal_diagnostics::verify_dlss_output_test(d3dcontext, resolvedColorResource, !NVSDK_NGX_FAILED(Result));

                if (NVSDK_NGX_FAILED(Result) )
                {
                    log::error("Failed to NVSDK_NGX_D3D11_EvaluateFeature for DLSS, code = 0x%08x, info: %ls", Result, GetNGXResultAsString(Result));
                }
            }
#endif
#if USE_DX12
            if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::D3D12)
            {
                commandList->endTrackingTextureState(unresolvedColor, nvrhi::AllSubresources, nvrhi::ResourceStates::SHADER_RESOURCE);
                commandList->endTrackingTextureState(resolvedColor, nvrhi::AllSubresources, nvrhi::ResourceStates::UNORDERED_ACCESS);
                commandList->endTrackingTextureState(motionVectors, nvrhi::AllSubresources, nvrhi::ResourceStates::SHADER_RESOURCE);

                NVSDK_NGX_Result Result;
                
                ID3D12GraphicsCommandList* d3dcommandList = commandList->getNativeObject(nvrhi::ObjectTypes::D3D12_GraphicsCommandList);
                ID3D12Resource* unresolvedColorResource = unresolvedColor->getNativeObject(nvrhi::ObjectTypes::D3D12_Resource);
                ID3D12Resource* motionVectorsResource = motionVectors->getNativeObject(nvrhi::ObjectTypes::D3D12_Resource);
                ID3D12Resource* resolvedColorResource = resolvedColor->getNativeObject(nvrhi::ObjectTypes::D3D12_Resource);
                ID3D12Resource* depthResource = depth->getNativeObject(nvrhi::ObjectTypes::D3D12_Resource);
                ID3D12Resource* exposureResource = exposure->getNativeObject(nvrhi::ObjectTypes::D3D12_Resource);

                NVSDK_NGX_D3D12_DLSS_Eval_Params D3D12DlssEvalParams;

                memset(&D3D12DlssEvalParams, 0, sizeof(D3D12DlssEvalParams));

                D3D12DlssEvalParams.Feature.pInColor = unresolvedColorResource;
                D3D12DlssEvalParams.Feature.pInOutput = resolvedColorResource;
                D3D12DlssEvalParams.pInDepth = depthResource;
                D3D12DlssEvalParams.pInMotionVectors = motionVectorsResource;
                D3D12DlssEvalParams.pInExposureTexture = exposureResource;
                D3D12DlssEvalParams.InJitterOffsetX = jitterOffset.x;
                D3D12DlssEvalParams.InJitterOffsetY = jitterOffset.y;
                D3D12DlssEvalParams.InReset = Reset;
                D3D12DlssEvalParams.InMVScaleX = mVScale.x;
                D3D12DlssEvalParams.InMVScaleY = mVScale.y;
                D3D12DlssEvalParams.InColorSubrectBase        = renderingOffset;
                D3D12DlssEvalParams.InDepthSubrectBase        = renderingOffset;
                D3D12DlssEvalParams.InTranslucencySubrectBase = renderingOffset;
                D3D12DlssEvalParams.InMVSubrectBase           = renderingOffset;
                D3D12DlssEvalParams.InRenderSubrectDimensions = renderingSize;

                Result = NGX_D3D12_EVALUATE_DLSS_EXT(d3dcommandList, m_dlssFeature, m_ngxParameters, &D3D12DlssEvalParams);

                if (NVSDK_NGX_FAILED(Result))
                {
                    log::error("Failed to NVSDK_NGX_D3D12_EvaluateFeature for DLSS, code = 0x%08x, info: %ls", Result, GetNGXResultAsString(Result));
                }

                commandList->clearState();
            }
#endif
#if USE_VK
            if (m_Device->getGraphicsAPI() == nvrhi::GraphicsAPI::VULKAN)
            {
                commandList->endTrackingTextureState(unresolvedColor, nvrhi::AllSubresources, nvrhi::ResourceStates::SHADER_RESOURCE);
                commandList->endTrackingTextureState(resolvedColor, nvrhi::AllSubresources, nvrhi::ResourceStates::UNORDERED_ACCESS);
                commandList->endTrackingTextureState(motionVectors, nvrhi::AllSubresources, nvrhi::ResourceStates::SHADER_RESOURCE);
                commandList->endTrackingTextureState(depth, nvrhi::AllSubresources, nvrhi::ResourceStates::SHADER_RESOURCE);

                VkCommandBuffer vkcommandbuffer = commandList->getNativeObject(nvrhi::ObjectTypes::VK_CommandBuffer);
                nvrhi::TextureSubresourceSet subresources = view->GetSubresources();

                NVSDK_NGX_Resource_VK unresolvedColorResource = TextureToResourceVK(unresolvedColor, subresources);
                NVSDK_NGX_Resource_VK resolvedColorResource = TextureToResourceVK(resolvedColor, subresources);
                NVSDK_NGX_Resource_VK motionVectorsResource = TextureToResourceVK(motionVectors, subresources);
                NVSDK_NGX_Resource_VK depthResource = TextureToResourceVK(depth, subresources);
                NVSDK_NGX_Resource_VK exposureResource = TextureToResourceVK(exposure, subresources);

                NVSDK_NGX_Result Result;

                NVSDK_NGX_VK_DLSS_Eval_Params VkDlssEvalParams;

                memset(&VkDlssEvalParams, 0, sizeof(VkDlssEvalParams));

                VkDlssEvalParams.Feature.pInColor = &unresolvedColorResource;
                VkDlssEvalParams.Feature.pInOutput = &resolvedColorResource;
                VkDlssEvalParams.pInDepth = &depthResource;
                VkDlssEvalParams.pInMotionVectors = &motionVectorsResource;
                VkDlssEvalParams.pInExposureTexture = &exposureResource;
                VkDlssEvalParams.InJitterOffsetX = jitterOffset.x;
                VkDlssEvalParams.InJitterOffsetY = jitterOffset.y;
                VkDlssEvalParams.InReset = Reset;
                VkDlssEvalParams.InMVScaleX = mVScale.x;
                VkDlssEvalParams.InMVScaleY = mVScale.y;
                VkDlssEvalParams.InColorSubrectBase        = renderingOffset;
                VkDlssEvalParams.InDepthSubrectBase        = renderingOffset;
                VkDlssEvalParams.InTranslucencySubrectBase = renderingOffset;
                VkDlssEvalParams.InMVSubrectBase           = renderingOffset;
                VkDlssEvalParams.InRenderSubrectDimensions = renderingSize;

                Result = NGX_VULKAN_EVALUATE_DLSS_EXT(vkcommandbuffer, m_dlssFeature, m_ngxParameters, &VkDlssEvalParams);

                if (NVSDK_NGX_FAILED(Result))
                {
                    log::error("Failed to NVSDK_NGX_VULKAN_EvaluateFeature for DLSS, code = 0x%08x, info: %ls", Result, GetNGXResultAsString(Result));
                }

                commandList->clearState();
            }
#endif
        }
    }

    commandList->endMarker();
}
