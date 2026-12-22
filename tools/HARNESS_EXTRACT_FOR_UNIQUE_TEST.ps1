<#
HARNESS_EXTRACT_FOR_UNIQUE_TEST.ps1 - one-off extract of dx11-diagnostic-harness-V3.ps1 (Harness.RenderDoc.ps1) for criterion D6:
which draw / primitive wrote each pixel of the ORIGINAL G-buffer pass, checked with RenderDoc on far more than the 300 pixels of E1.7b.
Requested by the user on 2026-12-22 (at most 3 iterations). Not part of any suite. Author: Opus 5.6.

It does only this:
  1. Reads the 320x180 identity map (event=gbuffer_identity_row) that a scene-jitter run already logged (-ReferenceLog).
  2. Uses an existing capture (-CaptureFile) or takes one (demo without ReShade, TAA + DLSS LOD bias, frame 120), and then checks
     jitter and scene_implicit_point lines against the reference log.
  3. Runs a generated copy of tools\renderdoc_identity_oracle.py (the original is not edited; every patch must match exactly once):
     - DEPTH_OWNER: depth target read back after every GBufferFill draw; the last draw that changed a pixel owns it (ALL pixels, draw only).
     - IDENTITY_ORACLE: PixelHistory (draw + primitive), ordered: one pixel per draw, one per draw/primitive pair, then the rest,
       until -BudgetSeconds or -MaxPixels.
Negative controls: -Mutation ShiftX | SwapHash (both must FAIL).
#>
param(
    [Parameter(Mandatory)][string]$ReferenceLog,
    [ValidateSet('forward', 'reverse')][string]$View = 'forward',
    [string]$CaptureFile = '',
    [string]$SourceRun = '',
    [ValidateSet('None', 'ShiftX', 'SwapHash')][string]$Mutation = 'None',
    [int]$MaxPixels = 0,
    [int]$BudgetSeconds = 1500,
    # PixelHistory rows are split as rows[ShardIndex::ShardCount] (after -MaxPixels) so several processes can share the work.
    [int]$ShardIndex = 0,
    [int]$ShardCount = 1,
    [string]$RenderDocDir = 'C:\Program Files\RenderDoc'
)
$ErrorActionPreference = 'Stop'
$demoRoot = Split-Path -Parent $PSScriptRoot
$root = (Resolve-Path (Join-Path $demoRoot '..\..')).Path
$ReferenceLog = (Resolve-Path -LiteralPath $ReferenceLog).Path
if ($CaptureFile) { $CaptureFile = (Resolve-Path -LiteralPath $CaptureFile).Path }
if ($SourceRun) { $SourceRun = (Resolve-Path -LiteralPath $SourceRun).Path }
$run = Join-Path $root "harness-runs\run-$(Get-Date -Format 'yyyyMMdd-HHmmss')$(if ($ShardCount -gt 1) { "-s$ShardIndex" })"
if (Test-Path -LiteralPath $run) { throw "run folder exists: $run" }
$case = Join-Path $run 'results\renderdoc-capture'
New-Item -ItemType Directory -Path $case | Out-Null
$summary = Join-Path $run 'harness-stdout.log'
function Say([string]$text) { Write-Output $text; [IO.File]::AppendAllText($summary, $text + "`r`n") }
$envNames = @('OPTISCALER_DEMO_TRACE', 'DONUT_MEDIA_PATH', 'OPTISCALER_DEMO_SCENE_JITTER_TEST', 'OPTISCALER_DEMO_SCENE_REVERSE_VIEW',
    'OPTISCALER_RENDERDOC_DLL', 'OPTISCALER_RENDERDOC_CAPTURE_TEMPLATE', 'OPTISCALER_RDC_FILE', 'OPTISCALER_RDC_OUT', 'OPTISCALER_ORACLE_SAMPLE',
    'OPTISCALER_ORACLE_PIXELS_OUT', 'OPTISCALER_ORACLE_MISMATCH_OUT', 'OPTISCALER_ORACLE_MUTATION', 'OPTISCALER_UT_BUDGET', 'OPTISCALER_UT_MAXPIXELS', 'OPTISCALER_UT_SHARD', 'OPTISCALER_UT_SHARDS')
$demo = $null; $qrd = $null; $exitCode = 1
try {
    Say "UNIQUE_TEST_BEGIN view=$View mutation=$Mutation shard=$ShardIndex/$ShardCount max_pixels=$MaxPixels reference=$ReferenceLog run=$run"
    # ---- 1. identity map -> ordered sample ----
    $width = 0; $rows = @{}; $refPoints = @{}; $refJitter = @{}; $refReverse = $false
    foreach ($l in [IO.File]::ReadLines($ReferenceLog)) {
        if ($l.Contains('event=gbuffer_identity_row ') -and $l -match '\brow=(\d+) width=(\d+) data=([0-9A-FIU]+)$') { $width = [int]$Matches[2]; $rows[[int]$Matches[1]] = $Matches[3] }
        elseif ($l -match '\bframe=(\d+) event=scene_implicit_point index=(\d+) (.*)$') { $refPoints["$($Matches[1]):$($Matches[2])"] = $Matches[3] }
        elseif ($l -match '\bframe=(\d+) event=frame mode=\S+ .*? jitter=(\S+) ') { $refJitter[$Matches[1]] = $Matches[2] }
        if ($l.Contains('view=reverse')) { $refReverse = $true }
    }
    if ($rows.Count -ne 180 -or $width -ne 320) { throw "reference identity map is ${width}x$($rows.Count), expected 320x180" }
    if ($refReverse -ne ($View -eq 'reverse')) { throw "reference log view does not match -View $View" }
    $order = 0..57599; $rng = New-Object Random 20261222
    for ($i = 57599; $i -gt 0; --$i) { $j = $rng.Next(0, $i + 1); $t = $order[$i]; $order[$i] = $order[$j]; $order[$j] = $t }
    $seenDraw = @{}; $seenPair = @{}
    $byDraw = New-Object Collections.Generic.List[string]; $byPair = New-Object Collections.Generic.List[string]; $rest = New-Object Collections.Generic.List[string]
    foreach ($p in $order) {
        $x = $p % 320; $y = [int][math]::Floor($p / 320); $d = $rows[$y].Substring($x * 29, 29)
        $hash = $d.Substring(17, 8); $pair = $d.Substring(9, 16)
        if (-not $seenDraw.ContainsKey($hash)) { $seenDraw[$hash] = 1; $seenPair[$pair] = 1; $set = 'draw'; $list = $byDraw }
        elseif (-not $seenPair.ContainsKey($pair)) { $seenPair[$pair] = 1; $set = 'pair'; $list = $byPair }
        else { $set = 'rest'; $list = $rest }
        $list.Add("event=gbuffer_identity_sample set=$set view=$View x=$x y=$y kind=$($d[0]) material=$([Convert]::ToInt32($d.Substring(1, 8), 16)) primitive=$([Convert]::ToInt32($d.Substring(9, 8), 16)) draw_hash=$hash count=$([Convert]::ToInt32($d.Substring(25, 4), 16))")
    }
    $sample = Join-Path $case 'identity-full-sample.txt'
    [IO.File]::WriteAllLines($sample, [string[]](@($byDraw) + @($byPair) + @($rest)), [Text.Encoding]::ASCII)
    Say "UNIQUE_TEST_SAMPLE rows=$($byDraw.Count + $byPair.Count + $rest.Count) visible_draws=$($seenDraw.Count) visible_pairs=$($seenPair.Count)"

    # ---- 2. capture (only when none is given) ----
    foreach ($n in $envNames) { [Environment]::SetEnvironmentVariable($n, $null, 'Process') }
    if (-not $CaptureFile) {
        if (-not $SourceRun) { throw 'taking a capture needs -SourceRun <harness-runs\run-*> (exe, DLL and shaders are read from it)' }
        $stage = Join-Path $run 'renderdoc-app'; $dxbc = Join-Path $run 'donut\shaders\dxbc'
        New-Item -ItemType Directory -Path $stage, $dxbc | Out-Null
        foreach ($f in @('ngx_dlss_demo.exe', 'nvngx_dlss.dll')) { Copy-Item -LiteralPath (Join-Path $SourceRun "app\$f") -Destination $stage }
        Copy-Item -Path (Join-Path $SourceRun 'donut\shaders\dxbc\*') -Destination $dxbc -Recurse
        $exe = Join-Path $stage 'ngx_dlss_demo.exe'
        $envSet = @{ OPTISCALER_DEMO_TRACE = '1'; DONUT_MEDIA_PATH = (Join-Path $demoRoot 'media'); OPTISCALER_DEMO_SCENE_JITTER_TEST = '1'
            OPTISCALER_RENDERDOC_DLL = (Join-Path $RenderDocDir 'renderdoc.dll'); OPTISCALER_RENDERDOC_CAPTURE_TEMPLATE = (Join-Path $case 'scene') }
        if ($View -eq 'reverse') { $envSet['OPTISCALER_DEMO_SCENE_REVERSE_VIEW'] = '1' }
        foreach ($n in $envSet.Keys) { [Environment]::SetEnvironmentVariable($n, $envSet[$n], 'Process') }
        $demo = Start-Process -FilePath $exe -WorkingDirectory $stage -PassThru -ArgumentList '-d3d11 -width 320 -height 180 -aamode temporal -diagnostic-ldr -diagnostic-lod-bias-like-dlss 640 -diagnostic-renderdoc-capture-frame 120'
        $null = $demo.Handle
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt 60) {
            if ($demo.HasExited) { throw "demo exited early: $($demo.ExitCode)" }
            if (@(Get-ChildItem -LiteralPath $case -Filter '*.rdc' -File).Count) { Start-Sleep -Milliseconds 1500; break }
            Start-Sleep -Milliseconds 250
        }
        $demo.Refresh()
        $foreign = @($demo.Modules | Where-Object { $_.ModuleName -match 'ReShade|OptiScaler' -or ($_.ModuleName -ieq 'dxgi.dll' -and (Split-Path -Parent $_.FileName) -ieq $stage) }).Count
        if (-not $demo.CloseMainWindow() -or -not $demo.WaitForExit(20000)) { throw 'demo did not close' }
        $rdc = @(Get-ChildItem -LiteralPath $case -Filter '*.rdc' -File)
        if ($rdc.Count -ne 1) { throw "expected one capture, found $($rdc.Count)" }
        $CaptureFile = $rdc[0].FullName
        $trace = @(Get-ChildItem -LiteralPath $stage -Filter 'TemporalInputs_*.log')
        if ($trace.Count -ne 1) { throw "expected one demo trace, found $($trace.Count)" }
        Copy-Item -LiteralPath $trace[0].FullName -Destination $case
        $points = 0; $pointDiff = 0; $jit = 0; $jitDiff = 0; $traceEnd = 0; $jit120 = 0
        foreach ($l in [IO.File]::ReadLines($trace[0].FullName)) {
            if ($l -match '\bframe=(\d+) event=scene_implicit_point index=(\d+) (.*)$') { ++$points; if ($refPoints["$($Matches[1]):$($Matches[2])"] -cne $Matches[3]) { ++$pointDiff } }
            elseif ($l -match '\bframe=(\d+) event=frame mode=\S+ .*? jitter=(\S+) ' -and $refJitter.ContainsKey($Matches[1])) { ++$jit; if ($Matches[1] -eq '120') { $jit120 = 1 }; if ($refJitter[$Matches[1]] -cne $Matches[2]) { ++$jitDiff } }
            elseif ($l -match 'event=trace_end lines=\d+ write_failed=0$') { ++$traceEnd }
        }
        Say "UNIQUE_TEST_CAPTURE exit=$($demo.ExitCode) trace_end_ok=$traceEnd reshade_modules=$foreign points=$points/$($refPoints.Count) point_diff=$pointDiff jitter_common=$jit jitter_diff=$jitDiff has_frame_120=$jit120 exe_sha256=$((Get-FileHash -LiteralPath $exe).Hash)"
        if ($demo.ExitCode -ne 0 -or $traceEnd -ne 1 -or $foreign -ne 0 -or $points -lt 1 -or $points -ne $refPoints.Count -or $pointDiff -ne 0 -or $jit -lt 10 -or $jitDiff -ne 0 -or -not $jit120) { throw 'capture is not equivalent to the reference run' }
    }
    Say "UNIQUE_TEST_RDC path=$CaptureFile sha256=$((Get-FileHash -LiteralPath $CaptureFile).Hash)"

    # ---- 3. oracle: generated copy of the E1.7b script ----
    $py = [IO.File]::ReadAllText((Join-Path $demoRoot 'tools\renderdoc_identity_oracle.py')).Replace("`r`n", "`n")
    $depthPhase = @'
    # ---- UNIQUE_TEST: owner draw of every pixel from depth changes, then the PixelHistory budget ----
    import time
    n = width * height
    ctl.SetFrameEvent(draws[0].eventId - 1, True)
    sub0 = rd.Subresource(0, 0, 0)

    def depth_words():
        data = bytes(ctl.GetTextureData(depth, sub0))
        if len(data) != n * 4:
            raise RuntimeError("depth_readback_size %d" % len(data))
        return [w & 0x00FFFFFF for w in struct.unpack("<%dI" % n, data)]

    previous = depth_words()
    owner = [0] * n
    for d in draws:
        ctl.SetFrameEvent(d.eventId, True)
        current = depth_words()
        if current != previous:
            for p in range(n):
                if current[p] != previous[p]:
                    owner[p] = d.eventId
        previous = current
    own_ok = own_bad = own_none = 0
    owned = set()
    owner_lines = []
    for r in work:
        eid = owner[r["qy"] * width + r["qx"]]
        if eid == 0:
            own_none += 1
            owner_lines.append("NO_OWNER x=%d y=%d expected=%s" % (r["x"], r["y"], r["hash"]))
        elif draw_info[eid]["hash"] == r["hash"]:
            own_ok += 1
            owned.add(r["hash"])
        else:
            own_bad += 1
            owner_lines.append("OWNER_MISMATCH x=%d y=%d expected=%s got=%s eid=%d" % (r["x"], r["y"], r["hash"], draw_info[eid]["hash"], eid))
    write_file(out_path + ".owner-mismatches.txt", ["# rows=%d" % len(owner_lines)] + owner_lines)
    emit("DEPTH_OWNER compared=%d equal=%d mismatches=%d no_owner=%d distinct_draws=%d depth_format=%s" % (
        len(work), own_ok, own_bad, own_none, len(owned), tex[depth].format.Name()))
    ctl.SetFrameEvent(draws[-1].eventId, True)
    limit = int(os.environ.get("OPTISCALER_UT_MAXPIXELS", "0"))
    if limit > 0:
        work = work[:limit]
    work = work[int(os.environ["OPTISCALER_UT_SHARD"])::int(os.environ["OPTISCALER_UT_SHARDS"])]
    started = time.time()
    budget = float(os.environ.get("OPTISCALER_UT_BUDGET", "0"))
    done_rows = 0

'@
    $patches = @(
        @('if r["view"] == "forward" and r["kind"] == "I"', "if r[`"view`"] == `"$View`" and r[`"kind`"] == `"I`""),
        @("    sub = rd.Subresource(0, 0, 0)`n", ($depthPhase.Replace("`r`n", "`n") + "    sub = rd.Subresource(0, 0, 0)`n")),
        @("    for r in work:`n        m = last_passing(rt0,", "    for r in work:`n        if time.time() - started > budget:`n            work = work[:done_rows]`n            break`n        done_rows += 1`n        m = last_passing(rt0,"),
        @("    write_file(pixels_out, pixel_lines)`n", "    pairs = set((r[`"hash`"], r[`"primitive`"]) for r in work)`n    emit(`"UNIQUE_TEST_HISTORY rows=%d distinct_draws=%d distinct_pairs=%d seconds=%.1f`" % (len(work), len(set(r[`"hash`"] for r in work)), len(pairs), time.time() - started))`n    write_file(pixels_out, pixel_lines)`n"))
    foreach ($patch in $patches) {
        if (([regex]::Matches($py, [regex]::Escape($patch[0]))).Count -ne 1) { throw "oracle patch does not match exactly once: $($patch[0])" }
        $py = $py.Replace($patch[0], $patch[1])
    }
    $pyFile = Join-Path $case 'oracle-generated.py'
    [IO.File]::WriteAllText($pyFile, $py, [Text.Encoding]::ASCII)
    $log = Join-Path $case 'identity-oracle.txt'
    $envSet = @{ OPTISCALER_RDC_FILE = $CaptureFile; OPTISCALER_RDC_OUT = $log; OPTISCALER_ORACLE_SAMPLE = $sample; OPTISCALER_ORACLE_MUTATION = $Mutation
        OPTISCALER_ORACLE_PIXELS_OUT = (Join-Path $case 'identity-oracle-pixels.txt'); OPTISCALER_ORACLE_MISMATCH_OUT = (Join-Path $case 'identity-oracle-mismatches.txt')
        OPTISCALER_UT_BUDGET = "$BudgetSeconds"; OPTISCALER_UT_MAXPIXELS = "$MaxPixels"; OPTISCALER_UT_SHARD = "$ShardIndex"; OPTISCALER_UT_SHARDS = "$ShardCount" }
    foreach ($n in $envSet.Keys) { [Environment]::SetEnvironmentVariable($n, $envSet[$n], 'Process') }
    $qrd = Start-Process -FilePath (Join-Path $RenderDocDir 'qrenderdoc.exe') -ArgumentList "--python `"$pyFile`"" -PassThru
    if (-not $qrd.WaitForExit(($BudgetSeconds + 300) * 1000)) { throw "qrenderdoc exceeded $($BudgetSeconds + 300) s" }
    if (-not (Test-Path -LiteralPath $log)) { throw 'qrenderdoc wrote no oracle log' }
    $lines = [IO.File]::ReadAllLines($log)
    foreach ($l in $lines) { if ($l -match '^(ORACLE_ERROR|ORACLE_GROUP|ORACLE_DRAWS|ORACLE_INPUT|ORACLE_MUTATION|DEPTH_OWNER|UNIQUE_TEST_HISTORY|ORACLE_SETS|IDENTITY_ORACLE|ORACLE_DONE)') { Say $l } }
    if ($lines -match '^ORACLE_ERROR') { throw 'oracle error' }
    $own = @($lines -match '^DEPTH_OWNER '); $id = @($lines -match '^IDENTITY_ORACLE ')
    if ($own.Count -ne 1 -or $id.Count -ne 1) { throw 'missing result lines' }
    if ($own[0] -notmatch "compared=57600 equal=57600 mismatches=0 no_owner=0 distinct_draws=$($seenDraw.Count) ") { throw "DEPTH_OWNER failed: $($own[0])" }
    if ($id[0] -notmatch 'compared=([1-9]\d*) draw_mismatches=0 prim_mismatches=0 unresolved=0 material_mismatches=0 depth_vs_color_disagree=0 ') { throw "IDENTITY_ORACLE failed: $($id[0])" }
    Say 'UNIQUE_TEST_RESULT PASS'
    $exitCode = 0
}
catch { Say "UNIQUE_TEST_RESULT FAIL $($_.Exception.Message)" }
finally {
    foreach ($p in @($demo, $qrd)) { if ($p) { $p.Refresh(); if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } } }
    foreach ($n in $envNames) { [Environment]::SetEnvironmentVariable($n, $null, 'Process') }
}
exit $exitCode
