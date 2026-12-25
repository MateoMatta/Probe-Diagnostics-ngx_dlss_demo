# Harness.FrameGen.ps1 - part of dx11-diagnostic-harness-V3.ps1, -AddonFrameGenOnly (E1.14b2; runs and exits, opt-in only).
# DX12 frame generation of the add-on for a DX11 program. Cases: fg-off (control), fg-fsrfg, fg-xefg, fg-dlssg, fg-inject
# (FSR FG with a declared failure after the FG swapchain exists: the program must keep a normal swapchain).
# The add-on log gives what the add-on says; the INDEPENDENT count is PresentMon (-AddonFrameGenPresentMon <exe>, asks for
# elevation): presents of the swapchain that reaches the screen against presents of the swapchain the program renders into.
# fg-dlssg needs the Streamline files in <app>\OptiScaler\streamline (-StageOverlay of unified-dx11-harness.ps1); without them
# it FAILS unless the case is left out with -AddonFrameGenCase. DLSS-G only generates with the window in front (sampled during the
# whole measurement), so without foreground its count is UNVERIFIED. Without PresentMon nothing independent says that frames
# reached the screen: the case is PASS_LOG_ONLY. Both are counted apart from PASS in HARNESS_SUMMARY.
# -DebugLayers adds the D3D12 / DXGI debug layers (0 error messages required). -ReplayDir reads saved case folders: every
# selected case needs its folder.
$allowed = @('AddonFrameGenOnly', 'AddonFrameGenPresentMon', 'AddonFrameGenCase', 'Executable', 'MediaPath', 'OutputPath',
    'SecondsPerCase', 'ShaderPath', 'ContinueOnError', 'FastExit', 'DebugLayers', 'ReplayDir')
foreach ($boundName in $PSBoundParameters.Keys) {
    if ($allowed -notcontains $boundName) { throw "-AddonFrameGenOnly cannot be combined with -$boundName" }
}

$fgCases = @(
    @{ Name = 'fg-off'; Fg = ''; Inject = '' },
    @{ Name = 'fg-fsrfg'; Fg = 'fsrfg'; Inject = '' },
    @{ Name = 'fg-xefg'; Fg = 'xefg'; Inject = '' },
    @{ Name = 'fg-dlssg'; Fg = 'dlssg'; Inject = '' },
    @{ Name = 'fg-inject'; Fg = 'fsrfg'; Inject = 'fg_fail_wrapper' }
)
$notSelected = 0
if ($AddonFrameGenCase) {
    $wanted = @($AddonFrameGenCase -split ',' | Where-Object { $_ })
    if (-not $wanted.Count) { throw "-AddonFrameGenCase names no case" }
    $unknown = @($wanted | Where-Object { @($fgCases | ForEach-Object { $_.Name }) -notcontains $_ })
    if ($unknown.Count) { throw "unknown -AddonFrameGenCase: $($unknown -join ', ')" }
    $notSelected = $fgCases.Count - $wanted.Count
    $fgCases = @($fgCases | Where-Object { $wanted -contains $_.Name })
}

function Invoke-FrameGenCase($fgCase, [string]$directory) {
    $appDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $Executable).Path
    New-Item -ItemType Directory -Path $directory | Out-Null
    $set = @{ OPTISCALER_ADDON_MODE = 'visible'; OPTISCALER_ADDON_FG = $fgCase.Fg; OPTISCALER_ADDON_TEST_INJECT = $fgCase.Inject
        OPTISCALER_ADDON_UPSCALER = ''; OPTISCALER_DEMO_TRACE = ''; DONUT_MEDIA_PATH = (Resolve-Path -LiteralPath $MediaPath).Path
        OPTISCALER_DEMO_DEBUG_LAYERS = $(if ($DebugLayers) { Join-Path $directory 'debug-layers.txt' } else { '' }) }
    foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $(if ($set[$name]) { $set[$name] } else { $null }), 'Process') }
    $reshadeIni = Join-Path $appDirectory 'ReShade.ini'
    if (Test-Path -LiteralPath $reshadeIni) {
        $kept = @(); $inSection = $false
        foreach ($line in [IO.File]::ReadAllLines($reshadeIni)) {
            if ($line -match '^\[') { $inSection = $line -eq '[OPTISCALER_ADDON]' }
            if (-not $inSection) { $kept += $line }
        }
        [IO.File]::WriteAllLines($reshadeIni, [string[]]$kept)
    }
    $preArchive = Move-ReShadeLogToArchive $appDirectory 'pre' $fgCase.Name
    if ($preArchive) { Write-Host "RESHADE_LOG_ARCHIVED phase=pre case=$($fgCase.Name) path=$preArchive" }
    $process = Start-Process -FilePath (Join-Path $appDirectory (Split-Path -Leaf $Executable)) -WorkingDirectory $appDirectory `
        -ArgumentList '-d3d11 -width 1600 -height 900 -aamode dlss -diagnostic-camera' -PassThru
    $foreground = 0; $presentMon = $null; $monitor = 'none'
    try {
        $null = $process.Handle
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($process.MainWindowHandle -eq 0 -and $watch.Elapsed.TotalSeconds -lt 30) {
            Start-Sleep -Milliseconds 250
            $process.Refresh()
            if ($process.HasExited) { throw "$($fgCase.Name): early exit $($process.ExitCode)" }
        }
        if ($process.MainWindowHandle -eq 0) { throw "$($fgCase.Name): main window did not appear within 30 seconds" }
        Start-Sleep -Seconds 3
        if ($AddonFrameGenPresentMon) {
            $csv = Join-Path $directory 'presentmon.csv'
            $presentMon = Start-Process -FilePath $AddonFrameGenPresentMon -Verb RunAs -PassThru -WindowStyle Hidden -ArgumentList `
                "--process_id $($process.Id) --output_file `"$csv`" --timed $([math]::Max(5, $SecondsPerCase - 6)) --terminate_after_timed --stop_existing_session --no_console_stats"
        }
        Add-Type -Namespace FgHarness -Name User32 -MemberDefinition '[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
            [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);' -ErrorAction SilentlyContinue
        $samples = 0; $owned = 0
        $measure = [Diagnostics.Stopwatch]::StartNew()
        while ($measure.Elapsed.TotalSeconds -lt $SecondsPerCase) {
            # Only while PresentMon records, when there is one: the focus lost after it does not change its count.
            if (-not $presentMon -or $measure.Elapsed.TotalSeconds -lt [math]::Max(5, $SecondsPerCase - 6)) {
                $owner = [uint32]0
                $null = [FgHarness.User32]::GetWindowThreadProcessId([FgHarness.User32]::GetForegroundWindow(), [ref]$owner)
                $samples++
                if ($owner -eq $process.Id) { $owned++ }
            }
            Start-Sleep -Milliseconds 250
        }
        $foreground = [int]($samples -gt 0 -and $owned -eq $samples)
        if ($presentMon) {
            $monitor = 'ok'
            if (-not $presentMon.WaitForExit(30000)) { $monitor = 'timeout' }
        }
        $process.Refresh()
        if ($process.HasExited) { throw "$($fgCase.Name): early exit $($process.ExitCode)" }
        if (-not $process.CloseMainWindow()) { throw "$($fgCase.Name): could not request close" }
        if (-not $process.WaitForExit(30000)) { throw "$($fgCase.Name): close timed out" }
    }
    finally {
        $process.Refresh()
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue }
        foreach ($filter in @("OptiScaler-ReShade_$($process.Id)_*.log", "OptiScaler-Core_$($process.Id).log")) {
            Get-ChildItem -LiteralPath $appDirectory -Filter $filter | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $directory }
        }
        if (Test-Path -LiteralPath (Join-Path $appDirectory 'ReShade.log')) {
            Copy-Item -LiteralPath (Join-Path $appDirectory 'ReShade.log') -Destination $directory
            $null = Move-ReShadeLogToArchive $appDirectory 'post' $fgCase.Name
        }
        foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    }
    [IO.File]::WriteAllLines((Join-Path $directory 'fg-meta.txt'), [string[]]@("exit=$($process.ExitCode) foreground=$foreground monitor=$monitor samples=$owned/$samples layers=$([int][bool]$DebugLayers)"))
}

function Assert-FrameGenCase($fgCase, [string]$directory) {
    $name = $fgCase.Name
    $meta = [IO.File]::ReadAllText((Join-Path $directory 'fg-meta.txt'))
    if ($meta -notmatch 'exit=(-?\d+) foreground=([01]) monitor=(\w+)') { throw "${name}: fg-meta.txt malformed" }
    $exitCode = [int]$Matches[1]; $foreground = [int]$Matches[2]; $monitor = $Matches[3]
    if ($exitCode -ne 0) { throw "${name}: demo exit code $exitCode" }
    $logs = @(Get-ChildItem -LiteralPath $directory -Filter 'OptiScaler-ReShade_*.log')
    if ($logs.Count -ne 1) { throw "${name}: expected one add-on log, found $($logs.Count)" }
    $lines = @([IO.File]::ReadAllLines($logs[0].FullName))
    $shutdown = @($lines | Where-Object { $_ -match '\bevent=logger_shutdown ' })
    if (-not $shutdown.Count -or @($shutdown | Where-Object { $_ -notmatch 'dropped=0 file_write_failed=0 .*truncated=0' }).Count) { throw "${name}: logger_shutdown missing or not clean" }
    if (-not @($lines | Where-Object { $_ -match '\bevent=core_shutdown hooks_installed=0 changed_prologues=0 changed_iat=0 ' }).Count) { throw "${name}: core_shutdown with hooks left or missing" }
    if (@($lines | Where-Object { $_ -match '\bevent=addon_upscale_eval_error\b' }).Count) { throw "${name}: upscaler evaluation error" }
    if (-not @($lines | Where-Object { $_ -match '\bevent=addon_upscale_eval_summary evaluates=[1-9]\d* succeeded=[1-9]\d* failures=0 ' }).Count) { throw "${name}: no successful upscaler evaluations" }
    $fg = @($lines | Where-Object { $_ -match '\bevent=addon_fg\b' })
    if (-not $fgCase.Fg) {
        if ($fg.Count) { throw "${name}: $($fg.Count) addon_fg line(s) with frame generation unset" }
    }
    else {
        $count = { param($pattern) @($fg | Where-Object { $_ -match $pattern }).Count }
        if ((& $count "phase=config output=$($fgCase.Fg) replacement=none\s*$") -ne 1) { throw "${name}: expected one config line for $($fgCase.Fg)" }
        if ((& $count 'phase=hook result=ok ') -ne 1) { throw "${name}: factory hook not installed" }
        if ((& $count 'phase=unhooked result=ok\s*$') -ne 1) { throw "${name}: factory hook not removed" }
        if ((& $count 'phase=shutdown swapchain_alive=0 ') -ne 1) { throw "${name}: FG swapchain alive at shutdown" }
        # What the add-on counted: frames copied to the DX12 side and calls of the generator.
        $measured = @($fg | Where-Object { $_ -match 'phase=summary dispatched=(\d+) dispatch_failed=(\d+) copies=(\d+) copy_failures=(\d+)' })
        if ($measured.Count -ne 1 -or $measured[0] -notmatch 'phase=summary dispatched=(\d+) dispatch_failed=(\d+) copies=(\d+) copy_failures=(\d+)') { throw "${name}: no addon_fg summary line" }
        $dispatched = [uint64]$Matches[1]; $dispatchFailed = [uint64]$Matches[2]; $copies = [uint64]$Matches[3]; $copyFailures = [uint64]$Matches[4]
        if ($copyFailures -ne 0 -or (& $count 'phase=copy_failed ') -ne 0) { throw "${name}: $copyFailures DX11 to DX12 frame copies failed" }
        if (-not $fgCase.Inject -and ($dispatched -eq 0 -or $copies -eq 0)) { throw "${name}: nothing was generated (dispatched=$dispatched copies=$copies)" }
        if (-not $fgCase.Inject -and $dispatchFailed -ne 0) { throw "${name}: $dispatchFailed frame(s) not generated (dispatch_failed)" }
        $coreLogs = @(Get-ChildItem -LiteralPath $directory -Filter 'OptiScaler-Core_*.log')
        if ($coreLogs.Count -ne 1) { throw "${name}: expected one core log, found $($coreLogs.Count)" }
        $coreErrors = @([IO.File]::ReadAllLines($coreLogs[0].FullName) | Where-Object { $_ -match '^\[[0-9:.]+\] \[[EC]\] ' })
        if ($coreErrors.Count) { throw "${name}: $($coreErrors.Count) error line(s) in the core log; first: $($coreErrors[0])" }
        if ($fgCase.Inject) {
            if ((& $count "phase=failed output=$($fgCase.Fg) step=wrapper hr=0x[0-9A-F]+ result=normal_swapchain") -lt 1) { throw "${name}: injected failure not reported" }
            if ((& $count 'phase=created ') -ne 0) { throw "${name}: FG swapchain reported created despite the injected failure" }
        }
        else {
            $detours = if ($fgCase.Fg -eq 'xefg') { 9 } else { 7 }
            if ((& $count 'phase=failed |result=error') -ne 0) { throw "${name}: frame generation reported a failure" }
            if ((& $count "phase=created output=$($fgCase.Fg) ") -lt 1) { throw "${name}: no FG swapchain created" }
            if ((& $count "phase=detours attached=$detours left=$detours result=attached") -lt 1) { throw "${name}: expected $detours swapchain detours while on" }
            if ((& $count "phase=detours attached=$detours left=0 result=detached") -ne 1) { throw "${name}: swapchain detours not removed at shutdown" }
        }
    }
    $debug = Join-Path $directory 'debug-layers.txt'
    $layersAsked = $DebugLayers -or $meta -match '\blayers=1\b'
    if ($layersAsked -and -not (Test-Path -LiteralPath $debug)) { throw "${name}: debug layers asked for but debug-layers.txt is missing" }
    if (Test-Path -LiteralPath $debug) {
        $messages = @([IO.File]::ReadAllLines($debug))
        if (-not @($messages | Where-Object { $_ -match '^finish\b' }).Count) { throw "${name}: debug-layers.txt has no finish line" }
        $errors = @($messages | Where-Object { $_ -match '^message .*severity=(ERROR|CORRUPTION)' })
        if ($errors.Count) { throw "${name}: $($errors.Count) debug layer error(s); first: $($errors[0])" }
    }
    $csv = Join-Path $directory 'presentmon.csv'
    if ($monitor -eq 'none') { Write-Host "FG_COUNT case=$name verdict=log_only reason=no_presentmon"; return 'PASS_LOG_ONLY' }
    if ($monitor -ne 'ok' -or -not (Test-Path -LiteralPath $csv)) { throw "${name}: PresentMon gave no data ($monitor)" }
    $chains = @(Import-Csv -LiteralPath $csv | Group-Object SwapChainAddress | Sort-Object Count -Descending)
    if (-not $chains.Count -or $chains[0].Count -lt 100) { throw "${name}: PresentMon saw too few presents" }
    $second = if ($chains.Count -gt 1) { $chains[1].Count } else { 0 }
    $ratio = if ($second) { [math]::Round($chains[0].Count / $second, 2) } else { 0 }
    $summary = "FG_COUNT case=$name chains=$($chains.Count) screen=$($chains[0].Count) program=$second ratio=$ratio foreground=$foreground"
    if ($fgCase.Fg -and -not $fgCase.Inject) {
        if ($second -lt 0.05 * $chains[0].Count -or $ratio -lt 1.7 -or $ratio -gt 2.3) {
            if ($fgCase.Fg -eq 'dlssg' -and -not $foreground) { Write-Host "$summary verdict=unverified reason=not_foreground"; return 'UNVERIFIED' }
            throw "${name}: presents on screen are not 2x the program's ($summary)"
        }
    }
    elseif ($second -ge 0.05 * $chains[0].Count) { throw "${name}: a second swapchain presents without frame generation ($summary)" }
    Write-Host "$summary verdict=pass"
    return 'PASS'
}

if ($AddonFrameGenPresentMon -and -not $Replay) {
    if (-not (Test-Path -LiteralPath $AddonFrameGenPresentMon -PathType Leaf)) { throw "PresentMon not found: $AddonFrameGenPresentMon" }
    Write-Output "FG_PRESENTMON sha256=$((Get-FileHash -LiteralPath $AddonFrameGenPresentMon -Algorithm SHA256).Hash) signature=$((Get-AuthenticodeSignature -LiteralPath $AddonFrameGenPresentMon).Status)"
}
$passed = 0; $logOnly = 0; $unverified = 0
$failures = New-Object System.Collections.Generic.List[string]
foreach ($fgCase in $fgCases) {
    $directory = Join-Path $output $fgCase.Name
    try {
        if (-not $Replay) {
            if (Get-Process -Name 'ngx_dlss_demo', 'ngx_dlss_demo_av', 'PresentMon-*' -ErrorAction SilentlyContinue) { throw "$($fgCase.Name): a demo or PresentMon is already running" }
            $streamline = Join-Path (Split-Path -Parent (Resolve-Path -LiteralPath $Executable).Path) 'OptiScaler\streamline\sl.interposer.dll'
            if ($fgCase.Fg -eq 'dlssg' -and -not (Test-Path -LiteralPath $streamline)) {
                throw "$($fgCase.Name): no Streamline files (leave the case out with -AddonFrameGenCase to run without it)"
            }
            Invoke-FrameGenCase $fgCase $directory
        }
        elseif (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            throw "$($fgCase.Name): no case folder in the replay (leave it out with -AddonFrameGenCase)"
        }
        $verdict = Assert-FrameGenCase $fgCase $directory
        Write-Output "$verdict $($fgCase.Name)"
        if ($verdict -eq 'PASS') { $passed++ } elseif ($verdict -eq 'PASS_LOG_ONLY') { $logOnly++ } else { $unverified++ }
    }
    catch {
        $failures.Add($fgCase.Name)
        Write-Output "HARNESS_FAILURE $($fgCase.Name): $($_.Exception.Message)"
        if (-not $ContinueOnError) { break }
    }
}
Write-Output "HARNESS_SUMMARY passed=$passed failed=$($failures.Count) pass_log_only=$logOnly unverified=$unverified not_selected=$notSelected"
$script:FrameGenExitCode = if ($failures.Count) { 1 } else { 0 }
