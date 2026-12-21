# Harness.Assert.Common.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Known-status exceptions, min NGX evaluations, jitter-reason table, Assert-TraceIntegrity. Original V2 lines 332-394 moved as-is (only $PSScriptRoot -> $DemoRoot).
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

