# Harness.Prelude.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Replay setup, parameter validation, environment save (script scope). Original V2 lines 110-207 moved as-is (only $PSScriptRoot -> $DemoRoot).
$ErrorActionPreference = 'Stop'
$Replay = [bool]$ReplayDir
if ($Replay) {
    if ($Executable -or $OutputPath) { throw '-ReplayDir cannot be combined with -Executable/-OutputPath' }
    if (-not (Test-Path -LiteralPath $ReplayDir -PathType Container)) { throw "ReplayDir does not exist: $ReplayDir" }
    # Some assertions (scene-jitter) re-read the static Sponza source textures; MediaPath defaults to <demo repo>\media (read-only).
    if (-not $MediaPath) { $MediaPath = Join-Path $DemoRoot 'media' }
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
if (-not $ChangedPixelsFile) { $ChangedPixelsFile = Join-Path $DemoRoot 'evidence\scene-profile-changed-pixels.txt' }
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
    'OPTISCALER_DEMO_GPU_PIPELINE_TEST', 'OPTISCALER_DEMO_MULTISWAP_TEST', 'OPTISCALER_DEMO_SECOND_DEVICE_TEST',
    'OPTISCALER_DEMO_LATE_ADDON_PATH', 'OPTISCALER_DEMO_OUTPUT_TEST', 'OPTISCALER_DEMO_INFLUENCE_TEST',
    'OPTISCALER_DEMO_TAA_HISTORY_TEST', 'OPTISCALER_DEMO_TAA_INFLUENCE_TEST',
    'OPTISCALER_DEMO_DLSS_RESIZE_SYNC_TEST', 'OPTISCALER_DEMO_RESIZE_BINDING_TEST',
    'OPTISCALER_DEMO_GBUFFER_CONTENT_TEST', 'OPTISCALER_DEMO_GBUFFER_REFERENCE_TEST',
    'OPTISCALER_DEMO_JITTER_RASTER_TEST', 'OPTISCALER_DEMO_GBUFFER_JITTER_TEST',
    'OPTISCALER_DEMO_SCENE_JITTER_TEST', 'OPTISCALER_DEMO_SCENE_MIP_TEST',
    'OPTISCALER_DEMO_SCENE_COVERAGE_TEST', 'OPTISCALER_DEMO_HIDE_DLSS', 'DONUT_MEDIA_PATH',
    'OPTISCALER_DEMO_SCENE_OPAQUE_CEILING', 'OPTISCALER_DEMO_SCENE_REVERSE_VIEW', 'OPTISCALER_DEMO_GBUFFER_IDENTITY', 'OPTISCALER_ADDON_NGX_OBSERVE', 'OPTISCALER_ADDON_NGX_READBACK', 'OPTISCALER_ADDON_HUD_OBSERVE', 'OPTISCALER_DEMO_HUD_NO_TAG', 'OPTISCALER_DEMO_HUD_EXTRA_FRAMES', 'OPTISCALER_ADDON_HUD_EXTRA_FRAMES', 'OPTISCALER_ADDON_CORE_INIT', 'OPTISCALER_ADDON_UPSCALE_CREATE', 'OPTISCALER_ADDON_UPSCALE_EVAL', 'OPTISCALER_ADDON_UPSCALER', 'OPTISCALER_ADDON_DLSS_PRESET', 'OPTISCALER_ADDON_FFX_INDEX', 'OPTISCALER_DEMO_DLSSD_GUIDES', 'OPTISCALER_ADDON_DLSSD_DX11_FORCE',
    'OPTISCALER_ADDON_MODE', 'OPTISCALER_ADDON_TEST_INJECT', 'OPTISCALER_DEMO_OUTPUT_HASH', 'OPTISCALER_DEMO_EVAL_SEPARATE_PARAMS', 'OPTISCALER_DEMO_TEST_MODE', 'OPTISCALER_DEMO_DEBUG_LAYERS', 'OPTISCALER_DEMO_DEBUG_CONTROL',
    'OPTISCALER_RENDERDOC_DLL', 'OPTISCALER_RENDERDOC_CAPTURE_TEMPLATE')
$previousEnvironment = @{}
foreach ($name in $environmentNames) {
    $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}

