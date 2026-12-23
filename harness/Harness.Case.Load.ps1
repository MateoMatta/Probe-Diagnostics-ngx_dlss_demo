# Harness.Case.Load.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Per-case trace load, trace integrity, pacing, addon log. Original V2 lines 1014-1040 moved as-is (only $PSScriptRoot -> $DemoRoot).
        $replayTraceFiles = @(Get-ChildItem -LiteralPath $caseDirectory -Filter 'TemporalInputs_*.log')
        if ($replayTraceFiles.Count -ne 1) { throw "$($case.Name): expected one TemporalInputs_*.log in $caseDirectory, found $($replayTraceFiles.Count)" }
        # E1.14-prep: ReadAllLines instead of Get-Content (which adds note properties to every line): same strings, less RAM and time.
        $trace = [IO.File]::ReadAllLines($replayTraceFiles[0].FullName)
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
        $addon = if ($case.Name -eq 'shader-bindings') { $null } else { [IO.File]::ReadAllLines($addonPath) }
