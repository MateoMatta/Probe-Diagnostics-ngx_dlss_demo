# Harness.Cases.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: per-selector case filtering. The case DATA (base table + selector mapping) lives in cases.psd1 (this file only loads it);
# the resulting case list is identical to the former inline tables (verified by a JSON dump of every selector before/after).
$caseData = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'cases.psd1')
$cases = @($caseData.Base)
if (($AddonUpscaleCreateControl -or $AddonUpscaleCreateLeak) -and (-not $AddonUpscaleCreateOnly -or ($AddonUpscaleCreateControl -and $AddonUpscaleCreateLeak))) { throw '-AddonUpscaleCreateControl / -AddonUpscaleCreateLeak need -AddonUpscaleCreateOnly and exclude each other' }
if ($AddonUpscaleActive -and $AddonUpscaleCreateOnly) { throw '-AddonUpscaleActive cannot be combined with -AddonUpscaleCreateOnly' }
$bridgeUpscaler = $AddonUpscaler -like '*_12'
if (($AddonUpscaler -or $AddonDlssPreset) -and -not $AddonUpscaleEvalOnly -and -not $AddonVisibleOnly -and -not ($bridgeUpscaler -and $AddonUpscaleCreateOnly)) { throw '-AddonUpscaler / -AddonDlssPreset need -AddonUpscaleEvalOnly (a *_12 backend also takes -AddonUpscaleCreateOnly)' }
if ($AddonFfxVersion -and $AddonUpscaler -ne 'ffx_12') { throw '-AddonFfxVersion needs -AddonUpscaler ffx_12' }
if ($AddonDlssPreset -and $AddonUpscaler -ne 'dlss' -and $AddonUpscaler -ne 'dlss_12') { throw '-AddonDlssPreset needs -AddonUpscaler dlss or dlss_12' }
if ($AddonDlssdForce -and $AddonUpscaler -ne 'dlssd') { throw '-AddonDlssdForce needs -AddonUpscaler dlssd' }
if ($AddonDlssdNoGuides -and $AddonUpscaler -ne 'dlssd' -and $AddonUpscaler -ne 'dlssd_12') { throw '-AddonDlssdNoGuides needs -AddonUpscaler dlssd' }
if (($AddonUpscaleStateSentinel -or $AddonUpscaleStateNoRestore -or $AddonUpscaleInjectFailure) -and -not ($AddonUpscaleActive -or $AddonUpscaleEvalOnly -or $AddonVisibleOnly)) {
    throw '-AddonUpscaleStateSentinel / -AddonUpscaleStateNoRestore / -AddonUpscaleInjectFailure need -AddonUpscaleActive or -AddonUpscaleEvalOnly'
}
if (($AddonVisibleConfig -or $AddonVisibleSeparateParams -or $AddonVisibleInject -or $AddonVisibleDemo -or $AddonVisibleResize -or $AddonVisibleQuietLog) -and -not $AddonVisibleOnly) { throw '-AddonVisible* modifiers need -AddonVisibleOnly' }
if (($AddonVisibleReference -or $AddonVisibleReferenceInputs) -and (-not $AddonVisibleOnly -or ($AddonVisibleReference -and $AddonVisibleReferenceInputs))) { throw '-AddonVisibleReference / -AddonVisibleReferenceInputs need -AddonVisibleOnly and exclude each other' }
if ($AddonVisibleEnvMode -and -not $AddonVisibleConfig) { throw '-AddonVisibleEnvMode needs -AddonVisibleConfig' }
if ($AddonVisibleQuietLog -and -not $AddonVisibleConfig) { throw '-AddonVisibleQuietLog needs -AddonVisibleConfig' }
# E1.14e1: a declared injection that abandons the DX11-DX12 bridge; only then may logger_shutdown / core_shutdown be missing.
$abandonInjected = [bool]($AddonVisibleOnly -and $AddonUpscaler -like '*_12' -and @($AddonVisibleInject -split ',' | Where-Object { $_ -eq 'wait_idle' -or $_ -eq 'ngx_reload' }).Count)
if ($AddonVisibleOnly -and ($AddonUpscaleEvalOnly -or $AddonUpscaleActive)) { throw '-AddonVisibleOnly cannot be combined with -AddonUpscaleEvalOnly / -AddonUpscaleActive' }
if (@($AddonVisibleOnly, $ShaderBindingsOnly, $OverlapOnly, $IdentityOnly, $DxgiAdapterOnly, $ResizeOnly, $ResizeDlssOnly, $ResizeGpuOnly, $ResizeBackBufferOnly, $BackBufferProvenanceOnly, $GpuPipelineOnly, $DlssGpuPipelineOnly, $CameraOnly, $MultiSwapOnly, $LateAddonOnly, $ColorOnly, $ExposureOnly, $OutputOnly, $InfluenceOnly, $CombinedOnly, $GBufferOnly, $GBufferContentOnly, $GBufferReferenceOnly, $GBufferMaterialOnly, $ToksvigOnly, $JitterOnly, $JitterRasterOnly, $GBufferJitterOnly, $SceneJitterOnly, $SceneMipOnly, $SceneSamplingOnly, $ScenePhaseSweepOnly, $LdrOutputOnly, $HistoryOnly, $TaaInfluenceOnly, $AddonUpscaleOnly, $HudOnly, $Frame1MvOnly, $AddonNgxObserveOnly, $AddonHudObserveOnly, $AddonCoreInitOnly, $AddonUpscaleCreateOnly, $AddonUpscaleEvalOnly, $AddonLifecycleOnly, $RenderDocCaptureOnly | Where-Object { $_ }).Count -gt 1) {
    throw 'Select only one targeted harness mode'
}
if ($BackBufferProvenanceOnly) { $ResizeBackBufferOnly = $true }
foreach ($sel in $caseData.Selectors) {
    $active = $false
    foreach ($swName in $sel.Switch) { if (Get-Variable -Name $swName -ValueOnly -ErrorAction SilentlyContinue) { $active = $true } }
    if (-not $active) { continue }
    if ($sel.ContainsKey('Filter')) {
        $keepName = $sel.Filter
        $cases = @($cases | Where-Object { $_.Name -eq $keepName })
    } else {
        $cases = @($sel.Cases | ForEach-Object {
            $c = $_
            if ($c.ContainsKey('ReadbackSwitch')) { $c = @{ Name = $c.Name; Args = $c.Args; Readback = [bool](Get-Variable -Name $c.ReadbackSwitch -ValueOnly -ErrorAction SilentlyContinue) } }
            $c
        })
    }
}

if ($Replay -and -not $AddonFrameGenOnly -and -not $AddonMenuOnly -and -not $AddonNativeSROnly -and -not $SceneBenchOnly -and -not $CompareOnly -and -not $DiagOnly) {
    # E1.2 replay: only cases that have a saved folder are analysed; the selector switches pick the case definitions.
    $replayCases = @($cases | Where-Object { Test-Path -LiteralPath (Join-Path $ReplayDir $_.Name) -PathType Container })
    if (-not $replayCases.Count) { throw "ReplayDir $ReplayDir has no case folder for the selected case(s): $(@($cases | ForEach-Object { $_.Name }) -join ', ')" }
    $cases = $replayCases
    Write-Output "REPLAY_MODE dir=$ReplayDir cases=$(@($cases | ForEach-Object { $_.Name }) -join ',') launch=none writes=none"
}

