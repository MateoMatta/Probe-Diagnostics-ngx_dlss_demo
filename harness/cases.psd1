@{
    # cases.psd1 - pure data for Harness.Cases.ps1 (name, args, readback, selector -> case mapping). No logic here.
    # Base: the full-suite case table (original order). Selectors: applied in order; the first line of each entry lists the switches
    # that activate it. Filter = keep the base case with that Name; Cases = replace the whole list; ReadbackSwitch = Readback is the
    # boolean value of that switch variable.
    Base = @(
    @{ Name = 'static-temporal'; Args = '-aamode temporal'; Readback = $true },
    @{ Name = 'camera-temporal'; Args = '-aamode temporal -diagnostic-camera'; Readback = $true },
    @{ Name = 'objects-baseline'; Args = '-aamode temporal -diagnostic-objects'; Readback = $true },
    @{ Name = 'objects-temporal'; Args = '-aamode temporal -diagnostic-objects -diagnostic-object-ids'; Readback = $true },
    @{ Name = 'objects-dlss-camera'; Args = '-aamode dlss -diagnostic-camera -diagnostic-objects -diagnostic-object-ids'; Readback = $true },
    @{ Name = 'coplanar-overlap'; Args = '-aamode temporal -diagnostic-objects -diagnostic-object-ids -diagnostic-overlap-selftest'; Readback = $true },
    @{ Name = 'identity-selftest'; Args = '-aamode temporal'; Readback = $false },
    @{ Name = 'stencil-reset'; Args = '-aamode dlss -diagnostic-camera -diagnostic-objects -diagnostic-clear-stencil -diagnostic-history-resets'; Readback = $true },
    @{ Name = 'mode-transitions'; Args = '-diagnostic-cycle -diagnostic-objects'; Readback = $false },
    @{ Name = 'resource-resize'; Args = '-aamode temporal -diagnostic-resize'; Readback = $false },
    @{ Name = 'resource-resize-dlss'; Args = '-aamode dlss -diagnostic-resize'; Readback = $false },
    @{ Name = 'gpu-pipeline'; Args = '-aamode temporal'; Readback = $false },
    @{ Name = 'multi-swapchain'; Args = '-aamode temporal'; Readback = $false },
    @{ Name = 'late-addon-resource'; Args = '-aamode temporal'; Readback = $false },
    @{ Name = 'frame-correlation'; Args = '-aamode dlss'; Readback = $false },
    @{ Name = 'all-target-bindings'; Args = '-aamode dlss'; Readback = $false },
    @{ Name = 'shader-bindings'; Args = '-aamode temporal'; Readback = $false },
    @{ Name = 'frame1-mv'; Args = '-aamode dlss -diagnostic-no-mv-clear'; Readback = $false }
    )
    Selectors = @(
    @{ Switch = @('ShaderBindingsOnly'); Filter = 'shader-bindings' },
    @{ Switch = @('GBufferOnly'); Filter = 'all-target-bindings' },
    @{ Switch = @('GBufferContentOnly'); Cases = @(@{ Name = 'gbuffer-content'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('GBufferReferenceOnly'); Cases = @(@{ Name = 'gbuffer-reference'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('GBufferMaterialOnly'); Cases = @(@{ Name = 'gbuffer-material'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('ToksvigOnly'); Cases = @(@{ Name = 'toksvig'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('OverlapOnly'); Filter = 'coplanar-overlap' },
    @{ Switch = @('IdentityOnly'); Filter = 'identity-selftest' },
    @{ Switch = @('DxgiAdapterOnly'); Cases = @(@{ Name = 'static-temporal'; Args = '-aamode temporal -diagnostic-dxgi-adapter'; Readback = $true }) },
    @{ Switch = @('ResizeOnly'); Filter = 'resource-resize' },
    @{ Switch = @('ResizeDlssOnly','ResizeGpuOnly'); Filter = 'resource-resize-dlss' },
    @{ Switch = @('ResizeBackBufferOnly'); Cases = @(@{ Name = 'resource-resize-dlss'; Args = '-aamode dlss -diagnostic-resize -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('GpuPipelineOnly'); Filter = 'gpu-pipeline' },
    @{ Switch = @('DlssGpuPipelineOnly'); Cases = @(@{ Name = 'gpu-pipeline-dlss'; Args = '-aamode dlss -diagnostic-camera'; Readback = $false }) },
    @{ Switch = @('MultiSwapOnly'); Filter = 'multi-swapchain' },
    @{ Switch = @('LateAddonOnly'); Filter = 'late-addon-resource' },
    @{ Switch = @('CameraOnly'); Filter = 'camera-temporal' },
    @{ Switch = @('ColorOnly','ExposureOnly','OutputOnly','InfluenceOnly','CombinedOnly'); Filter = 'objects-dlss-camera' },
    @{ Switch = @('JitterOnly','JitterRasterOnly','GBufferJitterOnly','LdrOutputOnly'); Cases = @(@{ Name = 'jitter-ldr'; Args = '-aamode dlss -diagnostic-camera -diagnostic-ldr'; ReadbackSwitch = 'LdrOutputOnly' }) },
    @{ Switch = @('SceneJitterOnly'); Cases = @(@{ Name = 'scene-jitter'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('SceneMipOnly'); Cases = @(@{ Name = 'scene-mip'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('SceneSamplingOnly'); Cases = @(@{ Name = 'scene-sampling'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('ScenePhaseSweepOnly'); Cases = @(@{ Name = 'scene-jitter-sweep'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }) },
    @{ Switch = @('HistoryOnly'); Cases = @(@{ Name = 'history-taa'; Args = '-aamode temporal -diagnostic-camera -diagnostic-history-resets'; Readback = $true },
        @{ Name = 'history-dlss'; Args = '-aamode dlss -diagnostic-camera -diagnostic-history-resets'; Readback = $true }) },
    @{ Switch = @('TaaInfluenceOnly'); Cases = @(@{ Name = 'history-taa'; Args = '-aamode temporal -diagnostic-camera -diagnostic-history-resets'; Readback = $false }) },
    # Stage 2 placeholder: validates clean startup + logger_shutdown only until upscaling assertions exist.
    @{ Switch = @('AddonUpscaleOnly'); Cases = @(@{ Name = 'addon-upscale-stage2'; Args = '-aamode dlss -diagnostic-camera'; Readback = $false }) },
    # Stage 1 (c): synthetic HUD + HUD-less color copy + HUD opacity mask (-diagnostic-hud), verified by demo readback.
    @{ Switch = @('HudOnly'); Cases = @(@{ Name = 'hud-resources'; Args = '-aamode dlss -diagnostic-camera -diagnostic-hud'; Readback = $false }) },
    # E1.8a: add-on NGX observer (env OPTISCALER_ADDON_NGX_OBSERVE=1); not part of the default suite.
    @{ Switch = @('AddonNgxObserveOnly'); Cases = @(@{ Name = 'ngx-observe'; Args = '-aamode dlss -diagnostic-camera'; Readback = $false }) },
    # E1.9: add-on HUD-less + mask locator (env OPTISCALER_ADDON_HUD_OBSERVE=1, demo tag via SetPrivateData); not part of the default suite.
    @{ Switch = @('AddonHudObserveOnly'); Cases = @(@{ Name = 'hud-observe'; Args = '-aamode dlss -diagnostic-camera -diagnostic-hud'; Readback = $false }) },
    # E1.10: minimal core init in the add-on (env OPTISCALER_ADDON_CORE_INIT=1: Config + State + core logger, no hooks); not part of the default suite.
    @{ Switch = @('AddonCoreInitOnly'); Cases = @(@{ Name = 'core-init'; Args = '-aamode temporal'; Readback = $false }) },
    # E1.11a: create/release a native FSR 2.2 DX11 feature 100 times in the add-on (env OPTISCALER_ADDON_UPSCALE_CREATE=1 + core init); no evaluation; not part of the default suite.
    @{ Switch = @('AddonUpscaleCreateOnly'); Cases = @(@{ Name = 'upscale-create'; Args = '-aamode temporal'; Readback = $false }) },
    # E1.11b: evaluate the add-on's own FSR 2.2 feature with the observed resources (env OPTISCALER_ADDON_UPSCALE_EVAL=1 + core init + observer); not part of the default suite.
    # E1.14e1: visible output of the add-on (settings, copy into the DLSS output, hashes on both sides); not part of the default suite.
    @{ Switch = @('AddonVisibleOnly'); Cases = @(@{ Name = 'visible'; Args = '-aamode dlss -diagnostic-camera'; Readback = $false }) },
    @{ Switch = @('AddonUpscaleEvalOnly'); Cases = @(@{ Name = 'upscale-eval'; Args = '-aamode dlss -diagnostic-camera'; Readback = $false }) },
    # E1.13 (C6): the three lifecycle cases under DLSS with C1-C4 and the evaluation active (names kept so their assertions apply).
    @{ Switch = @('AddonLifecycleOnly'); Cases = @(
        @{ Name = 'resource-resize-dlss'; Args = '-aamode dlss -diagnostic-resize -diagnostic-hud'; Readback = $false },
        @{ Name = 'multi-swapchain'; Args = '-aamode dlss -diagnostic-hud'; Readback = $false },
        @{ Name = 'late-addon-resource'; Args = '-aamode dlss -diagnostic-hud'; Readback = $false }) },
    @{ Switch = @('Frame1MvOnly'); Filter = 'frame1-mv' }
    )
}
