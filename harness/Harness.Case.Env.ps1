# Harness.Case.Env.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Per-case environment variables and demo launch preparation. Original V2 lines 856-952 moved as-is (only $PSScriptRoot -> $DemoRoot).
        $readback = $null
        if ($case.Readback) { $readback = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_READBACK', $readback, 'Process')
        $historyTest = $null
        if ($HistoryOnly -and $case.Name -eq 'history-taa') { $historyTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_TAA_HISTORY_TEST', $historyTest, 'Process')
        $taaInfluenceTest = $null
        if ($TaaInfluenceOnly -and $case.Name -eq 'history-taa') { $taaInfluenceTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_TAA_INFLUENCE_TEST', $taaInfluenceTest, 'Process')
        $resizeSyncTest = $null
        if ($ResizeGpuOnly -and $case.Name -eq 'resource-resize-dlss') { $resizeSyncTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_DLSS_RESIZE_SYNC_TEST', $resizeSyncTest, 'Process')
        $resizeBindingTest = $null
        if ($ResizeBackBufferOnly) { $resizeBindingTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_RESIZE_BINDING_TEST', $resizeBindingTest, 'Process')
        $gbufferContentTest = $null
        if ($GBufferContentOnly) { $gbufferContentTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_GBUFFER_CONTENT_TEST', $gbufferContentTest, 'Process')
        $gbufferReferenceTest = $null
        if ($GBufferReferenceOnly) { $gbufferReferenceTest = '1' }
        if ($GBufferMaterialOnly) { $gbufferReferenceTest = '2' }
        if ($ToksvigOnly) { $gbufferReferenceTest = '3' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_GBUFFER_REFERENCE_TEST', $gbufferReferenceTest, 'Process')
        $jitterRasterTest = $null
        if ($JitterRasterOnly) { $jitterRasterTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_JITTER_RASTER_TEST', $jitterRasterTest, 'Process')
        $gbufferJitterTest = $null
        if ($GBufferJitterOnly) { $gbufferJitterTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_GBUFFER_JITTER_TEST', $gbufferJitterTest, 'Process')
        $sceneJitterTest = $null
        if ($SceneJitterOnly) { $sceneJitterTest = '1' }
        if ($ScenePhaseSweepOnly) { $sceneJitterTest = '2' }
        $sceneMipTest = $null
        if ($SceneMipOnly) { $sceneMipTest = '1' }
        if ($SceneSamplingOnly) { $sceneMipTest = '2' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_SCENE_MIP_TEST', $sceneMipTest, 'Process')
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_SCENE_JITTER_TEST', $sceneJitterTest, 'Process')
        $sceneCoverageTest = $null
        if ($SceneCoverageCapture) { $sceneCoverageTest = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_SCENE_COVERAGE_TEST', $sceneCoverageTest, 'Process')
        $envOpaqueCeilingValue = $null
        if ($SceneOpaqueCeilingOff) { $envOpaqueCeilingValue = '0' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_SCENE_OPAQUE_CEILING', $envOpaqueCeilingValue, 'Process')
        $envReverseViewValue = $null
        if ($SceneReverseView) { $envReverseViewValue = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_SCENE_REVERSE_VIEW', $envReverseViewValue, 'Process')
        $envIdentityValue = $null
        if ($GBufferIdentityOff) { $envIdentityValue = '0' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_GBUFFER_IDENTITY', $envIdentityValue, 'Process')
        $ngxObserve = $null
        if ($AddonNgxObserveOnly -and -not $AddonNgxObserveOff) { $ngxObserve = '1' }
        if ($AddonUpscaleEvalOnly -or $AddonUpscaleActive) { $ngxObserve = '1' }   # E1.11b evaluates from the observer hook
        if ($AddonLifecycleOnly -and $AddonNgxObserveOff) { $ngxObserve = $null }   # C6 control: the evaluation has no observer
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_NGX_OBSERVE', $ngxObserve, 'Process')
        # E1.8b: declared test-mode readback of depth/MV by the add-on (second opt-in variable; off whenever the observer is off).
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_NGX_READBACK', $ngxObserve, 'Process')
        # E1.9: add-on HUD locator (opt-in) and the demo-side negative control that skips the SetPrivateData tag.
        $hudObserve = $null
        if ($AddonHudObserveOnly -or $AddonLifecycleOnly) { $hudObserve = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_HUD_OBSERVE', $hudObserve, 'Process')
        $hudNoTag = $null
        if (($AddonHudObserveOnly -or $AddonLifecycleOnly) -and $AddonHudNoTag) { $hudNoTag = '1' }
        if ($AddonLifecycleOnly -and $AddonHudNoTagAfterResize) { $hudNoTag = '2' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_HUD_NO_TAG', $hudNoTag, 'Process')
        # E1.13 (C6): HUD samples after the resizes (demo and add-on), only for the lifecycle selector.
        $hudExtraFrames = $null
        if ($AddonLifecycleOnly) { $hudExtraFrames = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_HUD_EXTRA_FRAMES', $hudExtraFrames, 'Process')
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_HUD_EXTRA_FRAMES', $hudExtraFrames, 'Process')
        # E1.10: minimal core init (Config + State + core logger) in the add-on; -AddonCoreInitOff = negative control (variable unset).
        $coreInit = $null
        if ($AddonCoreInitOnly -and -not $AddonCoreInitOff) { $coreInit = '1' }
        if ($AddonUpscaleCreateOnly -or $AddonUpscaleEvalOnly -or $AddonUpscaleActive) { $coreInit = '1' }   # E1.11a/b need the core init (core_init / core_shutdown are asserted too)
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_CORE_INIT', $coreInit, 'Process')
        # E1.11a: create/release a native FSR 2.2 DX11 feature in the add-on; -AddonUpscaleCreateOff = negative control (variable unset).
        $upscaleCreate = $null
        if ($AddonUpscaleCreateOnly -and -not $AddonUpscaleCreateOff) { $upscaleCreate = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_UPSCALE_CREATE', $upscaleCreate, 'Process')
        $createMode = $null
        if ($upscaleCreate -and $AddonUpscaleCreateControl) { $createMode = 'control' }
        if ($upscaleCreate -and $AddonUpscaleCreateLeak) { $createMode = 'leak' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_UPSCALE_CREATE_MODE', $createMode, 'Process')
        # E1.11b: evaluate the add-on's own feature; -AddonUpscaleEvalOff = negative control (variable unset).
        $upscaleEval = $null
        if (($AddonUpscaleEvalOnly -or $AddonUpscaleActive) -and -not $AddonUpscaleEvalOff) { $upscaleEval = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_UPSCALE_EVAL', $upscaleEval, 'Process')
        # E1.14a: backend and DLSS preset of the add-on evaluation (unset by default).
        $upscalerName = $null
        if ($AddonUpscaler) { $upscalerName = $AddonUpscaler }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_UPSCALER', $upscalerName, 'Process')
        $dlssPreset = $null
        if ($AddonDlssPreset) { $dlssPreset = $AddonDlssPreset }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_DLSS_PRESET', $dlssPreset, 'Process')
        $dlssdGuides = $null
        if (($AddonUpscaler -eq 'dlssd' -or $AddonUpscaler -eq 'dlssd_12') -and -not $AddonDlssdNoGuides) { $dlssdGuides = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_DLSSD_GUIDES', $dlssdGuides, 'Process')
        $ffxIndex = $null
        if ($AddonFfxVersion) { $ffxIndex = $AddonFfxVersion }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_FFX_INDEX', $ffxIndex, 'Process')
        $dlssdForce = $null
        if ($AddonDlssdForce) { $dlssdForce = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_DLSSD_DX11_FORCE', $dlssdForce, 'Process')
        # E1.11c: context state test modes of the evaluation (all unset by default).
        $stateSentinel = $null
        if ($AddonUpscaleStateSentinel) { $stateSentinel = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_UPSCALE_STATE_SENTINEL', $stateSentinel, 'Process')
        $stateNoRestore = $null
        if ($AddonUpscaleStateNoRestore) { $stateNoRestore = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_UPSCALE_STATE_NO_RESTORE', $stateNoRestore, 'Process')
        $inject = $null
        if ($AddonUpscaleInjectFailure) { $inject = $AddonUpscaleInjectFailure }
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_UPSCALE_EVAL_INJECT', $inject, 'Process')
        $detailStart = $null
        if ($case.Name -in @('frame-correlation', 'gbuffer-content')) { $detailStart = '115' }
        if ($ResizeBackBufferOnly) { $detailStart = if ($ResizeBackBufferStep -eq 1) { '118' } else { '238' } }
        [Environment]::SetEnvironmentVariable('OPTISCALER_PROBE_DETAIL_START', $detailStart, 'Process')
        $allBindings = $null
        if ($case.Name -eq 'all-target-bindings') { $allBindings = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_PROBE_ALL_TARGET_BINDINGS', $allBindings, 'Process')
        $shaderBindings = $null
        if ($case.Name -eq 'shader-bindings') { $shaderBindings = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_PROBE_SHADER_BINDINGS', $shaderBindings, 'Process')
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_GPU_SYNC_TEST', $shaderBindings, 'Process')
        $identity = $null
        if ($case.Name -eq 'identity-selftest') { $identity = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_IDENTITY_SELFTEST', $identity, 'Process')
        $lifetimes = $null
        if ($case.Name -in @('resource-resize', 'resource-resize-dlss', 'multi-swapchain', 'late-addon-resource', 'gpu-pipeline-dlss')) { $lifetimes = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_PROBE_RESOURCE_LIFETIMES', $lifetimes, 'Process')
        $pipeline = $null
        if ($case.Name -in @('gpu-pipeline', 'gpu-pipeline-dlss')) { $pipeline = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_GPU_PIPELINE_TEST', $pipeline, 'Process')
        $multiSwap = $null
        if ($case.Name -eq 'multi-swapchain') { $multiSwap = '1' }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_MULTISWAP_TEST', $multiSwap, 'Process')
        # E1.13 (C6): only the lifecycle selector also creates and destroys a second D3D11 device (frame 150).
        $secondDevice = if ($AddonLifecycleOnly -and $multiSwap) { '1' } else { $null }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_SECOND_DEVICE_TEST', $secondDevice, 'Process')
        $caseDirectory = Join-Path $output $case.Name
        if (-not $Replay) { New-Item -ItemType Directory -Path $caseDirectory | Out-Null }
        $lateAddonPath = $null
        if ($case.Name -eq 'late-addon-resource') { $lateDirectory = Join-Path $caseDirectory 'late-addon' }   # also read by -ReplayDir
        if (-not $Replay -and $case.Name -eq 'late-addon-resource') {
            New-Item -ItemType Directory -Path $lateDirectory | Out-Null
            foreach ($file in @('OptiScaler.addon64', 'OptiScaler.ini')) {
                Copy-Item -LiteralPath (Join-Path $workingDirectory $file) -Destination $lateDirectory
            }
            $lateAddonPath = Join-Path $lateDirectory 'OptiScaler.addon64'
        }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_LATE_ADDON_PATH', $lateAddonPath, 'Process')
        $existingLogs = @{}
        if (-not $Replay) {
        foreach ($pattern in @('TemporalInputs_*.log', 'OptiScaler-ReShade_*.log')) {
            Get-ChildItem -LiteralPath $workingDirectory -Filter $pattern | ForEach-Object {
                $existingLogs[$_.FullName] = $true
            }
        }
        $preArchive = Move-ReShadeLogToArchive $workingDirectory 'pre' $case.Name
        if ($preArchive) { Write-Output "RESHADE_LOG_ARCHIVED phase=pre case=$($case.Name) path=$preArchive" }
        $stressArgument = if ($StressFps) { ' -stress-fps' } else { '' }
        # E1.14-prep: optional window size (tools\Test-AddonDepthOwner.ps1); without the variable it is 640x360 as always.
        $windowArgument = '-width 640 -height 360'
        if ($env:OPTISCALER_HARNESS_WINDOW -match '^(\d+)x(\d+)$') { $windowArgument = "-width $($Matches[1]) -height $($Matches[2])" }
        $process = Start-Process -FilePath $executablePath -WorkingDirectory $workingDirectory `
            -ArgumentList "-d3d11 $windowArgument $($case.Args)$stressArgument" -PassThru
        }
