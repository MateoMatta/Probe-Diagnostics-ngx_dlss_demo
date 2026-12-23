# Harness.Case.Launch.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Per-case demo launch, wait and result collection. Original V2 lines 954-1013 moved as-is (only $PSScriptRoot -> $DemoRoot).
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
        # E1.10: the core logger (spdlog) of the add-on core init writes OptiScaler-Core_<pid>.log next to the add-on; copied when present.
        foreach ($coreLog in @(Get-ChildItem -LiteralPath $workingDirectory -Filter "OptiScaler-Core_$($process.Id).log" -ErrorAction SilentlyContinue)) {
            Copy-Item -LiteralPath $coreLog.FullName -Destination $caseDirectory
        }
        $reshadeLog = Join-Path $workingDirectory 'ReShade.log'
        if (-not (Test-Path -LiteralPath $reshadeLog -PathType Leaf)) { throw "$($case.Name): ReShade.log was not produced in $workingDirectory" }
        Copy-Item -LiteralPath $reshadeLog -Destination $caseDirectory
        $postArchive = Move-ReShadeLogToArchive $workingDirectory 'post' $case.Name
        Write-Output "RESHADE_LOG_ARCHIVED phase=post case=$($case.Name) path=$postArchive evidence=$(Join-Path $caseDirectory 'ReShade.log')"
        }   # end of live launch/close/collect section (skipped by -ReplayDir)
