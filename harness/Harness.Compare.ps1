# Harness.Compare.ps1 - part of dx11-diagnostic-harness-V3.ps1, -CompareOnly (E1.14f upscaler comparison; runs and exits,
# opt-in only). One case, 'compare': the scene bench panning sideways at DLSS Quality, one row each for the reference
# (3840x2160), native, TAA, the Windows stretch, NativeSR EASU, the demo's DLSS and the add-on's FSR 3.1 and XeSS. Checks: every
# run ends cleanly, the real render size and backend of each row, no black picture, the held (screen copy) rows show the
# same scene frame as the dumped rows (and not the next one), NativeSR closer to the reference than the Windows stretch.
# Frame rate and latency are printed with -ComparePresentMon <PresentMon exe> and never asserted. Needs the screen: nobody
# may cover the demo. -ReplayDir reads saved case folders.
$allowed = @('CompareOnly', 'ComparePresentMon', 'Executable', 'MediaPath', 'OutputPath', 'SecondsPerCase', 'ShaderPath',
    'ContinueOnError', 'FastExit', 'ReplayDir')
foreach ($boundName in $PSBoundParameters.Keys) {
    if ($allowed -notcontains $boundName) { throw "-CompareOnly cannot be combined with -$boundName" }
}
. (Join-Path $HarnessParts 'Harness.CompareLib.ps1')

$compareRuns = [ordered]@{ 'ref' = 120, 121; 'native' = 120, 121; 'hold' = 120, 121; 'stretch' = 120, 121
    'taa' = , 120; 'nativesr' = , 120; 'dlss' = , 120; 'fsr31' = , 120; 'xess_12' = , 120 }

function Assert-Compare([string]$directory) {
    $need = { param($condition, $message) if (-not $condition) { throw "compare: $message" } }
    $pictures = @{}
    foreach ($row in $compareRuns.Keys) {
        $folder = Join-Path $directory $row
        & $need (Test-Path -LiteralPath $folder -PathType Container) "no folder for row $row"
        $f = Get-CompareFacts $folder
        & $need ($f.Exit -eq '0') "$row exit=$($f.Exit)"
        & $need $f.CleanLog "$row add-on log did not close cleanly"
        & $need ($f.Errors -eq 0) "$row add-on log has $($f.Errors) error lines"
        $low = $row -in 'stretch', 'nativesr', 'dlss', 'fsr31', 'xess_12'
        $want = if ($row -eq 'ref') { '3840x2160' } elseif ($low) { '1280x720' } else { '1920x1080' }
        $mode = if ($row -in 'dlss', 'fsr31', 'xess_12') { 'DLSS' } elseif ($row -eq 'taa') { 'TemporalAA' } else { 'None' }
        & $need ($f.Render -eq $want) "$row render size: the demo reports '$($f.Render)', wanted $want"
        & $need ($f.Mode -eq $mode) "$row anti-aliasing: the demo reports '$($f.Mode)', wanted $mode"
        if ($row -notin 'hold', 'stretch', 'nativesr') { & $need ($f.DumpRender -eq $want) "$row render size: the dump holds '$($f.DumpRender)', wanted $want" }
        if ($row -in 'dlss', 'fsr31', 'xess_12') { & $need ($f.Observed -eq $want) "$row render size: the add-on saw '$($f.Observed)', wanted $want" }
        if ($row -in 'fsr31', 'xess_12') {
            & $need ($f.Backend -like "$row version=*") "$row backend: the add-on ran '$($f.Backend)'"
            & $need ($f.Evaluated -match '^evaluates=(\d+) succeeded=(\d+) failures=0$' -and [int]$Matches[2] -ge 100 -and $Matches[1] -eq $Matches[2]) "$row evaluations: '$($f.Evaluated)'"
        }
        else { & $need (-not $f.Backend) "$row backend: an add-on upscaler ran ($($f.Backend))" }
        if ($row -eq 'nativesr') { & $need ($f.NativeSR -eq '1280x720 client=1920x1080 output=1920x1080') "nativesr did not scale: '$($f.NativeSR)'" }
        else { & $need (-not $f.NativeSR) "$row was scaled by NativeSR" }
        foreach ($frame in $compareRuns[$row]) {
            $picture = Join-Path $folder "f$frame.png"
            & $need (Test-Path -LiteralPath $picture) "$row has no picture of frame $frame"
            $mean = [Cmp]::Difference($picture, $picture, 0)[2]
            & $need ($mean -gt 10) "$row picture of frame $frame is black (mean $([math]::Round($mean, 2)))"
        }
        $pictures[$row] = $folder
    }
    # Both ways of taking a picture show the same instant. Rows above 220: overlays of other programs.
    foreach ($frame in 120, 121) {
        $meta = [IO.File]::ReadAllLines((Join-Path $pictures['hold'] 'meta.txt'))
        & $need ([bool]($meta -match "^shot frame=$frame size=1920x1080 last_hold=$frame$")) "hold: frame $frame was not copied while held"
        $other = if ($frame -eq 120) { 121 } else { 120 }
        $same = [Cmp]::Difference("$($pictures['hold'])\f$frame.png", "$($pictures['native'])\f$frame.png", 220)[0]
        $next = [Cmp]::Difference("$($pictures['hold'])\f$frame.png", "$($pictures['native'])\f$other.png", 220)[0]
        Write-Host ("COMPARE same_instant frame={0} mad_same={1:N4} mad_frame{2}={3:N4}" -f $frame, $same, $other, $next)
        & $need ($same -lt 0.5 -and $next -gt 3) "wrong frame: held frame $frame against the dump of frame $frame mad=$same, of frame $other mad=$next"
    }
    $distance = @{}
    foreach ($row in 'native', 'taa', 'stretch', 'nativesr', 'dlss', 'fsr31', 'xess_12') {
        $d = [Cmp]::Difference("$($pictures[$row])\f120.png", "$($pictures['ref'])\f120.png", 220)
        $later = [Cmp]::Difference("$($pictures[$row])\f120.png", "$($pictures['ref'])\f121.png", 220)
        $distance[$row] = $d[0]
        Write-Host ("COMPARE row={0} mad={1:N3} psnr={2:N2}" -f $row, $d[0], $d[1])
        & $need ($d[0] -lt $later[0]) "wrong frame: row $row is closer to the reference of frame 121 than of frame 120"
    }
    & $need ($distance['nativesr'] -lt $distance['stretch']) "NativeSR (mad $($distance['nativesr'])) is not closer to the reference than the Windows stretch (mad $($distance['stretch']))"
}

$compareSpeedRows = 'native', 'taa', 'stretch', 'nativesr', 'dlss', 'fsr31', 'xess_12'

# The speed runs count only as runs that ended well at the size of their row and gave a measurement. The figures themselves
# are never asserted.
function Assert-CompareSpeed([string]$directory) {
    $need = { param($condition, $message) if (-not $condition) { throw "compare: $message" } }
    if (-not $ComparePresentMon -and -not (Test-Path -Path (Join-Path $directory 'speed-*'))) { return }
    foreach ($row in $compareSpeedRows) {
        $folder = Join-Path $directory "speed-$row"
        & $need (Test-Path -LiteralPath $folder -PathType Container) "no speed run of row $row"
        & $need (Test-Path -LiteralPath (Join-Path $folder 'meta.txt')) "speed $row has no meta.txt: the run did not finish"
        $f = Get-CompareFacts $folder
        $meta = [IO.File]::ReadAllLines((Join-Path $folder 'meta.txt'))
        & $need (-not ($meta -match '^(presentmon_timeout|timeout)=')) "speed $row timed out: $($meta -join ' ')"
        & $need ($f.Exit -eq '0') "speed $row exit=$($f.Exit)"
        & $need $f.CleanLog "speed $row add-on log did not close cleanly"
        $want = if ($row -in 'stretch', 'nativesr', 'dlss', 'fsr31', 'xess_12') { '1280x720' } else { '1920x1080' }
        & $need ($f.Render -eq $want) "speed $row render size: the demo reports '$($f.Render)', wanted $want"
        & $need ($null -ne (Get-CompareSpeed $folder)) "speed $row gave no measurement (no presentmon.csv, or fewer than 100 presents)"
    }
}

$directory = Join-Path $output 'compare'
$passed = 0; $failed = 0
try {
    if (-not $Replay) {
        $exe = (Resolve-Path -LiteralPath $Executable).Path
        $media = (Resolve-Path -LiteralPath $MediaPath).Path
        foreach ($row in $compareRuns.Keys) {
            Invoke-CompareRun $exe $media @{ Row = $row; Quality = 'quality'; Tokens = 'all;pan=h'; Frames = $compareRuns[$row] } (Join-Path $directory $row)
        }
        if ($ComparePresentMon) {
            foreach ($row in $compareSpeedRows) {
                $folder = Join-Path $directory "speed-$row"
                Invoke-CompareRun $exe $media @{ Row = $row; Quality = 'quality'; Tokens = 'all;pan=h'; Fps = 2000
                    PresentMon = $ComparePresentMon; Seconds = 8 } $folder
            }
        }
    }
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw 'compare: no case folder' }
    Assert-CompareSpeed $directory
    foreach ($row in $compareSpeedRows) {
        $s = Get-CompareSpeed (Join-Path $directory "speed-$row")
        if ($s) { Write-Output ("COMPARE speed row={0} fps={1:N1} gpu_ms={2:N3} latency_ms={3:N2} (reported only)" -f $row, $s.Fps, $s.GpuMs, $s.LatencyMs) }
        else { Write-Output "COMPARE speed row=$row not_measured" }
    }
    Assert-Compare $directory
    Write-Output 'PASS compare'
    $passed++
}
catch {
    $failed++
    Write-Output "HARNESS_FAILURE compare: $($_.Exception.Message)"
}
Write-Output "HARNESS_SUMMARY passed=$passed failed=$failed pass_log_only=0 unverified=0 not_selected=0"
$script:CompareExitCode = if ($failed) { 1 } else { 0 }
