# Harness.IO.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Stamp, ReShade log archiving, fast-exit frame, Read-TraceIncrement. Original V2 lines 499-570 moved as-is (only $PSScriptRoot -> $DemoRoot).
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

