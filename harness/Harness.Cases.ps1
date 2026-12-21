# Harness.Cases.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Case table and per-selector case filtering. Original V2 lines 208-331 moved as-is (only $PSScriptRoot -> $DemoRoot).
$cases = @(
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
if (@($ShaderBindingsOnly, $OverlapOnly, $IdentityOnly, $DxgiAdapterOnly, $ResizeOnly, $ResizeDlssOnly, $ResizeGpuOnly, $ResizeBackBufferOnly, $BackBufferProvenanceOnly, $GpuPipelineOnly, $DlssGpuPipelineOnly, $CameraOnly, $MultiSwapOnly, $LateAddonOnly, $ColorOnly, $ExposureOnly, $OutputOnly, $InfluenceOnly, $CombinedOnly, $GBufferOnly, $GBufferContentOnly, $GBufferReferenceOnly, $GBufferMaterialOnly, $ToksvigOnly, $JitterOnly, $JitterRasterOnly, $GBufferJitterOnly, $SceneJitterOnly, $SceneMipOnly, $SceneSamplingOnly, $ScenePhaseSweepOnly, $LdrOutputOnly, $HistoryOnly, $TaaInfluenceOnly, $AddonUpscaleOnly, $HudOnly, $Frame1MvOnly, $RenderDocCaptureOnly | Where-Object { $_ }).Count -gt 1) {
    throw 'Select only one targeted harness mode'
}
if ($BackBufferProvenanceOnly) { $ResizeBackBufferOnly = $true }
if ($ShaderBindingsOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'shader-bindings' })
}
if ($GBufferOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'all-target-bindings' })
}
if ($GBufferContentOnly) {
    $cases = @(@{ Name = 'gbuffer-content'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($GBufferReferenceOnly) {
    $cases = @(@{ Name = 'gbuffer-reference'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($GBufferMaterialOnly) {
    $cases = @(@{ Name = 'gbuffer-material'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($ToksvigOnly) {
    $cases = @(@{ Name = 'toksvig'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($OverlapOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'coplanar-overlap' })
}
if ($IdentityOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'identity-selftest' })
}
if ($DxgiAdapterOnly) {
    $cases = @(@{ Name = 'static-temporal'; Args = '-aamode temporal -diagnostic-dxgi-adapter'; Readback = $true })
}
if ($ResizeOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'resource-resize' })
}
if ($ResizeDlssOnly -or $ResizeGpuOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'resource-resize-dlss' })
}
if ($ResizeBackBufferOnly) {
    $cases = @(@{ Name = 'resource-resize-dlss'; Args = '-aamode dlss -diagnostic-resize -diagnostic-ldr'; Readback = $false })
}
if ($GpuPipelineOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'gpu-pipeline' })
}
if ($DlssGpuPipelineOnly) {
    $cases = @(@{ Name = 'gpu-pipeline-dlss'; Args = '-aamode dlss -diagnostic-camera'; Readback = $false })
}
if ($MultiSwapOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'multi-swapchain' })
}
if ($LateAddonOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'late-addon-resource' })
}
if ($CameraOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'camera-temporal' })
}
if ($ColorOnly -or $ExposureOnly -or $OutputOnly -or $InfluenceOnly -or $CombinedOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'objects-dlss-camera' })
}
if ($JitterOnly -or $JitterRasterOnly -or $GBufferJitterOnly -or $LdrOutputOnly) {
    $cases = @(@{ Name = 'jitter-ldr'; Args = '-aamode dlss -diagnostic-camera -diagnostic-ldr'; Readback = [bool]$LdrOutputOnly })
}
if ($SceneJitterOnly) {
    $cases = @(@{ Name = 'scene-jitter'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($SceneMipOnly) {
    $cases = @(@{ Name = 'scene-mip'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($SceneSamplingOnly) {
    $cases = @(@{ Name = 'scene-sampling'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($ScenePhaseSweepOnly) {
    $cases = @(@{ Name = 'scene-jitter-sweep'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false })
}
if ($HistoryOnly) {
    $cases = @(
        @{ Name = 'history-taa'; Args = '-aamode temporal -diagnostic-camera -diagnostic-history-resets'; Readback = $true },
        @{ Name = 'history-dlss'; Args = '-aamode dlss -diagnostic-camera -diagnostic-history-resets'; Readback = $true }
    )
}
if ($TaaInfluenceOnly) {
    $cases = @(@{ Name = 'history-taa'; Args = '-aamode temporal -diagnostic-camera -diagnostic-history-resets'; Readback = $false })
}
if ($AddonUpscaleOnly) {
    # Stage 2 placeholder: validates clean startup + logger_shutdown only until upscaling assertions exist.
    $cases = @(@{ Name = 'addon-upscale-stage2'; Args = '-aamode dlss -diagnostic-camera'; Readback = $false })
}

if ($HudOnly) {
    # Stage 1 (c): synthetic HUD + HUD-less color copy + HUD opacity mask (-diagnostic-hud), verified by demo readback.
    $cases = @(@{ Name = 'hud-resources'; Args = '-aamode dlss -diagnostic-camera -diagnostic-hud'; Readback = $false })
}

if ($Frame1MvOnly) {
    $cases = @($cases | Where-Object { $_.Name -eq 'frame1-mv' })
}

if ($Replay) {
    # E1.2 replay: only cases that have a saved folder are analysed; the selector switches pick the case definitions.
    $replayCases = @($cases | Where-Object { Test-Path -LiteralPath (Join-Path $ReplayDir $_.Name) -PathType Container })
    if (-not $replayCases.Count) { throw "ReplayDir $ReplayDir has no case folder for the selected case(s): $(@($cases | ForEach-Object { $_.Name }) -join ', ')" }
    $cases = $replayCases
    Write-Output "REPLAY_MODE dir=$ReplayDir cases=$(@($cases | ForEach-Object { $_.Name }) -join ',') launch=none writes=none"
}

