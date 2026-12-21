# Harness.RenderDoc.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: -RenderDocCaptureOnly branch (runs and exits). Original V2 lines 571-833 moved as-is (only $PSScriptRoot -> $DemoRoot).
# E1.7a: -RenderDocCaptureOnly. Launches the demo WITHOUT ReShade / the add-on (separate stage folder "renderdoc-app" beside the
# results folder: exe + non-ReShade DLLs only; the shader search walks up to <run>\donut\shaders\dxbc), with RenderDoc loaded
# in-process by the demo (-diagnostic-renderdoc-capture-frame N, renderdoc_app.h API; renderdoccmd cannot target a frame number).
# The .rdc is written next to the case results. Asserts RDC_CAPTURE frame=<N> rdc_bytes>0 events>0 reshade_loaded=0; opens the
# capture with qrenderdoc --python tools\renderdoc_list_events.py. E1.7b: with -RenderDocIdentityOracle it also runs
# tools\renderdoc_identity_oracle.py and fails on any IDENTITY_ORACLE mismatch. Any failure (e.g. frame never reached) -> FAIL + exit 1.
if ($RenderDocCaptureOnly) {
    if ($Replay) { throw '-RenderDocCaptureOnly cannot be combined with -ReplayDir' }
    foreach ($boundName in $PSBoundParameters.Keys) {
        if ($boundName -ne 'RenderDocCaptureOnly' -and $boundName -match 'Only$|^Scene|^GBufferIdentityOff$|^IdentityHashReferenceLog$|^StressFps$|^DiagnosticHideDlss$') {
            throw "-RenderDocCaptureOnly cannot be combined with -$boundName"
        }
    }
    if ($RenderDocIdentityOracle) {
        if ($RenderDocControlNoCapture) { throw '-RenderDocIdentityOracle cannot be combined with -RenderDocControlNoCapture' }
        if ($RenderDocAaMode -ne 'temporal') { throw '-RenderDocIdentityOracle needs -RenderDocAaMode temporal (NGX does not start under RenderDoc)' }
        if (-not $RenderDocIdentitySample -or -not (Test-Path -LiteralPath $RenderDocIdentitySample -PathType Leaf)) { throw "-RenderDocIdentityOracle needs -RenderDocIdentitySample <gbuffer-identity-sample.txt> (got '$RenderDocIdentitySample')" }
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
        $rdScript = Join-Path $DemoRoot 'tools\renderdoc_list_events.py'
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
        # E1.7b: identity oracle (qrenderdoc --python tools\renderdoc_identity_oracle.py) on the capture just taken.
        $rdOracleFailure = ''
        if ($RenderDocIdentityOracle) {
            $rdOracleScript = Join-Path $DemoRoot 'tools\renderdoc_identity_oracle.py'
            if (-not (Test-Path -LiteralPath $rdOracleScript -PathType Leaf)) { throw "Missing oracle script: $rdOracleScript" }
            $rdOracleLog = Join-Path $rdCaseDirectory 'identity-oracle.txt'
            $rdOraclePixels = Join-Path $rdCaseDirectory 'identity-oracle-pixels.txt'
            $rdOracleMismatches = Join-Path $rdCaseDirectory 'identity-oracle-mismatches.txt'
            [Environment]::SetEnvironmentVariable('OPTISCALER_RDC_FILE', $rdcPath, 'Process')
            [Environment]::SetEnvironmentVariable('OPTISCALER_RDC_OUT', $rdOracleLog, 'Process')
            [Environment]::SetEnvironmentVariable('OPTISCALER_ORACLE_SAMPLE', $RenderDocIdentitySample, 'Process')
            [Environment]::SetEnvironmentVariable('OPTISCALER_ORACLE_PIXELS_OUT', $rdOraclePixels, 'Process')
            [Environment]::SetEnvironmentVariable('OPTISCALER_ORACLE_MISMATCH_OUT', $rdOracleMismatches, 'Process')
            [Environment]::SetEnvironmentVariable('OPTISCALER_ORACLE_MUTATION', $RenderDocOracleMutation, 'Process')
            $rdOracleProc = Start-Process -FilePath (Join-Path $RenderDocDir 'qrenderdoc.exe') -ArgumentList "--python `"$rdOracleScript`"" -PassThru
            $rdOracleWatch = [Diagnostics.Stopwatch]::StartNew()
            while ($rdOracleWatch.Elapsed.TotalSeconds -lt 900) {
                if ((Test-Path -LiteralPath $rdOracleLog -PathType Leaf) -and @(Select-String -LiteralPath $rdOracleLog -Pattern '^ORACLE_DONE' -Quiet)) { break }
                $rdOracleProc.Refresh(); if ($rdOracleProc.HasExited) { break }
                Start-Sleep -Milliseconds 500
            }
            Start-Sleep -Milliseconds 500
            $rdOracleProc.Refresh()
            if (-not $rdOracleProc.HasExited) { Stop-Process -Id $rdOracleProc.Id -Force -ErrorAction SilentlyContinue }
            foreach ($rdOracleVar in @('OPTISCALER_ORACLE_SAMPLE', 'OPTISCALER_ORACLE_PIXELS_OUT', 'OPTISCALER_ORACLE_MISMATCH_OUT', 'OPTISCALER_ORACLE_MUTATION')) { [Environment]::SetEnvironmentVariable($rdOracleVar, $null, 'Process') }
            if (-not (Test-Path -LiteralPath $rdOracleLog -PathType Leaf)) { throw "$($rdCase.Name): qrenderdoc produced no oracle log" }
            $rdOracleLines = @(Get-Content -LiteralPath $rdOracleLog)
            $rdOracleErrors = @($rdOracleLines | Where-Object { $_ -match '^ORACLE_ERROR' })
            if ($rdOracleErrors.Count) { throw "$($rdCase.Name): $($rdOracleErrors[0])" }
            $rdOracleResult = @($rdOracleLines | Where-Object { $_ -match '^IDENTITY_ORACLE ' })
            if ($rdOracleResult.Count -ne 1) { throw "$($rdCase.Name): oracle log has $($rdOracleResult.Count) IDENTITY_ORACLE lines" }
            Write-Output "$($rdOracleResult[0]) sample=$RenderDocIdentitySample mismatches_file=$rdOracleMismatches pixels_file=$rdOraclePixels"
            if ($rdOracleResult[0] -notmatch 'compared=(\d+) draw_mismatches=(\d+) prim_mismatches=(\d+) unresolved=(\d+)') { throw "$($rdCase.Name): cannot parse $($rdOracleResult[0])" }
            $rdCompared = [int]$Matches[1]; $rdDrawMis = [int]$Matches[2]; $rdPrimMis = [int]$Matches[3]; $rdUnresolved = [int]$Matches[4]
            if ($rdDrawMis -ne 0 -or $rdPrimMis -ne 0 -or $rdUnresolved -ne 0 -or $rdCompared -lt $RenderDocOracleMinCompared) {
                $rdOracleFailure = "$($rdCase.Name): IDENTITY_ORACLE failed (compared=$rdCompared draw_mismatches=$rdDrawMis prim_mismatches=$rdPrimMis unresolved=$rdUnresolved, minimum compared $RenderDocOracleMinCompared, mutation=$RenderDocOracleMutation)"
            }
        }
        if ($rdEquivFailure) { throw $rdEquivFailure }
        if ($rdOracleFailure) { throw $rdOracleFailure }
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
        foreach ($name in @('OPTISCALER_RDC_FILE', 'OPTISCALER_RDC_OUT', 'OPTISCALER_ORACLE_SAMPLE', 'OPTISCALER_ORACLE_PIXELS_OUT', 'OPTISCALER_ORACLE_MISMATCH_OUT', 'OPTISCALER_ORACLE_MUTATION')) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    }
    Write-Phase "phase=summary passed=$([int]$rdPassed) failed=$([int](-not $rdPassed))"
    Write-Output "HARNESS_SUMMARY passed=$([int]$rdPassed) failed=$([int](-not $rdPassed))"
    # E1.12: `exit` inside a dot-sourced file only ends that file, so the exit code is handed to the entry script, which exits.
    if (-not $rdPassed) { Write-Output "HARNESS_FAILURE $($rdCase.Name): $rdFailure"; $script:RenderDocExitCode = 1; return }
    $script:RenderDocExitCode = 0; return
}

