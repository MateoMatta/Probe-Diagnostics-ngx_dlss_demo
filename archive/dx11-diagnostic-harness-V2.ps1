# dx11-diagnostic-harness-V2.ps1
# V2 = V1 (dx11-diagnostic-harness-V1.ps1, unchanged) plus autonomous-cycle additions. All V1 assertions,
# negative controls, hashes and log validations are preserved verbatim. V2 additions:
#   -ContinueOnError  per-case try/catch; failures are accumulated, evidence kept, HARNESS_SUMMARY printed, exit 1 if any failed.
#   -ShaderPath       explicit DXBC directory for -SceneCoverageCapture (default: V1 5-level ancestor search).
#   ReShade.log       never deleted: moved to <exe dir>\archive\ReShade_{pre|post}-<case>-<stamp>.log around every case;
#                     the post-run log is first copied to the case evidence directory.
#   -FastExit         poll TemporalInputs_<PID>_*.log every 250 ms and close as soon as the case terminal frame (+10 margin)
#                     and >=100 frame_pacing samples are seen; -SecondsPerCase stays the safety timeout.
#   -AddonUpscaleOnly Stage 2 placeholder case (clean startup + logger_shutdown only).
#   -HudOnly          synthetic HUD case: HUD-less backbuffer copy + HUD opacity mask resources verified by readback.
#   -Frame1MvOnly     E1.3: DLSS case run with -diagnostic-no-mv-clear; asserts mv_sanity stage=pre_clear on frame 1 is finite and ~0.
#   E1.5 ("27 vs 70" + opaque occlusion): with -SceneCoverageCapture the demo also renders an opaque-only depth pre-pass and a
#     second limit count restricted to fragments not strictly behind it (limit_visible). V2 checks the opaque-depth rows,
#     m <= n, per-pixel containment, and prints LIMIT_VS_CHANGED (intersection with the 89 profile-changed pixels published in
#     evidence\scene-profile-changed-pixels.txt, -ChangedPixelsFile to override). -SceneOpaqueCeilingOff = control (the
#     ceiling stays at far: limit_visible must equal limit). -SceneReverseView = the opposite camera direction (view=reverse).
#   Every case additionally requires exactly one clean event=logger_shutdown line in OptiScaler-ReShade_*.log.
#   E1.2 (no empty PASS):
#     per-case minimum NGX evaluations for every -aamode dlss case; any status=error trace line fails unless it is a named
#     exception; DLSS cases with zero eval inputs fail; event=aa_fallback fails; expected jitter_delta reasons per case;
#     the trace must end with event=trace_end lines=<N> write_failed=0 (N == lines before it).
#   -ReplayDir <results folder>  applies every post-run assertion to saved logs (<folder>\<case>\TemporalInputs_*.log,
#     OptiScaler-ReShade_*.log) WITHOUT launching the demo and without writing anything. Pass the same selector switches
#     that produced the folder (e.g. -SceneJitterOnly -SceneCoverageCapture, -HudOnly); only cases whose folder exists are
#     replayed. Do not pass -Executable/-OutputPath; -MediaPath defaults to <this script dir>\media (read-only texture inputs).
param(
    [string]$Executable = '',
    [string]$MediaPath = '',
    [string]$OutputPath = '',
    [string]$ReplayDir = '',
    [ValidateRange(8, 120)][int]$SecondsPerCase = 12,
    [switch]$ShaderBindingsOnly,
    [switch]$OverlapOnly,
    [switch]$IdentityOnly,
    [switch]$DxgiAdapterOnly,
    [switch]$ResizeOnly,
    [switch]$GpuPipelineOnly,
    [switch]$DlssGpuPipelineOnly,
    [switch]$CameraOnly,
    [switch]$ResizeDlssOnly,
    [switch]$ResizeGpuOnly,
    [switch]$ResizeBackBufferOnly,
    [switch]$BackBufferProvenanceOnly,
    [ValidateSet(1, 2)][int]$ResizeBackBufferStep = 1,
    [switch]$MultiSwapOnly,
    [switch]$LateAddonOnly,
    [switch]$ColorOnly,
    [switch]$ExposureOnly,
    [switch]$OutputOnly,
    [switch]$InfluenceOnly,
    [switch]$CombinedOnly,
    [switch]$GBufferOnly,
    [switch]$GBufferContentOnly,
    [switch]$GBufferReferenceOnly,
    [switch]$GBufferMaterialOnly,
    [switch]$ToksvigOnly,
    [switch]$JitterOnly,
    [switch]$JitterRasterOnly,
    [switch]$GBufferJitterOnly,
    [switch]$SceneJitterOnly,
    [switch]$SceneCoverageCapture,
    [switch]$SceneOpaqueCeilingOff,
    [switch]$SceneReverseView,
    # E1.6: -GBufferIdentityOff runs the demo with OPTISCALER_DEMO_GBUFFER_IDENTITY=0 (identity pass disabled; only the original
    # slot 0 / depth+stencil hashes are logged). -IdentityHashReferenceLog <TemporalInputs log of the other mode> makes V2 require
    # identical slot 0 / depth+stencil hashes between the two runs (one with and one without the pass).
    [switch]$GBufferIdentityOff,
    [string]$IdentityHashReferenceLog = '',
    [string]$ChangedPixelsFile = '',
    [switch]$SceneMipOnly,
    [switch]$SceneSamplingOnly,
    [switch]$ScenePhaseSweepOnly,
    [switch]$LdrOutputOnly,
    [switch]$HistoryOnly,
    [switch]$TaaInfluenceOnly,
    [switch]$AddonUpscaleOnly,
    [switch]$HudOnly,
    [switch]$Frame1MvOnly,
    # E1.7a: RenderDoc capture of the original G-buffer frame WITHOUT ReShade (see the -RenderDocCaptureOnly block). -RenderDocFrame
    # is the frame to capture (default 120; a frame that is never reached makes the run FAIL). NGX/DLSS does not start under
    # RenderDoc (E1.7a evidence: aa_fallback at frame 1), so the default is -RenderDocAaMode temporal at -RenderDocWidth x
    # -RenderDocHeight 320x180 = the DLSS render size of the E1.6 identity run (same pixel grid; same jitter sequence, checked
    # against a DLSS TemporalInputs log with -RenderDocJitterReferenceLog). dlss is still selectable (it FAILs on aa_fallback).
    # -RenderDocDir is the RenderDoc install folder.
    [switch]$RenderDocCaptureOnly,
    [ValidateRange(1, 100000000)][int]$RenderDocFrame = 120,
    [ValidateSet('dlss', 'temporal')][string]$RenderDocAaMode = 'temporal',
    [ValidateRange(64, 7680)][int]$RenderDocWidth = 320,
    [ValidateRange(64, 4320)][int]$RenderDocHeight = 180,
    [string]$RenderDocJitterReferenceLog = '',
    # E1.7a-fix: the TAA capture reproduces the DLSS sampler LOD bias log2(render/display)-1 (-diagnostic-lod-bias-like-dlss) using
    # -RenderDocLodDisplayWidth as the DLSS display width (640 = the window of the E1.6 DLSS run, whose render size is 320x180).
    # -RenderDocGBufferReferenceLog is a DLSS TemporalInputs log; the capture's scene_implicit_point lines are compared with it
    # (RDC_GBUFFER_EQUIV: id, depth and lod must be equal on every point; normal is reported). -RenderDocControlNoCapture runs the
    # same staging in DLSS mode (window = display width x 9/16) WITHOUT the RenderDoc flag and prints RDC_CONTROL.
    [ValidateRange(64, 7680)][int]$RenderDocLodDisplayWidth = 640,
    [string]$RenderDocGBufferReferenceLog = '',
    [switch]$RenderDocControlNoCapture,
    [string]$RenderDocDir = 'C:\Program Files\RenderDoc',
    [switch]$StressFps,
    [switch]$ContinueOnError,
    [switch]$FastExit,
    # E1.2 negative control: the demo is started with OPTISCALER_DEMO_HIDE_DLSS=1 (DLSS treated as unavailable); every
    # -aamode dlss case is then EXPECTED to FAIL (aa_fallback / minimum NGX evaluations).
    [switch]$DiagnosticHideDlss,
    [string]$ShaderPath = ''
)

$ErrorActionPreference = 'Stop'
$Replay = [bool]$ReplayDir
if ($Replay) {
    if ($Executable -or $OutputPath) { throw '-ReplayDir cannot be combined with -Executable/-OutputPath' }
    if (-not (Test-Path -LiteralPath $ReplayDir -PathType Container)) { throw "ReplayDir does not exist: $ReplayDir" }
    # Some assertions (scene-jitter) re-read the static Sponza source textures; MediaPath defaults to <demo repo>\media (read-only).
    if (-not $MediaPath) { $MediaPath = Join-Path $PSScriptRoot 'media' }
    if (-not (Test-Path -LiteralPath (Join-Path $MediaPath 'sponza.json') -PathType Leaf)) { throw "Replay needs the demo media folder (sponza.json) at: $MediaPath" }
} else {
    foreach ($requiredParameter in @(@('Executable', $Executable), @('MediaPath', $MediaPath), @('OutputPath', $OutputPath))) {
        if (-not $requiredParameter[1]) { throw "Parameter -$($requiredParameter[0]) is required unless -ReplayDir is used" }
    }
}
# E1.1 heartbeat: first executable lines create the output folder and start harness-phase.log so a silent
# hang before any case is distinguishable from a hang inside a case. Output path must not pre-exist.
$script:PhaseLog = $null
if (-not $Replay) {
    if (Test-Path -LiteralPath $OutputPath) {
        throw "Output path already exists: $OutputPath"
    }
    New-Item -ItemType Directory -Path $OutputPath | Out-Null
    $script:PhaseLog = Join-Path (Resolve-Path -LiteralPath $OutputPath).Path 'harness-phase.log'
}
function Write-Phase([string]$Message) {
    if (-not $script:PhaseLog) { return }
    try {
        Add-Content -LiteralPath $script:PhaseLog -Encoding ASCII -Value ('{0} pid={1} {2}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss.fff'), $PID, $Message)
    } catch { }
}
Write-Phase 'phase=v2_start'
if ($SceneCoverageCapture -and -not $SceneJitterOnly) {
    throw 'SceneCoverageCapture requires SceneJitterOnly'
}
if (($SceneOpaqueCeilingOff -or $SceneReverseView -or $GBufferIdentityOff -or $IdentityHashReferenceLog) -and -not $SceneCoverageCapture) {
    throw '-SceneOpaqueCeilingOff / -SceneReverseView / -GBufferIdentityOff / -IdentityHashReferenceLog require -SceneCoverageCapture'
}
if (-not $ChangedPixelsFile) { $ChangedPixelsFile = Join-Path $PSScriptRoot 'evidence\scene-profile-changed-pixels.txt' }
if (-not $Replay) {
$executablePath = (Resolve-Path -LiteralPath $Executable).Path
$media = (Resolve-Path -LiteralPath $MediaPath).Path
$workingDirectory = Split-Path -Parent $executablePath
foreach ($required in @('dxgi.dll', 'OptiScaler.addon64', 'OptiScaler.ini')) {
    if (-not (Test-Path -LiteralPath (Join-Path $workingDirectory $required) -PathType Leaf)) {
        throw "Missing $required in $workingDirectory"
    }
}
if (-not (Test-Path -LiteralPath (Join-Path $media 'sponza.json') -PathType Leaf)) {
    throw "Media path has no sponza.json: $media"
}
if ($SceneCoverageCapture) {
    $shaderDirectory = $null
    if ($ShaderPath) {
        $shaderDirectory = (Resolve-Path -LiteralPath $ShaderPath).Path
        if (-not (Test-Path -LiteralPath (Join-Path $shaderDirectory 'blit_ps.bin') -PathType Leaf)) {
            throw "Missing required scene-coverage shader: $(Join-Path $shaderDirectory 'blit_ps.bin')"
        }
        Write-Output "SHADER_PATH source=explicit directory=$shaderDirectory"
    } else {
        $ancestor = Get-Item -LiteralPath $workingDirectory
        for ($depth = 0; $depth -lt 5 -and $null -ne $ancestor; ++$depth) {
            $candidate = Join-Path $ancestor.FullName 'donut\shaders\dxbc'
            if (Test-Path -LiteralPath (Join-Path $candidate 'blit_ps.bin') -PathType Leaf) {
                $shaderDirectory = $candidate
                break
            }
            $ancestor = $ancestor.Parent
        }
        if (-not $shaderDirectory) { throw 'Cannot locate the demo DXBC shader directory' }
        Write-Output "SHADER_PATH source=ancestor directory=$shaderDirectory"
    }
    foreach ($shader in @('passes_material_front_alpha_ps.bin', 'passes_material_front_alpha_ps_main_peel.bin', 'passes_material_front_alpha_ps_main_tie.bin', 'passes_material_front_alpha_ps_main_deeper.bin', 'passes_material_front_alpha_ps_main_deeper_visible.bin', 'passes_gbuffer_identity_ps_main_identity.bin', 'passes_gbuffer_identity_ps_main_count.bin')) {
        if (-not (Test-Path -LiteralPath (Join-Path $shaderDirectory $shader) -PathType Leaf)) {
            throw "Missing required scene-coverage shader: $(Join-Path $shaderDirectory $shader)"
        }
    }
}
}
$output = if ($Replay) { (Resolve-Path -LiteralPath $ReplayDir).Path } else { (Resolve-Path -LiteralPath $OutputPath).Path }

$environmentNames = @('OPTISCALER_DEMO_TRACE', 'OPTISCALER_DEMO_READBACK',
    'OPTISCALER_PROBE_DETAIL_START', 'OPTISCALER_PROBE_ALL_TARGET_BINDINGS',
    'OPTISCALER_PROBE_SHADER_BINDINGS', 'OPTISCALER_DEMO_GPU_SYNC_TEST',
    'OPTISCALER_DEMO_IDENTITY_SELFTEST', 'OPTISCALER_PROBE_RESOURCE_LIFETIMES',
    'OPTISCALER_DEMO_GPU_PIPELINE_TEST', 'OPTISCALER_DEMO_MULTISWAP_TEST',
    'OPTISCALER_DEMO_LATE_ADDON_PATH', 'OPTISCALER_DEMO_OUTPUT_TEST', 'OPTISCALER_DEMO_INFLUENCE_TEST',
    'OPTISCALER_DEMO_TAA_HISTORY_TEST', 'OPTISCALER_DEMO_TAA_INFLUENCE_TEST',
    'OPTISCALER_DEMO_DLSS_RESIZE_SYNC_TEST', 'OPTISCALER_DEMO_RESIZE_BINDING_TEST',
    'OPTISCALER_DEMO_GBUFFER_CONTENT_TEST', 'OPTISCALER_DEMO_GBUFFER_REFERENCE_TEST',
    'OPTISCALER_DEMO_JITTER_RASTER_TEST', 'OPTISCALER_DEMO_GBUFFER_JITTER_TEST',
    'OPTISCALER_DEMO_SCENE_JITTER_TEST', 'OPTISCALER_DEMO_SCENE_MIP_TEST',
    'OPTISCALER_DEMO_SCENE_COVERAGE_TEST', 'OPTISCALER_DEMO_HIDE_DLSS', 'DONUT_MEDIA_PATH',
    'OPTISCALER_DEMO_SCENE_OPAQUE_CEILING', 'OPTISCALER_DEMO_SCENE_REVERSE_VIEW', 'OPTISCALER_DEMO_GBUFFER_IDENTITY',
    'OPTISCALER_RENDERDOC_DLL', 'OPTISCALER_RENDERDOC_CAPTURE_TEMPLATE')
$previousEnvironment = @{}
foreach ($name in $environmentNames) {
    $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}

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

# E1.2: per-case minimum number of event=ngx_dx11_evaluate_result lines. Trace sampling (TemporalDiagnostics.cpp
# begin_frame) logs frames 1..5, every frame % 120 == 0, mode/size/reset/recovery changes, scene-jitter frames
# 1..64 and 120..123 (sweep: 120..183) and gpu-pipeline-dlss 120..128, so each minimum below is a floor that also
# holds under -FastExit (which stops ~10 frames after the terminal frame). Observed counts (harness-runs):
#   run-20261219-153205 17-case suite: objects-dlss-camera 29, stencil-reset 12, resource-resize-dlss 14,
#   frame-correlation 29, all-target-bindings 29, mode-transitions 12; scene-jitter 72 (68 sampled in the window + later
#   %120 frames), scene-jitter-sweep 132, hud-resources/scene-sampling/addon-upscale-stage2 10.
#   The default floor of 6 (frames 1..5 + frame 120) applies to every other -aamode dlss case.
$script:MinNgxEvaluationsByCase = @{
    'scene-jitter' = 68; 'scene-jitter-sweep' = 128; 'resource-resize-dlss' = 12; 'stencil-reset' = 9
    'objects-dlss-camera' = 20; 'frame-correlation' = 20; 'all-target-bindings' = 20
    'gpu-pipeline-dlss' = 14; 'history-dlss' = 9; 'mode-transitions' = 10
}
$script:DefaultMinNgxEvaluations = 6
function Get-MinNgxEvaluations($case) {
    if ($script:MinNgxEvaluationsByCase.ContainsKey($case.Name)) { return [int]$script:MinNgxEvaluationsByCase[$case.Name] }
    if ($case.Args -match '(^|\s)-aamode\s+dlss\b') { return [int]$script:DefaultMinNgxEvaluations }
    return 0
}
# A DLSS case is one that must produce NGX evaluates (minimum > 0).
function Test-DlssCase($case) { return (Get-MinNgxEvaluations $case) -gt 0 }

# E1.2: expected minimum counts of jitter_delta reasons per case (reason=first is required in every DLSS case, since
# frame 1 is always sampled). Observed in run-20261219-153205: resource-resize-dlss size_change:2, stencil-reset reset:2,
# mode-transitions reset:1; history-dlss resets on frames 120/240 (reset frames; frame 1 is reported as first).
$script:ExpectedJitterReasonsByCase = @{
    'resource-resize-dlss' = @{ size_change = 1 }
    'stencil-reset' = @{ reset = 1 }
    'history-dlss' = @{ reset = 1 }
    'mode-transitions' = @{ reset = 1 }
}

# E1.2: deny-by-default for status=error in the trace. A line is excused only if its event is listed here, each with
# the reason it is legitimate. The list is EMPTY: no passing run in harness-runs (all run-*\results\*\TemporalInputs_*.log)
# contains a status=error line; the only ones ever logged (hud_resources x12, mv_sanity x2) came from runs that failed
# (run-20261219-134303/134354/134943, 150729/150826). Add an entry only with evidence that the event is a deliberate
# negative control or a documented non-failure.
$script:StatusErrorExceptions = @()   # @{ Event = '<event name>'; Reason = '<why status=error is legitimate>' }
function Test-StatusErrorException([string]$Line) {
    foreach ($exception in $script:StatusErrorExceptions) {
        if ($Line -match "\bevent=$([regex]::Escape($exception.Event))\b") { return $true }
    }
    return $false
}

# E1.2: trace integrity + DLSS availability preflight, run first on every case (live or replayed).
function Assert-TraceIntegrity($trace, $case) {
    $fallback = @($trace | Where-Object { $_ -match '\bevent=aa_fallback\b' })
    if ($fallback.Count) { throw "$($case.Name): demo fell back from DLSS ($($fallback.Count) aa_fallback event(s)): $($fallback[0])" }
    $traceEnd = @($trace | Where-Object { $_ -match '\bevent=trace_end\b' })
    if ($traceEnd.Count -ne 1) { throw "$($case.Name): expected exactly one event=trace_end, found $($traceEnd.Count) (trace closed abnormally or I/O failure)" }
    if ($traceEnd[0] -notmatch '\bevent=trace_end lines=(\d+) write_failed=0$') { throw "$($case.Name): trace_end reports a write failure or is malformed: $($traceEnd[0])" }
    $declared = [long]$Matches[1]
    if ($trace[$trace.Count - 1] -ne $traceEnd[0]) { throw "$($case.Name): trace_end is not the last trace line" }
    if ($declared -ne $trace.Count - 1) { throw "$($case.Name): trace_end declares lines=$declared but the trace has $($trace.Count - 1) lines before it" }
    $minimum = Get-MinNgxEvaluations $case
    $evaluations = @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_evaluate_result\b' })
    if ($minimum -gt 0 -and $evaluations.Count -lt $minimum) {
        throw "$($case.Name): DLSS case has $($evaluations.Count) ngx_dx11_evaluate_result lines, minimum is $minimum (DLSS did not run?)"
    }
    Write-Output "TRACE_INTEGRITY case=$($case.Name) trace_end_lines=$declared write_failed=0 aa_fallback=0 ngx_evaluations=$($evaluations.Count) min_ngx_evaluations=$minimum"
}

# E1.3: frame-1 motion vectors straight from the G-buffer pass (before RenderMotionVectors / the clear). With identical previous
# and current camera the vectors must be ~0. Threshold 0.01 px: the fixed build measures a constant 0.001953 (= 2^-9, float/half
# rounding of the reprojection, identical in all 10 runs) while the garbage seen before the fix was >= 159.5. (First guess 0.001 was
# below that rounding floor and was raised after the AFTER runs, see E1.3 report.)
$script:Frame1MvMaxAbs = 0.01
function Assert-Frame1Mv($trace, $caseName) {
    $lines = @($trace | Where-Object { $_ -match '\bframe=1 event=mv_sanity stage=pre_clear\b' })
    if ($lines.Count -ne 1) { Write-Output "FRAME1_MV case=$caseName stage=pre_clear frame=1 lines=$($lines.Count) status=error"; throw "${caseName}: expected exactly one mv_sanity stage=pre_clear frame=1 line, found $($lines.Count)" }
    $line = $lines[0]
    if ($line -notmatch '\bnonfinite=(\d+) out_of_range=(\d+) max_abs=([0-9.eE+-]+) ') { Write-Output "FRAME1_MV case=$caseName malformed status=error"; throw "${caseName}: malformed pre_clear line: $line" }
    $nonfinite = [long]$Matches[1]; $outOfRange = [long]$Matches[2]; $maxAbs = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
    $post = @($trace | Where-Object { $_ -match '\bframe=1 event=mv_sanity stage=post_render_mv\b' })
    $postText = if ($post.Count -eq 1 -and $post[0] -match '\bnonfinite=(\d+) out_of_range=(\d+) max_abs=([0-9.eE+-]+) ') { " post_render_mv_nonfinite=$($Matches[1]) post_render_mv_out_of_range=$($Matches[2]) post_render_mv_max_abs=$($Matches[3])" } else { '' }
    $ok = ($nonfinite -eq 0 -and $outOfRange -eq 0 -and $maxAbs -le $script:Frame1MvMaxAbs)
    $status = if ($ok) { 'pass' } else { 'error' }
    Write-Output "FRAME1_MV case=$caseName stage=pre_clear frame=1 nonfinite=$nonfinite out_of_range=$outOfRange max_abs=$maxAbs threshold=$($script:Frame1MvMaxAbs)$postText status=$status"
    if (-not $ok) { throw "${caseName}: frame-1 pre_clear MV not clean (nonfinite=$nonfinite out_of_range=$outOfRange max_abs=$maxAbs, threshold $($script:Frame1MvMaxAbs))" }
}

# Asserts the demo's event=hud_resources samples (>=3, all pass, zero mismatches, HUD present, negative control changed_in_hud>0).
function Assert-HudResources($trace, $caseName) {
    $samples = @($trace | Where-Object { $_ -match '\bevent=hud_resources\b' })
    if ($samples.Count -lt 3) { throw "${caseName}: expected >=3 hud_resources samples, got $($samples.Count)" }
    $last = $null
    foreach ($line in $samples) {
        if ($line -notmatch '\bstatus=pass\b') { throw "${caseName}: hud_resources sample not passing: $line" }
        $v = @{}
        foreach ($key in @('hud_pixels', 'opaque_pixels', 'translucent_pixels', 'outside_mismatch', 'opaque_mismatch', 'translucent_mismatch', 'mask_invalid', 'changed_in_hud')) {
            if ($line -notmatch "\b$key=(\d+)\b") { throw "${caseName}: hud_resources missing ${key}: $line" }
            $v[$key] = [long]$Matches[1]
        }
        foreach ($zero in @('outside_mismatch', 'opaque_mismatch', 'translucent_mismatch', 'mask_invalid')) {
            if ($v[$zero] -ne 0) { throw "${caseName}: hud_resources $zero=$($v[$zero]): $line" }
        }
        foreach ($positive in @('hud_pixels', 'opaque_pixels', 'translucent_pixels', 'changed_in_hud')) {
            if ($v[$positive] -le 0) { throw "${caseName}: hud_resources $positive=$($v[$positive]): $line" }
        }
        # The two HUD elements must partition the HUD, and the HUD must change (almost) every pixel it covers.
        if ($v.opaque_pixels + $v.translucent_pixels -ne $v.hud_pixels) { throw "${caseName}: hud_resources opaque+translucent != hud_pixels: $line" }
        if ($v.changed_in_hud * 100 -lt $v.hud_pixels * 99) { throw "${caseName}: hud_resources negative control too weak (changed_in_hud < 99% of hud_pixels): $line" }
        $last = $v
    }
    Write-Output "HUD_RESOURCES case=$caseName samples=$($samples.Count) hud_pixels=$($last.hud_pixels) opaque=$($last.opaque_pixels) translucent=$($last.translucent_pixels) outside_mismatch=0 negative_control=changed_in_hud:$($last.changed_in_hud) status=pass"
}

function Assert-OutputTests($trace, $caseName, $consumerName, $addon) {
    $results = @($trace | Where-Object { $_ -match 'event=output_test_result\b' })
    if ($results.Count -ne 8) { throw "${caseName}: expected 8 output tests, got $($results.Count)" }
    foreach ($result in $results) {
        if ($result -notmatch '\bframe=(\d+) event=output_test_result resource=([0-9A-Fa-f]+) size=(\d+)x(\d+) pixels=(\d+) sentinel=0 nonfinite=0 nonzero=(\d+) status=pass') {
            throw "${caseName}: invalid output test: $result"
        }
        $frame = $Matches[1]; $resource = $Matches[2]; $width = [long]$Matches[3]; $height = [long]$Matches[4]
        $pixels = [long]$Matches[5]; $nonzero = [long]$Matches[6]
        if ($pixels -ne $width * $height -or $nonzero -eq 0) { throw "${caseName}: invalid output pixel count" }
        $controls = @($trace | Where-Object { $_ -match "\bframe=$frame event=output_test_control resource=$resource pixels=$pixels sentinel=$pixels\b" })
        $inputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*output=$resource\b" })
        $evaluations = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" })
        $consumers = @($trace | Where-Object { $_ -match "\bframe=$frame event=output_test_consumer source=$resource ps_t0=$resource target=([0-9A-Fa-f]+) om_rtv0=\1 status=pass\b" })
        if ($controls.Count -ne 1 -or $inputs.Count -ne 1 -or $evaluations.Count -ne 1 -or $consumers.Count -ne 1) {
            throw "${caseName}: sentinel, NGX output, or $consumerName binding mismatch on frame $frame"
        }
        if ($consumerName -eq 'backbuffer_blit') {
            if ($result -notmatch '\bsentinel_rgb=(\d+)\b' -or [long]$Matches[1] -gt [math]::Floor($pixels / 1000)) {
                throw "${caseName}: insufficient RGB change on frame $frame"
            }
            if ($consumers[0] -notmatch '\btarget=([0-9A-Fa-f]+)\b') { throw "${caseName}: missing blit target" }
            $target = $Matches[1].TrimStart('0')
            if (-not @($addon | Where-Object { $_ -match "event=back_buffer index=0 resource=0x0*$target\b" }).Count) {
                throw "${caseName}: blit target is not an observed swapchain backbuffer"
            }
        }
        $qpcs = @()
        foreach ($entry in @($inputs[0], $controls[0], $evaluations[0], $result, $consumers[0])) {
            if ($entry -notmatch '\bqpc=(\d+)\b') { throw "${caseName}: output event has no QPC" }
            $qpcs += [long]$Matches[1]
        }
        for ($i = 1; $i -lt $qpcs.Count; ++$i) {
            if ($qpcs[$i] -le $qpcs[$i - 1]) { throw "${caseName}: output event ordering is invalid" }
        }
    }
    Write-Output "OUTPUT_TEST frames=$($results.Count) sentinel_overwritten=1 consumer=$consumerName"
}

function Assert-ColorReadback($trace, $caseName, $minimum = 1) {
    $colors = @($trace | Where-Object { $_ -match 'event=color_readback label=dlss_color\b' })
    if ($colors.Count -lt $minimum) { throw "${caseName}: insufficient DLSS color readbacks: $($colors.Count)" }
    foreach ($color in $colors) {
        if ($color -notmatch '\bframe=(\d+) event=color_readback label=dlss_color resource=([0-9A-Fa-f]+) region=(\d+),(\d+),(\d+),(\d+) pixels=(\d+) nonfinite=(\d+) nonzero=(\d+)') {
            throw "${caseName}: malformed color readback: $color"
        }
        $frame = $Matches[1]; $resource = $Matches[2]; $x = $Matches[3]; $y = $Matches[4]
        $width = [long]$Matches[5]; $height = [long]$Matches[6]
        if ([long]$Matches[7] -ne $width * $height -or [long]$Matches[8] -ne 0 -or [long]$Matches[9] -eq 0) {
            throw "${caseName}: invalid or all-black RGB input color: $color"
        }
        $inputs = @($trace | Where-Object {
            $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs color=$resource\b.*render=${width}x${height} offset=$x,$y\b"
        })
        if ($inputs.Count -ne 1) { throw "${caseName}: color readback does not match NGX input and region: $color" }
    }
    Write-Output "COLOR_READBACK captures=$($colors.Count) finite=1 input_identity=matched"
}

function Get-HarnessStamp { (Get-Date).ToString('yyyyMMdd-HHmmss-fff') }

# Moves (never deletes, never overwrites) <workingDirectory>\ReShade.log into <workingDirectory>\archive\.
function Move-ReShadeLogToArchive($workingDirectory, $prefix, $caseName) {
    $source = Join-Path $workingDirectory 'ReShade.log'
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { return $null }
    $archiveDirectory = Join-Path $workingDirectory 'archive'
    New-Item -ItemType Directory -Force -Path $archiveDirectory | Out-Null
    $stamp = Get-HarnessStamp
    $destination = Join-Path $archiveDirectory "ReShade_${prefix}-${caseName}-${stamp}.log"
    $counter = 1
    while (Test-Path -LiteralPath $destination) {
        $destination = Join-Path $archiveDirectory "ReShade_${prefix}-${caseName}-${stamp}-${counter}.log"
        ++$counter
    }
    Move-Item -LiteralPath $source -Destination $destination
    return $destination
}

# Terminal frame per case for -FastExit. Sources: TemporalDiagnostics.cpp scene-jitter window 120..123 (setting 2: ..183),
# gpu pipeline 120..128, history resets 120/121/240/241, resize gpu 120..260; DemoMain cycle 1/121/241/361.
function Get-FastExitTerminalFrame($caseName) {
    switch ($caseName) {
        'scene-jitter' { return [int]123 }
        'scene-jitter-sweep' { return [int]183 }
        { $_ -in @('scene-mip', 'scene-sampling', 'gbuffer-content', 'gbuffer-reference', 'gbuffer-material', 'toksvig', 'addon-upscale-stage2', 'hud-resources', 'frame1-mv') } { return [int]120 }
        { $_ -in @('gpu-pipeline', 'gpu-pipeline-dlss') } { return [int]128 }
        { $_ -in @('history-taa', 'history-dlss', 'stencil-reset') } { return [int]241 }
        { $_ -in @('resource-resize', 'resource-resize-dlss') } { return [int]260 }
        'mode-transitions' { return [int]361 }
        default { return $null }
    }
}

# Incremental reader for -FastExit. $State keys: Path, Offset, Leftover, MaxFrame, Pacing. IO errors are retried next tick.
function Read-TraceIncrement([hashtable]$State) {
    try {
        $stream = [IO.File]::Open($State.Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        try {
            $available = $stream.Length - $State.Offset
            if ($available -le 0) { return }
            $null = $stream.Seek($State.Offset, [IO.SeekOrigin]::Begin)
            $buffer = New-Object byte[] $available
            $total = 0
            while ($total -lt $available) {
                $read = $stream.Read($buffer, $total, $available - $total)
                if ($read -le 0) { break }
                $total += $read
            }
            $State.Offset += $total
            $text = $State.Leftover + [Text.Encoding]::UTF8.GetString($buffer, 0, $total)
        }
        finally { $stream.Dispose() }
    }
    catch [System.IO.IOException], [System.UnauthorizedAccessException] { $State.IoErrors = [int]$State.IoErrors + 1; return }
    $segments = $text -split "`n"
    $State.Leftover = $segments[$segments.Count - 1]
    for ($i = 0; $i -lt $segments.Count - 1; ++$i) {
        $line = $segments[$i]
        if ($line -match '\bframe=(\d+) ') {
            $frame = [long]$Matches[1]
            if ($frame -gt $State.MaxFrame) { $State.MaxFrame = $frame }
        }
        if ($line -match 'event=frame_pacing limit=') { $State.Pacing = $State.Pacing + 1 }
        # Addon log (OptiScaler-ReShade_*.log) progress: present sequence / logger_progress counter.
        if ($line -match 'event=(?:present sequence|logger_progress present_counter)=(\d+)') {
            $present = [long]$Matches[1]
            if ($present -gt [long]$State.MaxPresent) { $State.MaxPresent = $present }
        }
    }
}

# E1.7a: -RenderDocCaptureOnly. Launches the demo WITHOUT ReShade / the add-on (separate stage folder "renderdoc-app" beside the
# results folder: exe + non-ReShade DLLs only; the shader search walks up to <run>\donut\shaders\dxbc), with RenderDoc loaded
# in-process by the demo (-diagnostic-renderdoc-capture-frame N, renderdoc_app.h API; renderdoccmd cannot target a frame number).
# The .rdc is written next to the case results. Asserts RDC_CAPTURE frame=<N> rdc_bytes>0 events>0 reshade_loaded=0; opens the
# capture with qrenderdoc --python tools\renderdoc_list_events.py. Any failure (e.g. frame never reached) -> FAIL + exit 1.
if ($RenderDocCaptureOnly) {
    if ($Replay) { throw '-RenderDocCaptureOnly cannot be combined with -ReplayDir' }
    foreach ($boundName in $PSBoundParameters.Keys) {
        if ($boundName -ne 'RenderDocCaptureOnly' -and $boundName -match 'Only$|^Scene|^GBufferIdentityOff$|^IdentityHashReferenceLog$|^StressFps$|^DiagnosticHideDlss$') {
            throw "-RenderDocCaptureOnly cannot be combined with -$boundName"
        }
    }
    $rdControl = [bool]$RenderDocControlNoCapture
    $rdLodArgument = ''
    if ($RenderDocAaMode -eq 'temporal' -and -not $rdControl) { $rdLodArgument = " -diagnostic-lod-bias-like-dlss $RenderDocLodDisplayWidth" }
    $rdCase = @{ Name = 'renderdoc-capture'; Args = "-aamode $RenderDocAaMode -diagnostic-ldr$rdLodArgument -diagnostic-renderdoc-capture-frame $RenderDocFrame"; Readback = $false }
    $rdWindowWidth = $RenderDocWidth; $rdWindowHeight = $RenderDocHeight
    if ($rdControl) {
        # Control: DLSS, no RenderDoc flag/DLL; the window is the DLSS display size so NGX renders at the E1.6 render size.
        $rdCase = @{ Name = 'renderdoc-control'; Args = '-aamode dlss -diagnostic-ldr'; Readback = $false }
        $rdWindowWidth = $RenderDocLodDisplayWidth; $rdWindowHeight = [int][math]::Round($RenderDocLodDisplayWidth * 9 / 16)
    }
    $rdCaseDirectory = Join-Path $output $rdCase.Name
    $rdStage = Join-Path (Split-Path -Parent $output) 'renderdoc-app'
    $rdProcess = $null
    $rdPassed = $false
    $rdFailure = ''
    Write-Phase "phase=case_start case=$($rdCase.Name)"
    try {
        foreach ($rdRequired in @('renderdoc.dll', 'qrenderdoc.exe')) {
            if (-not (Test-Path -LiteralPath (Join-Path $RenderDocDir $rdRequired) -PathType Leaf)) { throw "RenderDoc not found: $(Join-Path $RenderDocDir $rdRequired)" }
        }
        $rdScript = Join-Path $PSScriptRoot 'tools\renderdoc_list_events.py'
        if (-not (Test-Path -LiteralPath $rdScript -PathType Leaf)) { throw "Missing helper: $rdScript" }
        if (Test-Path -LiteralPath $rdStage) { throw "RenderDoc stage folder already exists (never reused): $rdStage" }
        New-Item -ItemType Directory -Path $rdStage, $rdCaseDirectory | Out-Null
        # Stage: the demo exe plus every DLL except the ReShade proxy (dxgi.dll) and anything ReShade/OptiScaler-named.
        $rdExeName = Split-Path -Leaf $executablePath
        $rdLinked = 0; $rdCopied = 0
        foreach ($rdFile in @(Get-ChildItem -LiteralPath $workingDirectory -File)) {
            $keep = ($rdFile.Name -eq $rdExeName) -or ($rdFile.Extension -eq '.dll' -and $rdFile.Name -ine 'dxgi.dll' -and $rdFile.Name -notmatch 'ReShade|OptiScaler')
            if (-not $keep) { continue }
            $rdDest = Join-Path $rdStage $rdFile.Name
            $rdDone = $false
            if ($rdFile.Extension -eq '.dll' -and $rdFile.Length -gt 1MB) {
                try { New-Item -ItemType HardLink -Path $rdDest -Target $rdFile.FullName -ErrorAction Stop | Out-Null; $rdDone = $true; ++$rdLinked } catch { }
            }
            if (-not $rdDone) { Copy-Item -LiteralPath $rdFile.FullName -Destination $rdDest; ++$rdCopied }
        }
        $rdStagedExe = Join-Path $rdStage $rdExeName
        Write-Output "RDC_STAGE dir=$rdStage files=$(@(Get-ChildItem -LiteralPath $rdStage -File).Count) linked=$rdLinked copied=$rdCopied reshade_proxy_staged=$([int](Test-Path -LiteralPath (Join-Path $rdStage 'dxgi.dll'))) addon_staged=$([int](Test-Path -LiteralPath (Join-Path $rdStage 'OptiScaler.addon64')))"
        foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_TRACE', '1', 'Process')
        [Environment]::SetEnvironmentVariable('DONUT_MEDIA_PATH', $media, 'Process')
        # Same scene-jitter sequence as the E1.6 identity run (frame 120 jitter), without the coverage/identity passes.
        [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_SCENE_JITTER_TEST', '1', 'Process')
        if (-not $rdControl) {
            [Environment]::SetEnvironmentVariable('OPTISCALER_RENDERDOC_DLL', (Join-Path $RenderDocDir 'renderdoc.dll'), 'Process')
            [Environment]::SetEnvironmentVariable('OPTISCALER_RENDERDOC_CAPTURE_TEMPLATE', (Join-Path $rdCaseDirectory 'scene'), 'Process')
        }
        $rdProcess = Start-Process -FilePath $rdStagedExe -WorkingDirectory $rdStage -ArgumentList "-d3d11 -width $rdWindowWidth -height $rdWindowHeight $($rdCase.Args)" -PassThru
        $rdStartup = [Diagnostics.Stopwatch]::StartNew()
        do {
            $rdProcess.Refresh()
            if ($rdProcess.HasExited) { throw "$($rdCase.Name): early exit $($rdProcess.ExitCode) (demo did not start under RenderDoc)" }
            if ($rdProcess.MainWindowHandle -ne 0) { break }
            Start-Sleep -Milliseconds 250
        } while ($rdStartup.Elapsed.TotalSeconds -lt 30)
        if ($rdProcess.MainWindowHandle -eq 0) { throw "$($rdCase.Name): main window did not appear within 30 seconds" }
        $rdWait = [Diagnostics.Stopwatch]::StartNew()
        while ($rdWait.Elapsed.TotalSeconds -lt $SecondsPerCase) {
            $rdProcess.Refresh()
            if ($rdProcess.HasExited) { break }
            if (-not $rdControl -and @(Get-ChildItem -LiteralPath $rdCaseDirectory -Filter '*.rdc' -File -ErrorAction SilentlyContinue).Count) { Start-Sleep -Milliseconds 1500; break }
            if ($rdControl -and $rdWait.Elapsed.TotalSeconds -ge 8) { break }
            Start-Sleep -Milliseconds 250
        }
        $rdProcess.Refresh()
        if ($rdProcess.HasExited) { throw "$($rdCase.Name): early exit $($rdProcess.ExitCode)" }
        $rdModules = @()
        try { $rdModules = @($rdProcess.Modules | ForEach-Object { $_.FileName }) } catch { Write-Output "RDC_MODULES unavailable=$($_.Exception.Message)" }
        $rdReshadeModules = @($rdModules | Where-Object { (Split-Path -Leaf $_) -match 'ReShade|OptiScaler' -or ((Split-Path -Leaf $_) -ieq 'dxgi.dll' -and (Split-Path -Parent $_) -ieq $rdStage) })
        $rdRenderDocModules = @($rdModules | Where-Object { (Split-Path -Leaf $_) -ieq 'renderdoc.dll' })
        # Full module list (sorted) beside the case results, so two runs (e.g. DLSS under RenderDoc vs the control) can be diffed.
        $rdModules | Sort-Object | Set-Content -LiteralPath (Join-Path $rdCaseDirectory 'rdc-modules.txt') -Encoding ASCII
        $rdModuleNames = ''
        if ($rdReshadeModules.Count -gt 0) { $rdModuleNames = " names=$((@($rdReshadeModules | ForEach-Object { $_ }) -join ';'))" }
        Write-Output "RDC_MODULES count=$($rdModules.Count) reshade_modules=$($rdReshadeModules.Count) renderdoc_modules=$($rdRenderDocModules.Count)$rdModuleNames"
        if (-not $rdProcess.CloseMainWindow()) { throw "$($rdCase.Name): could not request close, PID $($rdProcess.Id)" }
        if (-not $rdProcess.WaitForExit(20000)) { throw "$($rdCase.Name): close timed out, PID $($rdProcess.Id)" }
        $rdExit = $rdProcess.ExitCode
        $rdTraceFiles = @(Get-ChildItem -LiteralPath $rdStage -Filter "TemporalInputs_$($rdProcess.Id)_*.log")
        if ($rdTraceFiles.Count -ne 1) { throw "$($rdCase.Name): expected one TemporalInputs_$($rdProcess.Id)_*.log, found $($rdTraceFiles.Count)" }
        Copy-Item -LiteralPath $rdTraceFiles[0].FullName -Destination $rdCaseDirectory
        $rdReshadeLogs = @(Get-ChildItem -LiteralPath $rdStage -File | Where-Object { $_.Name -match '^ReShade.*\.log$|^OptiScaler-ReShade_.*\.log$' })
        $rdTrace = @(Get-Content -LiteralPath (Join-Path $rdCaseDirectory $rdTraceFiles[0].Name))
        $rdInit = @($rdTrace | Where-Object { $_ -match '\bevent=renderdoc_init\b' })
        $rdEnd = @($rdTrace | Where-Object { $_ -match '\bevent=renderdoc_capture_end\b' })
        $rdLastFrame = [long]-1
        foreach ($rdLine in $rdTrace) { if ($rdLine -match '\bframe=(\d+) ' -and [long]$Matches[1] -gt $rdLastFrame) { $rdLastFrame = [long]$Matches[1] } }
        $rdNgx = @($rdTrace | Where-Object { $_ -match '\bevent=ngx_dx11_evaluate_result\b' }).Count
        $rdFallback = @($rdTrace | Where-Object { $_ -match '\bevent=aa_fallback\b' }).Count
        Write-Output "RDC_TRACE init=$($rdInit.Count) end=$($rdEnd.Count) last_frame=$rdLastFrame ngx_evaluations=$rdNgx aa_fallback=$rdFallback aa_mode=$RenderDocAaMode exit_code=$rdExit"
        if ($rdControl) {
            $rdTraceEnd = @($rdTrace | Where-Object { $_ -match '\bevent=trace_end lines=\d+ write_failed=0$' })
            Write-Output "RDC_CONTROL ngx_evaluations=$rdNgx aa_fallback=$rdFallback modules=$($rdModules.Count) reshade_modules=$($rdReshadeModules.Count) renderdoc_modules=$($rdRenderDocModules.Count) last_frame=$rdLastFrame trace_end_ok=$($rdTraceEnd.Count) exit_code=$rdExit window=${rdWindowWidth}x$rdWindowHeight"
            if ($rdInit.Count -ne 0) { throw "$($rdCase.Name): control run must not initialise RenderDoc" }
            if ($rdExit -ne 0 -or $rdTraceEnd.Count -ne 1) { throw "$($rdCase.Name): control run did not end cleanly (exit $rdExit, trace_end lines $($rdTraceEnd.Count))" }
            if ($rdFallback -ne 0 -or $rdNgx -le 0) { throw "$($rdCase.Name): control expected NGX evaluations > 0 and aa_fallback=0 (ngx=$rdNgx aa_fallback=$rdFallback)" }
            if ($rdReshadeModules.Count -ne 0) { throw "$($rdCase.Name): ReShade/OptiScaler present in the control run" }
            $rdPassed = $true
            Write-Output "PASS $($rdCase.Name) pid=$($rdProcess.Id) ngx_evaluations=$rdNgx"
        } else {
        if ($rdInit.Count -ne 1 -or $rdInit[0] -notmatch '\bstatus=ready\b') { throw "$($rdCase.Name): RenderDoc API not ready in the demo: $($rdInit -join ' | ')" }
        if ($rdEnd.Count -ne 1) { throw "$($rdCase.Name): expected one renderdoc_capture_end line, found $($rdEnd.Count)" }
        if ($rdEnd[0] -match '\bstatus=not_reached\b') {
            Write-Output "RDC_CAPTURE frame=$RenderDocFrame status=fail reason=frame_not_reached last_frame=$rdLastFrame rdc_bytes=0 events=0 reshade_loaded=$([int]($rdReshadeModules.Count -gt 0 -or $rdReshadeLogs.Count -gt 0))"
            throw "$($rdCase.Name): RDC_CAPTURE frame $RenderDocFrame never reached (trace last frame $rdLastFrame within $SecondsPerCase s); no capture taken"
        }
        if ($rdExit -ne 0) { throw "$($rdCase.Name): exit $rdExit" }
        Assert-TraceIntegrity $rdTrace $rdCase
        if ($rdEnd[0] -notmatch '\bstatus=ok\b' -or $rdEnd[0] -notmatch '\bpath=(.+)$') { throw "$($rdCase.Name): capture did not end ok: $($rdEnd[0])" }
        $rdcPath = $Matches[1].Trim()
        if (-not (Test-Path -LiteralPath $rdcPath -PathType Leaf)) {
            # GetCapture() can return the path template without the suffix RenderDoc appends (observed: ...\scene for scene_capture.rdc).
            $rdcCandidates = @(Get-ChildItem -LiteralPath $rdCaseDirectory -Filter '*.rdc' -File)
            if ($rdcCandidates.Count -ne 1) { throw "$($rdCase.Name): capture file missing: $rdcPath (and $($rdcCandidates.Count) *.rdc in $rdCaseDirectory)" }
            Write-Output "RDC_PATH_RESOLVED reported=$rdcPath actual=$($rdcCandidates[0].FullName)"
            $rdcPath = $rdcCandidates[0].FullName
        }
        $rdcItem = Get-Item -LiteralPath $rdcPath
        if ($rdcItem.Length -le 0) { throw "$($rdCase.Name): capture file is empty: $rdcPath" }
        $rdcHash = (Get-FileHash -LiteralPath $rdcPath -Algorithm SHA256).Hash
        # Jitter equality against a DLSS run (the NGX-free capture must use the same per-frame jitter sequence).
        $rdJitterText = ''
        if ($RenderDocJitterReferenceLog) {
            if (-not (Test-Path -LiteralPath $RenderDocJitterReferenceLog -PathType Leaf)) { throw "$($rdCase.Name): jitter reference log not found: $RenderDocJitterReferenceLog" }
            $rdJitterOf = {
                param($lines)
                $map = @{}
                foreach ($l in $lines) {
                    if ($l -match '\bframe=(\d+) event=frame mode=\S+ .*? jitter=(-?[0-9.]+),(-?[0-9.]+) ') { $map[[int]$Matches[1]] = @([double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture), [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)) }
                }
                return $map
            }
            $rdOurJitter = & $rdJitterOf $rdTrace
            $rdRefJitter = & $rdJitterOf @(Get-Content -LiteralPath $RenderDocJitterReferenceLog)
            $rdCommon = 0; $rdJitterMismatch = 0
            foreach ($k in $rdOurJitter.Keys) {
                if (-not $rdRefJitter.ContainsKey($k)) { continue }
                ++$rdCommon
                if ([math]::Abs($rdOurJitter[$k][0] - $rdRefJitter[$k][0]) -gt 1e-5 -or [math]::Abs($rdOurJitter[$k][1] - $rdRefJitter[$k][1]) -gt 1e-5) { ++$rdJitterMismatch }
            }
            Write-Output "RDC_JITTER_EQUAL reference=$RenderDocJitterReferenceLog common_frames=$rdCommon mismatches=$rdJitterMismatch has_frame_$RenderDocFrame=$([int]($rdOurJitter.ContainsKey([int]$RenderDocFrame) -and $rdRefJitter.ContainsKey([int]$RenderDocFrame)))"
            if ($rdCommon -lt 10 -or $rdJitterMismatch -ne 0 -or -not ($rdOurJitter.ContainsKey([int]$RenderDocFrame) -and $rdRefJitter.ContainsKey([int]$RenderDocFrame))) { throw "$($rdCase.Name): jitter sequence differs from the reference (common=$rdCommon mismatches=$rdJitterMismatch)" }
            $rdJitterText = " jitter_equal_frames=$rdCommon"
        }
        # E1.7a-fix: the capture run's scene_implicit_point lines must match the DLSS reference trace (same draw ids / depth / LOD).
        $rdEquivFailure = ''
        if ($RenderDocGBufferReferenceLog) {
            if (-not (Test-Path -LiteralPath $RenderDocGBufferReferenceLog -PathType Leaf)) { throw "$($rdCase.Name): G-buffer reference log not found: $RenderDocGBufferReferenceLog" }
            $rdPointOf = {
                param($lines)
                $map = @{}
                foreach ($l in $lines) {
                    if ($l.Contains('event=scene_implicit_point') -and $l -match '\bframe=(\d+) event=scene_implicit_point index=(\d+) id=(\d+) depth=([0-9A-Fa-f]+) normal=(\S+) lod=(\S+) name=(.*)$') {
                        $map["$($Matches[1]):$($Matches[2])"] = [pscustomobject]@{ Id = $Matches[3]; Depth = $Matches[4]; Normal = $Matches[5]; Lod = [double]::Parse($Matches[6], [Globalization.CultureInfo]::InvariantCulture); Name = $Matches[7] }
                    }
                }
                return $map
            }
            $rdOurPoints = & $rdPointOf $rdTrace
            $rdRefPoints = & $rdPointOf ([IO.File]::ReadLines($RenderDocGBufferReferenceLog))
            $rdTotal = 0; $rdEqId = 0; $rdEqDepth = 0; $rdEqLod = 0; $rdEqNormal = 0; $rdEqNormalClose = 0; $rdEqName = 0; $rdMissing = 0; $rdFirstDiff = ''
            foreach ($k in $rdRefPoints.Keys) {
                if (-not $rdOurPoints.ContainsKey($k)) { ++$rdMissing; continue }
                ++$rdTotal
                $o = $rdOurPoints[$k]; $r = $rdRefPoints[$k]
                if ($o.Id -eq $r.Id) { ++$rdEqId }
                if ($o.Depth -eq $r.Depth) { ++$rdEqDepth }
                if ([math]::Abs($o.Lod - $r.Lod) -le 1e-6) { ++$rdEqLod }
                if ($o.Name -eq $r.Name) { ++$rdEqName }
                if ($o.Normal -eq $r.Normal) { ++$rdEqNormal }
                $on = $o.Normal.Split(','); $rn = $r.Normal.Split(',')
                $close = $on.Count -eq 3 -and $rn.Count -eq 3
                if ($close) { for ($i = 0; $i -lt 3; ++$i) { if ([math]::Abs([double]::Parse($on[$i], [Globalization.CultureInfo]::InvariantCulture) - [double]::Parse($rn[$i], [Globalization.CultureInfo]::InvariantCulture)) -gt 1e-5) { $close = $false } } }
                if ($close) { ++$rdEqNormalClose }
                if (-not $rdFirstDiff -and ($o.Id -ne $r.Id -or $o.Depth -ne $r.Depth -or [math]::Abs($o.Lod - $r.Lod) -gt 1e-6)) { $rdFirstDiff = " first_diff=$k(ours id=$($o.Id) depth=$($o.Depth) lod=$($o.Lod); ref id=$($r.Id) depth=$($r.Depth) lod=$($r.Lod))" }
            }
            Write-Output "RDC_GBUFFER_EQUIV reference=$RenderDocGBufferReferenceLog points=$($rdRefPoints.Count) ours=$($rdOurPoints.Count) compared=$rdTotal missing=$rdMissing id_equal=$rdEqId/$rdTotal depth_equal=$rdEqDepth/$rdTotal lod_equal=$rdEqLod/$rdTotal name_equal=$rdEqName/$rdTotal normal_equal=$rdEqNormal/$rdTotal normal_close_1e-5=$rdEqNormalClose/$rdTotal$rdFirstDiff"
            if ($rdTotal -lt 1 -or $rdMissing -ne 0 -or $rdOurPoints.Count -ne $rdRefPoints.Count -or $rdEqId -ne $rdTotal -or $rdEqDepth -ne $rdTotal -or $rdEqLod -ne $rdTotal) {
                $rdEquivFailure = "$($rdCase.Name): RDC_GBUFFER_EQUIV failed (compared=$rdTotal missing=$rdMissing id=$rdEqId depth=$rdEqDepth lod=$rdEqLod of $rdTotal)"
            }
        }
        # Open the capture with qrenderdoc --python and list its actions.
        $rdInspectOut = Join-Path $rdCaseDirectory 'rdc-actions.txt'
        [Environment]::SetEnvironmentVariable('OPTISCALER_RDC_FILE', $rdcPath, 'Process')
        [Environment]::SetEnvironmentVariable('OPTISCALER_RDC_OUT', $rdInspectOut, 'Process')
        $rdInspect = Start-Process -FilePath (Join-Path $RenderDocDir 'qrenderdoc.exe') -ArgumentList "--python `"$rdScript`"" -PassThru
        $rdInspectWatch = [Diagnostics.Stopwatch]::StartNew()
        while ($rdInspectWatch.Elapsed.TotalSeconds -lt 120) {
            if ((Test-Path -LiteralPath $rdInspectOut -PathType Leaf) -and @(Select-String -LiteralPath $rdInspectOut -Pattern '^RDC_INSPECT_DONE' -Quiet)) { break }
            $rdInspect.Refresh(); if ($rdInspect.HasExited) { break }
            Start-Sleep -Milliseconds 500
        }
        Start-Sleep -Milliseconds 500
        $rdInspect.Refresh()
        if (-not $rdInspect.HasExited) { Stop-Process -Id $rdInspect.Id -Force -ErrorAction SilentlyContinue }
        if (-not (Test-Path -LiteralPath $rdInspectOut -PathType Leaf)) { throw "$($rdCase.Name): qrenderdoc produced no action list (RDC_INSPECT failed to run)" }
        $rdActions = @(Get-Content -LiteralPath $rdInspectOut)
        $rdErrors = @($rdActions | Where-Object { $_ -match '^RDC_INSPECT_ERROR' })
        if ($rdErrors.Count) { throw "$($rdCase.Name): $($rdErrors[0])" }
        $rdEvents = @($rdActions | Where-Object { $_ -match '^RDC_EVENTS total=(\d+) draws=(\d+) clears=(\d+)' })
        if ($rdEvents.Count -ne 1) { throw "$($rdCase.Name): action list has no RDC_EVENTS line" }
        $null = $rdEvents[0] -match '^RDC_EVENTS total=(\d+) draws=(\d+) clears=(\d+)'
        $rdEventCount = [long]$Matches[1]; $rdDrawCount = [long]$Matches[2]
        Write-Output "RDC_EVENTS events=$rdEventCount draws=$rdDrawCount actions_file=$rdInspectOut"
        # G-buffer pass: a marker group named like GBuffer, else the group whose draw count is nearest to the ~95 forward draws.
        $rdGroups = @($rdActions | Where-Object { $_ -match '^RDC_GROUP depth=(\d+) draws=(\d+) name=(.*)$' } | ForEach-Object {
            $null = $_ -match '^RDC_GROUP depth=(\d+) draws=(\d+) name=(.*)$'; [pscustomobject]@{ Depth = [int]$Matches[1]; Draws = [int]$Matches[2]; Name = $Matches[3] } })
        $rdByName = @($rdGroups | Where-Object { $_.Name -match 'GBuffer|G-Buffer|G_Buffer' } | Sort-Object Depth -Descending)
        if ($rdByName.Count) { Write-Output "RDC_GBUFFER_PASS method=name marker=`"$($rdByName[0].Name)`" draws=$($rdByName[0].Draws) groups_total=$($rdGroups.Count)" }
        else {
            $rdNear = @($rdGroups | Where-Object { $_.Draws -ge 60 -and $_.Draws -le 140 } | Sort-Object @{ Expression = { [math]::Abs($_.Draws - 95) } }, Depth | Select-Object -First 1)
            if ($rdNear.Count) { Write-Output "RDC_GBUFFER_PASS method=draw_count marker=`"$($rdNear[0].Name)`" draws=$($rdNear[0].Draws) groups_total=$($rdGroups.Count)" }
            else { Write-Output "RDC_GBUFFER_PASS method=none groups_total=$($rdGroups.Count) total_draws=$rdDrawCount" }
        }
        $rdReshadeLoaded = [int]($rdReshadeModules.Count -gt 0 -or $rdReshadeLogs.Count -gt 0)
        Write-Output "RDC_CAPTURE frame=$RenderDocFrame rdc_bytes=$($rdcItem.Length) events=$rdEventCount draws=$rdDrawCount reshade_loaded=$rdReshadeLoaded renderdoc_loaded=$([int]($rdRenderDocModules.Count -gt 0)) aa_mode=$RenderDocAaMode render=${RenderDocWidth}x$RenderDocHeight ngx_evaluations=$rdNgx$rdJitterText sha256=$rdcHash path=$rdcPath"
        if ($rdReshadeLoaded -ne 0) { throw "$($rdCase.Name): ReShade/OptiScaler present in the capture run (modules=$($rdReshadeModules.Count) logs=$($rdReshadeLogs.Count))" }
        if ($rdEventCount -le 0) { throw "$($rdCase.Name): capture has no events" }
        if ($rdEquivFailure) { throw $rdEquivFailure }
        $rdPassed = $true
        Write-Output "PASS $($rdCase.Name) pid=$($rdProcess.Id) rdc_bytes=$($rdcItem.Length) events=$rdEventCount"
        }
    }
    catch {
        $rdFailure = $_.Exception.Message
        Write-Warning "FAIL $($rdCase.Name): $rdFailure"
        try {
            if ($rdProcess -and $rdCaseDirectory -and (Test-Path -LiteralPath $rdCaseDirectory -PathType Container)) {
                Get-ChildItem -LiteralPath $rdStage -Filter "TemporalInputs_$($rdProcess.Id)_*.log" -ErrorAction SilentlyContinue | ForEach-Object {
                    if (-not (Test-Path -LiteralPath (Join-Path $rdCaseDirectory $_.Name))) { Copy-Item -LiteralPath $_.FullName -Destination $rdCaseDirectory }
                }
            }
        } catch { Write-Warning "$($rdCase.Name): evidence preservation failed: $_" }
    }
    finally {
        if ($rdProcess) {
            $rdProcess.Refresh()
            if (-not $rdProcess.HasExited) {
                if (-not $rdProcess.CloseMainWindow() -or -not $rdProcess.WaitForExit(10000)) { Stop-Process -Id $rdProcess.Id -Force -ErrorAction SilentlyContinue }
            }
        }
        foreach ($name in $environmentNames) { [Environment]::SetEnvironmentVariable($name, $previousEnvironment[$name], 'Process') }
        foreach ($name in @('OPTISCALER_RDC_FILE', 'OPTISCALER_RDC_OUT')) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    }
    Write-Phase "phase=summary passed=$([int]$rdPassed) failed=$([int](-not $rdPassed))"
    Write-Output "HARNESS_SUMMARY passed=$([int]$rdPassed) failed=$([int](-not $rdPassed))"
    if (-not $rdPassed) { Write-Output "HARNESS_FAILURE $($rdCase.Name): $rdFailure"; exit 1 }
    exit 0
}

$harnessExitCode = 0
try {
    $baselineHashes = @{}
    [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_TRACE', '1', 'Process')
    [Environment]::SetEnvironmentVariable('OPTISCALER_PROBE_DETAIL_START', $null, 'Process')
    $outputTest = $null
    if ($OutputOnly -or $CombinedOnly -or $LdrOutputOnly) { $outputTest = '1' }
    [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_OUTPUT_TEST', $outputTest, 'Process')
    $influenceTest = $null
    if ($InfluenceOnly -or $CombinedOnly -or $LdrOutputOnly) { $influenceTest = '1' }
    [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_INFLUENCE_TEST', $influenceTest, 'Process')
    [Environment]::SetEnvironmentVariable('DONUT_MEDIA_PATH', $media, 'Process')
    [Environment]::SetEnvironmentVariable('OPTISCALER_DEMO_HIDE_DLSS', $(if ($DiagnosticHideDlss) { '1' } else { $null }), 'Process')
    $failures = New-Object System.Collections.Generic.List[string]
    $passed = 0
    foreach ($case in $cases) {
        Write-Phase "phase=case_start case=$($case.Name)"
        $process = $null
        $caseDirectory = $null
        $terminalFrame = $null
        $fastMode = $null
        try {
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
        $caseDirectory = Join-Path $output $case.Name
        if (-not $Replay) { New-Item -ItemType Directory -Path $caseDirectory | Out-Null }
        $lateAddonPath = $null
        if (-not $Replay -and $case.Name -eq 'late-addon-resource') {
            $lateDirectory = Join-Path $caseDirectory 'late-addon'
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
        $process = Start-Process -FilePath $executablePath -WorkingDirectory $workingDirectory `
            -ArgumentList "-d3d11 -width 640 -height 360 $($case.Args)$stressArgument" -PassThru
        }
        try {
        if (-not $Replay) {
        $startup = [Diagnostics.Stopwatch]::StartNew()
        do {
            $process.Refresh()
            if ($process.HasExited) { throw "$($case.Name): early exit $($process.ExitCode)" }
            if ($process.MainWindowHandle -ne 0) { break }
            Start-Sleep -Milliseconds 250
        } while ($startup.Elapsed.TotalSeconds -lt 30)
        if ($process.MainWindowHandle -eq 0) { throw "$($case.Name): main window did not appear within 30 seconds" }
        $terminalFrame = if ($FastExit) { Get-FastExitTerminalFrame $case.Name } else { $null }
        if ($null -eq $terminalFrame) {
            if ($FastExit) { Write-Output "FAST_EXIT case=$($case.Name) mode=disabled reason=no_terminal_frame" }
            Start-Sleep -Seconds $SecondsPerCase
        } else {
            # TemporalInputs_*.log is opened by the demo with _wfopen_s(..., L"wx") (_SH_SECURE: no other reader while open),
            # so reads normally fail with a sharing violation until exit. The addon log (OptiScaler-ReShade_*.log) is
            # opened with FILE_SHARE_READ and reports present sequence / logger_progress present_counter; presents are
            # >= demo frames, so the addon fallback waits targetFrame + 300 presents (one extra logger_progress period).
            # Either way the frame reached is re-verified against the complete trace after exit (FAST_EXIT_VERIFY).
            $pollWatch = [Diagnostics.Stopwatch]::StartNew()
            $targetFrame = [long]$terminalFrame + 10
            $targetPresent = $targetFrame + 300
            $pollState = @{ Path = $null; Offset = 0L; Leftover = ''; MaxFrame = [long]-1; Pacing = 0; MaxPresent = [long]-1; IoErrors = 0 }
            $addonState = @{ Path = $null; Offset = 0L; Leftover = ''; MaxFrame = [long]-1; Pacing = 0; MaxPresent = [long]-1; IoErrors = 0 }
            $fastMode = 'timeout'
            while ($pollWatch.Elapsed.TotalSeconds -lt $SecondsPerCase) {
                $process.Refresh()
                if ($process.HasExited) { $fastMode = 'exited'; break }
                foreach ($probe in @(@{ State = $pollState; Pattern = "TemporalInputs_$($process.Id)_*.log" },
                                     @{ State = $addonState; Pattern = "OptiScaler-ReShade_$($process.Id)_*.log" })) {
                    if (-not $probe.State.Path) {
                        $found = @(Get-ChildItem -LiteralPath $workingDirectory -Filter $probe.Pattern -ErrorAction SilentlyContinue |
                            Where-Object { -not $existingLogs.ContainsKey($_.FullName) })
                        if ($found.Count -ge 1) { $probe.State.Path = $found[0].FullName }
                    }
                    if ($probe.State.Path) { Read-TraceIncrement $probe.State }
                }
                if ($pollState.MaxFrame -ge $targetFrame -and $pollState.Pacing -ge 100) { $fastMode = 'terminal'; break }
                if ($addonState.MaxPresent -ge $targetPresent) { $fastMode = 'terminal_addon_presents'; break }
                Start-Sleep -Milliseconds 250
            }
            Write-Output "FAST_EXIT case=$($case.Name) mode=$fastMode terminal_frame=$terminalFrame target_frame=$targetFrame target_present=$targetPresent observed_frame=$($pollState.MaxFrame) pacing=$($pollState.Pacing) trace_io_errors=$($pollState.IoErrors) observed_present=$($addonState.MaxPresent) elapsed_ms=$([int]$pollWatch.Elapsed.TotalMilliseconds)"
        }
        $process.Refresh()
        if ($process.HasExited) { throw "$($case.Name): early exit $($process.ExitCode)" }
        if (-not $process.CloseMainWindow()) { throw "$($case.Name): could not request close, PID $($process.Id)" }
        if (-not $process.WaitForExit(20000)) { throw "$($case.Name): close timed out, PID $($process.Id)" }
        if ($process.ExitCode -ne 0) { throw "$($case.Name): exit $($process.ExitCode)" }
        foreach ($pattern in @("TemporalInputs_$($process.Id)_*.log", "OptiScaler-ReShade_$($process.Id)_*.log")) {
            $files = @(Get-ChildItem -LiteralPath $workingDirectory -Filter $pattern |
                Where-Object { -not $existingLogs.ContainsKey($_.FullName) })
            if ($files.Count -ne 1) { throw "$($case.Name): expected one new $pattern, found $($files.Count)" }
            Copy-Item -LiteralPath $files[0].FullName -Destination $caseDirectory
        }
        $reshadeLog = Join-Path $workingDirectory 'ReShade.log'
        if (-not (Test-Path -LiteralPath $reshadeLog -PathType Leaf)) { throw "$($case.Name): ReShade.log was not produced in $workingDirectory" }
        Copy-Item -LiteralPath $reshadeLog -Destination $caseDirectory
        $postArchive = Move-ReShadeLogToArchive $workingDirectory 'post' $case.Name
        Write-Output "RESHADE_LOG_ARCHIVED phase=post case=$($case.Name) path=$postArchive evidence=$(Join-Path $caseDirectory 'ReShade.log')"
        }   # end of live launch/close/collect section (skipped by -ReplayDir)
        $replayTraceFiles = @(Get-ChildItem -LiteralPath $caseDirectory -Filter 'TemporalInputs_*.log')
        if ($replayTraceFiles.Count -ne 1) { throw "$($case.Name): expected one TemporalInputs_*.log in $caseDirectory, found $($replayTraceFiles.Count)" }
        $trace = @(Get-Content -LiteralPath $replayTraceFiles[0].FullName)
        Assert-TraceIntegrity $trace $case
        if ($null -ne $terminalFrame -and $fastMode -like 'terminal*') {
            $verifiedFrame = [long]-1; $verifiedPacing = 0
            foreach ($traceLine in $trace) {
                if ($traceLine -match '\bframe=(\d+) ' -and [long]$Matches[1] -gt $verifiedFrame) { $verifiedFrame = [long]$Matches[1] }
                if ($traceLine -match 'event=frame_pacing limit=') { ++$verifiedPacing }
            }
            if ($verifiedFrame -lt $targetFrame -or $verifiedPacing -lt 100) {
                throw "$($case.Name): FastExit closed before target frame $targetFrame (trace max frame $verifiedFrame, pacing $verifiedPacing)"
            }
            Write-Output "FAST_EXIT_VERIFY case=$($case.Name) target_frame=$targetFrame trace_max_frame=$verifiedFrame pacing=$verifiedPacing status=pass"
        }
        $expectedLimit = if ($StressFps) { 300 } else { 240 }
        $minimumInterval = [math]::Ceiling(1000000000.0 / $expectedLimit)
        $pacing = @($trace | Where-Object { $_ -match 'event=frame_pacing limit=(\d+) interval_ns=(\d+)' })
        if ($pacing.Count -lt 100) { throw "$($case.Name): insufficient frame pacing samples ($($pacing.Count))" }
        foreach ($line in $pacing) {
            if ($line -notmatch 'event=frame_pacing limit=(\d+) interval_ns=(\d+)' -or
                [int]$Matches[1] -ne $expectedLimit -or [long]$Matches[2] -lt $minimumInterval) {
                throw "$($case.Name): invalid frame pacing sample: $line"
            }
        }
        $addonPath = (Get-ChildItem -LiteralPath $caseDirectory -Filter 'OptiScaler-ReShade_*.log').FullName
        $addon = if ($case.Name -eq 'shader-bindings') { $null } else { Get-Content -LiteralPath $addonPath }
        if ($case.Name -in @('resource-resize', 'resource-resize-dlss')) {
            if (-not @($addon | Where-Object { $_ -match 'event=resource_lifetime_capture mode=enabled' }).Count -or
                @($addon | Where-Object { $_ -match 'event=resource_lifetime_error\b' }).Count) {
                throw "$($case.Name): resource lifetime capture unavailable or reported an error"
            }
            $live = @{}
            $seenGenerations = @{}
            $lifetimesByGeneration = @{}
            $lastSequence = 0L
            $creates = 0
            $destroys = 0
            $observed = 0
            $unknown = 0
            $epochs = @{}
            $seenEpochs = @{}
            $epochHistory = @{}
            $epochBegins = 0
            $epochEnds = 0
            $epochObservations = 0
            foreach ($line in $addon) {
                if ($line -match 'event=swapchain_buffer_epoch_error\b') {
                    throw "$($case.Name): swapchain buffer epoch error: $line"
                }
                if ($line -match 'event=swapchain_buffer_epoch action=(begin|end) swapchain=([0-9A-Fa-f]+) device=([0-9A-Fa-f]+) index=(\d+) resource=0x([0-9A-Fa-f]+) epoch=(\d+) resize=[01] qpc_valid=1 qpc=(\d+)') {
                    $action = $Matches[1]; $chain = $Matches[2]; $device = $Matches[3]
                    $index = $Matches[4]; $resource = $Matches[5]; $epoch = $Matches[6]
                    $qpc = [long]$Matches[7]
                    $key = "${chain}:${index}"
                    if ($qpc -le 0 -or $epoch -eq '0') { throw "$($case.Name): invalid swapchain epoch: $line" }
                    if ($action -eq 'begin') {
                        if ($epochs.ContainsKey($key) -or $seenEpochs.ContainsKey($epoch)) {
                            throw "$($case.Name): duplicate live or reused swapchain epoch: $line"
                        }
                        if ($line -notmatch '\bsize=(\d+x\d+)\b') {
                            throw "$($case.Name): missing swapchain buffer size: $line"
                        }
                        $epochs[$key] = @{ Chain = $chain; Index = $index; Device = $device; Resource = $resource; Epoch = $epoch; Qpc = $qpc; Size = $Matches[1]; End = $null }
                        $epochHistory[$epoch] = $epochs[$key]
                        $seenEpochs[$epoch] = $true
                        ++$epochBegins
                    } else {
                        if (-not $epochs.ContainsKey($key) -or $epochs[$key].Epoch -ne $epoch -or
                            $epochs[$key].Device -ne $device -or $epochs[$key].Resource -ne $resource -or
                            $qpc -lt $epochs[$key].Qpc) {
                            throw "$($case.Name): unmatched swapchain epoch end: $line"
                        }
                        $epochs[$key].End = $qpc
                        $epochs.Remove($key)
                        ++$epochEnds
                    }
                } elseif ($line -match 'event=swapchain_buffer_epoch\b') {
                    throw "$($case.Name): malformed swapchain epoch: $line"
                }
                if ($line -match 'event=swapchain_buffer_observe bind_sequence=\d+ device=([0-9A-Fa-f]+) resource=0x([0-9A-Fa-f]+) epoch=(\d+) status=(matched|ambiguous)') {
                    $device = $Matches[1]; $resource = $Matches[2]; $epoch = $Matches[3]; $status = $Matches[4]
                    $matchingEpochs = @($epochs.Values | Where-Object { $_.Device -eq $device -and $_.Resource -eq $resource })
                    if (($status -eq 'matched' -and ($matchingEpochs.Count -ne 1 -or $matchingEpochs[0].Epoch -ne $epoch)) -or
                        ($status -eq 'ambiguous' -and ($matchingEpochs.Count -lt 2 -or $epoch -ne '0'))) {
                        throw "$($case.Name): invalid swapchain buffer observation: $line"
                    }
                    ++$epochObservations
                } elseif ($line -match 'event=swapchain_buffer_observe\b') {
                    throw "$($case.Name): malformed swapchain observation: $line"
                }
                if ($line -match 'event=resource_lifetime action=(create|destroy|observe) sequence=(\d+) (?:bind_sequence=\d+ )?device=([0-9A-Fa-f]+) resource=0x([0-9A-Fa-f]+) generation=(\d+)') {
                    $action = $Matches[1]; $sequence = [long]$Matches[2]
                    $key = "$($Matches[3]):$($Matches[4])"; $generation = $Matches[5]
                    if ($sequence -le $lastSequence) { throw "$($case.Name): lifetime sequence out of order" }
                    $lastSequence = $sequence
                    if ($action -eq 'create') {
                        if ($live.ContainsKey($key) -or $seenGenerations.ContainsKey($generation) -or $generation -eq '0') {
                            throw "$($case.Name): duplicate live resource or generation"
                        }
                        $live[$key] = $generation; $seenGenerations[$generation] = $true; ++$creates
                        if ($line -notmatch '\bqpc_valid=1 qpc=(\d+)\b' -or [long]$Matches[1] -le 0) {
                            throw "$($case.Name): missing or invalid creation QPC"
                        }
                        $lifetimesByGeneration[$generation] = @{
                            Device = $key.Split(':')[0]
                            Resource = $key.Split(':')[1].TrimStart('0').ToUpperInvariant()
                            Created = [long]$Matches[1]; Destroyed = $null
                        }
                    } elseif ($action -eq 'destroy') {
                        if (-not $live.ContainsKey($key) -or $live[$key] -ne $generation) {
                            throw "$($case.Name): destruction does not match live generation"
                        }
                        if ($line -notmatch '\bqpc_valid=1 qpc=(\d+)\b' -or
                            [long]$Matches[1] -le 0 -or
                            [long]$Matches[1] -lt $lifetimesByGeneration[$generation].Created) {
                            throw "$($case.Name): missing, invalid or out-of-order destruction QPC"
                        }
                        $lifetimesByGeneration[$generation].Destroyed = [long]$Matches[1]
                        $live.Remove($key); ++$destroys
                    } elseif ($generation -eq '0') {
                        if ($live.ContainsKey($key) -or $line -notmatch '\bstatus=unknown\b') {
                            throw "$($case.Name): invalid unknown observation"
                        }
                        ++$unknown
                    } else {
                        if (-not $live.ContainsKey($key) -or $live[$key] -ne $generation -or $line -notmatch '\bstatus=live\b') {
                            throw "$($case.Name): observation does not match live generation"
                        }
                        ++$observed
                    }
                }
            }
            if ($creates -lt 2 -or $destroys -lt 2 -or $observed -lt 2) {
                throw "$($case.Name): insufficient lifecycle coverage: create=$creates destroy=$destroys observed=$observed"
            }
            if ($live.Count -ne 0 -or -not @($addon | Where-Object {
                $_ -match 'event=resource_lifetime_device_end\b.*\bremaining=0\b'
            }).Count) {
                throw "$($case.Name): tracked resources did not close cleanly with the device"
            }
            if ($epochs.Count -ne 0 -or $epochBegins -lt 3 -or $epochBegins -ne $epochEnds) {
                throw "$($case.Name): incomplete swapchain buffer epochs: begin=$epochBegins end=$epochEnds live=$($epochs.Count)"
            }
            foreach ($step in @(1, 2)) {
                if (@($trace | Where-Object { $_ -match "event=resize_request step=$step\b" }).Count -ne 1) {
                    throw "$($case.Name): missing resize request step $step"
                }
            }
            $mode = if ($case.Name -eq 'resource-resize-dlss') { 'DLSS' } else { 'TemporalAA' }
            $small = @($trace | Where-Object { $_ -match "event=frame mode=$mode\b.*display=640x360\b" })
            $large = @($trace | Where-Object { $_ -match "event=frame mode=$mode\b.*display=800x450\b" })
            $resizeBack = @($trace | Where-Object { $_ -match 'event=resize_request step=2\b' })[0]
            if ($resizeBack -notmatch '\bqpc=(\d+)') { throw "$($case.Name): missing resize timestamp" }
            $resizeBackQpc = [long]$Matches[1]
            $smallAfter = @($small | Where-Object {
                $_ -match '\bqpc=(\d+)' -and [long]$Matches[1] -gt $resizeBackQpc
            })
            if ($small.Count -lt 2 -or $large.Count -lt 1 -or $large[0] -notmatch 'previous_valid=0\b' -or
                $smallAfter.Count -lt 2 -or $smallAfter[0] -notmatch 'previous_valid=0\b' -or
                $smallAfter[1] -notmatch 'previous_valid=1\b' -or
                $large.Count -lt 2 -or $large[1] -notmatch 'previous_valid=1\b') {
                throw "$($case.Name): resize sizes or history invalidation not observed"
            }
            foreach ($pair in @(@($large[0], $large[1]), @($smallAfter[0], $smallAfter[1]))) {
                if ($pair[0] -notmatch '\bframe=(\d+)' ) { throw "$($case.Name): missing invalidation frame" }
                $firstFrame = [long]$Matches[1]
                if ($pair[1] -notmatch '\bframe=(\d+)' -or [long]$Matches[1] -ne $firstFrame + 1) {
                    throw "$($case.Name): history did not recover on the next sampled frame"
                }
                if ($mode -eq 'DLSS') {
                    $recoveryFrame = $Matches[1]
                    if (@($trace | Where-Object {
                        $_ -match "\bframe=$recoveryFrame event=ngx_dx11_evaluate_inputs\b.*\breset=0\b"
                    }).Count -ne 1) {
                        throw "$($case.Name): NGX reset did not clear on recovery frame $recoveryFrame"
                    }
                }
            }
            $previousGenerations = @{}
            $resizeEpochs = @{}
            $resizeBuffer = $null
            $event = if ($mode -eq 'DLSS') { 'ngx_dx11_evaluate_inputs' } else { 'taa_inputs' }
            $roles = if ($mode -eq 'DLSS') { @('color', 'output', 'motion', 'depth') } else {
                @('resolve_color', 'output', 'motion', 'motion_pass_depth', 'feedback1', 'feedback2')
            }
            foreach ($frameLine in @($small[0], $large[0], $smallAfter[0])) {
                if ($frameLine -notmatch '\bframe=(\d+)' ) { throw "$($case.Name): missing frame ID" }
                $frameId = $Matches[1]
                if ($frameLine -notmatch '\bqpc=(\d+).*?\bdisplay=(\d+x\d+)\b') {
                    throw "$($case.Name): missing frame timestamp or display dimensions"
                }
                $frameQpc = [long]$Matches[1]; $displaySize = $Matches[2]
                $frameEpochs = @($epochHistory.Values | Where-Object {
                    $_.Size -eq $displaySize -and $_.Qpc -le $frameQpc -and
                        $null -ne $_.End -and $frameQpc -lt $_.End
                })
                if ($frameEpochs.Count -ne 1) {
                    throw "$($case.Name): frame $frameId has $($frameEpochs.Count) matching swapchain buffer epochs"
                }
                $bufferKey = "$($frameEpochs[0].Chain):$($frameEpochs[0].Index)"
                if ($null -ne $resizeBuffer -and $resizeBuffer -ne $bufferKey) {
                    throw "$($case.Name): resize frames resolved to different swapchain buffer slots"
                }
                if ($resizeEpochs.ContainsKey($frameEpochs[0].Epoch)) {
                    throw "$($case.Name): resize frames reused a swapchain epoch"
                }
                $resizeBuffer = $bufferKey
                $resizeEpochs[$frameEpochs[0].Epoch] = $true
                $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=$event\b" })
                if ($inputs.Count -ne 1 -or $inputs[0] -notmatch '\bqpc=(\d+)') {
                    throw "$($case.Name): missing temporal input timestamp at frame $frameId"
                }
                $inputQpc = [long]$Matches[1]
                if ($mode -eq 'DLSS' -and $inputs[0] -notmatch '\breset=1\b') {
                    throw "$($case.Name): NGX reset missing at frame $frameId"
                }
                foreach ($role in $roles) {
                    if ($inputs[0] -notmatch "\b$role=([0-9A-Fa-f]+)") { throw "$($case.Name): missing $role" }
                    $resource = $Matches[1].TrimStart('0').ToUpperInvariant()
                    $matching = @($lifetimesByGeneration.Keys | Where-Object {
                        $life = $lifetimesByGeneration[$_]
                        $life.Resource -eq $resource -and $life.Created -le $inputQpc -and
                            ($null -eq $life.Destroyed -or $inputQpc -lt $life.Destroyed)
                    })
                    if ($matching.Count -ne 1) { throw "$($case.Name): $role at frame $frameId has $($matching.Count) live generations" }
                    if ($previousGenerations.ContainsKey($role) -and $previousGenerations[$role] -eq $matching[0]) {
                        throw "$($case.Name): $role was not recreated on resize"
                    }
                    $previousGenerations[$role] = $matching[0]
                }
            }
            if ($ResizeBackBufferOnly) {
                $createFlags = @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b' })
                if ($createFlags.Count -lt 3 -or @($createFlags | Where-Object { $_ -notmatch '\bhdr=0\b' }).Count) {
                    throw "$($case.Name): DLSS was not created in LDR mode for all resize epochs"
                }
                $selectedFrames = if ($ResizeBackBufferStep -eq 1) { @($large[0], $large[1]) } else { @($smallAfter[0], $smallAfter[1]) }
                foreach ($frameLine in $selectedFrames) {
                    if ($frameLine -notmatch '\bqpc=(\d+) frame=(\d+) event=frame\b.*\bdisplay=(\d+x\d+)\b') {
                        throw "$($case.Name): invalid resize binding frame"
                    }
                    $frameQpc = [long]$Matches[1]; $frameId = $Matches[2]; $size = $Matches[3]
                    $frameEpochs = @($epochHistory.Values | Where-Object {
                        $_.Size -eq $size -and $_.Qpc -le $frameQpc -and $null -ne $_.End -and $frameQpc -lt $_.End
                    })
                    $consumer = @($trace | Where-Object { $_ -match "\bframe=$frameId event=resize_backbuffer_consumer\b" })
                    $input = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_inputs\b" })
                    $evaluation = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($frameEpochs.Count -ne 1 -or $consumer.Count -ne 1 -or $input.Count -ne 1 -or $evaluation.Count -ne 1 -or
                        $consumer[0] -notmatch '\bqpc=(\d+).*source=([0-9A-Fa-f]+) ps_t0=\2 target=([0-9A-Fa-f]+) om_rtv0=\3 status=pass\b') {
                        throw "$($case.Name): missing valid backbuffer consumer for frame $frameId"
                    }
                    $consumerQpc = [long]$Matches[1]; $source = $Matches[2]; $targetKey = $Matches[3].TrimStart('0').ToUpperInvariant()
                    $epoch = $frameEpochs[0]
                    if ($targetKey -ne $epoch.Resource.TrimStart('0').ToUpperInvariant() -or
                        $consumerQpc -ge $epoch.End -or
                        $input[0] -notmatch "\boutput=$source\b" -or
                        $evaluation[0] -notmatch '\bqpc=(\d+)\b' -or
                        [long]$Matches[1] -ge $consumerQpc) {
                        throw "$($case.Name): DLSS output or target epoch mismatch at frame $frameId"
                    }
                    $evalQpc = [long]$Matches[1]
                    if ($BackBufferProvenanceOnly) {
                        $history = @($lifetimesByGeneration.Values | Where-Object {
                            $_.Device -eq $epoch.Device -and $_.Resource -eq $targetKey
                        })
                        $overlap = @($history | Where-Object {
                            $_.Created -lt $epoch.End -and ($null -eq $_.Destroyed -or $_.Destroyed -gt $epoch.Qpc)
                        })
                        if ($overlap.Count -ne 0) {
                            throw "$($case.Name): recorded resource generation overlaps backbuffer epoch $($epoch.Epoch)"
                        }
                        $earlier = @($history | Where-Object { $null -ne $_.Destroyed -and $_.Destroyed -le $epoch.Qpc }).Count
                        $later = @($history | Where-Object { $_.Created -ge $epoch.End }).Count
                    }
                    $target = [regex]::Escape($epoch.Resource)
                    $device = [regex]::Escape($epoch.Device)
                    $views = @($addon | Where-Object {
                        $_ -match "event=bound_view sequence=\d+ device=$device\b.* role=color index=0 view=0x[0-9A-Fa-f]+ resource=0x$target\b.* size=$size\b"
                    })
                    $matched = 0
                    foreach ($view in $views) {
                        if ($view -notmatch 'event=bound_view sequence=(\d+)\b') { continue }
                        $sequence = $Matches[1]
                        $times = @($addon | Where-Object { $_ -match "event=diagnostic_bind_time sequence=$sequence\b.* qpc_valid=1 qpc=(\d+)" })
                        $observations = @($addon | Where-Object {
                            $_ -match "event=swapchain_buffer_observe bind_sequence=$sequence device=$device resource=0x$target epoch=$($epoch.Epoch) status=matched\b"
                        })
                        if ($BackBufferProvenanceOnly -and $observations.Count -eq 1 -and
                            @($addon | Where-Object {
                                $_ -match "event=resource_lifetime action=observe sequence=\d+ bind_sequence=$sequence device=$device resource=0x$target generation=0 status=unknown\b"
                            }).Count -ne 1) {
                            throw "$($case.Name): swapchain observation did not retain unknown resource provenance"
                        }
                        if ($times.Count -eq 1 -and $observations.Count -eq 1 -and
                            $times[0] -match '\bqpc=(\d+)\b' -and [long]$Matches[1] -gt $evalQpc -and
                            [long]$Matches[1] -lt $consumerQpc) { ++$matched }
                    }
                    $chain = [regex]::Escape($epoch.Chain)
                    $presents = @($addon | Where-Object {
                        $_ -match "event=diagnostic_present present_counter=\d+ swapchain=$chain qpc_valid=1 qpc=(\d+)" -and
                            [long]$Matches[1] -gt $frameQpc -and [long]$Matches[1] -lt $epoch.End
                    })
                    if ($matched -lt 1 -or $presents.Count -lt 1 -or
                        $presents[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -le $consumerQpc) {
                        throw "$($case.Name): no matching timed ReShade backbuffer binding and subsequent present for frame $frameId"
                    }
                    Write-Output "RESIZE_BACKBUFFER step=$ResizeBackBufferStep frame=$frameId size=$size epoch=$($epoch.Epoch) bound=1 dlss_output=matched present=observed"
                    if ($BackBufferProvenanceOnly) {
                        Write-Output "BACKBUFFER_PROVENANCE step=$ResizeBackBufferStep frame=$frameId epoch=$($epoch.Epoch) generation=unknown overlapping_generations=0 earlier_generations=$earlier later_generations=$later"
                    }
                }
            }
            if ($ResizeGpuOnly) {
                foreach ($step in @(1, 2)) {
                    $frame = if ($step -eq 1) { 120 } else { 240 }
                    $expectedOld = if ($step -eq 1) { '640x360' } else { '800x450' }
                    $expectedNew = if ($step -eq 1) { '800x450' } else { '640x360' }
                    $submit = @($trace | Where-Object { $_ -match "\bframe=$frame event=resize_gpu_submit step=$step\b" })
                    $complete = @($trace | Where-Object { $_ -match "event=resize_gpu_complete step=$step\b" })
                    $request = @($trace | Where-Object { $_ -match "event=resize_request step=$step\b" })
                    if ($submit.Count -ne 1 -or $complete.Count -ne 1 -or $request.Count -ne 1 -or
                        $submit[0] -notmatch "\bqpc=(\d+).*submitted_frame=$frame output=([0-9A-Fa-f]+) size=$expectedOld\b") {
                        throw "$($case.Name): missing GPU resize submission for step $step"
                    }
                    $submitQpc = [long]$Matches[1]; $old = $Matches[2]; $oldKey = $old.TrimStart('0').ToUpperInvariant()
                    if ($complete[0] -notmatch "\bqpc=(\d+) frame=(\d+) event=resize_gpu_complete step=$step submitted_frame=$frame observed_frame=(\d+) old_output=$old new_output=([0-9A-Fa-f]+) old_size=$expectedOld new_size=$expectedNew wait_ms=(\d+)\b") {
                        throw "$($case.Name): invalid GPU resize completion for step $step"
                    }
                    $completeQpc = [long]$Matches[1]; $observedFrame = [long]$Matches[2]
                    $reportedFrame = [long]$Matches[3]; $new = $Matches[4]; $newKey = $new.TrimStart('0').ToUpperInvariant()
                    if ($request[0] -notmatch '\bqpc=(\d+)\b') { throw "$($case.Name): missing resize request time" }
                    $requestQpc = [long]$Matches[1]
                    if (-not $oldKey -or -not $newKey -or $oldKey -eq $newKey -or $observedFrame -ne $reportedFrame -or
                        $observedFrame -le $frame -or $submitQpc -ge $requestQpc -or $requestQpc -ge $completeQpc) {
                        throw "$($case.Name): invalid marker or resize ordering for step $step"
                    }
                    $oldInputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*output=$old\b" })
                    $newInputs = @($trace | Where-Object { $_ -match "\bframe=$observedFrame event=ngx_dx11_evaluate_inputs\b.*output=$new\b.*reset=1\b" })
                    $oldEval = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    $newEval = @($trace | Where-Object { $_ -match "\bframe=$observedFrame event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($oldInputs.Count -ne 1 -or $newInputs.Count -ne 1 -or $oldEval.Count -ne 1 -or $newEval.Count -ne 1 -or
                        $oldEval[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $submitQpc -or
                        $newEval[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $completeQpc) {
                        throw "$($case.Name): GPU marker not correlated with successful DLSS evaluations"
                    }
                    $oldLife = @($lifetimesByGeneration.Values | Where-Object {
                        $_.Resource -eq $oldKey -and $_.Created -le $submitQpc -and
                            $null -ne $_.Destroyed -and $_.Destroyed -gt $completeQpc
                    })
                    $newLife = @($lifetimesByGeneration.Values | Where-Object {
                        $_.Resource -eq $newKey -and $_.Created -le $completeQpc -and
                            $null -ne $_.Destroyed -and $_.Destroyed -gt $completeQpc
                    })
                    $oldEpoch = @($epochHistory.Values | Where-Object {
                        $_.Size -eq $expectedOld -and $_.Qpc -le $submitQpc -and $null -ne $_.End -and $_.End -gt $submitQpc
                    })
                    $newEpoch = @($epochHistory.Values | Where-Object {
                        $_.Size -eq $expectedNew -and $_.Qpc -le $completeQpc -and $null -ne $_.End -and $_.End -gt $completeQpc
                    })
                    if ($oldLife.Count -ne 1 -or $newLife.Count -ne 1 -or $oldEpoch.Count -ne 1 -or $newEpoch.Count -ne 1 -or
                        $oldEpoch[0].Epoch -eq $newEpoch[0].Epoch) {
                        throw "$($case.Name): lifetime or swapchain epoch mismatch for step $step"
                    }
                    Write-Output "RESIZE_GPU step=$step sizes=$expectedOld->$expectedNew marker_complete=1 generations=2 swapchain_epochs=2"
                }
            }
            Write-Output "RESOURCE_LIFETIMES create=$creates destroy=$destroys live_observations=$observed unknown_observations=$unknown"
            Write-Output "SWAPCHAIN_EPOCHS begin=$epochBegins end=$epochEnds observations=$epochObservations"
            Write-Output "RESOURCE_CORRELATION three_sizes=1 swapchain_epochs=1 roles=$($roles.Count) mode=$mode history_recovery=next_frame"
        }
        if ($case.Name -ne 'shader-bindings' -and
            -not @($addon | Where-Object { $_ -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count) {
            throw "$($case.Name): missing clean logger shutdown"
        }
        if ($case.Name -eq 'frame1-mv') { Assert-Frame1Mv $trace $case.Name }
        # E1.2: deny-by-default. Any status=error line fails unless its event is in $script:StatusErrorExceptions (empty).
        $statusErrors = @($trace | Where-Object { $_ -match '\bstatus=error\b' -and -not (Test-StatusErrorException $_) })
        if ($statusErrors.Count) { throw "$($case.Name): $($statusErrors.Count) trace line(s) with status=error; first: $($statusErrors[0])" }
        if (@($trace | Where-Object {
            $_ -match 'event=(readback_error|color_readback_error|exposure_readback_error|output_test_error|influence_error|combined_error|stencil_clear_error|taa_binding_error|taa_history_error|taa_influence_error|gpu_sync_error|temporal_parameter_error|multiswap_error|late_addon_error|gbuffer_content_error|gbuffer_reference_error|scene_visible_material_error|scene_mip_error)\b'
        }).Count) {
            throw "$($case.Name): diagnostic error; inspect archived trace"
        }
        if ($case.Name -in @('objects-dlss-camera', 'stencil-reset', 'jitter-ldr', 'scene-jitter', 'scene-jitter-sweep', 'history-dlss')) {
            $jitterChecks = @($trace | Where-Object { $_ -match 'event=jitter_projection status=pass\b' })
            if ($jitterChecks.Count -lt 3) { throw "$($case.Name): insufficient jitter projection checks" }
            $negativeControls = 0
            foreach ($line in $jitterChecks) {
                if ($line -notmatch '\bframe=(\d+) event=jitter_projection status=pass samples=3 render=(\d+x\d+) ngx=([-0-9.]+),([-0-9.]+) projected=[-0-9.]+,[-0-9.]+ max_error=[0-9.]+ tolerance=0\.001000 sign_x_rejected=([01]) sign_y_rejected=([01]) double_scale_x_rejected=([01]) double_scale_y_rejected=([01])') {
                    throw "$($case.Name): malformed jitter projection result: $line"
                }
                $frame = $Matches[1]; $size = $Matches[2]; $x = $Matches[3]; $y = $Matches[4]
                if ($Matches[5] -eq '1' -and $Matches[6] -eq '1' -and $Matches[7] -eq '1' -and $Matches[8] -eq '1') { ++$negativeControls }
                $jitterPattern = [regex]::Escape("$x,$y")
                $inputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*render=$size\b.*jitter=$jitterPattern\b" })
                $frames = @($trace | Where-Object { $_ -match "\bframe=$frame event=frame\b.*render=$size\b.*jitter=$jitterPattern\b" })
                if ($inputs.Count -ne 1 -or $frames.Count -ne 1) {
                    throw "$($case.Name): jitter not correlated with frame and NGX parameters: $line"
                }
            }
            if ($negativeControls -lt 1) { throw "$($case.Name): jitter negative controls were not exercised" }
            Write-Output "JITTER_PROJECTION frames=$($jitterChecks.Count) points_per_frame=3 negative_controls=$negativeControls"
        }
        if ($ToksvigOnly) {
            $toksvig = @($trace | Where-Object { $_ -match '\bframe=120 event=toksvig_result status=pass cases=33 mismatches=0 nonfinite=0 zero_power_nonfinite=5 max_error=([0-9.]+) hr=0x00000000\b' })
            if ($toksvig.Count -ne 1 -or $toksvig[0] -notmatch '\bmax_error=([0-9.]+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                throw "$($case.Name): invalid Toksvig reference result"
            }
            Write-Output "TOKSVIG $($toksvig[0])"
        }
        if ($SceneJitterOnly) {
            foreach ($phase in 1..64) {
                $projection = @($trace | Where-Object { $_ -match "\bframe=$phase event=jitter_projection status=pass\b" })
                if ($projection.Count -ne 1 -or $projection[0] -notmatch '\bngx=([-0-9.]+),([-0-9.]+)') {
                    throw "$($case.Name): missing phase $phase"
                }
                $actualX = [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture)
                $actualY = [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture)
                $expected = @(2, 3 | ForEach-Object {
                    $base = $_; $index = $phase; $factor = 1.0 / $base; $value = 0.0
                    while ($index -gt 0) {
                        $value += ($index % $base) * $factor
                        $index = [math]::Floor($index / $base)
                        $factor /= $base
                    }
                    $value - 0.5
                })
                if ([math]::Abs($actualX - $expected[0]) -gt 0.000002 -or
                    [math]::Abs($actualY - $expected[1]) -gt 0.000002) {
                    throw "$($case.Name): incorrect Halton phase $phase"
                }
            }
            $scene = @($trace | Where-Object { $_ -match '\bevent=scene_jitter_result\b' })
            if ($scene.Count -ne 4) { throw "$($case.Name): expected four scene jitter results" }
            $subpixel = @($trace | Where-Object { $_ -match '\bevent=scene_subpixel\b' })
            if ($subpixel.Count -ne 4) { throw "$($case.Name): expected four subpixel comparisons" }
            foreach ($sceneFrame in 120..123) {
            $sceneLine = @($scene | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_jitter_result\b" })
            if ($sceneLine.Count -ne 1 -or $sceneLine[0] -notmatch '\bstatus=pass render=(\d+)x(\d+) ngx=([-0-9.]+),([-0-9.]+) pixels=(\d+) geometry=(\d+) same_mismatch=(\d+) primary_changed=0 opposite_changed=(\d+) edges=(\d+) edges_changed=(\d+) x_match=(\d+) x_wrong=(\d+) x_double=(\d+) y_match=(\d+) y_wrong=(\d+) y_double=(\d+) tolerance=2\b') {
                throw "$($case.Name): invalid scene jitter result for frame $sceneFrame"
            }
            $width=[long]$Matches[1]; $height=[long]$Matches[2]; $jx=$Matches[3]; $jy=$Matches[4]
            $pixels=[long]$Matches[5]; $geometry=[long]$Matches[6]; $same=[long]$Matches[7]
            $changed=[long]$Matches[8]; $edges=[long]$Matches[9]; $edgesChanged=[long]$Matches[10]
            $xMatch=[long]$Matches[11]; $xWrong=[long]$Matches[12]; $xDouble=[long]$Matches[13]
            $yMatch=[long]$Matches[14]; $yWrong=[long]$Matches[15]; $yDouble=[long]$Matches[16]
            if ($pixels -ne ($width - 4) * ($height - 4) -or $geometry -lt 1024 -or $same * 1000 -gt $pixels -or
                $changed -lt 100 -or $edges -lt 100 -or $edgesChanged -lt 100 -or
                $xMatch * 100 -lt $pixels * 95 -or $yMatch * 100 -lt $pixels * 95 -or
                ($xMatch - $xWrong) * 100 -le $pixels -or ($yMatch - $yWrong) * 100 -le $pixels -or
                ($xMatch - $xDouble) * 100 -le $pixels -or ($yMatch - $yDouble) * 100 -le $pixels) {
                throw "$($case.Name): invalid scene jitter pixel thresholds"
            }
            $jitterPattern = [regex]::Escape("$jx,$jy")
            if (@($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=jitter_projection status=pass samples=3 render=${width}x$height ngx=$jitterPattern\b" }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=frame\b.*diagnostic_camera=0\b" }).Count -ne 1) {
                throw "$($case.Name): missing fixed-camera frame, matching jitter or successful DLSS evaluation"
            }
            $subpixelLine = @($subpixel | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_subpixel\b" })
            if ($subpixelLine.Count -ne 1 -or $subpixelLine[0] -notmatch '\bstatus=pass scale=8 materials=(\d+) alpha_mismatch=0 invalid_id=0 invalid_high_id=0 stable=(\d+) mismatch=(\d+) boundary=(\d+) boundary_mismatch=(\d+) sign_x=(\d+) double_x=(\d+) sign_y=(\d+) double_y=(\d+)\b') {
                throw "$($case.Name): invalid subpixel comparison for frame $sceneFrame"
            }
            $visibleCount=[long]$Matches[1]; $stable=[long]$Matches[2]; $stableMismatch=[long]$Matches[3]
            $boundary=[long]$Matches[4]; $boundaryMismatch=[long]$Matches[5]
            $signX=[long]$Matches[6]; $doubleX=[long]$Matches[7]; $signY=[long]$Matches[8]; $doubleY=[long]$Matches[9]
            $offsetX=[double]::Parse($jx, [cultureinfo]::InvariantCulture)
            $offsetY=[double]::Parse($jy, [cultureinfo]::InvariantCulture)
            if ($visibleCount -lt 1 -or $stable -lt $width * $height / 2 -or $stableMismatch * 1000 -gt $stable -or
                $boundary -lt 50 -or $boundaryMismatch * 100 -gt $boundary -or
                ([math]::Abs($offsetX) -ge 0.125 -and ($signX -lt 50 -or $doubleX -lt 50)) -or
                ([math]::Abs($offsetY) -ge 0.125 -and ($signY -lt 50 -or $doubleY -lt 50))) {
                throw "$($case.Name): invalid subpixel thresholds for frame $sceneFrame"
            }
            if ($sceneFrame -eq 120) { $expectedVisible = $visibleCount; $expectedGeometry = $geometry }
            Write-Output "SCENE_SUBPIXEL frame=$sceneFrame materials=$visibleCount stable=$stable mismatches=$stableMismatch boundary=$boundary boundary_mismatches=$boundaryMismatch sign_x=$signX double_x=$doubleX sign_y=$signY double_y=$doubleY"
            Write-Output "SCENE_JITTER frame=$sceneFrame pixels=$pixels same_mismatch=$same primary_changed=0 opposite_changed=$changed edges=$edges edges_changed=$edgesChanged x_match=$xMatch x_wrong=$xWrong y_match=$yMatch y_wrong=$yWrong"
            }
            Write-Output 'HALTON_PHASES count=64 independently_checked=1'
            $repeatDepth = @($trace | Where-Object { $_ -match '\bevent=scene_repeat_depth\b' })
            if ($repeatDepth.Count -ne 1 -or $repeatDepth[0] -notmatch '\bstatus=pass pixels=(\d+) mismatches=(\d+) max_difference=(\d+)\b' -or
                [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -gt [long]$Matches[1] -or
                (([long]$Matches[2] -eq 0) -ne ([long]$Matches[3] -eq 0))) {
                throw "$($case.Name): invalid repeated G-buffer depth observation"
            }
            Write-Output "SCENE_REPEAT_DEPTH $($repeatDepth[0])"
            $passDepths = @($trace | Where-Object { $_ -match '\bevent=scene_pass_depths\b' })
            if ($passDepths.Count -ne 1 -or $passDepths[0] -notmatch '\bstatus=pass pixels=(\d+) id_vs_original=(\d+) reference_vs_original=(\d+) reference_vs_id=(\d+)\b') {
                throw "$($case.Name): invalid scene pass depth observation"
            }
            $pixels=[long]$Matches[1]; $idVsOriginal=[long]$Matches[2]; $referenceVsOriginal=[long]$Matches[3]; $referenceVsId=[long]$Matches[4]
            if ($pixels -ne $width * $height -or $idVsOriginal -gt $pixels -or $referenceVsOriginal -gt $pixels -or
                $referenceVsId -gt $pixels -or $idVsOriginal -gt $referenceVsOriginal + $referenceVsId -or
                $referenceVsOriginal -gt $idVsOriginal + $referenceVsId -or $referenceVsId -gt $idVsOriginal + $referenceVsOriginal) {
                throw "$($case.Name): inconsistent scene pass depth counts"
            }
            if ($idVsOriginal -ne 0 -or $referenceVsOriginal -ne 0 -or $referenceVsId -ne 0) {
                throw "$($case.Name): scene passes selected different depths"
            }
            Write-Output "SCENE_PASS_DEPTHS $($passDepths[0])"
            $coverageRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_coverage_row\b' })
            $frontRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_front_alpha_row\b' })
            $frontResult = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_front_alpha_result\b' })
            $layerRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_layer_row\b' })
            $observationRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_observation_row\b' })
            $observationResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_observation_result\b' })
            $drawRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_draw\b' })
            $groupRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_draw_group\b' })
            $layerResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_layer_result\b' })
            $layerErrors = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_layer_error\b' })
            $a2cControl = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_a2c_control\b' })
            $a2cDifferences = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_a2c_difference\b' })
            $tieResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_result\b' })
            $tiePixelRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_pixel\b' })
            $tieControls = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_control\b' })
            $limitResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_result\b' })
            $limitPixelRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_pixel\b' })
            $opaqueResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_opaque_depth_result\b' })
            $opaqueRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_opaque_depth_row\b' })
            $visibleResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_visible_result\b' })
            $visibleRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_visible_pixel\b' })
            $tieRunRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_run\b' })
            $drawOrderRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_draw_order\b' })
            $identityEventsAll = @($trace | Where-Object { $_ -match '\bevent=gbuffer_identity' })
            if ($SceneCoverageCapture) {
                if ($coverageRows.Count -ne $height) { throw "$($case.Name): missing coverage rows" }
                $seenCoverageRows = @{}
                $coverageDataByRow = @{}
                foreach ($row in $coverageRows) {
                    if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed coverage row"
                    }
                    $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                    if ($rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 22 -or $seenCoverageRows.ContainsKey($rowIndex)) {
                        throw "$($case.Name): invalid or duplicate coverage row"
                    }
                    $seenCoverageRows[$rowIndex] = $true
                    $coverageDataByRow[$rowIndex] = $data
                }
                Write-Output "SCENE_COVERAGE_ROWS rows=$($coverageRows.Count) pixels=$($width * $height)"
                if ($frontRows.Count -ne $height -or $frontResult.Count -ne 1 -or
                    $frontResult[0] -notmatch '\bstatus=pass pixels=(\d+) covered=(\d+) below_cutoff=(\d+) selected_matches=(\d+) opacity_mismatch=0 tolerance=0\.002000\b' -or
                    [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -lt 1000 -or
                    [long]$Matches[3] -lt 100 -or [long]$Matches[4] -lt 100) {
                    throw "$($case.Name): invalid front alpha candidate result"
                }
                $seenFrontRows = @{}
                foreach ($row in $frontRows) {
                    if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed front alpha row"
                    }
                    $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                    if ($rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 38 -or $seenFrontRows.ContainsKey($rowIndex)) {
                        throw "$($case.Name): invalid or duplicate front alpha row"
                    }
                    $seenFrontRows[$rowIndex] = $true
                }
                Write-Output "SCENE_FRONT_ALPHA $($frontResult[0]) rows=$($frontRows.Count)"
                if ($layerErrors.Count -ne 0 -or $layerResults.Count -ne 7 -or $layerRows.Count -ne 7 * $height) {
                    throw "$($case.Name): missing or failed alpha layers: $($layerErrors -join '; ')"
                }
                $seenLayers = @{}
                if ($frontResult[0] -notmatch '\bcovered=(\d+)\b') { throw "$($case.Name): invalid first-layer count" }
                $previousCovered = [long]$Matches[1]
                $layerCoverage = @{ 0 = $previousCovered }
                foreach ($entry in $layerResults) {
                    if ($entry -notmatch '\blayer=(\d+) status=pass pixels=(\d+) covered=(\d+) below_cutoff=(\d+) selected_matches=(\d+) opacity_mismatch=0 tolerance=0\.002000\b') {
                        throw "$($case.Name): invalid alpha layer result"
                    }
                    $layer = [int]$Matches[1]; $pixels = [long]$Matches[2]; $covered = [long]$Matches[3]
                    $below = [long]$Matches[4]; $matched = [long]$Matches[5]
                    if ($layer -ne $seenLayers.Count + 1 -or $pixels -ne $width * $height -or
                        $covered -gt $previousCovered -or $below -gt $covered -or $matched -gt $covered -or
                        ($layer -eq 1 -and ($covered -lt 100 -or $matched -lt 1))) {
                        throw "$($case.Name): inconsistent alpha layer $layer"
                    }
                    $seenLayers[$layer] = @{}
                    $layerCoverage[$layer] = $covered
                    $previousCovered = $covered
                    Write-Output "SCENE_ALPHA_LAYER $entry"
                }
                foreach ($row in $layerRows) {
                    if ($row -notmatch '\blayer=(\d+) row=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed alpha layer row"
                    }
                    $layer = [int]$Matches[1]; $rowIndex = [int]$Matches[2]; $rowWidth = [long]$Matches[3]; $data = $Matches[4]
                    if (-not $seenLayers.ContainsKey($layer) -or $rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 38 -or $seenLayers[$layer].ContainsKey($rowIndex)) {
                        throw "$($case.Name): invalid or duplicate alpha layer row"
                    }
                    $seenLayers[$layer][$rowIndex] = $true
                }
                if ($observationRows.Count -ne 8 * $height -or $observationResults.Count -ne 8) {
                    throw "$($case.Name): missing alpha observation rows"
                }
                $seenObservationResults = @{}
                foreach ($entry in $observationResults) {
                    if ($entry -notmatch '\blayer=(\d+) status=pass covered=(\d+) nonzero_gradient=(\d+) nonzero_primitive=(\d+)\b') {
                        throw "$($case.Name): invalid alpha observation result"
                    }
                    $layer = [int]$Matches[1]; $covered = [long]$Matches[2]
                    $gradient = [long]$Matches[3]; $primitive = [long]$Matches[4]
                    if ($layer -ge 8 -or $seenObservationResults.ContainsKey($layer) -or
                        -not $layerCoverage.ContainsKey($layer) -or $covered -ne $layerCoverage[$layer] -or
                        $gradient -gt $covered -or $primitive -gt $covered -or
                        ($layer -eq 0 -and ($gradient -eq 0 -or $primitive -eq 0))) {
                        throw "$($case.Name): inconsistent alpha observation result for layer $layer"
                    }
                    $seenObservationResults[$layer] = $covered
                }
                $seenObservations = @{}
                foreach ($row in $observationRows) {
                    if ($row -notmatch '\blayer=(\d+) row=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed alpha observation row"
                    }
                    $layer = [int]$Matches[1]; $rowIndex = [int]$Matches[2]; $rowWidth = [long]$Matches[3]; $data = $Matches[4]
                    $key = "$layer,$rowIndex"
                    if ($layer -ge 8 -or $rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 72 -or $seenObservations.ContainsKey($key)) {
                        throw "$($case.Name): invalid or duplicate alpha observation row"
                    }
                    $seenObservations[$key] = $true
                }
                Write-Output "SCENE_ALPHA_OBSERVATIONS rows=$($observationRows.Count) pixels=$($width * $height * 8)"
                $drawMaps = @{}
                $usedGroups = @{}
                foreach ($entry in $drawRows) {
                    if ($entry -notmatch '\blayer=(\d+) draw=(\d+) material=(\d+) group=(\d+) index_start=(\d+) vertex_start=(\d+) instance=(\d+) indices=(\d+) transform_sha256=([0-9a-f]{64})$') {
                        throw "$($case.Name): malformed alpha draw mapping"
                    }
                    $layer = [int]$Matches[1]; $draw = [int]$Matches[2]; $material = [int]$Matches[3]
                    $group = [int]$Matches[4]; $indices = [long]$Matches[8]
                    if ($layer -ge 8 -or $material -le 0 -or $group -le 0 -or $indices -le 0 -or $indices % 3 -ne 0) {
                        throw "$($case.Name): invalid alpha draw mapping"
                    }
                    $usedGroups[$group] = $true
                    if (-not $drawMaps.ContainsKey($layer)) { $drawMaps[$layer] = [System.Collections.Generic.List[string]]::new() }
                    if ($draw -ne $drawMaps[$layer].Count + 1) { throw "$($case.Name): nonsequential alpha draw ID" }
                    $drawMaps[$layer].Add(($Matches[2..9] -join ','))
                }
                if ($drawMaps.Count -ne 8 -or $drawMaps[0].Count -eq 0) { throw "$($case.Name): missing alpha draw mappings" }
                for ($layer = 1; $layer -lt 8; ++$layer) {
                    if (-not $drawMaps.ContainsKey($layer) -or
                        ($drawMaps[$layer] -join ';') -cne ($drawMaps[0] -join ';')) {
                        throw "$($case.Name): alpha draw mapping changed between layers"
                    }
                }
                $seenGroups = @{}
                foreach ($entry in $groupRows) {
                    if ($entry -notmatch '\bgroup=(\d+) index_sha256=([0-9a-f]{64}) position_sha256=([0-9a-f]{64}) uv_sha256=([0-9a-f]{64}) transform_sha256=([0-9a-f]{64})$') {
                        throw "$($case.Name): malformed alpha group fingerprint"
                    }
                    $group = [int]$Matches[1]
                    if (-not $usedGroups.ContainsKey($group) -or $seenGroups.ContainsKey($group)) {
                        throw "$($case.Name): unexpected or duplicate alpha group fingerprint"
                    }
                    $seenGroups[$group] = $true
                }
                if ($seenGroups.Count -ne $usedGroups.Count) { throw "$($case.Name): missing alpha group fingerprints" }
                Write-Output "SCENE_ALPHA_DRAW_MAP layers=8 draws_per_layer=$($drawMaps[0].Count)"
                if ($a2cControl.Count -ne 1 -or $a2cControl[0] -notmatch '\bstatus=pass pixels=(\d+) changed=(\d+) farther=0\b' -or
                    [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -ne $a2cDifferences.Count) {
                    throw "$($case.Name): invalid scene alpha-to-coverage control"
                }
                $seenA2c = @{}
                foreach ($entry in $a2cDifferences) {
                    if ($entry -notmatch '\bx=(\d+) y=(\d+) enabled_depth=([0-9A-F]{6}) disabled_depth=([0-9A-F]{6})\b') {
                        throw "$($case.Name): malformed alpha-to-coverage difference"
                    }
                    $x = [int]$Matches[1]; $y = [int]$Matches[2]; $enabled = [Convert]::ToUInt32($Matches[3], 16)
                    $disabled = [Convert]::ToUInt32($Matches[4], 16); $point = "$x,$y"
                    if ($x -ge $width -or $y -ge $height -or $disabled -ge $enabled -or $seenA2c.ContainsKey($point)) {
                        throw "$($case.Name): invalid alpha-to-coverage difference"
                    }
                    $seenA2c[$point] = $true
                }
                Write-Output "SCENE_A2C_CONTROL $($a2cControl[0])"
                # D24 ties (currentDepth == previousDepth) and the 8-layer limit: findings, not failures; the checks below are internal consistency.
                if ($tieResults.Count -ne 8 -or $tieControls.Count -ne 32 -or $limitResults.Count -ne 1) {
                    throw "$($case.Name): missing alpha tie or limit results"
                }
                $tieByLayer = @{}
                $tieSeen = 0
                foreach ($entry in $tieResults) {
                    if ($entry -notmatch '\blayer=(\d+) ties=(\d+) same_primitive=(\d+) distinct_primitive=(\d+) tie_pixels=(\d+) distinct_pixels=(\d+) prev_covered=(\d+) pixels=(\d+) status=pass$') {
                        throw "$($case.Name): invalid alpha tie result"
                    }
                    $tieLayer = [int]$Matches[1]; $tieTotal = [long]$Matches[2]; $tieSame = [long]$Matches[3]; $tieDistinct = [long]$Matches[4]
                    $tiePixelCount = [long]$Matches[5]; $tieDistinctPixels = [long]$Matches[6]; $tiePrevCovered = [long]$Matches[7]; $tieAllPixels = [long]$Matches[8]
                    if ($tieLayer -ne $tieSeen + 1 -or $tieTotal -ne $tieSame + $tieDistinct -or $tieAllPixels -ne $width * $height -or
                        $tiePixelCount -gt $tieAllPixels -or $tiePixelCount -gt $tieTotal -or $tieDistinctPixels -gt $tiePixelCount -or
                        $tieDistinctPixels -gt $tieDistinct -or $tiePrevCovered -ne $layerCoverage[$tieLayer - 1] -or $tieSame -ne $tiePrevCovered) {
                        throw "$($case.Name): inconsistent alpha tie counts for layer $tieLayer"
                    }
                    $tieSeen = $tieLayer
                    $tieByLayer[$tieLayer] = @{ Same = $tieSame; Distinct = $tieDistinct; TiePixels = $tiePixelCount; DistinctPixels = $tieDistinctPixels; Logged = 0; LoggedDistinct = 0; RunPixels = 0L }
                    Write-Output "SCENE_ALPHA_TIES $entry"
                }
                $seenTiePixels = @{}
                foreach ($entry in $tiePixelRows) {
                    if ($entry -notmatch '\blayer=(\d+) x=(\d+) y=(\d+) same_primitive=(\d+) distinct_primitive=(\d+) distinct_draw_id_sum=(\d+)$') {
                        throw "$($case.Name): malformed alpha tie pixel"
                    }
                    $tieLayer = [int]$Matches[1]; $tieX = [long]$Matches[2]; $tieY = [long]$Matches[3]
                    $tieSame = [long]$Matches[4]; $tieDistinct = [long]$Matches[5]; $tieKey = "$tieLayer,$tieX,$tieY"
                    if (-not $tieByLayer.ContainsKey($tieLayer) -or $tieX -ge $width -or $tieY -ge $height -or $tieDistinct -lt 1 -or
                        $tieSame -gt 1 -or [long]$Matches[6] -lt $tieDistinct -or $seenTiePixels.ContainsKey($tieKey)) {
                        throw "$($case.Name): invalid alpha tie pixel"
                    }
                    $seenTiePixels[$tieKey] = $true
                    $tieByLayer[$tieLayer].Logged++
                    $tieByLayer[$tieLayer].LoggedDistinct += $tieDistinct
                }
                $seenRunPixels = @{}
                foreach ($entry in $tieRunRows) {
                    if ($entry -notmatch '\blayer=(\d+) y=(\d+) x=(\d+) len=(\d+)$') {
                        throw "$($case.Name): malformed alpha tie run"
                    }
                    $runLayer = [int]$Matches[1]; $runY = [long]$Matches[2]; $runX = [long]$Matches[3]; $runLen = [long]$Matches[4]
                    if (-not $tieByLayer.ContainsKey($runLayer) -or $runLen -lt 1 -or $runY -ge $height -or $runX + $runLen -gt $width) {
                        throw "$($case.Name): invalid alpha tie run"
                    }
                    foreach ($runPixel in $runX..($runX + $runLen - 1)) {
                        $runKey = "$runLayer,$runPixel,$runY"
                        if ($seenRunPixels.ContainsKey($runKey)) { throw "$($case.Name): overlapping alpha tie runs" }
                        $seenRunPixels[$runKey] = $true
                    }
                    $tieByLayer[$runLayer].RunPixels += $runLen
                }
                # Every distinct-pixel row must lie inside a logged tie run.
                foreach ($key in $seenTiePixels.Keys) {
                    if (-not $seenRunPixels.ContainsKey($key)) { throw "$($case.Name): distinct tie pixel $key outside every tie run" }
                }
                $tieDistinctTotal = 0L; $tieSameTotal = 0L; $tieDistinctLayers = 0
                foreach ($tieLayer in 1..8) {
                    $tieInfo = $tieByLayer[$tieLayer]
                    # No coordinate cap: every distinct pixel row and every tie pixel (as horizontal runs) must be present.
                    if ($tieInfo.Logged -ne $tieInfo.DistinctPixels -or $tieInfo.LoggedDistinct -ne $tieInfo.Distinct -or
                        $tieInfo.RunPixels -ne $tieInfo.TiePixels) {
                        throw "$($case.Name): alpha tie pixel evidence disagrees with layer $tieLayer result"
                    }
                    $tieDistinctTotal += $tieInfo.Distinct; $tieSameTotal += $tieInfo.Same
                    if ($tieInfo.Distinct -gt 0) { ++$tieDistinctLayers }
                }
                # Draw-order hashes: capture passes, tie passes, control passes and the limit pass must all share one order.
                if ($drawOrderRows.Count -ne 49) { throw "$($case.Name): expected 49 draw-order hashes, found $($drawOrderRows.Count)" }
                $orderHash = $null; $captureOrderByLayer = @{}
                foreach ($entry in $drawOrderRows) {
                    if ($entry -notmatch '\bpass=(\w+) layer=(\d+) draws=(\d+) hash=([0-9a-f]{16})$') {
                        throw "$($case.Name): malformed draw-order hash"
                    }
                    if ([long]$Matches[3] -ne $drawMaps[0].Count) { throw "$($case.Name): draw-order draw count differs from capture" }
                    if ($null -eq $orderHash) { $orderHash = $Matches[4] }
                    if ($Matches[4] -cne $orderHash) { throw "$($case.Name): draw order differs in pass $($Matches[1]) layer $($Matches[2])" }
                    if ($Matches[1] -ceq 'capture') { $captureOrderByLayer[[int]$Matches[2]] = $Matches[4] }
                }
                if ($captureOrderByLayer.Count -ne 8) { throw "$($case.Name): missing capture draw-order hashes" }
                $controlSeen = @{}
                foreach ($entry in $tieControls) {
                    if ($entry -notmatch '\blayer=(\d+) kind=(material|draw|primitive|positive) baseline_same_primitive=(\d+) baseline_distinct_primitive=(\d+) baseline_tie_pixels=(\d+) control_distinct=(\d+) control_same=(\d+) control_tie_pixels=(\d+) capture_hash=([0-9a-f]{16}) control_hash=([0-9a-f]{16}) status=pass$') {
                        throw "$($case.Name): alpha tie control failed or malformed: $entry"
                    }
                    $cLayer = [int]$Matches[1]; $cKind = $Matches[2]
                    $cBaseSame = [long]$Matches[3]; $cBaseDistinct = [long]$Matches[4]; $cBasePixels = [long]$Matches[5]
                    $cDistinct = [long]$Matches[6]; $cSame = [long]$Matches[7]; $cPixels = [long]$Matches[8]
                    $cCapture = $Matches[9]; $cHash = $Matches[10]
                    $cKey = "$cLayer,$cKind"
                    if ($cLayer -lt 1 -or $cLayer -gt 8 -or $controlSeen.ContainsKey($cKey) -or
                        $cBaseSame -ne $tieByLayer[$cLayer].Same -or $cBaseDistinct -ne $tieByLayer[$cLayer].Distinct -or
                        $cBasePixels -ne $tieByLayer[$cLayer].TiePixels -or $cPixels -ne $cBasePixels -or
                        $cCapture -cne $orderHash -or $cHash -cne $cCapture) {
                        throw "$($case.Name): alpha tie control $cKey disagrees with the baseline or the draw order"
                    }
                    if ($cKind -ceq 'positive') {
                        if ($cSame -ne $cBaseSame -or $cDistinct -ne $cBaseDistinct) { throw "$($case.Name): positive tie control $cKey did not reproduce the baseline" }
                    } elseif ($cSame -ne 0 -or $cDistinct -ne $cBaseSame + $cBaseDistinct -or $cDistinct -eq 0) {
                        throw "$($case.Name): mutated tie control $cKey did not turn every baseline tie into distinct"
                    }
                    $controlSeen[$cKey] = $true
                }
                if ($controlSeen.Count -ne 32) { throw "$($case.Name): missing alpha tie controls" }
                Write-Output "SCENE_ALPHA_TIE_CONTROL layers=8 kinds=material,draw,primitive,positive controls=$($controlSeen.Count) layer1_baseline_same=$($tieByLayer[1].Same) draw_order_hash=$orderHash"
                foreach ($entry in $tieControls) { if ($entry -match '\blayer=1 ') { Write-Output "SCENE_ALPHA_TIE_CONTROL $entry" } }
                Write-Output "SCENE_ALPHA_TIE_RUNS rows=$($tieRunRows.Count) tie_pixels=$($seenRunPixels.Count)"
                if ($limitResults[0] -notmatch '\blayers=8 status=pass remaining_after_limit=(\d+) extra_fragments=(\d+) remaining_opacity_ge_half=(\d+) extra_opacity_ge_half=(\d+) pixels=(\d+)$' -or
                    [long]$Matches[5] -ne $width * $height) {
                    throw "$($case.Name): invalid alpha limit result"
                }
                $limitRemaining = [long]$Matches[1]; $limitExtra = [long]$Matches[2]
                $limitRemainingHalf = [long]$Matches[3]; $limitExtraHalf = [long]$Matches[4]
                if ($limitRemaining -gt $width * $height -or $limitExtra -lt $limitRemaining -or $limitRemainingHalf -gt $limitRemaining -or
                    $limitExtraHalf -gt $limitExtra -or $limitExtraHalf -lt $limitRemainingHalf -or
                    ($limitRemaining -eq 0) -ne ($limitExtra -eq 0) -or ($limitRemainingHalf -eq 0) -ne ($limitExtraHalf -eq 0)) {
                    throw "$($case.Name): inconsistent alpha limit counts"
                }
                if ($limitPixelRows.Count -ne $limitRemaining) { throw "$($case.Name): alpha limit pixel evidence count mismatch" }
                $seenLimitPixels = @{}; $limitLoggedExtra = 0L
                foreach ($entry in $limitPixelRows) {
                    if ($entry -notmatch '\bx=(\d+) y=(\d+) extra_fragments=(\d+) extra_opacity_ge_half=(\d+)$') {
                        throw "$($case.Name): malformed alpha limit pixel"
                    }
                    $limitKey = "$($Matches[1]),$($Matches[2])"
                    if ([long]$Matches[1] -ge $width -or [long]$Matches[2] -ge $height -or [long]$Matches[3] -lt 1 -or
                        [long]$Matches[4] -gt [long]$Matches[3] -or $seenLimitPixels.ContainsKey($limitKey)) {
                        throw "$($case.Name): invalid alpha limit pixel"
                    }
                    $seenLimitPixels[$limitKey] = $true
                    $limitLoggedExtra += [long]$Matches[3]
                }
                if ($limitLoggedExtra -ne $limitExtra) {
                    throw "$($case.Name): alpha limit pixel evidence disagrees with result"
                }
                Write-Output "SCENE_ALPHA_TIE_SUMMARY layers=8 same_primitive=$tieSameTotal distinct_primitive=$tieDistinctTotal layers_with_distinct_ties=$tieDistinctLayers"
                Write-Output "SCENE_ALPHA_LIMIT $($limitResults[0])"
                # ---- E1.5: opaque ceiling, visible limit count, intersection with the profile-changed pixels ----
                $e15Present = ($opaqueResults.Count + $opaqueRows.Count + $visibleResults.Count + $visibleRows.Count) -gt 0
                if (-not $e15Present) {
                    if (-not $Replay) { throw "$($case.Name): E1.5 opaque-ceiling events missing from the trace" }
                    Write-Output "LIMIT_VS_CHANGED status=unavailable reason=trace_predates_e1_5 limit=$limitRemaining"
                } else {
                    if ($opaqueResults.Count -ne 1 -or $visibleResults.Count -ne 1 -or $opaqueRows.Count -ne $height) {
                        throw "$($case.Name): E1.5 expected 1 opaque result, 1 visible result and $height opaque rows (got $($opaqueResults.Count), $($visibleResults.Count), $($opaqueRows.Count))"
                    }
                    if ($opaqueResults[0] -notmatch '\bstatus=pass ceiling=(on|off) view=(forward|reverse) pixels=(\d+) opaque_pixels=(\d+)$' -or
                        [long]$Matches[3] -ne $width * $height) {
                        throw "$($case.Name): invalid opaque depth result: $($opaqueResults[0])"
                    }
                    $ceilingMode = $Matches[1]; $viewMode = $Matches[2]; $opaquePixelsLogged = [long]$Matches[4]
                    if (-not $Replay) {
                        if (($ceilingMode -eq 'off') -ne [bool]$SceneOpaqueCeilingOff) { throw "$($case.Name): trace ceiling=$ceilingMode contradicts -SceneOpaqueCeilingOff=$SceneOpaqueCeilingOff" }
                        if (($viewMode -eq 'reverse') -ne [bool]$SceneReverseView) { throw "$($case.Name): trace view=$viewMode contradicts -SceneReverseView=$SceneReverseView" }
                    }
                    # opaque depth (D24, 6 hex digits per pixel) and the selected-surface depth from the coverage rows (offset 8, 6 digits)
                    $opaqueDepthValues = New-Object 'int[]' ($width * $height)
                    $seenOpaqueRows = @{}
                    foreach ($row in $opaqueRows) {
                        if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') { throw "$($case.Name): malformed opaque depth row" }
                        $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                        if ($rowIndex -ge $height -or $rowWidth -ne $width -or $data.Length -ne $width * 6 -or $seenOpaqueRows.ContainsKey($rowIndex)) {
                            throw "$($case.Name): invalid or duplicate opaque depth row"
                        }
                        $seenOpaqueRows[$rowIndex] = $true
                        for ($px = 0; $px -lt $width; $px++) { $opaqueDepthValues[$rowIndex * $width + $px] = [Convert]::ToInt32($data.Substring($px * 6, 6), 16) }
                    }
                    $opaqueCounted = 0L; $selectedInFront = 0L; $selectedAtOpaque = 0L
                    for ($py = 0; $py -lt $height; $py++) {
                        $coverageData = $coverageDataByRow[[long]$py]
                        for ($px = 0; $px -lt $width; $px++) {
                            $opaqueD = $opaqueDepthValues[$py * $width + $px]
                            $selectedD = [Convert]::ToInt32($coverageData.Substring($px * 22 + 8, 6), 16)
                            if ($opaqueD -ne 16777215) { $opaqueCounted++ }
                            if ($selectedD -gt $opaqueD) { throw "$($case.Name): selected surface depth $selectedD is behind the opaque ceiling $opaqueD at ($px,$py)" }
                            if ($selectedD -lt $opaqueD) { $selectedInFront++ } else { $selectedAtOpaque++ }
                        }
                    }
                    if ($opaqueCounted -ne $opaquePixelsLogged) { throw "$($case.Name): opaque_pixels=$opaquePixelsLogged disagrees with the rows ($opaqueCounted)" }
                    if ($ceilingMode -eq 'off' -and $opaqueCounted -ne 0) { throw "$($case.Name): control run has a non-far opaque depth" }
                    if ($ceilingMode -eq 'on' -and ($opaqueCounted -lt 1000 -or $selectedAtOpaque -lt 1000)) {
                        throw "$($case.Name): opaque ceiling inert (opaque_pixels=$opaqueCounted selected_at_opaque=$selectedAtOpaque)"
                    }
                    Write-Output "SCENE_OPAQUE_CEILING ceiling=$ceilingMode view=$viewMode opaque_pixels=$opaqueCounted selected_at_opaque=$selectedAtOpaque selected_in_front_of_opaque=$selectedInFront"
                    # visible limit count
                    if ($visibleResults[0] -notmatch '\blayers=8 status=pass ceiling=(on|off) limit_visible=(\d+) visible_fragments=(\d+) visible_opacity_ge_half_pixels=(\d+) pixels=(\d+)$' -or
                        [long]$Matches[5] -ne $width * $height -or $Matches[1] -ne $ceilingMode) {
                        throw "$($case.Name): invalid visible limit result: $($visibleResults[0])"
                    }
                    $limitVisible = [long]$Matches[2]; $visibleFragments = [long]$Matches[3]; $visibleHalfPixels = [long]$Matches[4]
                    if ($limitVisible -gt $limitRemaining) { throw "$($case.Name): limit_visible=$limitVisible exceeds limit=$limitRemaining" }
                    if ($visibleFragments -gt $limitExtra -or $visibleFragments -lt $limitVisible -or $visibleHalfPixels -gt $limitVisible -or
                        ($limitVisible -eq 0) -ne ($visibleFragments -eq 0)) { throw "$($case.Name): inconsistent visible limit counts" }
                    if ($visibleRows.Count -ne $limitVisible) { throw "$($case.Name): visible limit pixel evidence count mismatch" }
                    # layer-8 (zero-based 7) depth per pixel: a visible deeper fragment lies strictly behind it and not behind the opaque depth
                    $layer7Data = @{}
                    foreach ($row in $layerRows) {
                        if ($row -match '\blayer=7 row=(\d+) width=\d+ data=([0-9A-F]+)$') { $layer7Data[[long]$Matches[1]] = $Matches[2] }
                    }
                    if ($layer7Data.Count -ne $height) { throw "$($case.Name): missing layer 7 rows for the visible-limit cross-check" }
                    $limitByPixel = @{}
                    foreach ($entry in $limitPixelRows) {
                        if ($entry -match '\bx=(\d+) y=(\d+) extra_fragments=(\d+) extra_opacity_ge_half=(\d+)$') { $limitByPixel["$($Matches[1]),$($Matches[2])"] = @([long]$Matches[3], [long]$Matches[4]) }
                    }
                    $visibleByPixel = @{}; $visibleSum = 0L; $visibleHalfCount = 0L
                    foreach ($entry in $visibleRows) {
                        if ($entry -notmatch '\bx=(\d+) y=(\d+) visible_fragments=(\d+) visible_opacity_ge_half=(\d+)$') { throw "$($case.Name): malformed visible limit pixel" }
                        $vx = [long]$Matches[1]; $vy = [long]$Matches[2]; $vAll = [long]$Matches[3]; $vHalf = [long]$Matches[4]
                        $vKey = "$vx,$vy"
                        if ($vx -ge $width -or $vy -ge $height -or $vAll -lt 1 -or $vHalf -gt $vAll -or $visibleByPixel.ContainsKey($vKey) -or -not $limitByPixel.ContainsKey($vKey)) {
                            throw "$($case.Name): invalid visible limit pixel $vKey (not a limit pixel, duplicate or out of range)"
                        }
                        if ($vAll -gt $limitByPixel[$vKey][0] -or $vHalf -gt $limitByPixel[$vKey][1]) { throw "$($case.Name): visible fragments exceed the limit fragments at $vKey" }
                        $layer7Depth = [Convert]::ToInt32($layer7Data[$vy].Substring([int]$vx * 38 + 8, 6), 16)
                        $opaqueAt = $opaqueDepthValues[$vy * $width + $vx]
                        if ($layer7Depth -ge $opaqueAt) { throw "$($case.Name): visible fragment at $vKey is not in front of the opaque depth (layer8=$layer7Depth opaque=$opaqueAt)" }
                        $visibleByPixel[$vKey] = @($vAll, $vHalf)
                        $visibleSum += $vAll; if ($vHalf -gt 0) { $visibleHalfCount++ }
                    }
                    if ($visibleSum -ne $visibleFragments -or $visibleHalfCount -ne $visibleHalfPixels) { throw "$($case.Name): visible limit pixel evidence disagrees with the result" }
                    if ($ceilingMode -eq 'off') {
                        if ($limitVisible -ne $limitRemaining -or $visibleFragments -ne $limitExtra) {
                            throw "$($case.Name): control (ceiling off) must give limit_visible == limit (got $limitVisible vs $limitRemaining)"
                        }
                        foreach ($vKey in $limitByPixel.Keys) {
                            if (-not $visibleByPixel.ContainsKey($vKey) -or $visibleByPixel[$vKey][0] -ne $limitByPixel[$vKey][0] -or $visibleByPixel[$vKey][1] -ne $limitByPixel[$vKey][1]) {
                                throw "$($case.Name): control (ceiling off) pixel $vKey differs between limit and visible counts"
                            }
                        }
                    }
                    # published profile-changed pixels (30 forward + 59 reverse) -> intersection with the limit and visible sets
                    if (-not (Test-Path -LiteralPath $ChangedPixelsFile -PathType Leaf)) { throw "$($case.Name): changed pixel file not found: $ChangedPixelsFile" }
                    $changedTotal = 0; $changedView = 0; $unresolvedTotal = 0; $unresolvedView = 0
                    $changedSeen = @{}; $changedViewSet = @{}; $changedUnresolved = @{}
                    $changedSummary = $null
                    foreach ($changedLine in [System.IO.File]::ReadAllLines($ChangedPixelsFile)) {
                        if ($changedLine.Length -eq 0 -or $changedLine.StartsWith('#')) { continue }
                        if ($changedLine -match '^event=scene_profile_changed_summary changed=(\d+) forward=(\d+) reverse=(\d+) unresolved=(\d+)') {
                            $changedSummary = @([long]$Matches[1], [long]$Matches[2], [long]$Matches[3], [long]$Matches[4]); continue
                        }
                        if ($changedLine -notmatch '^event=scene_profile_changed_pixel view=(forward|reverse) x=(\d+) y=(\d+) .*\bhit_layer=(-?\d+)\b') { throw "$($case.Name): malformed changed pixel line: $changedLine" }
                        $cView = $Matches[1]; $cx = [long]$Matches[2]; $cy = [long]$Matches[3]; $cHit = [long]$Matches[4]
                        $cKey = "$cView,$cx,$cy"
                        if ($cx -ge $width -or $cy -ge $height -or $changedSeen.ContainsKey($cKey) -or $cHit -lt 0 -or $cHit -gt 7) { throw "$($case.Name): invalid or duplicate changed pixel $cKey" }
                        $changedSeen[$cKey] = $true; $changedTotal++
                        $unresolved = $cHit -ge 1
                        if ($unresolved) { $unresolvedTotal++ }
                        if ($cView -eq $viewMode) {
                            $changedView++; $changedViewSet["$cx,$cy"] = $true
                            if ($unresolved) { $unresolvedView++; $changedUnresolved["$cx,$cy"] = $true }
                        }
                    }
                    if ($null -eq $changedSummary -or $changedSummary[0] -ne $changedTotal -or $changedSummary[1] + $changedSummary[2] -ne $changedTotal -or $changedSummary[3] -ne $unresolvedTotal) {
                        throw "$($case.Name): changed pixel file summary disagrees with its rows (rows=$changedTotal unresolved=$unresolvedTotal)"
                    }
                    if ($changedView -eq 0) { throw "$($case.Name): no changed pixels published for view=$viewMode" }
                    $intersection = 0; $intersectionVisible = 0; $unresolvedInLimit = 0; $unresolvedInVisible = 0
                    foreach ($k in $limitByPixel.Keys) {
                        if ($changedViewSet.ContainsKey($k)) {
                            $intersection++
                            if ($visibleByPixel.ContainsKey($k)) { $intersectionVisible++ }
                            if ($changedUnresolved.ContainsKey($k)) { $unresolvedInLimit++; if ($visibleByPixel.ContainsKey($k)) { $unresolvedInVisible++ } }
                        }
                    }
                    if ($intersectionVisible -gt $intersection -or $intersection -gt $limitRemaining -or $limitVisible -gt $limitRemaining) { throw "$($case.Name): inconsistent intersection counts" }
                    Write-Output "LIMIT_VS_CHANGED limit=$limitRemaining limit_visible=$limitVisible changed=$changedTotal intersection=$intersection view=$viewMode ceiling=$ceilingMode changed_view=$changedView intersection_visible=$intersectionVisible unresolved27_total=$unresolvedTotal unresolved27_view=$unresolvedView unresolved27_in_limit=$unresolvedInLimit unresolved27_in_visible=$unresolvedInVisible source=$([System.IO.Path]::GetFileName($ChangedPixelsFile))"
                    # ---- E1.6: identity of the ORIGINAL G-buffer pass (events gbuffer_identity*) ----
                    $idErrors = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_error\b' })
                    $idHashLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_hash\b' })
                    $idResults = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity pixels=' })
                    $idRowLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_row\b' })
                    $idAlphaRowLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_alpha_row\b' })
                    $idCrossLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_crosscheck\b' })
                    $idDrawLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_draws\b' })
                    $e16Present = ($idHashLines.Count + $idResults.Count + $idRowLines.Count + $idAlphaRowLines.Count + $idCrossLines.Count + $idDrawLines.Count) -gt 0
                    if (-not $e16Present) {
                        if (-not $Replay) { throw "$($case.Name): E1.6 gbuffer_identity events missing from the trace" }
                        Write-Output 'GBUFFER_IDENTITY status=unavailable reason=trace_predates_e1_6'
                    } else {
                        if ($idErrors.Count -ne 0) { throw "$($case.Name): gbuffer identity errors: $($idErrors -join '; ')" }
                        if ($idHashLines.Count -ne 2) { throw "$($case.Name): expected 2 gbuffer_identity_hash lines (before/after), got $($idHashLines.Count)" }
                        $idHash = @{}
                        foreach ($hashLine in $idHashLines) {
                            if ($hashLine -notmatch '\bstage=(before|after) identity_pass=(on|off) pixels=(\d+) slot0_sha256=([0-9a-f]{64}) depth_stencil_sha256=([0-9a-f]{64})$' -or
                                [long]$Matches[3] -ne $width * $height -or $idHash.ContainsKey($Matches[1])) {
                                throw "$($case.Name): malformed or duplicate gbuffer_identity_hash line: $hashLine"
                            }
                            $idHash[$Matches[1]] = @($Matches[2], $Matches[4], $Matches[5])
                        }
                        if (-not $idHash.ContainsKey('before') -or -not $idHash.ContainsKey('after')) { throw "$($case.Name): gbuffer_identity_hash needs before and after" }
                        $identityMode = $idHash['before'][0]
                        if ($idHash['after'][0] -ne $identityMode) { throw "$($case.Name): identity_pass differs between the before and after hash lines" }
                        if (-not $Replay -and (($identityMode -eq 'off') -ne [bool]$GBufferIdentityOff)) { throw "$($case.Name): trace identity_pass=$identityMode contradicts -GBufferIdentityOff=$GBufferIdentityOff" }
                        if ($idHash['before'][1] -ne $idHash['after'][1] -or $idHash['before'][2] -ne $idHash['after'][2]) {
                            throw "$($case.Name): original G-buffer slot 0 / depth+stencil hash changed across the identity pass"
                        }
                        Write-Output "GBUFFER_IDENTITY_HASH identity_pass=$identityMode before_after_equal=1 slot0_sha256=$($idHash['after'][1]) depth_stencil_sha256=$($idHash['after'][2])"
                        if ($IdentityHashReferenceLog) {
                            if (-not (Test-Path -LiteralPath $IdentityHashReferenceLog -PathType Leaf)) { throw "$($case.Name): reference log not found: $IdentityHashReferenceLog" }
                            $refHash = $null; $refMode = $null
                            foreach ($refLine in [System.IO.File]::ReadLines($IdentityHashReferenceLog)) {
                                if ($refLine.Contains('event=gbuffer_identity_hash') -and $refLine -match '\bstage=after identity_pass=(on|off) pixels=(\d+) slot0_sha256=([0-9a-f]{64}) depth_stencil_sha256=([0-9a-f]{64})$') {
                                    $refMode = $Matches[1]; $refHash = @($Matches[3], $Matches[4])
                                }
                            }
                            if ($null -eq $refHash) { throw "$($case.Name): reference log has no gbuffer_identity_hash stage=after line" }
                            if ($refMode -eq $identityMode) { throw "$($case.Name): reference identity_pass=$refMode equals this run; the control needs one run with and one without the pass" }
                            if ($refHash[0] -ne $idHash['after'][1] -or $refHash[1] -ne $idHash['after'][2]) {
                                throw "$($case.Name): slot 0 / depth+stencil hash differs between identity_pass=$identityMode and the reference identity_pass=$refMode"
                            }
                            Write-Output "IDENTITY_HASH_CONTROL this_identity_pass=$identityMode reference_identity_pass=$refMode slot0_equal=1 depth_stencil_equal=1 reference=$([System.IO.Path]::GetFileName($IdentityHashReferenceLog))"
                        }
                        if ($identityMode -eq 'off') {
                            if ($idResults.Count -ne 0 -or $idRowLines.Count -ne 0 -or $idAlphaRowLines.Count -ne 0 -or $idCrossLines.Count -ne 0 -or $idDrawLines.Count -ne 0) {
                                throw "$($case.Name): identity pass disabled but identity events were logged"
                            }
                            Write-Output 'GBUFFER_IDENTITY status=disabled (control run: only the slot 0 / depth hashes are checked)'
                        } else {
                            if ($idResults.Count -ne 1 -or $idCrossLines.Count -ne 1 -or $idDrawLines.Count -ne 1 -or $idRowLines.Count -ne $height -or $idAlphaRowLines.Count -ne $height) {
                                throw "$($case.Name): expected 1 identity result, 1 crosscheck, 1 draw summary and $height identity/alpha rows (got $($idResults.Count), $($idCrossLines.Count), $($idDrawLines.Count), $($idRowLines.Count), $($idAlphaRowLines.Count))"
                            }
                            $npix = $width * $height
                            if ($idResults[0] -notmatch '\bpixels=(\d+) identified=(\d+) ambiguous=(\d+) background=(\d+) unidentified=(\d+) fragments=(\d+) draws=(\d+) materials=(\d+) sum_ok=1$' -or [long]$Matches[1] -ne $npix) {
                                throw "$($case.Name): invalid gbuffer_identity result: $($idResults[0])"
                            }
                            $loggedIdentity = @([long]$Matches[2], [long]$Matches[3], [long]$Matches[4], [long]$Matches[5], [long]$Matches[6], [long]$Matches[7], [long]$Matches[8])
                            if ($idDrawLines[0] -notmatch '\bdraws=(\d+) distinct_hashes=(\d+)$' -or [long]$Matches[1] -ne $loggedIdentity[5] -or [long]$Matches[1] -ne [long]$Matches[2]) {
                                throw "$($case.Name): draw table / normalized hash count mismatch (hash collision?): $($idDrawLines[0])"
                            }
                            $idKind = New-Object 'char[]' $npix
                            $idMat = New-Object 'long[]' $npix; $idPrim = New-Object 'long[]' $npix
                            $idDrawHash = New-Object 'long[]' $npix; $idCount = New-Object 'long[]' $npix
                            $seenIdRows = @{}
                            foreach ($row in $idRowLines) {
                                if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-FIU]+)$') { throw "$($case.Name): malformed identity row" }
                                $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                                if ($rowIndex -ge $height -or $rowWidth -ne $width -or $data.Length -ne $width * 29 -or $seenIdRows.ContainsKey($rowIndex)) { throw "$($case.Name): invalid or duplicate identity row" }
                                $seenIdRows[$rowIndex] = $true
                                for ($px = 0; $px -lt $width; $px++) {
                                    $o = $px * 29; $p = $rowIndex * $width + $px
                                    $idKind[$p] = $data[$o]
                                    $idMat[$p] = [Convert]::ToInt64($data.Substring($o + 1, 8), 16)
                                    $idPrim[$p] = [Convert]::ToInt64($data.Substring($o + 9, 8), 16)
                                    $idDrawHash[$p] = [Convert]::ToInt64($data.Substring($o + 17, 8), 16)
                                    $idCount[$p] = [Convert]::ToInt64($data.Substring($o + 25, 4), 16)
                                }
                            }
                            $kindIdentified = 0L; $kindAmbiguous = 0L; $kindBackground = 0L; $kindUnidentified = 0L; $fragmentSum = 0L; $materialVsCoverage = 0L
                            for ($p = 0; $p -lt $npix; $p++) {
                                $py = [long][math]::Floor($p / $width); $px = $p % $width
                                $coverageData = $coverageDataByRow[$py]
                                $originalDepth = [Convert]::ToInt32($coverageData.Substring($px * 22 + 8, 6), 16)
                                $kind = $idKind[$p]
                                if ($kind -eq 'I' -or $kind -eq 'A') {
                                    if ($idMat[$p] -lt 1 -or $idMat[$p] -gt $loggedIdentity[6] -or $idDrawHash[$p] -eq 0 -or ($kind -eq 'I') -ne ($idCount[$p] -eq 1) -or $idCount[$p] -lt 1) { throw "$($case.Name): invalid identified pixel ($px,$py)" }
                                    $fragmentSum += $idCount[$p]
                                    if ($kind -eq 'I') { $kindIdentified++ } else { $kindAmbiguous++ }
                                    if ($idMat[$p] -ne [Convert]::ToInt64($coverageData.Substring($px * 22, 8), 16)) { $materialVsCoverage++ }
                                } elseif ($kind -eq 'B' -or $kind -eq 'U') {
                                    if ($idCount[$p] -ne 0 -or $idMat[$p] -ne 0 -or $idPrim[$p] -ne 0 -or $idDrawHash[$p] -ne 0) { throw "$($case.Name): background/unidentified pixel ($px,$py) carries an identity" }
                                    if (($kind -eq 'B') -ne ($originalDepth -eq 16777215)) { throw "$($case.Name): pixel ($px,$py) kind=$kind contradicts the original depth $originalDepth" }
                                    if ($kind -eq 'B') { $kindBackground++ } else { $kindUnidentified++ }
                                } else { throw "$($case.Name): unknown identity kind at ($px,$py)" }
                            }
                            if ($kindIdentified + $kindAmbiguous + $kindBackground + $kindUnidentified -ne $npix) { throw "$($case.Name): identified+ambiguous+background+unidentified != $npix" }
                            if ($kindIdentified -ne $loggedIdentity[0] -or $kindAmbiguous -ne $loggedIdentity[1] -or $kindBackground -ne $loggedIdentity[2] -or $kindUnidentified -ne $loggedIdentity[3] -or $fragmentSum -ne $loggedIdentity[4]) {
                                throw "$($case.Name): identity rows disagree with the logged totals"
                            }
                            if ($kindUnidentified -ne 0) { throw "$($case.Name): $kindUnidentified covered pixels have no fragment passing depth EQUAL (identity pass does not reproduce the original depth)" }
                            Write-Output "GBUFFER_IDENTITY pixels=$npix identified=$kindIdentified ambiguous=$kindAmbiguous background=$kindBackground unidentified=$kindUnidentified sum=$($kindIdentified + $kindAmbiguous + $kindBackground + $kindUnidentified) fragments=$fragmentSum draws=$($loggedIdentity[5]) distinct_draw_hashes=$($loggedIdentity[5]) materials=$($loggedIdentity[6]) material_vs_coverage_mismatch=$materialVsCoverage view=$viewMode"
                            if ($materialVsCoverage -ne 0) { throw "$($case.Name): $materialVsCoverage identified pixels disagree with the independent coverage material id" }
                            # second pass (layer-0 alpha capture) identity, same normalized hash, compared with the identity pass
                            $alFlag = New-Object 'bool[]' $npix
                            $alMat = New-Object 'long[]' $npix; $alPrim = New-Object 'long[]' $npix; $alHash = New-Object 'long[]' $npix
                            $seenAlphaIdRows = @{}
                            foreach ($row in $idAlphaRowLines) {
                                if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') { throw "$($case.Name): malformed identity alpha row" }
                                $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                                if ($rowIndex -ge $height -or $rowWidth -ne $width -or $data.Length -ne $width * 25 -or $seenAlphaIdRows.ContainsKey($rowIndex)) { throw "$($case.Name): invalid or duplicate identity alpha row" }
                                $seenAlphaIdRows[$rowIndex] = $true
                                for ($px = 0; $px -lt $width; $px++) {
                                    $o = $px * 25; $p = $rowIndex * $width + $px
                                    $alFlag[$p] = $data[$o] -eq '1'
                                    $alMat[$p] = [Convert]::ToInt64($data.Substring($o + 1, 8), 16)
                                    $alPrim[$p] = [Convert]::ToInt64($data.Substring($o + 9, 8), 16)
                                    $alHash[$p] = [Convert]::ToInt64($data.Substring($o + 17, 8), 16)
                                }
                            }
                            $flagged = 0L; $compared = 0L; $crossMismatches = 0L; $skippedAmbiguous = 0L; $notIdentified = 0L; $matDiff = 0L; $primDiff = 0L; $hashDiff = 0L
                            for ($p = 0; $p -lt $npix; $p++) {
                                if (-not $alFlag[$p]) {
                                    if ($alMat[$p] -ne 0 -or $alPrim[$p] -ne 0 -or $alHash[$p] -ne 0) { throw "$($case.Name): unflagged alpha identity carries data at pixel $p" }
                                    continue
                                }
                                $flagged++
                                if ($idKind[$p] -eq 'A') { $skippedAmbiguous++; continue }
                                $compared++
                                if ($idKind[$p] -ne 'I') { $crossMismatches++; $notIdentified++; continue }
                                $differs = $false
                                if ($idMat[$p] -ne $alMat[$p]) { $matDiff++; $differs = $true }
                                if ($idPrim[$p] -ne $alPrim[$p]) { $primDiff++; $differs = $true }
                                if ($idDrawHash[$p] -ne $alHash[$p]) { $hashDiff++; $differs = $true }
                                if ($differs) { $crossMismatches++ }
                            }
                            if ($frontResult[0] -notmatch '\bselected_matches=(\d+)\b' -or [long]$Matches[1] -ne $flagged) { throw "$($case.Name): flagged alpha identity pixels ($flagged) != layer-0 selected_matches" }
                            if ($idCrossLines[0] -notmatch '\bcompared=(\d+) mismatches=(\d+) skipped_ambiguous=(\d+) not_identified=(\d+) material_differs=(\d+) primitive_differs=(\d+) hash_differs=(\d+)$' -or
                                [long]$Matches[1] -ne $compared -or [long]$Matches[2] -ne $crossMismatches -or [long]$Matches[3] -ne $skippedAmbiguous) {
                                throw "$($case.Name): demo crosscheck disagrees with the V2 recomputation (V2 compared=$compared mismatches=$crossMismatches skipped_ambiguous=$skippedAmbiguous): $($idCrossLines[0])"
                            }
                            Write-Output "IDENTITY_CROSSCHECK compared=$compared mismatches=$crossMismatches skipped_ambiguous=$skippedAmbiguous flagged=$flagged not_identified=$notIdentified material_differs=$matDiff primitive_differs=$primDiff hash_differs=$hashDiff view=$viewMode"
                            if ($compared -lt 100) { throw "$($case.Name): identity crosscheck compared too few pixels ($compared)" }
                            if ($crossMismatches -ne 0) {
                                throw "$($case.Name): IDENTITY_CROSSCHECK mismatches=$crossMismatches of compared=$compared (not_identified=$notIdentified material=$matDiff primitive=$primDiff draw_hash=$hashDiff)"
                            }
                            # sample: the limit pixels, the profile-changed pixels of this view and 200 random pixels (fixed seed)
                            $sampleRows = New-Object System.Collections.Generic.List[string]
                            $sampleCounts = @{ identified = 0; ambiguous = 0; background = 0; unidentified = 0 }
                            $sampleSets = @(
                                @('limit', @($limitByPixel.Keys | Sort-Object { [long]($_ -split ',')[1] * $width + [long]($_ -split ',')[0] })),
                                @('changed', @($changedViewSet.Keys | Sort-Object { [long]($_ -split ',')[1] * $width + [long]($_ -split ',')[0] })))
                            $randomKeys = New-Object System.Collections.Generic.List[string]
                            $rng = New-Object System.Random 20261221
                            $randomSeen = @{}
                            while ($randomKeys.Count -lt 200) {
                                $rp = $rng.Next(0, $npix)
                                if ($randomSeen.ContainsKey($rp)) { continue }
                                $randomSeen[$rp] = $true
                                $randomKeys.Add("$($rp % $width),$([long][math]::Floor($rp / $width))")
                            }
                            $sampleSets += , @('random', @($randomKeys))
                            $sampleSizes = @{}
                            foreach ($set in $sampleSets) {
                                $sampleSizes[$set[0]] = @($set[1]).Count
                                foreach ($key in $set[1]) {
                                    $xy = $key -split ','
                                    $sx = [long]$xy[0]; $sy = [long]$xy[1]; $p = $sy * $width + $sx
                                    switch ($idKind[$p]) { 'I' { $sampleCounts.identified++ } 'A' { $sampleCounts.ambiguous++ } 'B' { $sampleCounts.background++ } 'U' { $sampleCounts.unidentified++ } }
                                    $sampleRows.Add(('event=gbuffer_identity_sample set={0} view={1} x={2} y={3} kind={4} material={5} primitive={6} draw_hash={7:X8} count={8} alpha_flag={9} alpha_material={10} alpha_primitive={11} alpha_draw_hash={12:X8}' -f $set[0], $viewMode, $sx, $sy, $idKind[$p], $idMat[$p], $idPrim[$p], $idDrawHash[$p], $idCount[$p], [int]$alFlag[$p], $alMat[$p], $alPrim[$p], $alHash[$p]))
                                }
                            }
                            if ($sampleSizes['limit'] -ne $limitRemaining -or $sampleSizes['changed'] -ne $changedView -or $sampleSizes['random'] -ne 200) { throw "$($case.Name): identity sample sizes are inconsistent" }
                            $sampleFile = ''
                            if (-not $Replay) {
                                $sampleFile = Join-Path $caseDirectory 'gbuffer-identity-sample.txt'
                                [System.IO.File]::WriteAllLines($sampleFile, [string[]]$sampleRows.ToArray(), [System.Text.Encoding]::ASCII)
                            }
                            Write-Output "IDENTITY_SAMPLE limit=$($sampleSizes['limit']) changed=$($sampleSizes['changed']) random=200 rows=$($sampleRows.Count) identified=$($sampleCounts.identified) ambiguous=$($sampleCounts.ambiguous) background=$($sampleCounts.background) unidentified=$($sampleCounts.unidentified) view=$viewMode file=$(if ($sampleFile) { [System.IO.Path]::GetFileName($sampleFile) } else { 'none(replay)' })"
                        }
                    }
                }
            } elseif ($coverageRows.Count -ne 0 -or $frontRows.Count -ne 0 -or $frontResult.Count -ne 0 -or
                      $layerRows.Count -ne 0 -or $layerResults.Count -ne 0 -or $layerErrors.Count -ne 0 -or
                      $observationRows.Count -ne 0 -or $observationResults.Count -ne 0 -or $drawRows.Count -ne 0 -or $groupRows.Count -ne 0 -or
                      $a2cControl.Count -ne 0 -or $a2cDifferences.Count -ne 0 -or $tieResults.Count -ne 0 -or $tiePixelRows.Count -ne 0 -or
                      $tieControls.Count -ne 0 -or $limitResults.Count -ne 0 -or $limitPixelRows.Count -ne 0 -or
                      $opaqueResults.Count -ne 0 -or $opaqueRows.Count -ne 0 -or $visibleResults.Count -ne 0 -or $visibleRows.Count -ne 0 -or
                      $tieRunRows.Count -ne 0 -or $drawOrderRows.Count -ne 0 -or $identityEventsAll.Count -ne 0) {
                throw "$($case.Name): unexpected coverage capture"
            }
            $normals = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_normal_maps\b' })
            if ($normals.Count -ne 1 -or $normals[0] -notmatch '\bstatus=pass maps=(\d+) pixels=(\d+) normal_changed=(\d+) roughness_changed=(\d+) baseline_mismatch=0 diffuse_changed=0 original_changed=0 other_changed=0\b' -or
                [long]$Matches[1] -lt 1 -or [long]$Matches[3] -lt 100) {
                throw "$($case.Name): real scene normal map test failed"
            }
            $normalChanged = [long]$Matches[3]
            Write-Output "SCENE_NORMAL_MAPS maps=$($Matches[1]) pixels=$($Matches[2]) normal_changed=$($Matches[3]) roughness_changed=$($Matches[4])"
            $implicitPoints = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_implicit_point\b' })
            if ($implicitPoints.Count -lt 100) { throw "$($case.Name): insufficient implicit sampling points" }
            $seenPoints = @{}
            foreach ($point in $implicitPoints) {
                if ($point -notmatch '\bindex=(\d+) id=(\d+) depth=([0-9A-F]{6}) normal=([-+0-9.eE]+),([-+0-9.eE]+),([-+0-9.eE]+) lod=([-+0-9.eE]+) name=(.+)$') {
                    throw "$($case.Name): malformed implicit sampling point"
                }
                $index = [long]$Matches[1]; $id = [long]$Matches[2]; $depth = $Matches[3]
                if ($index -ge $width * $height -or $index % 61 -ne 0 -or $id -eq 0 -or $seenPoints.ContainsKey($index)) {
                    throw "$($case.Name): invalid or duplicate implicit sampling point"
                }
                if ($SceneCoverageCapture) {
                    $rowIndex = [long][math]::Floor($index / $width)
                    $offset = [int](($index % $width) * 22)
                    $data = $coverageDataByRow[$rowIndex]
                    if ([Convert]::ToUInt32($data.Substring($offset, 8), 16) -ne $id -or
                        $data.Substring($offset + 8, 6) -ne $depth) {
                        throw "$($case.Name): coverage row disagrees with implicit sampling point"
                    }
                }
                $seenPoints[$index] = $true
            }
            Write-Output "SCENE_IMPLICIT_POINTS count=$($implicitPoints.Count) stride=61"
            $materials = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_material_maps\b' })
            if ($materials.Count -ne 1 -or $materials[0] -notmatch '\bstatus=pass diffuse_maps=(\d+) diffuse_changed=(\d+) specular_maps=(\d+) specular_changed=(\d+)\b' -or
                [long]$Matches[1] -lt 1 -or [long]$Matches[2] -lt 100 -or
                [long]$Matches[3] -lt 1 -or [long]$Matches[4] -lt 100) {
                throw "$($case.Name): real scene material map test failed"
            }
            $diffuseChanged = [long]$Matches[2]; $specularChanged = [long]$Matches[4]
            Write-Output "SCENE_MATERIAL_MAPS diffuse_maps=$($Matches[1]) diffuse_changed=$diffuseChanged specular_maps=$($Matches[3]) specular_changed=$specularChanged"
            $reference = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_material_reference\b' })
            if ($reference.Count -ne 1 -or $reference[0] -notmatch '\bstatus=pass pixels=(\d+) id_mismatch=0 nonfinite=0 diffuse_mismatch=0 specular_mismatch=0 normal_mismatch=0 roughness_mismatch=0 normal_skipped=0 roughness_skipped=0 diffuse_control=(\d+) specular_control=(\d+) normal_control=(\d+) roughness_control=(\d+)\b' -or
                [long]$Matches[1] -ne $expectedGeometry -or [long]$Matches[2] -lt 100 -or
                [long]$Matches[3] -lt 100 -or [long]$Matches[4] -lt 100 -or [long]$Matches[5] -lt 100) {
                throw "$($case.Name): invalid scene material reference"
            }
            Write-Output "SCENE_MATERIAL_REFERENCE pixels=$($Matches[1]) mismatches=0 skipped=0 diffuse_control=$($Matches[2]) specular_control=$($Matches[3]) normal_control=$($Matches[4]) roughness_control=$($Matches[5])"
            $implicit = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_implicit_sampling\b' })
            if ($implicit.Count -ne 1 -or $implicit[0] -notmatch '\bstatus=pass pixels=(\d+) mismatch=0 wrong_gradient_rejected=(\d+) minified=(\d+) fractional_lod=(\d+) lod_clamp_mismatch=0 max_error=([0-9.]+) min_lod=([-0-9.]+) max_lod=([-0-9.]+)\b' -or
                [long]$Matches[1] -lt 1000 -or [long]$Matches[2] -lt 100 -or [long]$Matches[3] -lt 100) {
                throw "$($case.Name): implicit scene sampling test failed"
            }
            Write-Output "SCENE_IMPLICIT_SAMPLING $($implicit[0])"
            foreach ($name in @('arch', 'bricks')) {
                $entry = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_implicit_sampling_material\b.*\bname=$name\s*$" })
                if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bpixels=(\d+) wrong_gradient_rejected=(\d+)\b' -or
                    [long]$Matches[1] -lt 100 -or [long]$Matches[2] -lt 10) {
                    throw "$($case.Name): implicit normal sampling missing control for $name"
                }
                Write-Output "SCENE_IMPLICIT_MATERIAL $($entry[0])"
            }
            $visible = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_visible_material\b' })
            if ($visible.Count -ne $expectedVisible) { throw "$($case.Name): visible material count differs" }
            $seenIds = @{}; $seenNames = @{}; $sumPixels = 0L; $sumDiffuse = 0L; $sumSpecular = 0L; $sumNormal = 0L
            foreach ($entry in $visible) {
                if ($entry -notmatch '\bid=(\d+) pixels=(\d+) maps=(\d+) diffuse_changed=(\d+) specular_changed=(\d+) normal_changed=(\d+) ref_checked=(\d+) diffuse_bad=0 specular_bad=0 normal_bad=0 roughness_bad=0 normal_skipped=0 roughness_skipped=0 name=(\S+)\s*$') {
                    throw "$($case.Name): malformed visible material: $entry"
                }
                $id=[int]$Matches[1]; $count=[long]$Matches[2]; $maps=[int]$Matches[3]
                $diff=[long]$Matches[4]; $spec=[long]$Matches[5]; $normal=[long]$Matches[6]
                $checked=[long]$Matches[7]; $name=$Matches[8]
                if ($seenIds.ContainsKey($id) -or $count -lt 1 -or $checked -ne $count -or
                    $diff -gt $count -or $spec -gt $count -or $normal -gt $count -or
                    (($maps -band 2) -eq 0 -and $spec -ne 0) -or (($maps -band 4) -eq 0 -and $normal -ne 0)) {
                    throw "$($case.Name): inconsistent visible material $name"
                }
                $seenIds[$id] = $true; $seenNames[$name] = @($maps, $diff, $spec, $normal)
                $sumPixels += $count; $sumDiffuse += $diff; $sumSpecular += $spec; $sumNormal += $normal
            }
            if ($sumPixels -ne $expectedGeometry -or $sumDiffuse -ne $diffuseChanged -or
                $sumSpecular -ne $specularChanged -or $sumNormal -ne $normalChanged) {
                throw "$($case.Name): material totals differ from the image"
            }
            foreach ($name in @('arch', 'bricks')) {
                if (-not $seenNames.ContainsKey($name) -or $seenNames[$name][0] -ne 7 -or
                    $seenNames[$name][1] -lt 100 -or $seenNames[$name][2] -lt 100 -or $seenNames[$name][3] -lt 100) {
                    throw "$($case.Name): missing visible textured material $name"
                }
            }
            Write-Output "VISIBLE_MATERIALS count=$expectedVisible pixels=$sumPixels arch_and_bricks=verified"
        }
        if ($SceneJitterOnly -or $SceneMipOnly -or $SceneSamplingOnly) {
            Add-Type -AssemblyName System.Drawing
            Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
public static class SceneTextureDigest {
    public static string Read(string path) {
        using (var bitmap = new Bitmap(path))
        using (var hash = SHA256.Create())
        using (var swapped = SHA256.Create()) {
            var data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height),
                ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try {
                var bgra = new byte[bitmap.Width * 4];
                var rgba = new byte[bgra.Length];
                for (int y = 0; y < bitmap.Height; ++y) {
                    Marshal.Copy(IntPtr.Add(data.Scan0, y * data.Stride), bgra, 0, bgra.Length);
                    for (int x = 0; x < bgra.Length; x += 4) {
                        rgba[x] = bgra[x + 2]; rgba[x + 1] = bgra[x + 1];
                        rgba[x + 2] = bgra[x]; rgba[x + 3] = bgra[x + 3];
                    }
                    hash.TransformBlock(rgba, 0, rgba.Length, rgba, 0);
                    swapped.TransformBlock(bgra, 0, bgra.Length, bgra, 0);
                }
                hash.TransformFinalBlock(new byte[0], 0, 0);
                swapped.TransformFinalBlock(new byte[0], 0, 0);
                return bitmap.Width + " " + bitmap.Height + " " +
                    BitConverter.ToString(hash.Hash).Replace("-", "").ToLowerInvariant() + " " +
                    BitConverter.ToString(swapped.Hash).Replace("-", "").ToLowerInvariant();
            } finally { bitmap.UnlockBits(data); }
        }
    }
}
'@
            $sourceFiles = @{ arch = 'sponza_arch_ddn.png'; bricks = 'spnza_bricks_a_ddn.png' }
            foreach ($name in @('arch', 'bricks')) {
                $event = if ($SceneMipOnly -or $SceneSamplingOnly) { 'scene_mip_base' } else { 'scene_texture_digest' }
                $digest = @($trace | Where-Object { $_ -match "\bframe=120 event=$event name=$name\b" })
                if ($digest.Count -ne 1 -or $digest[0] -notmatch '\bwidth=(\d+) height=(\d+) (?:mip=0|levels=11) rgba_sha256=([0-9a-f]{64})\b') {
                    throw "$($case.Name): missing source texture digest for $name"
                }
                $gpuWidth = [int]$Matches[1]; $gpuHeight = [int]$Matches[2]; $gpuDigest = $Matches[3]
                $file = Join-Path (Join-Path $MediaPath 'Sponza\textures') $sourceFiles[$name]
                $cpu = [SceneTextureDigest]::Read($file).Split(' ')
                if ([int]$cpu[0] -ne $gpuWidth -or [int]$cpu[1] -ne $gpuHeight -or
                    $cpu[2] -ne $gpuDigest -or $cpu[3] -eq $gpuDigest) {
                    throw "$($case.Name): source texture mismatch or ineffective channel-swap control for $name"
                }
                Write-Output "SCENE_SOURCE_TEXTURE name=$name size=${gpuWidth}x$gpuHeight mip=0 rgba_sha256=$gpuDigest channel_swap_rejected=1"
            }
        }
        if ($SceneMipOnly) {
            foreach ($name in @('arch', 'bricks')) {
                $levels = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_mip_result status=pass name=$name\b" })
                if ($levels.Count -ne 10) { throw "$($case.Name): missing mip levels for $name" }
                $totalChannels = 0L; $totalRejected = 0L; $maxError = 0; $chainMaxError = 0
                foreach ($level in 1..10) {
                    $line = @($levels | Where-Object { $_ -match "\blevel=$level\b" })
                    if ($line.Count -ne 1 -or $line[0] -notmatch '\bwidth=(\d+) height=(\d+) channels=(\d+) mismatches=0 max_error_quarters=(\d+) nearest_rejected=(\d+) chain_mismatches=0 chain_max_error=(\d+)\b') {
                        throw "$($case.Name): invalid mip $level for $name"
                    }
                    $width=[int]$Matches[1]; $height=[int]$Matches[2]; $channels=[long]$Matches[3]
                    $errorQuarters=[int]$Matches[4]; $rejected=[long]$Matches[5]; $chainError=[int]$Matches[6]
                    $expected = 1024 -shr $level
                    if ($width -ne $expected -or $height -ne $expected -or $channels -ne $width * $height * 4 -or $errorQuarters -gt 4 -or $chainError -gt $level) {
                        throw "$($case.Name): invalid mip dimensions or tolerance for $name level $level"
                    }
                    $totalChannels += $channels; $totalRejected += $rejected
                    $maxError = [math]::Max($maxError, $errorQuarters)
                    $chainMaxError = [math]::Max($chainMaxError, $chainError)
                }
                if ($totalRejected -lt 1000 -or
                    @($trace | Where-Object { $_ -match "\bframe=120 event=scene_mip_controls status=pass name=$name nearest_rejected=$totalRejected\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                    throw "$($case.Name): mip control or DLSS evaluation failed for $name"
                }
                Write-Output "SCENE_MIPS name=$name levels=10 channels=$totalChannels mismatches=0 max_error_quarters=$maxError nearest_rejected=$totalRejected chain_mismatches=0 chain_max_error=$chainMaxError"
            }
        }
        if ($SceneSamplingOnly) {
            foreach ($name in @('arch', 'bricks')) {
                $line = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_result status=pass name=$name\b" })
                if ($line.Count -ne 1 -or $line[0] -notmatch '\bsamples=240 channels=960 linear_bad=0 point_mip_bad=0 anisotropic_integer_bad=0 nonfinite=0 max_linear=([0-9.]+) max_point_mip=([0-9.]+) max_anisotropic_integer=([0-9.]+) wrong_mip_rejected=(\d+) nearest_rejected=(\d+) wrap_rejected=(\d+)\b' -or
                    [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [long]$Matches[4] -lt 20 -or [long]$Matches[5] -lt 20 -or [long]$Matches[6] -lt 20 -or
                    @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                    throw "$($case.Name): invalid sampling comparison for $name"
                }
                Write-Output "SCENE_SAMPLING $($line[0])"
                $fractional = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_anisotropic_fractional\b.*\bname=$name\b" })
                if ($fractional.Count -ne 1 -or $fractional[0] -notmatch '\bstatus=(pass|issue)\b.*\bchannels=640 mismatches=(\d+) max_error=([0-9.]+) tolerance=0\.002000 nearest_mip_bad=(\d+) nearest_mip_max_error=([0-9.]+)\b' -or
                    (($Matches[1] -eq 'pass') -ne ([long]$Matches[2] -eq 0)) -or
                    [long]$Matches[2] -gt 640 -or [long]$Matches[4] -gt 640) {
                    throw "$($case.Name): missing fractional anisotropic observation for $name"
                }
                $fractionalBad = [long]$Matches[2]; $pointBad = [long]$Matches[4]; $fractionalSum = 0L; $pointSum = 0L
                foreach ($lod in @('1.250', '2.375', '4.750', '9.625')) {
                    $lodPattern = [regex]::Escape($lod)
                    $lodLine = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_anisotropic_lod name=$name lod=$lodPattern\b" })
                    if ($lodLine.Count -ne 1 -or $lodLine[0] -notmatch '\bchannels=160 trilinear_bad=(\d+) nearest_mip_bad=(\d+)\b' -or
                        [long]$Matches[1] -gt 160 -or [long]$Matches[2] -gt 160) {
                        throw "$($case.Name): invalid anisotropic LOD observation for $name"
                    }
                    $fractionalSum += [long]$Matches[1]; $pointSum += [long]$Matches[2]
                }
                if ($fractionalSum -ne $fractionalBad -or $pointSum -ne $pointBad) {
                    throw "$($case.Name): anisotropic LOD totals differ for $name"
                }
                Write-Output "SCENE_SAMPLING_ANISOTROPIC $($fractional[0])"
                $anisotropy = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_anisotropy_comparison name=$name\b" })
                if ($anisotropy.Count -ne 1 -or $anisotropy[0] -notmatch '\bchannels=960 different_1x=(\d+) different_4x=(\d+) different_8x=(\d+) tolerance=0\.002000\b' -or
                    [long]$Matches[1] -gt 960 -or [long]$Matches[2] -gt 960 -or [long]$Matches[3] -gt 960) {
                    throw "$($case.Name): invalid anisotropy comparison for $name"
                }
                Write-Output "SCENE_SAMPLING_ANISOTROPY $($anisotropy[0])"
                $empirical = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_empirical_model\b.*\bname=$name\b" })
                if ($empirical.Count -ne 1 -or $empirical[0] -notmatch '\bstatus=(match|different) name=\S+ channels=640 mismatches=(\d+) max_error=([0-9.]+) tolerance=0\.002000\b' -or
                    (($Matches[1] -eq 'match') -ne ([long]$Matches[2] -eq 0)) -or [long]$Matches[2] -gt 640) {
                    throw "$($case.Name): invalid empirical mip model observation for $name"
                }
                Write-Output "SCENE_SAMPLING_EMPIRICAL $($empirical[0])"
            }
            $synthetic = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_result\b' })
            if ($synthetic.Count -ne 1 -or $synthetic[0] -notmatch '\bstatus=pass levels=11 samples=240 channels=960 source_bad=0 nonfinite=0 linear_bad=0 point_mip_bad=0 aniso_integer_bad=0 grad_linear_bad=0 grad_control=(\d+) grad_linear_max=([0-9.]+)\b' -or
                [long]$Matches[1] -lt 100 -or [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) -gt 0.002) {
                throw "$($case.Name): synthetic mip comparison failed"
            }
            Write-Output "SYNTHETIC_MIP $($synthetic[0])"
            $syntheticAniso = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_anisotropic\b' })
            if ($syntheticAniso.Count -ne 1 -or $syntheticAniso[0] -notmatch '\bstatus=(pass|issue) fractional_bad=(\d+) fractional_max=([0-9.]+) grad_bad=(\d+) grad_max=([0-9.]+) elongated_different=(\d+) elongated_max_difference=([0-9.]+)\b' -or
                (($Matches[1] -eq 'pass') -ne ([long]$Matches[2] -eq 0 -and [long]$Matches[4] -eq 0)) -or
                [long]$Matches[2] -gt 640 -or [long]$Matches[4] -gt 960 -or [long]$Matches[6] -gt 960) {
                throw "$($case.Name): invalid synthetic anisotropic observation"
            }
            Write-Output "SYNTHETIC_ANISOTROPIC $($syntheticAniso[0])"
            foreach ($lod in @('0.000', '1.250', '2.375', '4.750', '7.000', '9.625')) {
                $lodPattern = [regex]::Escape($lod)
                $lodLine = @($trace | Where-Object { $_ -match "\bframe=120 event=synthetic_mip_lod lod=$lodPattern\b" })
                if ($lodLine.Count -ne 1 -or $lodLine[0] -notmatch '\bexpected=[0-9.]+ linear=[0-9.]+ aniso1=[0-9.]+ aniso4=[0-9.]+ aniso8=[0-9.]+ aniso16=[0-9.]+ grad_linear=[0-9.]+ grad_aniso16=[0-9.]+ grad_elongated=[0-9.]+\b') {
                    throw "$($case.Name): invalid synthetic observation for LOD $lod"
                }
                Write-Output "SYNTHETIC_LOD $($lodLine[0])"
            }
            $sweep = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_sweep\b' })
            if ($sweep.Count -ne 1 -or $sweep[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 linear_bad=0 point_mip_bad=0 aniso_integer_bad=0 aniso1_bad=0 grad_linear_bad=0 grad_control=(\d+) aniso_fractional_bad=(\d+)\b' -or
                [long]$Matches[1] -lt 20 -or [long]$Matches[2] -gt 124) {
                throw "$($case.Name): synthetic fractional sweep failed"
            }
            $points = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_sweep_point\b' })
            if ($points.Count -ne 33) { throw "$($case.Name): expected 33 sweep points" }
            $lastValue = -1.0
            for ($i = 0; $i -lt 33; ++$i) {
                if ($points[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) aniso1=([0-9.]+) aniso4=([0-9.]+) aniso8=([0-9.]+) aniso16=([0-9.]+)\b' -or [int]$Matches[1] -ne $i) {
                    throw "$($case.Name): malformed sweep point $i"
                }
                $number = [cultureinfo]::InvariantCulture
                $actualLod = [double]::Parse($Matches[2], $number)
                $aniso1 = [double]::Parse($Matches[3], $number)
                $aniso16 = [double]::Parse($Matches[6], $number)
                $expectedLod = 1.0 + $i / 32.0
                if ([math]::Abs($actualLod - $expectedLod) -gt 0.00001 -or
                    [math]::Abs($aniso1 - (16.0 + 20.0 * $expectedLod) / 255.0) -gt 0.002 -or
                    $aniso16 -lt $lastValue - 0.002 -or $aniso16 -lt 0.139 -or $aniso16 -gt 0.222) {
                    throw "$($case.Name): invalid synthetic sweep values at point $i"
                }
                $lastValue = $aniso16
            }
            Write-Output "SYNTHETIC_SWEEP $($sweep[0])"
            $model = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_sweep_model\b' })
            if ($model.Count -ne 1 -or $model[0] -notmatch '\bstatus=(match|different) channels=132 bad_4x=(\d+) max_4x=([0-9.]+) bad_8x=(\d+) max_8x=([0-9.]+) bad_16x=(\d+) max_16x=([0-9.]+) linear_rejected=(\d+) tolerance=0\.002000\b' -or
                (($Matches[1] -eq 'match') -ne ([long]$Matches[2] -eq 0 -and [long]$Matches[4] -eq 0 -and [long]$Matches[6] -eq 0)) -or
                [long]$Matches[2] -gt 132 -or [long]$Matches[4] -gt 132 -or [long]$Matches[6] -gt 132 -or [long]$Matches[8] -gt 132) {
                throw "$($case.Name): invalid synthetic sweep model observation"
            }
            Write-Output "SYNTHETIC_SWEEP_MODEL $($model[0])"
            $basis = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_basis_result\b' })
            if ($basis.Count -ne 1 -or $basis[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 invalid=0 linear_bad=0 model_status=(match|different) model_bad=(\d+) model_max=([0-9.]+) gradient_different=(\d+) gradient_max=([0-9.]+) linear_rejected=(\d+)\b' -or
                (($Matches[1] -eq 'match') -ne ([long]$Matches[2] -eq 0)) -or
                [long]$Matches[2] -gt 33 -or [long]$Matches[4] -gt 33 -or [long]$Matches[6] -gt 33) {
                throw "$($case.Name): invalid mip basis result"
            }
            Write-Output "MIP_BASIS_RESULT $($basis[0])"
            $warpBasis = @($trace | Where-Object { $_ -match '\bframe=120 event=warp_basis_result\b' })
            if ($warpBasis.Count -ne 1 -or $warpBasis[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 invalid=0 linear_bad=0 aniso1_bad=0 aniso4_bad=0 aniso8_bad=0 aniso16_bad=0 max_error=([0-9.]+) wrong_mip_rejected=(\d+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or [long]$Matches[2] -lt 30) {
                throw "$($case.Name): WARP basis comparison failed"
            }
            Write-Output "WARP_BASIS_RESULT $($warpBasis[0])"
            $state = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_state_result\b' })
            if ($state.Count -ne 1 -or $state[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 linear_bias_bad=0 address_different=(\d+) bias_different=(\d+) lod_clamp_different=(\d+) max_level_error=([0-9.]+)\b') {
                throw "$($case.Name): invalid sampler state result"
            }
            $reportedAddress = [int]$Matches[1]; $reportedBias = [int]$Matches[2]; $reportedClamp = [int]$Matches[3]
            $reportedMax = [double]::Parse($Matches[4], [cultureinfo]::InvariantCulture)
            $statePoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_state_point\b' })
            if ($statePoints.Count -ne 33) { throw "$($case.Name): expected 33 sampler state points" }
            $values = @()
            for ($i = 0; $i -lt 33; ++$i) {
                if ($statePoints[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) linear=([0-9.]+) aniso1=([0-9.]+) aniso4=([0-9.]+) aniso8=([0-9.]+) aniso16=([0-9.]+) address_clamp=([0-9.]+) bias=([0-9.]+) linear_bias=([0-9.]+) lod_clamp=([0-9.]+)\b' -or [int]$Matches[1] -ne $i) {
                    throw "$($case.Name): malformed sampler state point $i"
                }
                $row = @(2..11 | ForEach-Object { [double]::Parse($Matches[$_], [cultureinfo]::InvariantCulture) })
                if ([math]::Abs($row[0] - (1 + $i / 32.0)) -gt 0.00001 -or
                    [math]::Abs($row[1] - $i / 32.0) -gt 0.002 -or
                    [math]::Abs($row[2] - $i / 32.0) -gt 0.002 -or
                    ($i -le 24 -and [math]::Abs($row[8] - ($i / 32.0 + 0.25)) -gt 0.002)) {
                    throw "$($case.Name): sampler control failed at point $i"
                }
                $values += ,$row
            }
            $addressCount = 0; $biasCount = 0; $clampCount = 0; $maxError = 0.0
            for ($i = 0; $i -lt 33; ++$i) {
                $row = $values[$i]
                if ([math]::Abs($row[6] - $row[5]) -gt 0.002) { ++$addressCount }
                if ($i -le 24 -and [math]::Abs($row[7] - $values[$i + 8][5]) -gt 0.002) { ++$biasCount }
                if ([math]::Abs($row[9] - $values[16][5]) -gt 0.002) { ++$clampCount }
                $maxError = [math]::Max($maxError, [math]::Abs($row[5] - $i / 32.0))
            }
            if ($addressCount -ne $reportedAddress -or $biasCount -ne $reportedBias -or $clampCount -ne $reportedClamp -or
                [math]::Abs($maxError - $reportedMax) -gt 0.000002) {
                throw "$($case.Name): sampler state totals differ from points"
            }
            Write-Output "MIP_STATE_RESULT $($state[0])"
            foreach ($i in @(0, 8, 16, 24, 32)) { Write-Output "MIP_STATE_POINT $($statePoints[$i])" }
            $orientation = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_orientation_result\b' })
            if ($orientation.Count -ne 1 -or $orientation[0] -notmatch '\bstatus=pass samples=33 nonfinite=0 invalid=0 gradient_info_bad=0 roundtrip_max=([0-9.]+) rotated_different=(\d+) rotated_max=([0-9.]+) axis_different=(\d+) axis_max=([0-9.]+) diagonal_different=(\d+) diagonal_max=([0-9.]+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001 -or
                [long]$Matches[2] -gt 33 -or [long]$Matches[4] -gt 33 -or [long]$Matches[6] -gt 33) {
                throw "$($case.Name): invalid orientation sweep result"
            }
            $orientationPoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_orientation_point\b' })
            if ($orientationPoints.Count -ne 33) { throw "$($case.Name): expected 33 orientation points" }
            for ($i = 0; $i -lt 33; ++$i) {
                if ($orientationPoints[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) gradient=([0-9.]+) actual_lod=([0-9.]+) level_high=([0-9.]+) isotropic_high=([0-9.]+) rotated_high=([0-9.]+) x8_high=([0-9.]+) y8_high=([0-9.]+) diagonal_positive_high=([0-9.]+) diagonal_negative_high=([0-9.]+) x8_other=([0-9.]+) diagonal_other=([0-9.]+)\b' -or
                    [int]$Matches[1] -ne $i -or
                    [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - (1 + $i / 32.0)) -gt 0.00001 -or
                    [math]::Abs([double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) - (1 + $i / 32.0)) -gt 0.00001) {
                    throw "$($case.Name): invalid orientation point $i"
                }
                Write-Output "MIP_ORIENTATION_POINT $($orientationPoints[$i])"
            }
            Write-Output "MIP_ORIENTATION_RESULT $($orientation[0])"
            $precision = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_precision_result\b' })
            if ($precision.Count -ne 1 -or $precision[0] -notmatch '\bstatus=pass samples=33 nudge_info_bad=0 up_changed=(\d+) down_changed=(\d+) up_resolved=(\d+) down_resolved=(\d+) diagonal_sign_different=(\d+) linear_grad_different=(\d+) linear_grad_max=([0-9.]+) linear_grad_model_bad=(\d+) linear_grad_model_max=([0-9.]+)\b' -or
                [long]$Matches[1] -gt 33 -or [long]$Matches[2] -gt 33 -or [long]$Matches[3] -gt 33 -or [long]$Matches[4] -gt 33 -or [long]$Matches[5] -gt 33 -or [long]$Matches[6] -gt 33 -or [long]$Matches[8] -gt 33) {
                throw "$($case.Name): invalid precision sweep result"
            }
            $precisionPoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_precision_point\b' })
            if ($precisionPoints.Count -ne 33) { throw "$($case.Name): expected 33 precision points" }
            for ($i = 0; $i -lt 33; ++$i) {
                if ($precisionPoints[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) actual_lod=([0-9.]+) up_lod=([0-9.]+) down_lod=([0-9.]+) level_high=([0-9.]+) grad_high=([0-9.]+) up_high=([0-9.]+) down_high=([0-9.]+) linear_grad_high=([0-9.]+)\b' -or [int]$Matches[1] -ne $i) {
                    throw "$($case.Name): malformed precision point $i"
                }
                $number = [cultureinfo]::InvariantCulture
                $actual = [double]::Parse($Matches[3], $number)
                $up = [double]::Parse($Matches[4], $number)
                $down = [double]::Parse($Matches[5], $number)
                if ([math]::Abs($actual - (1 + $i / 32.0)) -gt 0.00001 -or
                    [math]::Abs($up - $actual - 1.0 / 4096.0) -gt 0.00001 -or
                    [math]::Abs($down - $actual + 1.0 / 4096.0) -gt 0.00001) {
                    throw "$($case.Name): invalid gradient perturbation at point $i"
                }
                Write-Output "MIP_PRECISION_POINT $($precisionPoints[$i])"
            }
            Write-Output "MIP_PRECISION_RESULT $($precision[0])"
            $fine = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_result\b' })
            if ($fine.Count -ne 1 -or $fine[0] -notmatch '\bstatus=pass samples=231 source_bad=0 nonfinite=0 invalid=0 gradient_bad=0 packing_bad=0 gradient_max=([0-9.]+) axis_diagonal_2=(\d+) axis_diagonal_4=(\d+) axis_diagonal_8=(\d+) axis_diagonal_16=(\d+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001 -or
                [long]$Matches[2] -gt 231 -or [long]$Matches[3] -gt 231 -or [long]$Matches[4] -gt 231 -or [long]$Matches[5] -gt 231) {
                throw "$($case.Name): invalid fine LOD sweep result"
            }
            $finePoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_point\b' })
            $fineGroups = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_group\b' })
            $centers = @(1.3125, 1.34375, 1.375, 1.46875, 1.53125, 1.65625, 1.6875)
            if ($finePoints.Count -ne 231 -or $fineGroups.Count -ne 7) { throw "$($case.Name): missing fine LOD sweep points or groups" }
            for ($i = 0; $i -lt 231; ++$i) {
                if ($finePoints[$i] -notmatch '\bgroup=(\d+) index=(\d+) lod=([0-9.]+) actual_lod=([0-9.]+) level=([0-9.]+) isotropic=([0-9.]+) axis=([0-9.,]+) diagonal=([0-9.,]+) axis_other=([0-9.,]+) diagonal_other=([0-9.,]+)\b') {
                    throw "$($case.Name): malformed fine sweep point $i"
                }
                $group = [math]::Floor($i / 33); $index = $i % 33
                $expected = $centers[$group] + ($index - 16) / 4096.0
                if ([int]$Matches[1] -ne $group -or [int]$Matches[2] -ne $index -or
                    [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - $expected) -gt 0.000001 -or
                    [math]::Abs([double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) - $expected) -gt 0.00001) {
                    throw "$($case.Name): invalid fine sweep position $i"
                }
                foreach ($field in 7..10) {
                    if (($Matches[$field] -split ',').Count -ne 4) { throw "$($case.Name): invalid fine sweep vector $i" }
                }
                Write-Output "MIP_FINE_POINT $($finePoints[$i])"
            }
            for ($i = 0; $i -lt 7; ++$i) {
                if ($fineGroups[$i] -notmatch '\bgroup=(\d+) center=([0-9.]+) transitions=(\d+)\b' -or
                    [int]$Matches[1] -ne $i -or [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - $centers[$i]) -gt 0.00001 -or [long]$Matches[3] -gt 32) {
                    throw "$($case.Name): invalid fine sweep group $i"
                }
                Write-Output "MIP_FINE_GROUP $($fineGroups[$i])"
            }
            Write-Output "MIP_FINE_RESULT $($fine[0])"
            $aspect = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_aspect\b' })
            if ($aspect.Count -ne 1 -or $aspect[0] -notmatch '\bsamples=231 axis_iso_2=(\d+) axis_iso_4=(\d+) axis_iso_8=(\d+) axis_iso_16=(\d+) other_nonzero=(\d+) other_max=([0-9.]+)\b' -or
                [long]$Matches[1] -gt 231 -or [long]$Matches[2] -gt 231 -or [long]$Matches[3] -gt 231 -or
                [long]$Matches[4] -gt 231 -or [long]$Matches[5] -gt 924) {
                throw "$($case.Name): invalid fine aspect observations"
            }
            Write-Output "MIP_FINE_ASPECT $($aspect[0])"
            $micro = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_micro_result\b' })
            if ($micro.Count -ne 1 -or $micro[0] -notmatch '\bstatus=pass samples=514 source_bad=0 nonfinite=0 invalid=0 gradient_bad=0 duplicate_gradient=0 decreasing_gradient=0 gradient_max=([0-9.]+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001) {
                throw "$($case.Name): invalid micro LOD sweep result"
            }
            $microPoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_micro_point\b' })
            $microGroups = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_micro_group\b' })
            $microStarts = @(1.312744140625, 1.533203125)
            if ($microPoints.Count -ne 514 -or $microGroups.Count -ne 2) { throw "$($case.Name): missing micro LOD sweep points or groups" }
            for ($i = 0; $i -lt 514; ++$i) {
                if ($microPoints[$i] -notmatch '\bgroup=(\d+) index=(\d+) lod=([0-9.]+) actual_lod=([0-9.]+) gradient=([0-9.]+) high=([0-9.]+) other=([0-9.]+)\b') {
                    throw "$($case.Name): malformed micro sweep point $i"
                }
                $group = [math]::Floor($i / 257); $index = $i % 257
                $expected = $microStarts[$group] + $index / 1048576.0
                if ([int]$Matches[1] -ne $group -or [int]$Matches[2] -ne $index -or
                    [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - $expected) -gt 0.00000001 -or
                    [math]::Abs([double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) - $expected) -gt 0.00001) {
                    throw "$($case.Name): invalid micro sweep position $i"
                }
            }
            for ($i = 0; $i -lt 2; ++$i) {
                if ($microGroups[$i] -notmatch '\bgroup=(\d+) start=([0-9.]+) end=([0-9.]+) transitions=(\d+) small=(\d+) large=(\d+) decreases=(\d+)\b' -or
                    [int]$Matches[1] -ne $i -or [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - $microStarts[$i]) -gt 0.00000001 -or
                    [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - ($microStarts[$i] + 1.0 / 4096.0)) -gt 0.00000001 -or
                    [long]$Matches[4] -gt 256 -or [long]$Matches[5] + [long]$Matches[6] -ne [long]$Matches[4] -or [long]$Matches[7] -gt [long]$Matches[4]) {
                    throw "$($case.Name): invalid micro sweep group $i"
                }
                Write-Output "MIP_MICRO_GROUP $($microGroups[$i])"
            }
            Write-Output "MIP_MICRO_RESULT $($micro[0])"
            foreach ($low in @(1, 2, 4)) {
                $ulp = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_ulp_result status=pass base=$low\b" })
                if ($ulp.Count -ne 1 -or $ulp[0] -notmatch '\bsamples=258 source_bad=0 nonfinite=0 invalid=0 gradient_bad=0\b') {
                    throw "$($case.Name): invalid ULP sweep result for mip $low"
                }
                $ulpPoints = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_ulp_point base=$low\b" })
                $ulpGroups = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_ulp_group base=$low\b" })
                if ($ulpPoints.Count -ne 258 -or $ulpGroups.Count -ne 2) { throw "$($case.Name): missing ULP sweep for mip $low" }
                for ($i = 0; $i -lt 258; ++$i) {
                    if ($ulpPoints[$i] -notmatch '\bgroup=(\d+) index=(\d+) bits=([0-9A-F]{8}) gradient=([0-9.]+) lod=([0-9.]+) high=([0-9.]+) other=([0-9.]+)\b') {
                        throw "$($case.Name): malformed ULP point $i for mip $low"
                    }
                    $group = [math]::Floor($i / 129); $index = $i % 129
                    $center = if ($group -eq 0) { 2.484375 } else { 2.89453125 }
                    $centerFloat = [single]($center * [math]::Pow(2, $low - 1))
                    $centerBits = [BitConverter]::ToUInt32([BitConverter]::GetBytes($centerFloat), 0)
                    $actualBits = [Convert]::ToUInt32($Matches[3], 16)
                    $actualGradient = [single][double]::Parse($Matches[4], [cultureinfo]::InvariantCulture)
                    $gradientBits = [BitConverter]::ToUInt32([BitConverter]::GetBytes($actualGradient), 0)
                    if ([int]$Matches[1] -ne $group -or [int]$Matches[2] -ne $index -or
                        $actualBits -ne ($centerBits + $index - 64) -or $gradientBits -ne $actualBits) {
                        throw "$($case.Name): incorrect adjacent float at point $i for mip $low"
                    }
                }
                for ($group = 0; $group -lt 2; ++$group) {
                    if ($ulpGroups[$group] -notmatch '\bgroup=(\d+) transitions=(\d+) large=(\d+) decreases=(\d+) max_step=([0-9.]+)\b' -or
                        [int]$Matches[1] -ne $group -or [long]$Matches[2] -gt 128 -or
                        [long]$Matches[3] -gt [long]$Matches[2] -or [long]$Matches[4] -gt [long]$Matches[2]) {
                        throw "$($case.Name): invalid ULP group $group for mip $low"
                    }
                    Write-Output "MIP_ULP_GROUP $($ulpGroups[$group])"
                }
                Write-Output "MIP_ULP_RESULT $($ulp[0])"
            }
            foreach ($lod in @('1.25000', '1.37500', '1.50000', '1.62500', '1.75000')) {
                $lodPattern = [regex]::Escape($lod)
                $point = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_basis_point lod=$lodPattern\b" })
                if ($point.Count -ne 1 -or $point[0] -notmatch '\blinear_high=([0-9.]+) aniso_low=([0-9.]+) aniso_high=([0-9.]+) other_mips=([0-9.]+) grad_high=([0-9.]+)\b' -or
                    [math]::Abs([double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) - ([double]::Parse($lod, [cultureinfo]::InvariantCulture) - 1)) -gt 0.002 -or
                    [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) + [double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - 1) -gt 0.002 -or
                    [double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) -gt 0.002) {
                    throw "$($case.Name): invalid mip basis point $lod"
                }
                Write-Output "MIP_BASIS_POINT $($point[0])"
            }
            foreach ($spatialCase in @('center', 'subtexel')) {
                $expectedX = if ($spatialCase -eq 'subtexel') { 0.25 } else { 0.0 }
                $expectedY = if ($spatialCase -eq 'subtexel') { 0.375 } else { 0.0 }
                $spatial = @($trace | Where-Object { $_ -match "\bframe=120 event=spatial_sampling_result status=pass case=$spatialCase\b" })
                if ($spatial.Count -ne 1 -or $spatial[0] -notmatch '\bprobes=961 kernels=6 source_bad=0 nonfinite=0 out_of_range=0 linear_bad=0 moments_ok=1 direction_ok=1 x_vs_y=([0-9.]+) positive_vs_negative=([0-9.]+)\b' -or
                    [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -le 0.2 -or
                    [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) -le 0.2) {
                    throw "$($case.Name): spatial sampling test failed for $spatialCase"
                }
                foreach ($kernel in @('linear', 'x4', 'x8', 'y8', 'diagonal_positive', 'diagonal_negative')) {
                    $entry = @($trace | Where-Object { $_ -match "\bframe=120 event=spatial_sampling_kernel case=$spatialCase name=$kernel\b" })
                    if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bsum=([-0-9.]+) mean_x=([-0-9.]+) mean_y=([-0-9.]+) var_x=([-0-9.]+) var_y=([-0-9.]+) cov_xy=([-0-9.]+) edge=([0-9.]+)\b' -or
                        [math]::Abs([double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) - 1.0) -gt 0.02 -or
                        [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - $expectedX) -gt 0.1 -or
                        [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - $expectedY) -gt 0.1 -or
                        [double]::Parse($Matches[7], [cultureinfo]::InvariantCulture) -gt 0.001) {
                        throw "$($case.Name): invalid $spatialCase spatial kernel $kernel"
                    }
                    Write-Output "SPATIAL_KERNEL $($entry[0])"
                }
                Write-Output "SPATIAL_RESULT $($spatial[0])"
                $pattern = @($trace | Where-Object { $_ -match "\bframe=120 event=spatial_pattern_result status=pass case=$spatialCase\b" })
                if ($pattern.Count -ne 1 -or $pattern[0] -notmatch '\btiles=961 samples=5766 source_bad=0 nonfinite=0 mismatches=0 max_error=([0-9.]+) tolerance=0\.002000 wrong_axis_rejected=(\d+) point_rejected=(\d+)\b' -or
                    [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [long]$Matches[2] -lt 100 -or [long]$Matches[3] -lt 100) {
                    throw "$($case.Name): spatial pattern reconstruction failed for $spatialCase"
                }
                Write-Output "SPATIAL_PATTERN $($pattern[0])"
            }
            foreach ($direction in @('horizontal', 'vertical', 'diagonal')) {
                $kernel = @($trace | Where-Object { $_ -match "\bframe=120 event=multimip_kernel name=$direction\b" })
                if ($kernel.Count -ne 1 -or $kernel[0] -notmatch '\bmip0=([0-9.]+) mip1=([0-9.]+) edge0=([0-9.]+) edge1=([0-9.]+)\b') {
                    throw "$($case.Name): missing multimip kernel $direction"
                }
                $mip0 = [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture)
                $mip1 = [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture)
                if ($mip0 -le 0.05 -or $mip1 -le 0.05 -or [math]::Abs($mip0 + $mip1 - 1) -ge 0.02 -or
                    [double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) -ge 0.001 -or
                    [double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) -ge 0.001) {
                    throw "$($case.Name): invalid multimip kernel $direction"
                }
                Write-Output "MULTIMIP_KERNEL $($kernel[0])"
            }
            $multimip = @($trace | Where-Object { $_ -match '\bframe=120 event=multimip_result\b' })
            if ($multimip.Count -ne 1 -or $multimip[0] -notmatch '\bstatus=pass tiles=961 samples=5766 source_bad=0 nonfinite=0 invalid=0 kernel_ok=1 mismatches=0 max_error=([0-9.]+) tolerance=0\.002000 wrong_axis=(\d+) missing_mip0=(\d+) missing_mip1=(\d+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                [long]$Matches[2] -lt 100 -or [long]$Matches[3] -lt 100 -or [long]$Matches[4] -lt 100) {
                throw "$($case.Name): multimip reconstruction failed"
            }
            Write-Output "MULTIMIP_RESULT $($multimip[0])"
        }
        if ($ScenePhaseSweepOnly) {
            $sweepScenes = @($trace | Where-Object { $_ -match '\bevent=scene_jitter_result\b' })
            $sweepPixels = @($trace | Where-Object { $_ -match '\bevent=scene_subpixel\b' })
            if ($sweepScenes.Count -ne 64 -or $sweepPixels.Count -ne 64) {
                throw "$($case.Name): expected 64 scene and subpixel comparisons"
            }
            $stableTotal=0L; $mismatchTotal=0L; $boundaryTotal=0L; $boundaryMismatchTotal=0L
            $signXTotal=0L; $doubleXTotal=0L; $signYTotal=0L; $doubleYTotal=0L
            foreach ($sceneFrame in 120..183) {
                $sceneLine = @($sweepScenes | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_jitter_result\b" })
                if ($sceneLine.Count -ne 1 -or $sceneLine[0] -notmatch '\bstatus=pass render=(\d+)x(\d+) ngx=([-0-9.]+),([-0-9.]+) pixels=(\d+) geometry=(\d+) same_mismatch=(\d+) primary_changed=0 opposite_changed=(\d+) edges=(\d+) edges_changed=(\d+) x_match=(\d+) x_wrong=(\d+) x_double=(\d+) y_match=(\d+) y_wrong=(\d+) y_double=(\d+) tolerance=2\b') {
                    throw "$($case.Name): invalid scene frame $sceneFrame"
                }
                $width=[long]$Matches[1]; $height=[long]$Matches[2]; $jx=$Matches[3]; $jy=$Matches[4]
                $pixels=[long]$Matches[5]; $geometry=[long]$Matches[6]; $same=[long]$Matches[7]
                $changed=[long]$Matches[8]; $edges=[long]$Matches[9]; $edgesChanged=[long]$Matches[10]
                $xMatch=[long]$Matches[11]; $xWrong=[long]$Matches[12]; $xDouble=[long]$Matches[13]
                $yMatch=[long]$Matches[14]; $yWrong=[long]$Matches[15]; $yDouble=[long]$Matches[16]
                if ($pixels -ne ($width - 4) * ($height - 4) -or $geometry -lt 1024 -or $same * 1000 -gt $pixels -or
                    $changed -lt 100 -or $edges -lt 100 -or $edgesChanged -lt 100 -or
                    $xMatch * 100 -lt $pixels * 95 -or $yMatch * 100 -lt $pixels * 95 -or
                    ($xMatch - $xWrong) * 100 -le $pixels -or ($yMatch - $yWrong) * 100 -le $pixels -or
                    ($xMatch - $xDouble) * 100 -le $pixels -or ($yMatch - $yDouble) * 100 -le $pixels) {
                    throw "$($case.Name): invalid scene thresholds for frame $sceneFrame"
                }
                $phase = (($sceneFrame - 1) % 64) + 1
                $expected = @(2, 3 | ForEach-Object {
                    $base = $_; $index = $phase; $factor = 1.0 / $base; $value = 0.0
                    while ($index -gt 0) {
                        $value += ($index % $base) * $factor
                        $index = [math]::Floor($index / $base); $factor /= $base
                    }
                    $value - 0.5
                })
                $offsetX=[double]::Parse($jx, [cultureinfo]::InvariantCulture)
                $offsetY=[double]::Parse($jy, [cultureinfo]::InvariantCulture)
                if ([math]::Abs($offsetX - $expected[0]) -gt 0.000002 -or
                    [math]::Abs($offsetY - $expected[1]) -gt 0.000002) {
                    throw "$($case.Name): wrong Halton phase $phase"
                }
                $jitterPattern = [regex]::Escape("$jx,$jy")
                if (@($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=jitter_projection status=pass samples=3 render=${width}x$height ngx=$jitterPattern\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=frame\b.*diagnostic_camera=0\b" }).Count -ne 1) {
                    throw "$($case.Name): frame $sceneFrame is not fixed-camera or does not match NGX"
                }
                $subpixelLine = @($sweepPixels | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_subpixel\b" })
                if ($subpixelLine.Count -ne 1 -or $subpixelLine[0] -notmatch '\bstatus=pass scale=8 materials=(\d+) alpha_mismatch=0 invalid_id=0 invalid_high_id=0 stable=(\d+) mismatch=(\d+) boundary=(\d+) boundary_mismatch=(\d+) sign_x=(\d+) double_x=(\d+) sign_y=(\d+) double_y=(\d+)\b') {
                    throw "$($case.Name): invalid subpixel frame $sceneFrame"
                }
                $visible=[long]$Matches[1]; $stable=[long]$Matches[2]; $mismatch=[long]$Matches[3]
                $boundary=[long]$Matches[4]; $boundaryMismatch=[long]$Matches[5]
                $signX=[long]$Matches[6]; $doubleX=[long]$Matches[7]; $signY=[long]$Matches[8]; $doubleY=[long]$Matches[9]
                if ($visible -lt 1 -or $stable -lt $width * $height / 2 -or $mismatch * 1000 -gt $stable -or
                    $boundary -lt 50 -or $boundaryMismatch * 100 -gt $boundary -or
                    ([math]::Abs($offsetX) -ge 0.125 -and ($signX -lt 50 -or $doubleX -lt 50)) -or
                    ([math]::Abs($offsetY) -ge 0.125 -and ($signY -lt 50 -or $doubleY -lt 50))) {
                    throw "$($case.Name): invalid subpixel thresholds for frame $sceneFrame"
                }
                $stableTotal += $stable; $mismatchTotal += $mismatch; $boundaryTotal += $boundary; $boundaryMismatchTotal += $boundaryMismatch
                $signXTotal += $signX; $doubleXTotal += $doubleX; $signYTotal += $signY; $doubleYTotal += $doubleY
            }
            Write-Output "SCENE_PHASE_SWEEP phases=64 stable=$stableTotal mismatches=$mismatchTotal boundary=$boundaryTotal boundary_mismatches=$boundaryMismatchTotal sign_x=$signXTotal double_x=$doubleXTotal sign_y=$signYTotal double_y=$doubleYTotal"
        }
        if ($GBufferJitterOnly) {
            $bindings = @($trace | Where-Object { $_ -match '\bevent=gbuffer_jitter_binding\b' })
            if ($bindings.Count -ne 4) { throw "$($case.Name): expected four G-buffer jitter bindings" }
            $raster = @($trace | Where-Object { $_ -match '\bevent=gbuffer_jitter_raster\b' })
            if ($raster.Count -ne 4) { throw "$($case.Name): expected four G-buffer shader raster results" }
            $quadrants = @{}
            foreach ($frame in 2..5) {
                $entry = @($bindings | Where-Object { $_ -match "\bframe=$frame event=gbuffer_jitter_binding\b" })
                if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bstatus=pass render=(\d+x\d+) ngx=([-0-9.]+),([-0-9.]+) matrix_max_error=0\.00000000 vs_b0=pass diffuse_rtv=pass vertex_shader=bound\b') {
                    throw "$($case.Name): invalid G-buffer jitter binding for frame $frame"
                }
                $render = $Matches[1]; $jx = $Matches[2]; $jy = $Matches[3]
                $jitterPattern = [regex]::Escape("$jx,$jy")
                if (@($trace | Where-Object { $_ -match "\bframe=$frame event=jitter_projection status=pass samples=3 render=$render ngx=$jitterPattern\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1) {
                    throw "$($case.Name): G-buffer jitter does not match NGX for frame $frame"
                }
                if (@($raster | Where-Object { $_ -match "\bframe=$frame event=gbuffer_jitter_raster status=pass render=$render ngx=$jitterPattern coverage=[01],[01],[01],[01] mismatches=0 cross_axis_mismatches=0 sign_rejected=2 double_scale_rejected=2 hr=0x00000000\b" }).Count -ne 1) {
                    throw "$($case.Name): G-buffer shader raster controls failed for frame $frame"
                }
                $xValue = [double]::Parse($jx, [Globalization.CultureInfo]::InvariantCulture)
                $yValue = [double]::Parse($jy, [Globalization.CultureInfo]::InvariantCulture)
                if ([Math]::Abs($xValue) -lt 0.03 -or [Math]::Abs($yValue) -lt 0.03) {
                    throw "$($case.Name): insufficient jitter to distinguish controls for frame $frame"
                }
                $quadrants["$($xValue -gt 0),$($yValue -gt 0)"] = $true
            }
            if ($quadrants.Count -ne 4) { throw "$($case.Name): expected all four jitter sign combinations" }
            Write-Output 'GBUFFER_JITTER bindings=4 matching_ngx=4 matrices_exact=4 shader_raster=4 sign_combinations=4 controls=16'
        }
        if ($JitterRasterOnly) {
            $raster = @($trace | Where-Object { $_ -match '\bevent=jitter_raster\b' })
            if ($raster.Count -ne 4) { throw "$($case.Name): expected four raster results, got $($raster.Count)" }
            $quadrants = @{}
            foreach ($frame in 2..5) {
                $entry = @($raster | Where-Object { $_ -match "\bframe=$frame event=jitter_raster\b" })
                if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bstatus=pass render=(\d+x\d+) ngx=([-0-9.]+),([-0-9.]+) coverage=([01],[01],[01],[01]) mismatches=0 cross_axis_mismatches=0 sign_rejected=2 double_scale_rejected=2 hr=0x00000000\b') {
                    throw "$($case.Name): invalid raster result for frame $frame"
                }
                $render = $Matches[1]; $jx = $Matches[2]; $jy = $Matches[3]; $coverage = $Matches[4]
                $jitterPattern = [regex]::Escape("$jx,$jy")
                if (@($trace | Where-Object { $_ -match "\bframe=$frame event=jitter_projection status=pass samples=3 render=$render ngx=$jitterPattern\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1) {
                    throw "$($case.Name): raster result for frame $frame does not match projection and successful DLSS evaluation"
                }
                $xValue = [double]::Parse($jx, [Globalization.CultureInfo]::InvariantCulture)
                $yValue = [double]::Parse($jy, [Globalization.CultureInfo]::InvariantCulture)
                if ([Math]::Abs($xValue) -lt 0.03 -or [Math]::Abs($yValue) -lt 0.03) {
                    throw "$($case.Name): insufficient jitter to distinguish controls for frame $frame"
                }
                $quadrants["$($xValue -gt 0),$($yValue -gt 0)"] = $true
                Write-Output "JITTER_RASTER frame=$frame render=$render jitter=$jx,$jy coverage=$coverage controls=4"
            }
            if ($quadrants.Count -ne 4) { throw "$($case.Name): raster cases do not cover all four sign combinations" }
            Write-Output 'JITTER_RASTER_SUMMARY frames=4 sign_combinations=4 pixels=16 gpu_negative_controls=16'
        }
        if ($case.Name -eq 'jitter-ldr') {
            if (-not @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags flags=0x[0-9A-Fa-f]+ hdr=0\b' }).Count -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=1\b' }).Count) {
                throw "$($case.Name): DLSS was not created in LDR mode"
            }
            foreach ($role in @('color', 'output')) {
                if (-not @($trace | Where-Object {
                    $_ -match "event=resource_contract path=dlss role=$role\b.*format=28\b.*status=pass"
                }).Count) { throw "$($case.Name): missing RGBA8_UNORM $role contract" }
            }
            if (-not @($trace | Where-Object { $_ -match 'event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count) {
                throw "$($case.Name): no successful DLSS evaluation"
            }
            Write-Output 'DLSS_LDR hdr_flag=0 input=RGBA8_UNORM output=RGBA8_UNORM evaluation=success'
            if ($LdrOutputOnly) {
                if (-not @($trace | Where-Object { $_ -match 'event=ldr_color_selftest status=pass region=1,1,2,2 rgba=17,83,147,23 sentinel=4\b' }).Count) {
                    throw "$($case.Name): missing LDR color selftest"
                }
                Assert-ColorReadback $trace $case.Name 8
                Assert-OutputTests $trace $case.Name 'backbuffer_blit' $addon
                $begin = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_begin\b' })
                $results = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_result\b' })
                if ($begin.Count -ne 1 -or $results.Count -ne 1 -or
                    $begin[0] -notmatch '\bqpc=(\d+).*event=influence_begin source=([0-9A-Fa-f]+) target=([0-9A-Fa-f]+) pixels=(\d+) black_rgb=0\b') {
                    throw "$($case.Name): missing blit influence control"
                }
                $beginQpc = [long]$Matches[1]; $source = $Matches[2]; $target = $Matches[3]; $sourcePixels = [long]$Matches[4]
                if ($results[0] -notmatch "\bqpc=(\d+).*event=influence_result target=$target size=(\d+)x(\d+) pixels=(\d+) changed_rgb=(\d+) restore_mismatch=0 status=pass\b") {
                    throw "$($case.Name): invalid blit influence result"
                }
                $resultQpc = [long]$Matches[1]; $width = [long]$Matches[2]; $height = [long]$Matches[3]
                $pixels = [long]$Matches[4]; $changed = [long]$Matches[5]
                if ($resultQpc -le $beginQpc -or $pixels -ne $width * $height -or
                    $sourcePixels -ne $pixels -or $changed * 100 -lt $pixels) {
                    throw "$($case.Name): insufficient blit influence or incorrect event order"
                }
                $inputs = @($trace | Where-Object { $_ -match "\bframe=120 event=ngx_dx11_evaluate_inputs\b.*output=$source\b" })
                $evaluations = @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' })
                $bindings = @($trace | Where-Object { $_ -match "\bframe=120 event=output_test_consumer source=$source ps_t0=$source target=$target om_rtv0=$target status=pass\b" })
                $swapTarget = $target.TrimStart('0')
                if ($inputs.Count -ne 1 -or $evaluations.Count -ne 1 -or $bindings.Count -ne 1 -or
                    -not @($addon | Where-Object { $_ -match "event=back_buffer index=0 resource=0x0*$swapTarget\b" }).Count -or
                    $evaluations[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $beginQpc) {
                    throw "$($case.Name): blit influence not correlated with NGX and swapchain"
                }
                if ($inputs[0] -notmatch '\brender=(\d+)x(\d+) offset=(\d+),(\d+)\b') {
                    throw "$($case.Name): missing NGX render region"
                }
                $region = "$($Matches[3]),$($Matches[4]),$($Matches[1]),$($Matches[2])"
                foreach ($role in @('depth', 'motion')) {
                    if ($inputs[0] -notmatch "\b$role=([0-9A-Fa-f]+)\b") {
                        throw "$($case.Name): missing NGX $role input"
                    }
                    $resource = $Matches[1]
                    $samples = @($trace | Where-Object {
                        $_ -match "\bframe=120 event=readback label=$role resource=$resource region=$region samples=256 nonfinite=0\b"
                    })
                    if ($samples.Count -ne 1) { throw "$($case.Name): $role readback does not match the NGX input" }
                }
                Write-Output "BLIT_INFLUENCE pixels=$pixels changed_rgb=$changed restored=exact swapchain=matched"
                Write-Output 'TEMPORAL_INPUTS frame=120 depth=matched motion=matched finite_samples=256'
            }
        }
        if ($case.Name -in @('objects-dlss-camera', 'stencil-reset', 'history-dlss')) {
            $selftest = @($trace | Where-Object { $_ -match 'event=color_selftest status=pass region=1,1,2,2' })
            if ($selftest.Count -ne 1) {
                throw "$($case.Name): missing color selftest or DLSS color readback"
            }
            Assert-ColorReadback $trace $case.Name
            $exposureTest = @($trace | Where-Object { $_ -match 'event=exposure_selftest status=pass expected=0.5' })
            $exposures = @($trace | Where-Object { $_ -match 'event=exposure_readback label=dlss_exposure\b' })
            if ($exposureTest.Count -ne 1 -or $exposures.Count -lt 1) {
                throw "$($case.Name): missing exposure selftest or DLSS exposure readback"
            }
            foreach ($exposure in $exposures) {
                if ($exposure -notmatch '\bframe=(\d+) event=exposure_readback label=dlss_exposure resource=([0-9A-Fa-f]+) bits=0x[0-9A-Fa-f]+ value=\S+ finite=1\b') {
                    throw "$($case.Name): malformed or non-finite exposure readback: $exposure"
                }
                $frame = $Matches[1]; $resource = $Matches[2]
                $inputs = @($trace | Where-Object {
                    $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*exposure=$resource\b"
                })
                if ($inputs.Count -ne 1) {
                    throw "$($case.Name): exposure readback does not match the NGX input: $exposure"
                }
            }
            Write-Output "EXPOSURE_READBACK selftest=pass captures=$($exposures.Count) finite=1 input_identity=matched"
            if ($InfluenceOnly -or $CombinedOnly) {
                $begin = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_begin\b' })
                $results = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_result\b' })
                if ($begin.Count -ne 1 -or $results.Count -ne 1 -or
                    $begin[0] -notmatch '\bsource=([0-9A-Fa-f]+) target=([0-9A-Fa-f]+) pixels=(\d+) black_rgb=0\b') {
                    throw "$($case.Name): missing influence test control"
                }
                $source = $Matches[1]; $target = $Matches[2]; $sourcePixels = [long]$Matches[3]
                if ($results[0] -notmatch "\btarget=$target size=(\d+)x(\d+) pixels=(\d+) changed_rgb=(\d+) restore_mismatch=0 status=pass\b") {
                    throw "$($case.Name): invalid influence result"
                }
                $width = [long]$Matches[1]; $height = [long]$Matches[2]
                $pixels = [long]$Matches[3]; $changed = [long]$Matches[4]
                if ($pixels -ne $width * $height -or $sourcePixels -ne $pixels -or $changed * 100 -lt $pixels) {
                    throw "$($case.Name): insufficient changed pixels"
                }
                $inputs = @($trace | Where-Object { $_ -match "\bframe=120 event=ngx_dx11_evaluate_inputs\b.*output=$source\b" })
                $evaluations = @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' })
                if ($inputs.Count -ne 1 -or $evaluations.Count -ne 1) { throw "$($case.Name): NGX output not correlated" }
                Write-Output "TONEMAP_INFLUENCE pixels=$pixels changed_rgb=$changed restored=exact exposure_recomputed=0"
            }
            if ($OutputOnly -or $CombinedOnly) {
                Assert-OutputTests $trace $case.Name 'tone_mapping'
            }
            if ($CombinedOnly) {
                $depth24 = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_depth format=d24s8 views=dsv,srv depth=0.75 stencil=73 samples=256 status=pass\b' })
                $depth32 = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_depth format=d32 views=dsv,srv depth=0.125 samples=256 status=pass\b' })
                $depth16 = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_depth format=d16 views=dsv,srv depth=0.5 samples=256 status=pass\b' })
                $stencil = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_stencil depth=0.75 stencil=19 samples=256 status=pass\b' })
                $srgb = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_srgb\b.*status=pass\b' })
                $back = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_backbuffer\b' })
                if ($depth24.Count -ne 1 -or $depth32.Count -ne 1 -or $depth16.Count -ne 1 -or
                    $stencil.Count -ne 1 -or $srgb.Count -ne 1 -or $back.Count -ne 1 -or
                    $back[0] -notmatch '\bsource=([0-9A-Fa-f]+) ps_t0=\1 target=([0-9A-Fa-f]+) om_rtv0=\2 size=(\d+)x(\d+) pixels=(\d+) nonblack=(\d+) status=pass\b') {
                    throw "$($case.Name): combined depth or backbuffer test failed"
                }
                $source = $Matches[1]; $target = $Matches[2].TrimStart('0'); $width = [long]$Matches[3]; $height = [long]$Matches[4]
                $pixels = [long]$Matches[5]; $nonblack = [long]$Matches[6]
                if ($pixels -ne $width * $height -or $nonblack -eq 0) { throw "$($case.Name): invalid backbuffer content" }
                $influence = @($trace | Where-Object { $_ -match "\bframe=120 event=influence_result target=$source\b.*status=pass\b" })
                if ($influence.Count -ne 1 -or $influence[0] -notmatch '\bqpc=(\d+)\b') {
                    throw "$($case.Name): backbuffer source is not the influence-tested target"
                }
                $influenceQpc = [long]$Matches[1]
                if ($back[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -le $influenceQpc) {
                    throw "$($case.Name): backbuffer check did not follow tone-map influence test"
                }
                $swap = @($addon | Where-Object { $_ -match "event=back_buffer index=0 resource=0x0*$target\b" })
                if ($swap.Count -lt 1) { throw "$($case.Name): target was not observed as swapchain backbuffer" }
                Write-Output "COMBINED depth=d24s8,d32,d16 stencil_preserved=1 srgb=pass backbuffer_pixels=$pixels nonblack=$nonblack swapchain=matched"
            }
        }
        if ($case.Name -eq 'late-addon-resource') {
            $created = @($trace | Where-Object { $_ -match 'event=late_addon_texture_created resource=([0-9A-Fa-f]+)' })
            $registered = @($trace | Where-Object { $_ -match 'event=late_addon_registered resource=' })
            $bound = @($trace | Where-Object { $_ -match 'event=late_addon_bound resource=' })
            if ($created.Count -ne 1 -or $registered.Count -ne 1 -or $bound.Count -ne 1 -or
                $created[0] -notmatch '\bqpc=(\d+).*resource=([0-9A-Fa-f]+)') {
                throw "$($case.Name): missing late registration markers"
            }
            $creationQpc = [long]$Matches[1]; $resource = $Matches[2].TrimStart('0')
            if ($registered[0] -notmatch "\bqpc=(\d+).*resource=0*$resource\b" -or [long]$Matches[1] -le $creationQpc) {
                throw "$($case.Name): registration did not follow resource creation"
            }
            $registrationQpc = [long]$Matches[1]
            if ($bound[0] -notmatch "\bqpc=(\d+).*resource=0*$resource\b" -or [long]$Matches[1] -le $registrationQpc) {
                throw "$($case.Name): binding did not follow registration"
            }
            $lateLogs = @(Get-ChildItem -LiteralPath $lateDirectory -Filter 'OptiScaler-ReShade_*.log')
            if ($lateLogs.Count -ne 1) { throw "$($case.Name): expected one late add-on log, got $($lateLogs.Count)" }
            $lateLog = Get-Content -LiteralPath $lateLogs[0].FullName
            if (@($lateLog | Where-Object { $_ -match "event=resource_lifetime action=create\b.*resource=0x0*$resource\b" }).Count -ne 0 -or
                @($lateLog | Where-Object { $_ -match "event=resource_lifetime action=observe\b.*resource=0x0*$resource\b.*generation=0 status=unknown\b" }).Count -ne 1 -or
                @($lateLog | Where-Object { $_ -match 'event=addon_registered\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=late_addon_result status=complete\b' }).Count -ne 1 -or
                @($lateLog | Where-Object { $_ -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count -ne 1) {
                throw "$($case.Name): pre-registration resource was not observed as unknown with clean logging"
            }
            if (@($addon | Where-Object { $_ -match "event=resource_lifetime action=create\b.*resource=0x0*$resource\b generation=[1-9]\d*\b" }).Count -ne 1) {
                throw "$($case.Name): primary add-on did not observe pre-registration resource creation"
            }
            $controlCreated = @($trace | Where-Object { $_ -match 'event=late_addon_control_created resource=' })
            if ($controlCreated.Count -ne 1 -or $controlCreated[0] -notmatch '\bqpc=(\d+).*resource=([0-9A-Fa-f]+)' -or
                [long]$Matches[1] -le $registrationQpc) {
                throw "$($case.Name): missing post-registration control"
            }
            $control = $Matches[2].TrimStart('0')
            $controlCreate = @($lateLog | Where-Object { $_ -match "event=resource_lifetime action=create\b.*resource=0x0*$control\b" })
            if ($controlCreate.Count -ne 1 -or $controlCreate[0] -notmatch '\bgeneration=([1-9]\d*)\b') {
                throw "$($case.Name): control creation generation missing"
            }
            $generation = $Matches[1]
            if (@($lateLog | Where-Object { $_ -match "event=resource_lifetime action=observe\b.*resource=0x0*$control\b generation=$generation status=live\b" }).Count -ne 1) {
                throw "$($case.Name): post-registration control was not observed live"
            }
            Write-Output 'LATE_ADDON pre_registration=unknown post_registration=live'
        }
        if ($case.Name -eq 'multi-swapchain') {
            $created = @($trace | Where-Object { $_ -match 'event=multiswap_created index=[01] chain=' })
            if ($created.Count -ne 2 -or
                @($trace | Where-Object { $_ -match 'event=multiswap_result status=pass chains=2 first=96x64 second=64x64' }).Count -ne 1 -or
                @($addon | Where-Object { $_ -match 'event=(resource_lifetime_error|swapchain_buffer_epoch_error)\b' }).Count) {
                throw "$($case.Name): multi-swapchain self-test failed"
            }
            $initChains = @($addon | Where-Object { $_ -match 'event=init_swapchain swapchain=.*resize=0\b' })
            if ($initChains.Count -lt 3) {
                throw "$($case.Name): ReShade did not observe the primary and both test swapchains"
            }
            $ids = @()
            foreach ($index in 0..1) {
                $marker = @($created | Where-Object { $_ -match "event=multiswap_created index=$index\b" })
                if ($marker.Count -ne 1 -or $marker[0] -notmatch '\bhwnd=([0-9A-Fa-f]+)') {
                    throw "$($case.Name): missing window for swapchain $index"
                }
                $hwnd = $Matches[1]
                $init = @($initChains | Where-Object { $_ -match "\bhwnd=$hwnd\b" })
                if ($init.Count -ne 1 -or $init[0] -notmatch '\bswapchain=([0-9A-Fa-f]+)') {
                    throw "$($case.Name): cannot correlate swapchain $index to ReShade"
                }
                $ids += $Matches[1]
            }
            if ($ids[0] -eq $ids[1]) { throw "$($case.Name): ReShade swapchain identifiers overlap" }
            $epochRecords = @{}
            foreach ($index in 0..1) {
                $id = $ids[$index]
                $starts = @($addon | Where-Object { $_ -match "event=swapchain_buffer_epoch action=begin swapchain=$id\b" })
                $ends = @($addon | Where-Object { $_ -match "event=swapchain_buffer_epoch action=end swapchain=$id\b" })
                $expected = if ($index -eq 0) { 2 } else { 1 }
                if ($starts.Count -ne $expected -or $ends.Count -ne $expected -or
                    @($addon | Where-Object { $_ -match "event=destroy_swapchain swapchain=$id resize=0\b" }).Count -ne 1) {
                    throw "$($case.Name): incomplete epoch lifecycle for test swapchain $index"
                }
                if ($index -eq 0 -and
                    (@($starts | Where-Object { $_ -match '\bresize=0\b.*\bsize=64x64\b' }).Count -ne 1 -or
                     @($starts | Where-Object { $_ -match '\bresize=1\b.*\bsize=96x64\b' }).Count -ne 1 -or
                     @($ends | Where-Object { $_ -match '\bresize=1\b' }).Count -ne 1)) {
                    throw "$($case.Name): first swapchain resize epochs incorrect"
                }
                if ($index -eq 1 -and ($starts[0] -notmatch '\bsize=64x64\b' -or
                    @($ends | Where-Object { $_ -match '\bresize=1\b' }).Count -ne 0)) {
                    throw "$($case.Name): second swapchain unexpectedly resized"
                }
                foreach ($line in $starts) {
                    if ($line -notmatch '\bepoch=(\d+)\b.*\bqpc_valid=1 qpc=(\d+)\b') {
                        throw "$($case.Name): missing epoch ID or QPC"
                    }
                    $epochId = $Matches[1]; $startQpc = [long]$Matches[2]
                    $matchingEnd = @($ends | Where-Object { $_ -match "\bepoch=$epochId\b" })
                    if ($matchingEnd.Count -ne 1 -or
                        $matchingEnd[0] -notmatch '\bqpc_valid=1 qpc=(\d+)\b') {
                        throw "$($case.Name): missing end for epoch $epochId"
                    }
                    $endQpc = [long]$Matches[1]
                    if ($startQpc -le 0 -or $endQpc -lt $startQpc) {
                        throw "$($case.Name): invalid epoch timing $epochId"
                    }
                    $epochRecords[$epochId] = @{ Index = $index; Begin = $startQpc; End = $endQpc; Line = $line }
                }
            }
            $before = @($epochRecords.Values | Where-Object { $_.Index -eq 0 -and $_.Line -match '\bsize=64x64\b' })
            $after = @($epochRecords.Values | Where-Object { $_.Index -eq 0 -and $_.Line -match '\bsize=96x64\b' })
            $other = @($epochRecords.Values | Where-Object { $_.Index -eq 1 })
            if ($before.Count -ne 1 -or $after.Count -ne 1 -or $other.Count -ne 1 -or
                $other[0].Begin -ge $before[0].End -or $other[0].End -le $after[0].Begin -or
                $before[0].End -gt $after[0].Begin) {
                throw "$($case.Name): second swapchain did not span the first swapchain resize"
            }
            Write-Output "MULTISWAP created=2 reshade_init_callbacks=$($initChains.Count)"
        }
        if ($case.Name -in @('gpu-pipeline', 'gpu-pipeline-dlss')) {
            $submissions = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_submit\b' })
            $completions = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_complete\b' })
            $results = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_result submitted=8 completed=8 max_outstanding=(\d+)' })
            if ($submissions.Count -ne 8 -or $completions.Count -ne 8 -or $results.Count -ne 1 -or
                $results[0] -notmatch 'max_outstanding=(\d+)' -or [int]$Matches[1] -lt 3) {
                throw "$($case.Name): incomplete multi-frame GPU query experiment"
            }
            for ($i = 0; $i -lt 8; ++$i) {
                $expectedFrame = 120 + $i
                if ($submissions[$i] -notmatch "\bsubmitted_frame=$expectedFrame\b" -or
                    $completions[$i] -notmatch "\bsubmitted_frame=$expectedFrame observed_frame=(\d+)\b" -or
                    [long]$Matches[1] -lt $expectedFrame) {
                    throw "$($case.Name): invalid query ordering for frame $expectedFrame"
                }
            }
            $immediate = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_immediate submitted_frame=\d+ status=(not_ready|complete)\b' })
            $summary = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_immediate_summary not_ready=(\d+) complete=(\d+) unretired_before_first_drain=(\d+)' })
            if ($immediate.Count -ne 8 -or $summary.Count -ne 1 -or
                $summary[0] -notmatch 'not_ready=(\d+) complete=(\d+) unretired_before_first_drain=(\d+)' -or
                ([int]$Matches[1] + [int]$Matches[2]) -ne 8 -or [int]$Matches[3] -ne 2) {
                throw "$($case.Name): invalid immediate GPU query observations"
            }
            $notReadyCount = [int]$Matches[1]; $completeCount = [int]$Matches[2]
            if (@($immediate | Where-Object { $_ -match '\bstatus=not_ready\b' }).Count -ne $notReadyCount -or
                @($immediate | Where-Object { $_ -match '\bstatus=complete\b' }).Count -ne $completeCount) {
                throw "$($case.Name): GPU query summary does not match individual observations"
            }
            foreach ($frame in 120..127) {
                if (@($immediate | Where-Object { $_ -match "submitted_frame=$frame\b" }).Count -ne 1) {
                    throw "$($case.Name): missing immediate observation for frame $frame"
                }
            }
            if ($case.Name -eq 'gpu-pipeline-dlss') {
                if (-not @($addon | Where-Object { $_ -match 'event=resource_lifetime_capture mode=enabled' }).Count -or
                    @($addon | Where-Object { $_ -match 'event=resource_lifetime_error\b' }).Count -or
                    -not @($addon | Where-Object { $_ -match 'event=resource_lifetime_device_end\b.*\bremaining=0\b' }).Count) {
                    throw "$($case.Name): resource lifetime tracking incomplete"
                }
                $generations = @{}
                foreach ($line in $addon) {
                    if ($line -match 'event=resource_lifetime action=(create|destroy) sequence=\d+ device=([0-9A-Fa-f]+) resource=0x([0-9A-Fa-f]+) generation=(\d+) qpc_valid=1 qpc=(\d+)\b') {
                        $action = $Matches[1]; $resource = $Matches[3].TrimStart('0').ToUpperInvariant()
                        $generation = $Matches[4]; $qpc = [long]$Matches[5]
                        if ($action -eq 'create') {
                            if ($generations.ContainsKey($generation)) { throw "$($case.Name): duplicate lifetime generation" }
                            $generations[$generation] = @{ Resource = $resource; Created = $qpc; Destroyed = $null }
                        } else {
                            if (-not $generations.ContainsKey($generation) -or $generations[$generation].Resource -ne $resource -or
                                $null -ne $generations[$generation].Destroyed -or $qpc -lt $generations[$generation].Created) {
                                throw "$($case.Name): unmatched lifetime destruction"
                            }
                            $generations[$generation].Destroyed = $qpc
                        }
                    }
                }
                for ($i = 0; $i -lt 8; ++$i) {
                    $frame = 120 + $i
                    if ($submissions[$i] -notmatch '\bqpc=(\d+).*path=dlss output=([0-9A-Fa-f]+)\b') {
                        throw "$($case.Name): malformed DLSS submission"
                    }
                    $submitQpc = [long]$Matches[1]; $resource = $Matches[2]; $normalized = $resource.TrimStart('0').ToUpperInvariant()
                    if (-not $normalized -or $completions[$i] -notmatch "\bqpc=(\d+).*path=dlss output=$resource\b") {
                        throw "$($case.Name): completion resource does not match submission"
                    }
                    $completeQpc = [long]$Matches[1]
                    $inputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*output=$resource\b" })
                    $evaluations = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($inputs.Count -ne 1 -or $evaluations.Count -ne 1 -or
                        $evaluations[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $submitQpc -or
                        $completeQpc -le $submitQpc) {
                        throw "$($case.Name): NGX result and GPU query not ordered for frame $frame"
                    }
                    $live = @($generations.Values | Where-Object {
                        $_.Resource -eq $normalized -and $_.Created -le $submitQpc -and
                            $null -ne $_.Destroyed -and $_.Destroyed -gt $completeQpc
                    })
                    if ($live.Count -ne 1) {
                        throw "$($case.Name): output has $($live.Count) observed live generations through completion at frame $frame"
                    }
                }
                Write-Output 'DLSS_GPU_LIFETIME frames=8 evaluation=success outputs=live_through_completion scope=immediate_context'
            }
            Write-Output "GPU_IMMEDIATE $($summary[0])"
            Write-Output "GPU_PIPELINE submitted=8 completed=8 minimum_outstanding=3"
        }
        $evaluations = @($trace | Where-Object { $_ -match '\bevent=(taa_inputs|ngx_dx11_evaluate_inputs)\b' })
        $sampledFrames = @($trace | Where-Object { $_ -match '\bevent=frame mode=' })
        $frameTimings = @($trace | Where-Object { $_ -match '\bevent=frame_timing frame_start_interval_ns=\d+ animation_delta_seconds=' })
        if ($sampledFrames.Count -eq 0 -or $frameTimings.Count -ne $sampledFrames.Count) {
            throw "$($case.Name): missing sampled frame timing"
        }
        if ($evaluations.Count -gt 0) {
            if (@($trace | Where-Object { $_ -match 'event=resource_contract_selftest status=pass cases=5\b' }).Count -ne 1) {
                throw "$($case.Name): resource contract self-test missing or failed"
            }
            $contracts = @{}
            foreach ($line in $trace) {
                if ($line -match '\bframe=(\d+) event=resource_contract path=(taa|dlss) role=(\w+)\b.*\bstatus=(pass|absent_optional)\b') {
                    $key = "$($Matches[1]):$($Matches[2]):$($Matches[3])"
                    if ($contracts.ContainsKey($key)) { throw "$($case.Name): duplicate resource contract $key" }
                    $contracts[$key] = $Matches[4]
                }
            }
            foreach ($line in $evaluations) {
                if ($line -notmatch '\bframe=(\d+) event=(taa_inputs|ngx_dx11_evaluate_inputs)\b') {
                    throw "$($case.Name): invalid evaluation line"
                }
                $frame = $Matches[1]
                $path = if ($Matches[2] -eq 'taa_inputs') { 'taa' } else { 'dlss' }
                $roles = if ($path -eq 'taa') { @('color', 'depth', 'motion', 'output', 'feedback1', 'feedback2') } else { @('color', 'depth', 'motion', 'output', 'exposure') }
                foreach ($role in $roles) {
                    $key = "${frame}:${path}:${role}"
                    if (-not $contracts.ContainsKey($key) -or
                        ($contracts[$key] -ne 'pass' -and -not ($role -eq 'exposure' -and $contracts[$key] -eq 'absent_optional'))) {
                        throw "$($case.Name): missing valid resource contract $key"
                    }
                }
            }
        }
        if ($case.Name -eq 'identity-selftest') {
            $identityResults = @($trace | Where-Object { $_ -match '\bframe=120 event=identity_selftest\b' })
            if ($identityResults.Count -ne 1 -or
                $identityResults[0] -notmatch '\bstatus=pass cases=14 pixels=106496 mismatches=0 hr=0x00000000\b') {
                throw "$($case.Name): identity self-test missing or failed: $identityResults"
            }
        }
        if ($case.Readback -and -not @($trace | Where-Object { $_ -match 'event=readback_selftest status=pass' }).Count) {
            throw "$($case.Name): GPU readback self-test missing or failed"
        }
        $checks = @($trace | Where-Object { $_ -match 'event=motion_reprojection_check scope=' })
        if ($case.Name -eq 'static-temporal' -and
            ($checks.Count -lt 3 -or @($checks | Where-Object { $_ -notmatch 'compared=256' -or $_ -notmatch '\bmismatches=0\b' }).Count)) {
            throw "$($case.Name): static reprojection validation failed"
        }
        if ($case.Name -eq 'camera-temporal' -or ($case.Name -eq 'history-taa' -and $case.Readback) -or $LdrOutputOnly) {
            if ($checks.Count -lt 3 -or @($checks | Where-Object {
                $_ -notmatch 'compared=256' -or $_ -notmatch '\bmismatches=0\b' -or
                $_ -notmatch '\bmax_expected=([0-9.eE+-]+)' -or
                [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) -le 0.02
            }).Count) {
                throw "$($case.Name): camera-motion reprojection validation failed"
            }
            $controls = @($trace | Where-Object { $_ -match 'event=motion_convention_controls\b' })
            if ($controls.Count -lt 3) { throw "$($case.Name): missing motion convention controls" }
            foreach ($line in $controls) {
                if ($line -notmatch '\binformative=(\d+) reversed_rejected=(\d+) normalized_rejected=(\d+)' -or
                    [int]$Matches[1] -lt 20 -or [int]$Matches[2] -lt 20 -or [int]$Matches[3] -lt 20) {
                    throw "$($case.Name): insufficient evidence against reversed or normalized motion: $line"
                }
            }
        }
        if ($case.Name -like 'objects-*') {
            $models = @($trace | Where-Object { $_ -match 'event=object_motion_models' })
            foreach ($index in @(0, 1)) {
                if (-not @($models | Where-Object { $_ -match "matches$index=[1-9]\d*\b" }).Count) {
                    throw "$($case.Name): no distinguishable matches for object model $index"
                }
                if ($case.Name -ne 'objects-baseline') {
                    $ids = @($trace | Where-Object { $_ -match '\bframe=120 event=object_id_motion_check\b' })
                    if ($ids.Count -ne 1 -or $ids[0] -notmatch 'compared0=[1-9]\d* matches0=[1-9]\d* mismatches0=0' -or
                        $ids[0] -notmatch 'compared1=[1-9]\d* matches1=[1-9]\d* mismatches1=0' -or
                        $ids[0] -notmatch 'distinct0=[1-9]\d*' -or $ids[0] -notmatch 'distinct1=[1-9]\d*' -or
                        $ids[0] -notmatch 'id_without_motion_stencil=0') {
                        throw "$($case.Name): object ID comparison failed at frame 120"
                    }
                    $depthSamples = @($trace | Where-Object { $_ -match '\bframe=120 event=readback label=depth\b' })
                    if ($depthSamples.Count -ne 1 -or
                        $depthSamples[0] -notmatch 'id0_pixels=[1-9]\d* id1_pixels=[1-9]\d* ambiguous_pixels=0\b') {
                        throw "$($case.Name): missing IDs or ambiguous stencil over full render region"
                    }
                }
            }
            if ($case.Name -eq 'objects-baseline' -or $case.Name -eq 'objects-temporal') {
                foreach ($label in @('motion', 'depth')) {
                    $samples = @($trace | Where-Object { $_ -match "\bframe=120 event=readback label=$label\b" })
                    if ($samples.Count -ne 1 -or $samples[0] -notmatch 'full_hash=([0-9A-F]{16})\b') {
                        throw "$($case.Name): missing frame 120 $label sample hash"
                    }
                    $hash = $Matches[1]
                    if ($case.Name -eq 'objects-baseline') { $baselineHashes[$label] = $hash }
                    elseif ($hash -ne $baselineHashes[$label]) {
                        throw "$($case.Name): frame 120 $label samples changed with object ID pass"
                    }
                }
            }
        }
        if ($case.Name -eq 'coplanar-overlap') {
            $depthSamples = @($trace | Where-Object { $_ -match '\bframe=120 event=readback label=depth\b' })
            if ($depthSamples.Count -ne 1 -or $depthSamples[0] -notmatch '\bambiguous_pixels=[1-9]\d*\b') {
                throw "$($case.Name): expected full-region overlap was not detected"
            }
            $ids = @($trace | Where-Object { $_ -match '\bframe=120 event=object_id_motion_check\b' })
            if ($ids.Count -ne 1 -or $ids[0] -notmatch '\bambiguous=[1-9]\d*\b') {
                throw "$($case.Name): expected sampled overlap was not rejected as ambiguous"
            }
            if (-not $OverlapOnly) {
                foreach ($label in @('motion', 'depth')) {
                    $samples = @($trace | Where-Object { $_ -match "\bframe=120 event=readback label=$label\b" })
                    if ($samples.Count -ne 1 -or $samples[0] -notmatch 'full_hash=([0-9A-F]{16})\b' -or
                        $Matches[1] -ne $baselineHashes[$label]) {
                        throw "$($case.Name): full-region $label hash differs from baseline"
                    }
                }
            }
        }
        if ($case.Name -eq 'stencil-reset') {
            if ($checks.Count -lt 3 -or @($checks | Where-Object {
                $_ -notmatch 'compared=256 stencil_set=0 stencil_unset=256' -or $_ -notmatch '\bmismatches=0\b'
            }).Count) { throw "$($case.Name): stencil-unset reprojection validation failed" }
            foreach ($frame in @(120, 121, 240, 241)) {
                $reset = if ($frame -eq 120 -or $frame -eq 240) { 1 } else { 0 }
                $previous = 1 - $reset
                if (-not @($trace | Where-Object { $_ -match "frame=$frame event=frame .*previous_valid=$previous .*diagnostic_reset=$reset\b" }).Count -or
                    -not @($trace | Where-Object { $_ -match "frame=$frame event=ngx_dx11_evaluate_inputs .*reset=$reset\b" }).Count) {
                    throw "$($case.Name): missing expected reset or recovery at frame $frame"
                }
            }
            if (-not @($trace | Where-Object { $_ -match 'frame=240 event=frame .*diagnostic_cut=1' }).Count) {
                throw "$($case.Name): camera-cut evidence missing"
            }
        }
        $ngx = @($trace | Where-Object { $_ -match 'event=ngx_dx11_evaluate_result' })
        if (@($ngx | Where-Object { $_ -notmatch 'result=0x00000001' }).Count) {
            throw "$($case.Name): sampled NGX evaluation failed"
        }
        $taa = @($trace | Where-Object { $_ -match 'event=taa_bindings' })
        if (@($taa | Where-Object { $_ -notmatch 'identity_valid=1' }).Count) {
            throw "$($case.Name): invalid TAA bindings"
        }
        if ($case.Name -in @('history-taa', 'history-dlss')) {
            $mode = if ($case.Name -eq 'history-taa') { 'TemporalAA' } else { 'DLSS' }
            $bindingsByFrame = @{}
            if ($mode -eq 'TemporalAA') {
                foreach ($line in $taa) {
                    if ($line -notmatch '\bframe=(\d+) event=taa_bindings\b.*cs_t2_feedback_input=([0-9A-Fa-f]+) cs_u1_feedback_output=([0-9A-Fa-f]+) feedback1=([0-9A-Fa-f]+) feedback2=([0-9A-Fa-f]+) identity_valid=1\b') {
                        throw "$($case.Name): malformed history bindings: $line"
                    }
                    $frameId = [int]$Matches[1]
                    if ($bindingsByFrame.ContainsKey($frameId)) { throw "$($case.Name): duplicate history binding for frame $frameId" }
                    $bindingsByFrame[$frameId] = @{ Input = $Matches[2]; Output = $Matches[3]; First = $Matches[4]; Second = $Matches[5] }
                }
            }
            foreach ($frameId in @(120, 121, 240, 241)) {
                $reset = if ($frameId -eq 120 -or $frameId -eq 240) { 1 } else { 0 }
                $valid = 1 - $reset
                $cut = if ($frameId -eq 240) { 1 } else { 0 }
                $recovery = 1 - $reset
                $frames = @($trace | Where-Object {
                    $_ -match "\bframe=$frameId event=frame mode=$mode\b.*previous_valid=$valid\b.*diagnostic_reset=$reset diagnostic_cut=$cut diagnostic_recovery=$recovery\b"
                })
                if ($frames.Count -ne 1) { throw "$($case.Name): missing history state at frame $frameId" }
                if ($mode -eq 'TemporalAA') {
                    $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_inputs\b.*feedback_valid=$valid\b" })
                    if ($inputs.Count -ne 1 -or -not $bindingsByFrame.ContainsKey($frameId)) {
                        throw "$($case.Name): missing TAA history validity or bindings at frame $frameId"
                    }
                } else {
                    $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_inputs\b.*reset=$reset\b" })
                    $results = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($inputs.Count -ne 1 -or $results.Count -ne 1) {
                        throw "$($case.Name): missing DLSS reset or successful evaluation at frame $frameId"
                    }
                }
            }
            if ($mode -eq 'TemporalAA') {
                if ($HistoryOnly -and @($trace | Where-Object { $_ -match 'event=taa_history_selftest status=pass format=rgba16_snorm region=1,1,2,2\b' }).Count -ne 1) {
                    throw "$($case.Name): missing SNORM readback selftest"
                }
                $pairs = 0
                foreach ($frameId in ($bindingsByFrame.Keys | Sort-Object)) {
                    if (-not $bindingsByFrame.ContainsKey($frameId + 1)) { continue }
                    $current = $bindingsByFrame[$frameId]; $next = $bindingsByFrame[$frameId + 1]
                    if ($current.First -ne $next.First -or $current.Second -ne $next.Second -or
                        $current.Output -ne $next.Input -or $current.Input -ne $next.Output) {
                        throw "$($case.Name): feedback did not alternate between frames $frameId and $($frameId + 1)"
                    }
                    ++$pairs
                }
                if ($pairs -lt 4) { throw "$($case.Name): insufficient consecutive history bindings" }
                if ($HistoryOnly) { foreach ($frameId in @(120, 121, 240, 241)) {
                    $consecutive = if ($frameId -eq 121 -or $frameId -eq 241) { 1 } else { 0 }
                    $content = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_history_content\b" })
                    if ($content.Count -ne 1 -or $content[0] -notmatch '\binput=([0-9A-Fa-f]+) output=([0-9A-Fa-f]+) size=(\d+)x(\d+) pixels=(\d+) output_changed=(\d+) output_nonzero=(\d+) input_unchanged=1 consecutive=([01]) previous_exact=([01]) status=pass\b') {
                        throw "$($case.Name): invalid history content result for frame $frameId"
                    }
                    $inputResource = $Matches[1]; $outputResource = $Matches[2]; $width = [long]$Matches[3]; $height = [long]$Matches[4]
                    $pixels = [long]$Matches[5]; $changed = [long]$Matches[6]; $nonzero = [long]$Matches[7]
                    if ($pixels -ne $width * $height -or $changed -le 0 -or $nonzero -le 0 -or
                        [int]$Matches[8] -ne $consecutive -or [int]$Matches[9] -ne $consecutive -or
                        $bindingsByFrame[$frameId].Input -ne $inputResource -or $bindingsByFrame[$frameId].Output -ne $outputResource) {
                        throw "$($case.Name): history contents do not match bindings or preceding frame $frameId"
                    }
                }
                Write-Output "TAA_HISTORY reset_frames=120,240 recovered=121,241 alternating_pairs=$pairs content_frames=4 previous_exact=2 scope=bindings_and_readback"
                }
                if ($TaaInfluenceOnly) {
                    foreach ($frameId in @(120, 121, 240, 241)) {
                        $valid = if ($frameId -eq 121 -or $frameId -eq 241) { 1 } else { 0 }
                        $begin = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_influence_begin\b" })
                        $result = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_influence_result\b" })
                        if ($begin.Count -ne 1 -or $result.Count -ne 1 -or
                            $begin[0] -notmatch '\bqpc=(\d+).*input=([0-9A-Fa-f]+) feedback_output=([0-9A-Fa-f]+) resolved=([0-9A-Fa-f]+) pixels=(\d+) black_rgb=0 feedback_valid=([01])\b') {
                            throw "$($case.Name): missing influence control for frame $frameId"
                        }
                        $beginQpc = [long]$Matches[1]; $inputResource = $Matches[2]; $outputResource = $Matches[3]; $resolved = $Matches[4]
                        $sourcePixels = [long]$Matches[5]; $beginValid = [int]$Matches[6]
                        if ($result[0] -notmatch "\bqpc=(\d+).*input=$inputResource feedback_output=$outputResource resolved=$resolved size=(\d+)x(\d+) pixels=(\d+) feedback_valid=([01]) changed_rgb=(\d+) restored=1 bindings=1 status=pass\b") {
                            throw "$($case.Name): invalid influence result for frame $frameId"
                        }
                        $endQpc = [long]$Matches[1]; $width = [long]$Matches[2]; $height = [long]$Matches[3]
                        $pixels = [long]$Matches[4]; $resultValid = [int]$Matches[5]; $changed = [long]$Matches[6]
                        $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_inputs\b.*output=$resolved\b.*feedback_valid=$valid\b" })
                        if ($endQpc -le $beginQpc -or $pixels -ne $width * $height -or $pixels -ne $sourcePixels -or
                            $beginValid -ne $valid -or $resultValid -ne $valid -or
                            ($valid -eq 0 -and $changed -ne 0) -or ($valid -eq 1 -and $changed * 100 -lt $pixels) -or
                            $bindingsByFrame[$frameId].Input -ne $inputResource -or $bindingsByFrame[$frameId].Output -ne $outputResource -or
                            $inputs.Count -ne 1) {
                            throw "$($case.Name): influence mismatch for frame $frameId"
                        }
                        Write-Output "TAA_INFLUENCE frame=$frameId feedback_valid=$valid pixels=$pixels changed_rgb=$changed restored=exact"
                    }
                }
            } else {
                Write-Output 'DLSS_HISTORY reset_frames=120,240 recovered=121,241 scope=parameters_and_success'
            }
        }
        if (($case.Name -eq 'objects-dlss-camera' -or $case.Name -eq 'stencil-reset') -and $ngx.Count -eq 0) {
            throw "$($case.Name): no sampled NGX evaluations"
        }
        if (($case.Name -eq 'static-temporal' -or $case.Name -eq 'objects-temporal') -and $taa.Count -eq 0) {
            throw "$($case.Name): no sampled TAA bindings"
        }
        if ($case.Name -eq 'mode-transitions') {
            foreach ($mode in @('DLSS', 'TemporalAA', 'None')) {
                if (-not @($trace | Where-Object { $_ -match "event=frame mode=$mode\b" }).Count) {
                    throw "$($case.Name): missing mode $mode"
                }
            }
            if ($ngx.Count -eq 0 -or $taa.Count -eq 0) { throw "$($case.Name): missing temporal evaluations" }
        }
        if ($case.Name -eq 'frame-correlation') {
            $inputLines = @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_inputs\b' })
            if ($inputLines.Count -ne 1) { throw "$($case.Name): missing unique frame 120 DLSS inputs" }
            $inputLine = $inputLines[0]
            $qpcMatch = [regex]::Match($inputLine, '\bqpc=(\d+)')
            $motionMatch = [regex]::Match($inputLine, '\bmotion=([0-9A-Fa-f]+)')
            $depthMatch = [regex]::Match($inputLine, '\bdepth=([0-9A-Fa-f]+)')
            if (-not $qpcMatch.Success -or -not $motionMatch.Success -or -not $depthMatch.Success) {
                throw "$($case.Name): missing QPC or resource identities"
            }
        }
            if ($case.Name -eq 'shader-bindings') {
                $marker = @($trace | Where-Object { $_ -match '\bframe=120 event=gpu_sync_marker scope=taa_after_dispatch\b' })
                $completed = @($trace | Where-Object { $_ -match '\bframe=120 event=gpu_sync_complete scope=taa_after_dispatch\b' })
                if ($marker.Count -ne 1 -or $completed.Count -ne 1) {
                    throw "$($case.Name): GPU completion marker missing"
                }
                $inputs = @($trace | Where-Object { $_ -match '\bframe=120 event=taa_inputs\b' })
                $bindings = @($taa | Where-Object { $_ -match '\bframe=120 event=taa_bindings\b.*identity_valid=1' })
                if ($inputs.Count -ne 1 -or $bindings.Count -ne 1) {
                    throw "$($case.Name): missing frame 120 TAA inputs or binding verification"
                }
                $startMatch = [regex]::Match($inputs[0], '\bqpc=(\d+)')
                $endMatch = [regex]::Match($bindings[0], '\bqpc=(\d+)')
                if (-not $startMatch.Success -or -not $endMatch.Success) { throw "$($case.Name): missing QPC" }
                $startQpc = [long]$startMatch.Groups[1].Value
                $endQpc = [long]$endMatch.Groups[1].Value
                $markerQpc = [regex]::Match($marker[0], '\bqpc=(\d+)')
                $completeQpc = [regex]::Match($completed[0], '\bqpc=(\d+)')
                if (-not $markerQpc.Success -or -not $completeQpc.Success -or
                    $startQpc -ge $endQpc -or $endQpc -ge [long]$markerQpc.Groups[1].Value -or
                    [long]$markerQpc.Groups[1].Value -gt [long]$completeQpc.Groups[1].Value) {
                    throw "$($case.Name): GPU marker ordering is invalid"
                }
                $expected = @{}
                foreach ($entry in @(@('2:1', 'cs_t1_motion'), @('2:2', 'cs_t2_feedback_input'), @('3:1', 'cs_u1_feedback_output'))) {
                    $match = [regex]::Match($bindings[0], "\b$($entry[1])=([0-9A-Fa-f]+)")
                    if (-not $match.Success -or $match.Groups[1].Value -match '^0+$') {
                        throw "$($case.Name): missing resource $($entry[1])"
                    }
                    $expected[$entry[0]] = $match.Groups[1].Value.TrimStart('0').ToUpperInvariant()
                }
                $relevant = @{}
                $found = @{}
                $shaderHeaders = 0
                $shaderViews = 0
                $shaderSlots = 0
                $shaderCallbacks = $null
                $auxHeaders = 0
                $auxSlots = 0
                $auxViews = 0
                $auxCallbacks = $null
                $auxTypes = @{}
                $cleanShutdown = $false
                foreach ($line in [IO.File]::ReadLines($addonPath)) {
                    if ($line.Contains('event=logger_shutdown')) {
                        if ($line -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0') {
                            $cleanShutdown = $true
                        }
                        continue
                    }
                    if (-not $line.Contains('event=shader_') -and -not $line.Contains('event=addon_detach')) {
                        continue
                    }
                    if ($line -match 'event=(shader_bind|shader_view|shader_aux_bind) error=') { throw "$($case.Name): $line" }
                    if ($line -match 'event=shader_bind sequence=\d+ .* count=(\d+) qpc_valid=') {
                        ++$shaderHeaders
                        $shaderSlots += [long]$Matches[1]
                    }
                    elseif ($line -match 'event=shader_view sequence=\d+ index=') { ++$shaderViews }
                    elseif ($line -match 'event=addon_detach .*shader_bind_callbacks=(\d+)') { $shaderCallbacks = [long]$Matches[1] }
                    if ($line -match 'event=shader_aux_bind sequence=\d+ .*type=(\d+) count=(\d+) qpc_valid=') {
                        ++$auxHeaders
                        $auxTypes[$Matches[1]] = $true
                        $auxSlots += [long]$Matches[2]
                    }
                    elseif ($line -match 'event=shader_aux_slot sequence=\d+ index=') { ++$auxViews }
                    elseif ($line -match 'event=addon_detach .*shader_aux_callbacks=(\d+)') { $auxCallbacks = [long]$Matches[1] }
                    if ($line -match 'event=shader_bind sequence=(\d+) command_list=([0-9A-Fa-f]+) stages=32 .*type=(\d+) .*qpc_valid=1 qpc=(\d+)') {
                        $qpc = [long]$Matches[4]
                        if ($qpc -gt $startQpc -and $qpc -lt $endQpc) {
                            $relevant[$Matches[1]] = @{ Command = $Matches[2]; Type = $Matches[3] }
                        }
                    }
                    elseif ($line -match 'event=shader_view sequence=(\d+) index=\d+ binding=(\d+) view=0x[0-9A-Fa-f]+ resource=0x([0-9A-Fa-f]+)') {
                        $seq = $Matches[1]
                        if ($relevant.ContainsKey($seq)) {
                            $key = "$($relevant[$seq].Type):$($Matches[2])"
                            if ($expected.ContainsKey($key) -and $Matches[3].TrimStart('0').ToUpperInvariant() -eq $expected[$key]) {
                                $found[$key] = $relevant[$seq].Command
                            }
                        }
                    }
                }
                if ($found.Count -ne 3 -or $found['2:1'] -ne $found['2:2'] -or $found['2:1'] -ne $found['3:1']) {
                    throw "$($case.Name): TAA slots did not correlate within the same command list and QPC interval"
                }
                if ($null -eq $shaderCallbacks -or $shaderCallbacks -eq 0 -or
                    $shaderHeaders -ne $shaderCallbacks -or $shaderSlots -ne $shaderViews) {
                    throw "$($case.Name): shader callback or slot totals do not match"
                }
                if ($null -eq $auxCallbacks -or $auxCallbacks -eq 0 -or $auxHeaders -ne $auxCallbacks -or
                    $auxSlots -ne $auxViews -or -not $auxTypes.ContainsKey('0') -or -not $auxTypes.ContainsKey('6')) {
                    throw "$($case.Name): sampler or constant-buffer totals do not match"
                }
                if (-not $cleanShutdown) {
                    throw "$($case.Name): missing clean logger shutdown"
                }
                Write-Output "SHADER_BINDINGS callbacks=$shaderCallbacks slots=$shaderSlots"
                Write-Output "SHADER_AUX_BINDINGS callbacks=$auxCallbacks slots=$auxSlots types=sampler,constant_buffer"
                Write-Output "SHADER_CORRELATION frame=120 CS_t1=motion CS_t2=feedback_input CS_u1=feedback_output"
            }
        if ($case.Name -eq 'frame-correlation') {
            $evaluationQpc = [long]$qpcMatch.Groups[1].Value
            if ($evaluationQpc -le 0 -or -not @($ngx | Where-Object {
                $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b'
            }).Count) {
                throw "$($case.Name): frame 120 has no valid QPC or successful DLSS result"
            }
            $motion = $motionMatch.Groups[1].Value.TrimStart('0')
            $depth = $depthMatch.Groups[1].Value.TrimStart('0')
            if (-not $motion -or -not $depth) { throw "$($case.Name): null temporal resource" }
            $markers = @($addon | Where-Object { $_ -match 'event=diagnostic_present .*qpc_valid=1' } |
                ForEach-Object {
                    $present = [regex]::Match($_, '\bpresent_counter=(\d+)')
                    $qpc = [regex]::Match($_, '\bqpc=(\d+)')
                    if ($present.Success -and $qpc.Success) {
                        [pscustomobject]@{ Present = [long]$present.Groups[1].Value; Qpc = [long]$qpc.Groups[1].Value }
                    }
                })
            $before = @($markers | Where-Object { $_.Qpc -lt $evaluationQpc } | Sort-Object Qpc | Select-Object -Last 1)
            $after = @($markers | Where-Object { $_.Qpc -gt $evaluationQpc } | Sort-Object Qpc | Select-Object -First 1)
            if ($before.Count -ne 1 -or $after.Count -ne 1 -or $after[0].Present -ne $before[0].Present + 1) {
                throw "$($case.Name): frame 120 is outside a consecutive detailed present interval"
            }
            $motionLines = @($addon | Where-Object {
                $_ -match "event=bound_view .*present_counter=$($before[0].Present)\b.*role=color index=3 .*resource=0x0*$motion\b"
            })
            $found = $false
            foreach ($motionLine in $motionLines) {
                $sequence = [regex]::Match($motionLine, '\bsequence=(\d+)').Groups[1].Value
                $depthLines = @($addon | Where-Object {
                    $_ -match "event=bound_view sequence=$sequence\b.*present_counter=$($before[0].Present)\b.*role=depth .*resource=0x0*$depth\b"
                })
                $times = @($addon | Where-Object {
                    $_ -match "event=diagnostic_bind_time sequence=$sequence\b.*present_counter=$($before[0].Present)\b.*qpc_valid=1"
                })
                if ($depthLines.Count -eq 0 -or $times.Count -ne 1) { continue }
                $bindQpcMatch = [regex]::Match($times[0], '\bqpc=(\d+)')
                if (-not $bindQpcMatch.Success) { continue }
                $bindQpc = [long]$bindQpcMatch.Groups[1].Value
                if ($before[0].Qpc -lt $bindQpc -and $bindQpc -lt $evaluationQpc -and $evaluationQpc -lt $after[0].Qpc) {
                    $found = $true
                    Write-Output "CORRELATION frame=120 present=$($before[0].Present)->$($after[0].Present) sequence=$sequence"
                    break
                }
            }
            if (-not $found) { throw "$($case.Name): no matching timed motion/depth binding in the present interval" }
        }
        if ($case.Name -eq 'gbuffer-material') {
            $nonuniform = @($trace | Where-Object { $_ -match '\bframe=120 event=nonuniform_normal status=pass\b.*\bnaive=0 mapped=1 mirrored=1 sheared=1\b' })
            if ($nonuniform.Count -ne 1) { throw "$($case.Name): nonuniform normal diagnosis failed" }
            Write-Output "NONUNIFORM_NORMAL $($nonuniform[0])"
            if (@($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_material_result status=pass cases=7 mismatches=0 hr=0x00000000 normal_map_rejected=2 roughness_rejected=1\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=0\b' }).Count -eq 0) {
                throw "$($case.Name): missing valid textured-material result or LDR DLSS evaluation"
            }
            foreach ($index in 0..6) {
                if (@($trace | Where-Object { $_ -match "\bframe=120 event=gbuffer_material_case index=$index mismatches=0\b" }).Count -ne 1) {
                    throw "$($case.Name): missing material case $index"
                }
            }
            Write-Output 'GBUFFER_MATERIAL cases=7 mismatches=0 normal_map_controls=2 roughness_control=1'
        }
        if ($case.Name -eq 'gbuffer-reference') {
            if (@($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_reference_result status=pass cases=4 mismatches=0 hr=0x00000000 local_rejected=3 view_rejected=2\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=0\b' }).Count -eq 0) {
                throw "$($case.Name): missing valid shader reference or LDR DLSS evaluation"
            }
            Write-Output 'GBUFFER_REFERENCE cases=4 mismatches=0 shaders=demo_vs_ps'
        }
        if ($case.Name -eq 'gbuffer-content') {
            $frame = @($trace | Where-Object { $_ -match '\bframe=120 event=frame\b' })
            $result = @($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_content_result status=pass\b' })
            if ($frame.Count -ne 1 -or $frame[0] -notmatch '\bqpc=(\d+).*render=(\d+)x(\d+) .*offset=(\d+),(\d+)' -or
                $result.Count -ne 1 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_content_selftest status=pass\b.*\bnegative_controls=4\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=0\b' }).Count -eq 0 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                throw "$($case.Name): missing frame, content result, self-test or DLSS evaluation"
            }
            $null = $frame[0] -match '\bqpc=(\d+).*render=(\d+)x(\d+) .*offset=(\d+),(\d+)'
            $frameQpc = [long]$Matches[1]; $width = [long]$Matches[2]; $height = [long]$Matches[3]
            $offsetX = $Matches[4]; $offsetY = $Matches[5]
            if ($result[0] -notmatch 'pixels=(\d+) geometry=(\d+) diffuse_nonzero=(\d+) specular_or_emissive_nonzero=(\d+) emissive=\d+ invalid_opacity=0 invalid_normal=0 invalid_roughness=0 invalid_specular_flag=0 normal_tolerance=0.01\b' -or
                [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -lt 1024 -or
                [long]$Matches[3] -eq 0 -or [long]$Matches[4] -eq 0) {
                throw "$($case.Name): invalid G-buffer content result"
            }
            $geometry = $Matches[2]
            $gbuffer = @{}
            foreach ($role in @('diffuse', 'specular', 'normals', 'motion')) {
                $contracts = @($trace | Where-Object {
                    $_ -match "\bframe=120 event=resource_contract path=gbuffer role=$role resource=([0-9A-Fa-f]+).*same_device=1 status=pass\b"
                })
                if ($contracts.Count -ne 1 -or $contracts[0] -notmatch "role=$role resource=([0-9A-Fa-f]+)") {
                    throw "$($case.Name): missing $role contract"
                }
                $gbuffer[$role] = $Matches[1].TrimStart('0').ToUpperInvariant()
                if ($role -ne 'motion') {
                    $resource = [regex]::Escape($gbuffer[$role])
                    $reads = @($trace | Where-Object {
                        $_ -match "\bframe=120 event=color_readback label=gbuffer_$role resource=0*$resource region=$offsetX,$offsetY,$width,$height pixels=$($width * $height) nonfinite=0\b"
                    })
                    if ($reads.Count -ne 1) { throw "$($case.Name): missing or mismatched $role readback" }
                }
            }
            if (@($gbuffer.Values | Select-Object -Unique).Count -ne 4) {
                throw "$($case.Name): aliased G-buffer resources"
            }
            $presentQpcs = @($addon | ForEach-Object {
                if ($_ -match 'event=diagnostic_present .*qpc_valid=1 qpc=(\d+)') { [long]$Matches[1] }
            } | Where-Object { $_ -lt $frameQpc } | Sort-Object)
            if ($presentQpcs.Count -eq 0) { throw "$($case.Name): missing preceding present timestamp" }
            $previousPresent = $presentQpcs[-1]
            $times = @{}
            $slots = @{}
            foreach ($line in $addon) {
                if ($line -match 'event=diagnostic_bind_time sequence=(\d+) .*qpc_valid=1 qpc=(\d+)') {
                    $times[$Matches[1]] = [long]$Matches[2]
                } elseif ($line -match 'event=bound_view sequence=(\d+) .*role=color index=([0-3]) view=0x[0-9A-Fa-f]+ resource=0x([0-9A-Fa-f]+) status=texture_2d') {
                    $sequence = $Matches[1]; $index = [int]$Matches[2]; $resource = $Matches[3].TrimStart('0').ToUpperInvariant()
                    $role = @('diffuse', 'specular', 'normals', 'motion')[$index]
                    if ($resource -eq $gbuffer[$role]) {
                        if (-not $slots.ContainsKey($sequence)) { $slots[$sequence] = @{} }
                        $slots[$sequence][$index] = $true
                    }
                }
            }
            $matched = @($slots.Keys | Where-Object {
                $slots[$_].Count -eq 4 -and $times.ContainsKey($_) -and
                    $times[$_] -gt $previousPresent -and $times[$_] -lt $frameQpc
            })
            if ($matched.Count -eq 0) { throw "$($case.Name): G-buffer binding not found in frame 120 present interval" }
            Write-Output "GBUFFER_CONTENT frame=120 region=${width}x$height geometry=$geometry formats=srgb8,snorm16 slots=matched normal_tolerance=0.01"
        }
        if ($case.Name -eq 'all-target-bindings') {
            if (-not @($addon | Where-Object { $_ -match 'event=target_bind_capture mode=all scope=dx11_render_targets_and_depth' }).Count) {
                throw "$($case.Name): exhaustive target binding capture not active"
            }
            $seen = @{}
            $slots = @{}
            $times = @{}
            $expectedViews = @{}
            $observedViews = @{}
            $totalTargets = 0
            $targetLines = 0
            $callbackCount = $null
            foreach ($line in $addon) {
                if ($line -match 'event=(bind_targets|bound_view) error=') {
                    throw "$($case.Name): binding inspection error: $line"
                }
                if ($line -match 'event=bind_targets sequence=(\d+) .*target_count=(\d+) depth_view=0x([0-9A-Fa-f]+) .*detail=1') {
                    $seq = [long]$Matches[1]
                    if ($seen.ContainsKey($seq)) { throw "$($case.Name): duplicate bind sequence $seq" }
                    $seen[$seq] = [long]$Matches[2]
                    $totalTargets += [long]$Matches[2]
                    if ($Matches[3] -notmatch '^0+$') { $expectedViews["${seq}:depth:0"] = $Matches[3].TrimStart('0').ToUpperInvariant() }
                }
                elseif ($line -match 'event=bind_target sequence=(\d+) index=(\d+) view=0x([0-9A-Fa-f]+)') {
                    $key = "$($Matches[1]):$($Matches[2])"
                    if ($slots.ContainsKey($key)) { throw "$($case.Name): duplicate target slot $key" }
                    $slots[$key] = $true
                    if ($Matches[3] -notmatch '^0+$') {
                        $expectedViews["$($Matches[1]):color:$($Matches[2])"] = $Matches[3].TrimStart('0').ToUpperInvariant()
                    }
                    ++$targetLines
                }
                elseif ($line -match 'event=bound_view sequence=(\d+) .*role=(color|depth) index=(\d+) view=0x([0-9A-Fa-f]+)') {
                    $key = "$($Matches[1]):$($Matches[2]):$($Matches[3])"
                    if ($observedViews.ContainsKey($key)) { throw "$($case.Name): duplicate bound view $key" }
                    $observedViews[$key] = $Matches[4].TrimStart('0').ToUpperInvariant()
                }
                elseif ($line -match 'event=diagnostic_bind_time sequence=(\d+) .*qpc_valid=1 qpc=\d+') {
                    $seq = [long]$Matches[1]
                    if ($times.ContainsKey($seq)) { throw "$($case.Name): duplicate binding timestamp $seq" }
                    $times[$seq] = $true
                }
                elseif ($line -match 'event=addon_detach .*target_bind_callbacks=(\d+)') { $callbackCount = [long]$Matches[1] }
            }
            if ($null -eq $callbackCount -or $callbackCount -eq 0 -or $seen.Count -ne $callbackCount -or
                $totalTargets -ne $targetLines -or $times.Count -ne $callbackCount -or
                $expectedViews.Count -ne $observedViews.Count) {
                throw "$($case.Name): callback or target counts do not match"
            }
            for ($seq = 1; $seq -le $callbackCount; ++$seq) {
                if (-not $seen.ContainsKey([long]$seq)) { throw "$($case.Name): missing bind sequence $seq" }
                for ($index = 0; $index -lt $seen[[long]$seq]; ++$index) {
                    if (-not $slots.ContainsKey("${seq}:$index")) { throw "$($case.Name): missing slot ${seq}:$index" }
                }
            }
            foreach ($key in $expectedViews.Keys) {
                if (-not $observedViews.ContainsKey($key) -or $observedViews[$key] -ne $expectedViews[$key]) {
                    throw "$($case.Name): missing or mismatched bound view $key"
                }
            }
            $gbuffer = @{}
            foreach ($line in $trace) {
                if ($line -match '\bframe=120 event=resource_contract path=gbuffer role=(diffuse|specular|normals|motion) resource=([0-9A-Fa-f]+).*region_checked=1 region_fits=1 same_device=1 status=pass') {
                    if ($gbuffer.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate G-buffer role $($Matches[1])" }
                    $gbuffer[$Matches[1]] = $Matches[2].TrimStart('0').ToUpperInvariant()
                }
            }
            if ($gbuffer.Count -ne 4 -or @($gbuffer.Values | Select-Object -Unique).Count -ne 4) {
                throw "$($case.Name): missing, invalid or aliased frame 120 G-buffer resources"
            }
            $matchedSlots = @{}
            foreach ($line in $addon) {
                if ($line -match 'event=bound_view sequence=(\d+) .*role=color index=([0-3]) view=0x[0-9A-Fa-f]+ resource=0x([0-9A-Fa-f]+) status=texture_2d') {
                    $sequence = $Matches[1]; $index = [int]$Matches[2]
                    $role = @('diffuse', 'specular', 'normals', 'motion')[$index]
                    if ($Matches[3].TrimStart('0').ToUpperInvariant() -eq $gbuffer[$role]) {
                        if (-not $matchedSlots.ContainsKey($sequence)) { $matchedSlots[$sequence] = @{} }
                        $matchedSlots[$sequence][$index] = $true
                    }
                }
            }
            $matchingSequences = @($matchedSlots.Keys | Where-Object { $matchedSlots[$_].Count -eq 4 })
            if ($matchingSequences.Count -eq 0) { throw "$($case.Name): G-buffer resources not observed together in expected target slots" }
            Write-Output "GBUFFER frame=120 roles=4 matched_sequences=$($matchingSequences.Count) scope=target_bindings"
            Write-Output "TARGET_BINDINGS callbacks=$callbackCount target_slots=$targetLines views=$($observedViews.Count) gaps=0"
        }
        # V2 (Stage 1 c): every sampled NGX evaluate must carry one ngx_dx11_eval_contract line on the same frame whose
        # render/jitter/motion_scale/reset equal ngx_dx11_evaluate_inputs, with a finite perspective projection whose
        # aspect (m11/m00) matches the render viewport. Negative control: the swapped aspect (m00/m11) must be rejected.
        $evalInputs = @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_evaluate_inputs\b' })
        # E1.2 (A1): a DLSS case with zero eval inputs is a FAIL; the contract/readback/MV/jitter assertions below run for
        # every DLSS case instead of silently vanishing when the trace has no ngx_dx11_evaluate_inputs lines.
        $dlssCase = Test-DlssCase $case
        if ($dlssCase -and $evalInputs.Count -eq 0) { throw "$($case.Name): DLSS case has no ngx_dx11_evaluate_inputs lines (contract, readback, mv_sanity and jitter_delta cannot be checked)" }
        $runEvalAssertions = $dlssCase -or $evalInputs.Count -gt 0
        if ($runEvalAssertions) {
            $contracts = @{}
            foreach ($line in @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_eval_contract\b' })) {
                if ($line -notmatch '\bframe=(\d+) event=ngx_dx11_eval_contract render=(\d+)x(\d+) .*\bjitter=([-0-9.]+),([-0-9.]+) motion_scale=([-0-9.]+),([-0-9.]+) reset=(-?\d+) pre_exposure=(-?inf|[-0-9.]+) exposure_scale=(-?inf|[-0-9.]+) frame_time_delta_ms=(-?inf|[-0-9.]+) .*\btransparency_mask=([0-9A-Fa-fx]+) reactive_mask=([0-9A-Fa-fx]+) .*\bproj_m00=([-0-9.]+) proj_m11=([-0-9.]+) .*\bprojection=perspective fov_y_deg=(-?inf|[-0-9.]+) fov_x_deg=(-?inf|[-0-9.]+) aspect=(-?inf|[-0-9.]+) plane_ndc0=(\S+) plane_ndc1=(\S+) status=pass$') {
                    throw "$($case.Name): malformed or failing NGX eval contract: $line"
                }
                if ($contracts.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate NGX eval contract on frame $($Matches[1])" }
                $contracts[$Matches[1]] = @($Matches[0..20])
            }
            $preExposures = @{}; $masks = @{}; $fovs = @{}; $planes = @{}; $aspectControl = 'rejected'
            foreach ($evalInput in $evalInputs) {
                if ($evalInput -notmatch '\bframe=(\d+) event=ngx_dx11_evaluate_inputs .*\brender=(\d+)x(\d+) offset=\d+,\d+ jitter=([-0-9.]+),([-0-9.]+) motion_scale=([-0-9.]+),([-0-9.]+) reset=(\d)') {
                    throw "$($case.Name): malformed NGX evaluate inputs: $evalInput"
                }
                $frameKey = $Matches[1]; $inputMatch = @($Matches[0..8])
                if (-not $contracts.ContainsKey($frameKey)) { throw "$($case.Name): NGX evaluate on frame $frameKey has no eval contract" }
                $contract = $contracts[$frameKey]
                for ($i = 2; $i -le 8; ++$i) {
                    if ([double]::Parse($contract[$i], [cultureinfo]::InvariantCulture) -ne [double]::Parse($inputMatch[$i], [cultureinfo]::InvariantCulture)) {
                        throw "$($case.Name): eval contract field $i ($($contract[$i])) differs from evaluate inputs ($($inputMatch[$i])) on frame $frameKey"
                    }
                }
                $m00 = [double]::Parse($contract[14], [cultureinfo]::InvariantCulture)
                $m11 = [double]::Parse($contract[15], [cultureinfo]::InvariantCulture)
                $viewportAspect = [double]$inputMatch[2] / [double]$inputMatch[3]
                if ([math]::Abs($m11 / $m00 - $viewportAspect) -gt 0.001) { throw "$($case.Name): projection aspect $($m11 / $m00) != viewport $viewportAspect on frame $frameKey" }
                # Swapped-aspect control is only discriminating for non-square viewports; a square one is reported, not failed.
                if ([math]::Abs($viewportAspect - 1.0) -gt 0.01 -and [math]::Abs($m00 / $m11 - $viewportAspect) -le 0.001) { throw "$($case.Name): swapped-aspect negative control not rejected on frame $frameKey" }
                if ([math]::Abs($viewportAspect - 1.0) -le 0.01) { $aspectControl = 'not_applicable_square' }
                $preExposures[$contract[9]] = $true
                $masks["transparency=$($contract[12]) reactive=$($contract[13])"] = $true
                $fovs["$($contract[16])x$($contract[17])"] = $true
                $planes["$($contract[19])/$($contract[20])"] = $true
            }
            if ($contracts.Count -ne $evalInputs.Count) { throw "$($case.Name): $($contracts.Count) eval contracts for $($evalInputs.Count) evaluates" }
            Write-Output "DLSS_EVAL_CONTRACT case=$($case.Name) frames=$($evalInputs.Count) cross_checked=1 aspect_negative_control=$aspectControl pre_exposure=$(@($preExposures.Keys) -join ',') masks=$(@($masks.Keys) -join ';') fov_y_x_deg=$(@($fovs.Keys) -join ',') planes_ndc0_ndc1=$(@($planes.Keys) -join ',')"
        }
        if ($case.Name -eq 'hud-resources') { Assert-HudResources $trace $case.Name }
        # V2 (Stage 1 c, GITC-inspired): NGX parameter readback, MV sanity and jitter-delta tracking, all on the sampled frames
        # that carry an eval contract. Negative controls live in the trace: missing_key_control must be not_found and the
        # MV selftest must detect its synthetic NaN/Inf/huge values exactly.
        if ($runEvalAssertions) {
            $invariant = [cultureinfo]::InvariantCulture
            $readbackLines = @($trace | Where-Object { $_ -match '\bevent=ngx_param_readback\b' })
            $readbackFrames = @{}
            foreach ($line in $readbackLines) {
                if ($line -notmatch '\bframe=(\d+) event=ngx_param_readback .*\bmismatches=0 mismatch_keys=none missing_key_control=not_found status=pass$') {
                    throw "$($case.Name): NGX parameter readback failed or malformed: $line"
                }
                if ($readbackFrames.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate NGX parameter readback on frame $($Matches[1])" }
                $readbackFrames[$Matches[1]] = $true
            }
            if ($readbackLines.Count -ne $contracts.Count) { throw "$($case.Name): $($readbackLines.Count) NGX parameter readbacks for $($contracts.Count) eval contracts" }
            foreach ($frameKey in $contracts.Keys) {
                if (-not $readbackFrames.ContainsKey($frameKey)) { throw "$($case.Name): eval contract on frame $frameKey has no NGX parameter readback" }
            }
            Write-Output "NGX_PARAM_READBACK case=$($case.Name) frames=$($readbackLines.Count) mismatches=0 missing_key_control=not_found"

            $mvLines = @($trace | Where-Object { $_ -match '\bevent=mv_sanity (?!stage=)' })   # E1.3: stage=pre_clear/post_render_mv lines are checked by Assert-Frame1Mv
            $mvFrames = @{}; $mvMax = 0.0
            foreach ($line in $mvLines) {
                if ($line -notmatch '\bframe=(\d+) event=mv_sanity .*\bnonfinite=0 out_of_range=0 max_abs=([-0-9.]+) .*\bstatus=pass$') {
                    throw "$($case.Name): MV sanity failed or malformed: $line"
                }
                if ($mvFrames.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate MV sanity on frame $($Matches[1])" }
                $mvFrames[$Matches[1]] = $true
                $mvMax = [math]::Max($mvMax, [double]::Parse($Matches[2], $invariant))
            }
            if ($mvLines.Count -ne $contracts.Count) { throw "$($case.Name): $($mvLines.Count) MV sanity lines for $($contracts.Count) sampled evaluates" }
            foreach ($frameKey in $contracts.Keys) {
                if (-not $mvFrames.ContainsKey($frameKey)) { throw "$($case.Name): sampled evaluate on frame $frameKey has no MV sanity" }
            }
            $mvSelftests = @($trace | Where-Object { $_ -match '\bevent=mv_sanity_selftest\b' })
            $mvSelftestsPass = @($mvSelftests | Where-Object { $_ -match '\bevent=mv_sanity_selftest pixels=9 nonfinite=3 expected_nonfinite=3 out_of_range=2 expected_out_of_range=2 scaled_out_of_range=1 expected_scaled_out_of_range=1 status=pass$' })
            if ($mvSelftests.Count -ne 1 -or $mvSelftestsPass.Count -ne 1) { throw "$($case.Name): expected exactly one passing mv_sanity_selftest, saw $($mvSelftests.Count) ($($mvSelftestsPass.Count) passing)" }
            Write-Output "MV_SANITY case=$($case.Name) frames=$($mvLines.Count) nonfinite=0 out_of_range=0 max_abs=$($mvMax.ToString('0.######', $invariant)) selftest=pass"

            $jitterLines = @($trace | Where-Object { $_ -match '\bevent=jitter_delta\b' })
            $jitterFrames = @{}; $validCount = 0; $reasons = @{}; $maxJitterError = 0.0
            foreach ($line in $jitterLines) {
                if ($line -notmatch '\bframe=(\d+) event=jitter_delta jitter=([-0-9.]+),([-0-9.]+) prev_jitter=([-0-9.]+),([-0-9.]+) render=(\d+)x(\d+) delta_norm=([-0-9.]+),([-0-9.]+) valid=([01]) reason=(reset|size_change|first|ok)$') {
                    throw "$($case.Name): malformed jitter delta: $line"
                }
                $frameKey = $Matches[1]; $jitterMatch = @($Matches[0..11])
                if ($jitterFrames.ContainsKey($frameKey)) { throw "$($case.Name): duplicate jitter delta on frame $frameKey" }
                $jitterFrames[$frameKey] = $true
                if (-not $contracts.ContainsKey($frameKey)) { throw "$($case.Name): jitter delta on frame $frameKey has no eval contract" }
                $contract = $contracts[$frameKey]
                $jitter = @(2, 3 | ForEach-Object { [double]::Parse($jitterMatch[$_], $invariant) })
                $previous = @(4, 5 | ForEach-Object { [double]::Parse($jitterMatch[$_], $invariant) })
                $delta = @(8, 9 | ForEach-Object { [double]::Parse($jitterMatch[$_], $invariant) })
                $renderSize = @([double]$jitterMatch[6], [double]$jitterMatch[7])
                $valid = $jitterMatch[10] -eq '1'; $reason = $jitterMatch[11]
                if ($contract[2] -ne $jitterMatch[6] -or $contract[3] -ne $jitterMatch[7]) { throw "$($case.Name): jitter delta render $($jitterMatch[6])x$($jitterMatch[7]) differs from eval contract $($contract[2])x$($contract[3]) on frame $frameKey" }
                for ($axis = 0; $axis -lt 2; ++$axis) {
                    if ([math]::Abs($jitter[$axis] - [double]::Parse($contract[4 + $axis], $invariant)) -gt 1e-5) { throw "$($case.Name): jitter delta jitter differs from eval contract on frame $frameKey" }
                    $expectedDelta = if ($valid) { ($jitter[$axis] - $previous[$axis]) / $renderSize[$axis] } else { 0.0 }
                    $deltaError = [math]::Abs($delta[$axis] - $expectedDelta)
                    $maxJitterError = [math]::Max($maxJitterError, $deltaError)
                    if ($deltaError -gt 1e-5) { throw "$($case.Name): jitter delta_norm axis $axis $($delta[$axis]) != recomputed $expectedDelta on frame $frameKey" }
                }
                if ($valid -ne ($reason -eq 'ok')) { throw "$($case.Name): jitter delta valid=$($jitterMatch[10]) inconsistent with reason=$reason on frame $frameKey" }
                if ([int]$contract[8] -eq 1 -and $valid) { throw "$($case.Name): jitter delta valid=1 on reset frame $frameKey" }
                $previousKey = [string]([int]$frameKey - 1)
                if ($contracts.ContainsKey($previousKey)) {
                    $previousContract = $contracts[$previousKey]
                    for ($axis = 0; $axis -lt 2; ++$axis) {
                        if ([math]::Abs($previous[$axis] - [double]::Parse($previousContract[4 + $axis], $invariant)) -gt 1e-5) { throw "$($case.Name): jitter delta prev_jitter differs from frame $previousKey eval contract on frame $frameKey" }
                    }
                }
                if ($valid) { ++$validCount }
                $reasons[$reason] = 1 + [int]$reasons[$reason]
            }
            if ($jitterLines.Count -ne $contracts.Count) { throw "$($case.Name): $($jitterLines.Count) jitter deltas for $($contracts.Count) sampled evaluates" }
            # E1.2 (A7): expected reasons per case. reason=first is required everywhere (frame 1 is always sampled).
            $expectedReasons = @{ first = 1 }
            if ($script:ExpectedJitterReasonsByCase.ContainsKey($case.Name)) {
                foreach ($reasonName in $script:ExpectedJitterReasonsByCase[$case.Name].Keys) { $expectedReasons[$reasonName] = $script:ExpectedJitterReasonsByCase[$case.Name][$reasonName] }
            }
            foreach ($reasonName in $expectedReasons.Keys) {
                if ([int]$reasons[$reasonName] -lt $expectedReasons[$reasonName]) {
                    throw "$($case.Name): jitter_delta reason '$reasonName' expected >= $($expectedReasons[$reasonName]) but saw $([int]$reasons[$reasonName]) (reasons: $(@($reasons.Keys | Sort-Object | ForEach-Object { "${_}:$($reasons[$_])" }) -join ','))"
                }
            }
            Write-Output "JITTER_DELTA case=$($case.Name) frames=$($jitterLines.Count) valid=$validCount reasons=$(@($reasons.Keys | Sort-Object | ForEach-Object { "${_}:$($reasons[$_])" }) -join ',') max_delta_error=$($maxJitterError.ToString('0.#######', $invariant))"
        }
        $shutdownLines = @([IO.File]::ReadLines($addonPath) | Where-Object { $_.Contains('event=logger_shutdown') })
        if ($shutdownLines.Count -lt 1 -or @($shutdownLines | Where-Object { $_ -notmatch 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count) {
            throw "$($case.Name): logger_shutdown missing or not clean ($($shutdownLines.Count) lines)"
        }
        Write-Output "LOGGER_SHUTDOWN case=$($case.Name) clean=1"
        Write-Output "PASS $($case.Name) pid=$($process.Id) checks=$($checks.Count) ngx=$($ngx.Count) taa=$($taa.Count)"
        }
        finally {
            if ($process) { $process.Refresh() }
            if ($process -and -not $process.HasExited) {
                if (-not $process.CloseMainWindow() -or -not $process.WaitForExit(10000)) {
                    Write-Warning "$($case.Name): stopping test process PID $($process.Id) after failed graceful close"
                    Stop-Process -Id $process.Id -ErrorAction Stop
                    $process.WaitForExit()
                }
            }
        }
        ++$passed
        }
        catch {
            if (-not $ContinueOnError) { throw }
            $failures.Add("$($case.Name): $($_.Exception.Message)")
            Write-Warning "FAIL $($case.Name): $_"
            # Best-effort evidence preservation; logs already copied to the case directory are kept. Warnings only.
            # (Replay mode launches nothing and never writes: nothing to preserve.)
            if (-not $Replay) { try {
                if ($caseDirectory -and (Test-Path -LiteralPath $caseDirectory -PathType Container)) {
                    if ($process) {
                        foreach ($pattern in @("TemporalInputs_$($process.Id)_*.log", "OptiScaler-ReShade_$($process.Id)_*.log")) {
                            Get-ChildItem -LiteralPath $workingDirectory -Filter $pattern -ErrorAction SilentlyContinue |
                                Where-Object { -not $existingLogs.ContainsKey($_.FullName) } | ForEach-Object {
                                    if (-not (Test-Path -LiteralPath (Join-Path $caseDirectory $_.Name))) {
                                        Copy-Item -LiteralPath $_.FullName -Destination $caseDirectory
                                    }
                                }
                        }
                    }
                    $failedReshadeLog = Join-Path $workingDirectory 'ReShade.log'
                    if (Test-Path -LiteralPath $failedReshadeLog -PathType Leaf) {
                        if (-not (Test-Path -LiteralPath (Join-Path $caseDirectory 'ReShade.log'))) {
                            Copy-Item -LiteralPath $failedReshadeLog -Destination $caseDirectory
                        }
                    }
                }
                $failedArchive = Move-ReShadeLogToArchive $workingDirectory 'post' $case.Name
                if ($failedArchive) { Write-Output "RESHADE_LOG_ARCHIVED phase=post case=$($case.Name) path=$failedArchive" }
            }
            catch { Write-Warning "$($case.Name): evidence preservation failed: $_" } }
        }
    }
    Write-Phase "phase=summary passed=$passed failed=$($failures.Count)"
    Write-Output "HARNESS_SUMMARY passed=$passed failed=$($failures.Count)"
    if ($failures.Count -gt 0) {
        foreach ($failure in $failures) { Write-Output "HARNESS_FAILURE $failure" }
        $harnessExitCode = 1
    }
}
finally {
    foreach ($name in $environmentNames) {
        [Environment]::SetEnvironmentVariable($name, $previousEnvironment[$name], 'Process')
    }
}
if ($harnessExitCode) { exit 1 }
