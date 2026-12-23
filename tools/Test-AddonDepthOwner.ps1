<#
.SYNOPSIS
Checks the add-on's "which draw wrote each pixel" map (no RenderDoc) against the demo's identity map of the same run.

.DESCRIPTION
The add-on (OPTISCALER_ADDON_DEPTH_OWNER=1) reads depth and render target 0 after every draw of the original G-buffer pass of
demo frame 120 and logs, per pixel, the ordinal of the last draw that changed either of them. The demo (scene-jitter with coverage capture)
logs event=gbuffer_identity_row (draw hash per pixel) and, with the same variable, event=gbuffer_identity_draw (draw table).
The two passes number their draws differently, so each add-on draw is mapped to a demo draw hash by
(first_index, vertex_offset, index_count, first_instance). All pixels are compared. Instanced draws cannot be mapped (FAIL).
The demo trace must show frame 120 rendered with DLSS and no aa_fallback.

Prints: DEPTH_OWNER_ADDON compared= equal= mismatches= no_owner= distinct_draws= verdict=PASS|FAIL   (exit 0 / 1).
no_owner counts all pixels without an owner; a background pixel is equal only if it has no owner.

Limits: a draw with the same depth and the same color as the pixel is not seen; draws, not triangles; less independent than RenderDoc (the hashes come from the demo).

.PARAMETER RunDir
Mode 1 (compare only): a harness-runs\run-* folder (or any folder) holding one TemporalInputs_*.log and one
OptiScaler-ReShade_*.log, searched recursively under results\scene-jitter or the folder itself.

.PARAMETER ShiftPixels
Negative control: shifts the add-on map right by this many pixels (wrapping in the row). Must FAIL.

.PARAMETER ReverseView
Mode 2 (no -RunDir): runs the reverse camera view (-SceneReverseView).

.PARAMETER RenderSize
Expected render size of the identity map, 320x180 (window 640x360) or 640x360 (window 1280x720). Mode 2 sets
OPTISCALER_HARNESS_WINDOW for the latter; the harness must honour that variable or the size check FAILs.

.PARAMETER TimeoutMinutes
Mode 2: wall-clock limit of the harness run; on timeout its process tree is killed and the result is FAIL.

.EXAMPLE
powershell -NoProfile -File Test-AddonDepthOwner.ps1 -RunDir ..\..\..\harness-runs\run-20261223-120000
.EXAMPLE
powershell -NoProfile -File Test-AddonDepthOwner.ps1 -ReverseView -RenderSize 320x180
#>
[CmdletBinding()]
param(
    [string]$RunDir = '',
    [int]$ShiftPixels = 0,
    [switch]$ReverseView,
    [ValidateSet('320x180', '640x360')][string]$RenderSize = '320x180',
    [ValidateRange(1, 120)][int]$TimeoutMinutes = 15
)
$ErrorActionPreference = 'Stop'

function Get-OneLog([string]$Root, [string]$Pattern) {
    $scene = Join-Path $Root 'results\scene-jitter'
    if (Test-Path -LiteralPath $scene -PathType Container) { $Root = $scene }
    $found = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter $Pattern)
    if ($found.Count -ne 1) { throw "expected one $Pattern under $Root, found $($found.Count)" }
    return $found[0].FullName
}

function Compare-DepthOwner([string]$Root) {
    $trace = Get-OneLog $Root 'TemporalInputs_*.log'
    $addon = Get-OneLog $Root 'OptiScaler-ReShade_*.log'

    $demoRows = @{}; $demoDraws = @{}; $demoWidth = 0; $dlss = 0; $fallback = 0
    foreach ($l in [IO.File]::ReadLines($trace)) {
        if ($l.Contains('event=gbuffer_identity_row ')) {
            if ($l -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-FIU]+)$') { throw 'malformed gbuffer_identity_row' }
            $y = [int]$Matches[1]; $w = [int]$Matches[2]
            if ($demoRows.ContainsKey($y) -or ($demoWidth -and $w -ne $demoWidth) -or $Matches[3].Length -ne $w * 29) { throw "bad or duplicate identity row $y" }
            $demoWidth = $w; $demoRows[$y] = $Matches[3]
        }
        elseif ($l -match '\bevent=gbuffer_identity_draw ordinal=\d+ draw_hash=([0-9A-F]{8}) first_index=(\d+) vertex_offset=(-?\d+) index_count=(\d+) first_instance=(\d+) instances=(\d+)$') {
            $key = "$($Matches[2]),$($Matches[3]),$($Matches[4]),$($Matches[5])"
            if ($demoDraws.ContainsKey($key)) { throw "duplicate demo draw $key" }
            $demoDraws[$key] = $Matches[1]
        }
        elseif ($l -match '\bframe=120 event=frame mode=DLSS ') { ++$dlss }
        elseif ($l.Contains('event=aa_fallback ')) { ++$fallback }
    }
    if ($dlss -ne 1 -or $fallback -ne 0) { throw "not a real DLSS run (frame 120 DLSS lines=$dlss aa_fallback=$fallback)" }
    if ($demoRows.Count -eq 0) { throw 'no identity rows in the demo trace' }
    if ($demoDraws.Count -eq 0) { throw 'no gbuffer_identity_draw lines (run the demo with OPTISCALER_ADDON_DEPTH_OWNER=1)' }
    $height = $demoRows.Count
    if ("${demoWidth}x$height" -ne $RenderSize) { throw "identity map is ${demoWidth}x$height, expected $RenderSize" }

    $chunks = @{}; $draws = @{}; $results = New-Object Collections.Generic.List[string]
    foreach ($l in [IO.File]::ReadLines($addon)) {
        if (-not $l.Contains('event=addon_depth_owner')) { continue }
        if ($l -match '\bevent=addon_depth_owner_row row=(\d+) x=(\d+) width=(\d+) data=([0-9A-F]+)$') {
            if ([int]$Matches[3] -ne $demoWidth) { throw "add-on width $($Matches[3]) differs from demo width $demoWidth" }
            $key = "$([int]$Matches[1]):$([int]$Matches[2])"
            if ($chunks.ContainsKey($key)) { throw "duplicate add-on row chunk $key" }
            $chunks[$key] = $Matches[4]
        }
        elseif ($l -match '\bevent=addon_depth_owner_draw ordinal=(\d+) kind=(\w+) first_index=(\d+) vertex_offset=(-?\d+) index_count=(\d+) first_instance=(\d+) instances=(\d+)$') {
            $draws[[int]$Matches[1]] = @{ Kind = $Matches[2]; Key = "$($Matches[3]),$($Matches[4]),$($Matches[5]),$($Matches[6])"; Instances = [int]$Matches[7] }
        }
        elseif ($l -match '\bevent=addon_depth_owner frame=') { $results.Add($l) }
    }
    if ($results.Count -ne 1) { throw "expected one addon_depth_owner result, got $($results.Count)" }
    if ($results[0] -notmatch '\bframe=120 draws=(\d+) pixels=(\d+) owned=(\d+) no_owner=(\d+) distinct_draws=\d+ depth_format=\d+ status=ok$') { throw "add-on result is not ok: $($results[0])" }
    $total = $demoWidth * $height
    if ([int]$Matches[2] -ne $total) { throw "wrong pixel total: add-on $($Matches[2]), demo $total" }
    if ($draws.Count -ne [int]$Matches[1]) { throw "add-on draw table has $($draws.Count) of $($Matches[1]) draws" }
    $claimedNoOwner = [int]$Matches[4]

    # Add-on ordinal -> demo hash ('' = unmapped: a pixel owned by it is a mismatch).
    $hashOf = @{}
    foreach ($o in $draws.Keys) {
        $d = $draws[$o]
        $hashOf[$o] = ''
        if ($d.Kind -eq 'indexed' -and $d.Instances -eq 1 -and $demoDraws.ContainsKey($d.Key)) { $hashOf[$o] = $demoDraws[$d.Key] }
    }

    $compared = 0; $equal = 0; $mismatch = 0; $noOwner = 0; $rawNoOwner = 0; $owners = @{}
    for ($y = 0; $y -lt $height; ++$y) {
        if (-not $demoRows.ContainsKey($y)) { throw "missing demo identity row $y" }
        $sb = New-Object Text.StringBuilder
        for ($x = 0; $x -lt $demoWidth; $x += 256) {
            $key = "${y}:$x"
            if (-not $chunks.ContainsKey($key)) { throw "missing add-on row chunk $key" }
            if ($chunks[$key].Length -ne [math]::Min(256, $demoWidth - $x) * 3) { throw "wrong add-on row chunk length $key" }
            [void]$sb.Append($chunks[$key])
        }
        $row = $sb.ToString()
        $ids = New-Object int[] $demoWidth
        for ($x = 0; $x -lt $demoWidth; ++$x) { $ids[$x] = [Convert]::ToInt32($row.Substring($x * 3, 3), 16); if (-not $ids[$x]) { ++$rawNoOwner } }
        $data = $demoRows[$y]
        for ($x = 0; $x -lt $demoWidth; ++$x) {
            $owner = $ids[(($x - $ShiftPixels) % $demoWidth + $demoWidth) % $demoWidth]
            $kind = $data[$x * 29]
            ++$compared
            if ($owner -eq 0) { ++$noOwner; if ($kind -ceq 'B') { ++$equal } else { ++$mismatch } ; continue }
            if (-not $hashOf.ContainsKey($owner)) { throw "owner ordinal $owner is not in the add-on draw table" }
            $owners[$owner] = 1
            if (($kind -ceq 'I' -or $kind -ceq 'A') -and $hashOf[$owner] -ceq $data.Substring($x * 29 + 17, 8)) { ++$equal } else { ++$mismatch }
        }
    }
    if ($rawNoOwner -ne $claimedNoOwner) { throw "add-on rows hold $rawNoOwner unowned pixels, result line says $claimedNoOwner" }
    return @{ Compared = $compared; Equal = $equal; Mismatch = $mismatch; NoOwner = $noOwner; Distinct = $owners.Count; Total = $total }
}

function Invoke-SceneJitterRun {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
    $unified = Join-Path $root 'unified-dx11-harness.ps1'
    $harnessArgs = '-SceneJitterOnly -SceneCoverageCapture'
    if ($ReverseView) { $harnessArgs += ' -SceneReverseView' }
    $window = $null
    if ($RenderSize -eq '640x360') { $window = '1280x720' }
    $old = @{}
    foreach ($n in @('OPTISCALER_ADDON_DEPTH_OWNER', 'OPTISCALER_HARNESS_WINDOW')) { $old[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    $temp = Join-Path ([IO.Path]::GetTempPath()) "depth-owner-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$PID"
    New-Item -ItemType Directory -Path $temp | Out-Null
    $in = Join-Path $temp 'stdin.txt'; $out = Join-Path $temp 'stdout.log'; $err = Join-Path $temp 'stderr.log'
    New-Item -ItemType File -Path $in | Out-Null
    try {
        [Environment]::SetEnvironmentVariable('OPTISCALER_ADDON_DEPTH_OWNER', '1', 'Process')
        [Environment]::SetEnvironmentVariable('OPTISCALER_HARNESS_WINDOW', $window, 'Process')
        $arguments = "-NoProfile -NonInteractive -InputFormat None -ExecutionPolicy Bypass -File `"$unified`" -SkipOptiBuild -SkipDemoBuild -FastExit -HarnessArgs `"$harnessArgs`""
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -PassThru -NoNewWindow `
            -RedirectStandardInput $in -RedirectStandardOutput $out -RedirectStandardError $err
        $null = $p.Handle
        if (-not $p.WaitForExit($TimeoutMinutes * 60000)) {
            & taskkill.exe /T /F /PID $p.Id | Out-Null
            throw "HUNG: harness exceeded $TimeoutMinutes minutes (output $out)"
        }
        $run = $null
        foreach ($l in [IO.File]::ReadLines($out)) { if ($l -match '^UNIFIED_START .* run_root=(.+)$') { $run = $Matches[1].Trim() } }
        if (-not $run) { throw "harness printed no run folder (output $out)" }
        Write-Host "DEPTH_OWNER_RUN path=$run harness_exit=$($p.ExitCode) output=$out"
        if ($p.ExitCode -ne 0) { throw "harness failed with exit $($p.ExitCode)" }
        return $run
    }
    finally {
        foreach ($n in $old.Keys) { [Environment]::SetEnvironmentVariable($n, $old[$n], 'Process') }
    }
}

$r = @{ Compared = 0; Equal = 0; Mismatch = 0; NoOwner = 0; Distinct = 0; Total = 0 }
$reason = ''
try {
    if (-not $RunDir) { $RunDir = Invoke-SceneJitterRun }
    $r = Compare-DepthOwner ((Resolve-Path -LiteralPath $RunDir).Path)
}
catch { $reason = $_.Exception.Message }
$pass = (-not $reason) -and $r.Compared -gt 0 -and $r.Compared -eq $r.Total -and $r.Mismatch -eq 0 -and $r.Equal -eq $r.Compared
if ($reason) { Write-Output "DEPTH_OWNER_ADDON_ERROR $reason" }
$verdict = 'FAIL'
if ($pass) { $verdict = 'PASS' }
Write-Output "DEPTH_OWNER_ADDON compared=$($r.Compared) equal=$($r.Equal) mismatches=$($r.Mismatch) no_owner=$($r.NoOwner) distinct_draws=$($r.Distinct) verdict=$verdict"
if ($pass) { exit 0 }
exit 1
