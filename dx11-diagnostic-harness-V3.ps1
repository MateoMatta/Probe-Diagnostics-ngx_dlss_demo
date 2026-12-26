# dx11-diagnostic-harness-V3.ps1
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
    [ValidateRange(8, 400)][int]$SecondsPerCase = 12,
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
    # E1.8a: -AddonNgxObserveOnly runs one DLSS case ('ngx-observe') with OPTISCALER_ADDON_NGX_OBSERVE=1; the add-on must log one
    # addon_ngx_evaluate (same four resource pointers) for every sampled ngx_param_readback of the demo. -AddonNgxObserveOff = control:
    # the variable is left unset, so the add-on logs 0 events and the case must FAIL.
    [switch]$AddonNgxObserveOnly,
    [switch]$AddonNgxObserveOff,
    # E1.9: -AddonHudObserveOnly runs one DLSS case ('hud-observe', -diagnostic-hud) with OPTISCALER_ADDON_HUD_OBSERVE=1: the demo tags the
    # HUD-less copy and the opacity mask with SetPrivateData (fixed GUID) and the add-on must find both (same pointers as the demo's
    # hud_resources) and repeat the change-in-HUD check (>= 99 %). -AddonHudNoTag = negative control: OPTISCALER_DEMO_HUD_NO_TAG=1 makes
    # the demo skip the tag, so the add-on logs status=missing and the case must FAIL.
    [switch]$AddonHudObserveOnly,
    [switch]$AddonHudNoTag,
    # E1.10: -AddonCoreInitOnly runs one case ('core-init', -aamode temporal) with OPTISCALER_ADDON_CORE_INIT=1: the add-on initialises only Config,
    # State and the core logger (no hooks, no forwards) and must log exactly one event=core_init config=1 state=1 hooks_installed=0 (measured by
    # comparing API prologues and the module IAT before/after) plus one core_shutdown, and leave OptiScaler-Core_<pid>.log in the results.
    # -AddonCoreInitOff = negative control: the variable is left unset, so the add-on logs no core_init and the case must FAIL.
    [switch]$AddonCoreInitOnly,
    [switch]$AddonCoreInitOff,
    # E1.11a: -AddonUpscaleCreateOnly runs one case ('upscale-create', -aamode temporal) with OPTISCALER_ADDON_CORE_INIT=1 and
    # OPTISCALER_ADDON_UPSCALE_CREATE=1: from the ReShade present callback the add-on creates and releases a native FSR 2.2 DX11 feature 100 times
    # through its own NVSDK_NGX_D3D11_* entry points (no evaluation) and must log event=addon_upscale_create result=ok backend=fsr22 cycles=100
    # with handles_after == handles_before and hooks_installed=0, plus the negative control (output 0x0) as result=error control=zero_output.
    # Needs a long -SecondsPerCase (each release sleeps 500 ms in the core: ~60-100 s). -AddonUpscaleCreateOff = negative control: the
    # upscale variable is left unset (core init stays on), so the add-on logs no addon_upscale_* line and the case must FAIL.
    [switch]$AddonUpscaleCreateOnly,
    [switch]$AddonUpscaleCreateOff,
    # E1.11c (only with -AddonUpscaleCreateOnly): -AddonUpscaleCreateControl = same cycles and sampling without creating any feature
    # (what the host alone does); -AddonUpscaleCreateLeak = the add-on leaks one handle every 10 cycles (the case must FAIL).
    [switch]$AddonUpscaleCreateControl,
    [switch]$AddonUpscaleCreateLeak,
    # E1.11b: -AddonUpscaleEvalOnly runs one DLSS case ('upscale-eval') with the observer, the core init and OPTISCALER_ADDON_UPSCALE_EVAL=1:
    # after every evaluate of the demo the add-on evaluates its own FSR 2.2 DX11 feature into a texture it owns (never presented), measures
    # sampled frames and runs a constant-input control. -AddonUpscaleEvalOff = negative control: that variable is left unset, so the case must FAIL.
    [switch]$AddonUpscaleEvalOnly,
    [switch]$AddonUpscaleEvalOff,
    # E1.14e1: -AddonVisibleOnly runs one DLSS case ('visible') with the add-on in -AddonVisibleMode (OPTISCALER_ADDON_MODE).
    # -AddonVisibleConfig = no OPTISCALER_ADDON_* mode/upscaler/eval variables: the settings go into ReShade.ini, as a user would.
    # -AddonVisibleSeparateParams = the demo evaluates with a parameter block without creation keys. -AddonVisibleInject = add-on
    # test modes (OPTISCALER_ADDON_TEST_INJECT): no_copy (control, must FAIL), no_creation, format_mismatch, force_reset.
    [switch]$AddonVisibleOnly,
    [ValidateSet('visible', 'observe', 'off')][string]$AddonVisibleMode = 'visible',
    [switch]$AddonVisibleConfig,
    [switch]$AddonVisibleSeparateParams,
    # Only with -AddonVisibleConfig: OPTISCALER_ADDON_MODE set on top of the ini's Mode=<AddonVisibleMode>; the variable must win.
    [ValidateSet('', 'visible', 'observe')][string]$AddonVisibleEnvMode = '',
    [string]$AddonVisibleInject = '',
    # -AddonVisibleDemo = demo test mode (OPTISCALER_DEMO_TEST_MODE); -AddonVisibleResize = the demo resizes its window at frames 120/240.
    [ValidateSet('', 'render_vary', 'output_subrect', 'optimal_query', 'optimal_query_other', 'eval_pause', 'eval_pause_released', 'flags_change', 'second_feature', 'second_alternate', 'second_release', 'exposure_alternate', 'exposure_scale', 'exit_process', 'shutdown_thread', 'shutdown_inline', 'deferred_context', 'flags_change,exit_process')][string]$AddonVisibleDemo = '',
    [switch]$AddonVisibleResize,
    # -AddonVisibleQuietLog = the staged OptiScaler.ini names no LogLevel (a user's default), with -AddonVisibleConfig.
    [switch]$AddonVisibleQuietLog,
    # E1.14e1 step Q: -AddonVisibleReference = the demo renders a supersampled reference of the sampled frames and measures the
    # upscaler output and the trivial upscales against it (OPTISCALER_DEMO_REFERENCE=1); controls and criterion are asserted.
    # -AddonVisibleReferenceInputs = only the hashes of the upscaler inputs (the comparison run without the reference).
    [switch]$AddonVisibleReference,
    [switch]$AddonVisibleReferenceInputs,
    # E1.14e1 detector runs, for any case. -DebugLayers = D3D11/D3D12/DXGI debug layers in the demo, messages in debug-layers.txt
    # of the case results. -DebugControl = the demo's deliberate misuse for one detector (positive control).
    # -AppVerifier = run a copy of the demo named ngx_dlss_demo_av.exe (Application Verifier is enabled for that name only).
    [switch]$DebugLayers,
    [ValidateSet('', 'd3d11', 'd3d12', 'verifier', 'amdext', 'd3d12twice')][string]$DebugControl = '',
    [switch]$AppVerifier,
    # E1.11b: -AddonUpscaleActive is a modifier for any selector with a DLSS case (for example -ResizeDlssOnly): it sets the observer, core
    # init and upscale evaluate variables, turns the "zero events" checks of those three into positive checks of the evaluation, and follows
    # feature recreations. The contrast/DLSS discrimination rule is only applied by -AddonUpscaleEvalOnly (calibrated on that scene).
    [switch]$AddonUpscaleActive,
    # E1.11c: modifiers of the add-on evaluation (need -AddonUpscaleEvalOnly or -AddonUpscaleActive). -AddonUpscaleStateSentinel enters
    # every probed section (creation, sampled evaluate, control, release) with add-on sentinel objects bound, including state the core
    # disturbs and does not restore; -AddonUpscaleStateNoRestore = negative control: the add-on's work is not isolated from the caller's
    # context state, so with the sentinels the case must FAIL (without them nothing visible changes in this demo).
    # -AddonUpscaleInjectFailure fail|throw makes evaluate 240 fail / throw inside the isolated section (the case must FAIL; the
    # addon_upscale_state lines still show the state restored).
    [switch]$AddonUpscaleStateSentinel,
    [switch]$AddonUpscaleStateNoRestore,
    [ValidateSet('', 'fail', 'throw')][string]$AddonUpscaleInjectFailure = '',
    # E1.14a (only with -AddonUpscaleEvalOnly): native DX11 backend of the add-on's feature (OPTISCALER_ADDON_UPSCALER) and DLSS render
    # preset A..O (OPTISCALER_ADDON_DLSS_PRESET). Without -AddonUpscaler the variable is unset (FSR 2.2, log as before). Every
    # creation must then log addon_upscale_backend with actual = requested: a fallback never passes.
    # E1.14b: fsr21_12 ... dlssd_12 run the backend on D3D12 through OptiScaler's D3D11 -> D3D12 bridge; they are also accepted with
    # -AddonUpscaleCreateOnly (100 cycles of the whole bridge, with the handle census). -AddonFfxVersion (ffx_12 only) is the index
    # in the version list of the FFX DLL (OPTISCALER_ADDON_FFX_INDEX; the list is logged as addon_upscale_ffx_versions).
    [ValidateSet('', 'fsr22', 'fsr31', 'dlss', 'dlssd', 'xess', 'fsr21_12', 'fsr22_12', 'ffx_12', 'xess_12', 'dlss_12', 'dlssd_12')][string]$AddonUpscaler = '',
    [ValidatePattern('^[0-9]?$')][string]$AddonFfxVersion = '',
    [ValidatePattern('^[A-O]?$')][string]$AddonDlssPreset = '',
    # E1.14a (D12-D14): -AddonUpscaler dlssd also sets OPTISCALER_DEMO_DLSSD_GUIDES=1 (the demo publishes its G-buffer). The control
    # -AddonDlssdNoGuides leaves it unset and must FAIL with missing_dlssd_inputs.
    [switch]$AddonDlssdNoGuides,
    # The add-on refuses dlssd on DX11 (dlssd_dx11_blocked: NVIDIA's DLSS-RR 310.9.16 crashes there), so -AddonUpscaler dlssd FAILs
    # with that reason. -AddonDlssdForce sets OPTISCALER_ADDON_DLSSD_DX11_FORCE=1 to retest; without it the variable is cleared.
    [switch]$AddonDlssdForce,
    # E1.13 (C6): -AddonLifecycleOnly runs three DLSS cases (resource-resize-dlss, multi-swapchain, late-addon-resource) with the
    # NGX observer, readback, HUD locator, core init and the add-on evaluation all active (it implies -AddonUpscaleActive), with
    # -diagnostic-hud and HUD samples every 30 frames up to 300 (demo and add-on), and adds the lifecycle assertions. Controls:
    # -AddonHudNoTag (demo never tags), -AddonHudNoTagAfterResize (the textures recreated by a resize stay untagged),
    # -AddonNgxObserveOff (observer unset).
    [switch]$AddonLifecycleOnly,
    [switch]$AddonHudNoTagAfterResize,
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
    # E1.7b: -RenderDocIdentityOracle = the RenderDoc capture above PLUS tools\renderdoc_identity_oracle.py (qrenderdoc --python): for every
    # forward-view row of -RenderDocIdentitySample (a gbuffer-identity-sample.txt from an E1.6 identity run at the same frame / render
    # size / jitter) PixelHistory on the G-buffer slot-0 target and depth finds the last passing GBufferFill draw + SV_PrimitiveID, the
    # draw identity hash is rebuilt from the bound buffers / draw arguments / material constants with the E1.6 definition and compared.
    # Prints IDENTITY_ORACLE compared=N draw_mismatches=M prim_mismatches=K unresolved=U; FAILs if any mismatch / unresolved or
    # compared < -RenderDocOracleMinCompared. -RenderDocOracleMutation perturbs the COMPARISON INPUT only (None | ShiftX = query x+1 |
    # SwapHash = swap the expected hash of two rows); each mutation must FAIL. Files: identity-oracle-{pixels,mismatches}.txt.
    [switch]$RenderDocIdentityOracle,
    [string]$RenderDocIdentitySample = '',
    [ValidateSet('None', 'ShiftX', 'SwapHash')][string]$RenderDocOracleMutation = 'None',
    [ValidateRange(1, 100000)][int]$RenderDocOracleMinCompared = 300,
    [string]$RenderDocDir = 'C:\Program Files\RenderDoc',
    [switch]$StressFps,
    [switch]$ContinueOnError,
    [switch]$FastExit,
    # E1.2 negative control: the demo is started with OPTISCALER_DEMO_HIDE_DLSS=1 (DLSS treated as unavailable); every
    # -aamode dlss case is then EXPECTED to FAIL (aa_fallback / minimum NGX evaluations).
    [switch]$DiagnosticHideDlss,
    [string]$ShaderPath = '',
    # E1.14b2: opt-in frame generation cases of the add-on (Harness.FrameGen.ps1, runs and exits). -AddonFrameGenPresentMon =
    # PresentMon executable (asks for elevation) for the count that does not come from the add-on's log.
    [switch]$AddonFrameGenOnly,
    [string]$AddonFrameGenPresentMon = '',
    # The cases to run or replay (comma separated; default all). The others are reported as not selected in the summary.
    [string]$AddonFrameGenCase = '',

    # E1.14e1b: opt-in cases of OptiScaler's own menu in the add-on (Harness.Menu.ps1, runs and exits). Needs the window on
    # screen; posts keys to it, types nothing into the user's session.
    [switch]$AddonMenuOnly,
    [string]$AddonMenuCase = '',

    # E1.14f1: opt-in cases of NativeSR (Harness.NativeSR.ps1, runs and exits). Needs the window on screen and uses the real
    # mouse in the click cases.
    [switch]$AddonNativeSROnly,
    [string]$AddonNativeSRCase = '',

    # E1.14f: opt-in cases of the demo's scene bench (Harness.SceneBench.ps1, runs and exits). Needs no mouse or focus.
    # -SceneBenchReference is the demo built from the previous commit, for check B1.
    [switch]$SceneBenchOnly,
    [string]$SceneBenchCase = '',
    [string]$SceneBenchReference = '',

    # E1.14f: opt-in comparison of the upscalers on the scene bench (Harness.Compare.ps1, one case, runs and exits). Needs
    # the window on screen. -ComparePresentMon = PresentMon executable (asks for elevation) for the reported frame rates.
    [switch]$CompareOnly,
    [string]$ComparePresentMon = '',

    # E1.14f diagnostic round: what each bench effect writes and NativeSR's own capture (Harness.Diag.ps1, runs and exits).
    [switch]$DiagOnly,
    [string]$DiagCase = ''
)

# The case and reference switches of the self-contained modes would otherwise be ignored and the whole suite would start.
if ($DiagCase -and -not $DiagOnly) { throw '-DiagCase needs -DiagOnly' }
if ($ComparePresentMon -and -not $CompareOnly) { throw '-ComparePresentMon needs -CompareOnly' }
if (($SceneBenchCase -or $SceneBenchReference) -and -not $SceneBenchOnly) { throw '-SceneBenchCase and -SceneBenchReference need -SceneBenchOnly' }

# E1.12: mechanical extraction. The body of V2 now lives in dot-sourced parts under .\harness\ (run in THIS script scope, so
# $script: variables, $PSBoundParameters and the case loop behave exactly as in the monolith). Archived V2: archive\dx11-diagnostic-harness-V2.ps1.
# E1.7b: the oracle is the capture run plus an analysis step (Harness.RenderDoc.ps1 handles both).
if ($RenderDocIdentityOracle) { $RenderDocCaptureOnly = [switch]::Present }
$DemoRoot = $PSScriptRoot
$HarnessParts = Join-Path $PSScriptRoot 'harness'
if ($AddonLifecycleOnly) { $AddonUpscaleActive = [switch]::Present }
. (Join-Path $HarnessParts 'Harness.Prelude.ps1')
. (Join-Path $HarnessParts 'Harness.Cases.ps1')
. (Join-Path $HarnessParts 'Harness.Assert.Common.ps1')
. (Join-Path $HarnessParts 'Harness.Assert.Hud.ps1')
. (Join-Path $HarnessParts 'Harness.Assert.Output.ps1')
. (Join-Path $HarnessParts 'Harness.Assert.Visible.ps1')
. (Join-Path $HarnessParts 'Harness.IO.ps1')
. (Join-Path $HarnessParts 'Harness.Detectors.ps1')
. (Join-Path $HarnessParts 'Harness.RenderDoc.ps1')
if ($AddonFrameGenOnly) {   # E1.14b2: self-contained cases; nothing below applies to them
    . (Join-Path $HarnessParts 'Harness.FrameGen.ps1')
    exit $script:FrameGenExitCode
}
if ($AddonMenuOnly) {   # E1.14e1b: self-contained cases; nothing below applies to them
    . (Join-Path $HarnessParts 'Harness.Menu.ps1')
    exit $script:MenuExitCode
}
if ($AddonNativeSROnly) {   # E1.14f1: self-contained cases; nothing below applies to them
    . (Join-Path $HarnessParts 'Harness.NativeSR.ps1')
    exit $script:NativeSRExitCode
}
if ($SceneBenchOnly) {   # E1.14f scene bench: self-contained cases; nothing below applies to them
    . (Join-Path $HarnessParts 'Harness.SceneBench.ps1')
    exit $script:SceneBenchExitCode
}
if ($CompareOnly) {   # E1.14f upscaler comparison: self-contained case; nothing below applies to it
    . (Join-Path $HarnessParts 'Harness.Compare.ps1')
    exit $script:CompareExitCode
}
if ($DiagOnly) {   # E1.14f diagnostic round: self-contained cases; nothing below applies to them
    . (Join-Path $HarnessParts 'Harness.Diag.ps1')
    exit $script:DiagExitCode
}
if ($RenderDocCaptureOnly) { exit $script:RenderDocExitCode }   # E1.12: the part cannot exit the entry script itself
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
        . (Join-Path $HarnessParts 'Harness.Case.Env.ps1')
        try {
        try { . (Join-Path $HarnessParts 'Harness.Case.Launch.ps1') }
        finally { if ($AppVerifier -and -not $Replay -and $process) { Assert-NoVerifierStop $process $caseDirectory $case.Name $verifierStart } }
        . (Join-Path $HarnessParts 'Harness.Case.Load.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.Resize.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.Generic.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.SceneJitter.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.SceneMip.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.SceneSampling.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.Jitter.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.Pipeline.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.Temporal.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.GBuffer.ps1')
        . (Join-Path $HarnessParts 'Harness.Assert.NgxHud.ps1')
        $shutdownLines = @([IO.File]::ReadLines($addonPath) | Where-Object { $_.Contains('event=logger_shutdown') })
        # An abandoned bridge: no logger_shutdown (Harness.Assert.Generic.ps1 required the abandon summary with zero counters).
        if ($abandonInjected -and $shutdownLines.Count -eq 0) { }
        elseif ($shutdownLines.Count -lt 1 -or @($shutdownLines | Where-Object { $_ -notmatch 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count) {
            throw "$($case.Name): logger_shutdown missing or not clean ($($shutdownLines.Count) lines)"
        }
        Write-Output "LOGGER_SHUTDOWN case=$($case.Name) clean=$(if ($shutdownLines.Count) { 1 } else { 'abandoned' })"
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
    # E1.13: visible notice only (no PASS/FAIL change). OPTISCALER_PROBE_SHADER_BINDINGS is set only by the shader-bindings case.
    if (@($cases | ForEach-Object { $_.Name }) -notcontains 'shader-bindings') {
        Write-Output "SHADER_BINDINGS_NOT_IN_RUN cases=$(@($cases).Count): shader-bindings case and logging are not part of this run; it is NOT closing evidence on its own"
    }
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
