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
# fg-live-<generator> (E1.14e1b): the frames generated per program frame are changed in ONE running process, x2 then five times
# x4 and x2 (keys F17 / F18, declared add-on test mode fg_live), phases 4-5 and 8-9 with the menu open, a window resize before
# phase 7. Per phase, from PresentMon alone: program FPS, presented FPS and their ratio. Tolerance 10 percent of the expected
# multiplier: the count error of a 3 s window is under 1 percent, and 10 percent keeps x2, x3 and x4 apart. A generator that
# offers one generated frame runs the same steps and is ONLY_X2 (never PASS). OPTISCALER_HARNESS_FG_INJECT adds test tokens
# to these cases (mutations: fg_live_ignore = the count is not applied).
# E1.14f: fg-live-xefg-mfg / fg-live-fsrfg-mfg are the live cases with a community nvngx_dlssg replacement (UNOFFICIAL,
# unsigned DLL) under DLSS-G's Streamline, fg-mfg-smoke-* the short x2 runs of the same. The library comes from a stage overlay
# (OptiScaler\custom\<name>\dlssg or OptiScaler\dlss-enabler-headless.dll). The live ones join the default selection only when
# their library is staged, the smoke ones only by name. They require that THAT library generated (module path, evaluate
# count) and a maximum of x4 or more: DLSS-G also reaches x4, so x4 alone proves nothing. Mutations: fg_provider_wrong,
# fg_provider_max1, fg_no_redirect, fg_live_ignore, and an overlay without the library.
# fg-xefg-restart (E1.14e1b): XeFG is created before the first DLSS evaluate, so the add-on keeps the game's depth / motion
# vector flags in ReShade.ini for the next start. Three starts, no PresentMon: (1) section empty, OptiScaler.ini on auto:
# created with the default, the difference is logged and stored; (2) created with the game's values; (3) DepthInverted=true
# written in OptiScaler.ini: the user's value wins. OptiScaler.ini is byte-identical over every start and put back after.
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
    @{ Name = 'fg-inject'; Fg = 'fsrfg'; Inject = 'fg_fail_wrapper' },
    @{ Name = 'fg-xefg-restart'; Fg = 'xefg'; Inject = ''; Restart = $true },
    @{ Name = 'fg-live-dlssg'; Fg = 'dlssg'; Inject = 'fg_live'; Live = $true },
    @{ Name = 'fg-live-xefg'; Fg = 'xefg'; Inject = 'fg_live'; Live = $true },
    @{ Name = 'fg-live-fsrfg'; Fg = 'fsrfg'; Inject = 'fg_live'; Live = $true },
    @{ Name = 'fg-mfg-smoke-xefg'; Fg = 'dlssg'; Mfg = 'xefg'; Inject = ''; Explicit = $true },
    @{ Name = 'fg-mfg-smoke-fsrfg'; Fg = 'dlssg'; Mfg = 'fsrfg'; Inject = ''; Explicit = $true },
    @{ Name = 'fg-live-xefg-mfg'; Fg = 'dlssg'; Mfg = 'xefg'; Inject = 'fg_live'; Live = $true },
    @{ Name = 'fg-live-fsrfg-mfg'; Fg = 'dlssg'; Mfg = 'fsrfg'; Inject = 'fg_live'; Live = $true },
    # The program shuts NGX down and starts it again in the middle of the run (demo test mode shutdown_inline, evaluate 200):
    # the replacement must be shut down with it, started again and generate afterwards. foreign: a module other than
    # Streamline calls the add-on's D3D12 NGX Init / Shutdown1 meanwhile (demo test mode foreign_ngx): the provider stays.
    @{ Name = 'fg-mfg-restart-xefg'; Fg = 'dlssg'; Mfg = 'xefg'; Inject = ''; NgxRestart = $true; DemoMode = 'shutdown_inline' },
    @{ Name = 'fg-mfg-restart-fsrfg'; Fg = 'dlssg'; Mfg = 'fsrfg'; Inject = ''; NgxRestart = $true; DemoMode = 'shutdown_inline' },
    @{ Name = 'fg-mfg-foreign-fsrfg'; Fg = 'dlssg'; Mfg = 'fsrfg'; Inject = ''; Explicit = $true; Foreign = $true; DemoMode = 'foreign_ngx' }
)
# Fg stays the generator the add-on reports (dlssg); the replacement goes only into the environment variable.
$xefgLibraries = 'XeMFG XMX', 'dlssg-to-xefg' # the first staged one is used
$livePlan = 2, 4, 2, 4, 2, 4, 2, 4, 2, 4, 2
$liveMenuToggle = 3, 5, 7, 9 # open at 3, closed at 5, open at 7, closed at 9 (phase index from 0)
$liveResizeAt = 6      # larger
$liveRestoreAt = 10    # the first size again, so that the last x2 phase compares with the first

Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class FgLive
{
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr wparam, IntPtr lparam);
    [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint code, uint type);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int left, top, right, bottom; }
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rect rect);
    // Captures the client area and returns the share of pixels that are (nearly) black; 1 when it cannot be captured.
    public static double Capture(IntPtr window, string path)
    {
        Rect r;
        if (!GetClientRect(window, out r) || r.right <= 0 || r.bottom <= 0) return 1.0;
        using (var bitmap = new Bitmap(r.right, r.bottom, PixelFormat.Format32bppRgb))
        {
            using (var g = Graphics.FromImage(bitmap))
            {
                var dc = g.GetHdc();
                bool ok = PrintWindow(window, dc, 3);
                g.ReleaseHdc(dc);
                if (!ok) return 1.0;
            }
            bitmap.Save(path, ImageFormat.Png);
            var data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            var pixels = new int[bitmap.Width * bitmap.Height];
            Marshal.Copy(data.Scan0, pixels, 0, pixels.Length);
            bitmap.UnlockBits(data);
            int black = 0;
            foreach (int p in pixels)
                if (((p >> 16) & 255) < 8 && ((p >> 8) & 255) < 8 && (p & 255) < 8) black++;
            return (double)black / pixels.Length;
        }
    }
}
'@

function Send-FgKey($process, [int]$key) {
    $process.Refresh()
    $bits = 1L -bor ([long][FgLive]::MapVirtualKey([uint32]$key, 0) -shl 16) -bor $(if ($key -eq 0x2D) { 1L -shl 24 } else { 0L })
    $null = [FgLive]::PostMessage($process.MainWindowHandle, 0x100, [IntPtr]$key, [IntPtr]$bits)
    Start-Sleep -Milliseconds 100
    $null = [FgLive]::PostMessage($process.MainWindowHandle, 0x101, [IntPtr]$key, [IntPtr]($bits -bor 0xC0000000L))
}

function Get-QpcMs { [Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [Diagnostics.Stopwatch]::Frequency }

# The phases of a live case; returns one line per phase (times on the clock PresentMon writes with --qpc_time_ms).
function Invoke-FrameGenPhases($process, [string]$directory) {
    $lines = @()
    $culture = [Globalization.CultureInfo]::InvariantCulture
    for ($i = 0; $i -lt $livePlan.Count; $i++) {
        $settle = 2000
        if ($liveMenuToggle -contains $i) { Send-FgKey $process 0x2D; Start-Sleep -Milliseconds 300 }
        if ($i -eq $liveResizeAt -or $i -eq $liveRestoreAt) {
            $process.Refresh()
            $r = New-Object FgLive+Rect
            $null = [FgLive]::GetWindowRect($process.MainWindowHandle, [ref]$r)
            $grow = if ($i -eq $liveResizeAt) { 1 } else { -1 }
            # no move, no z order change, no activation
            $null = [FgLive]::SetWindowPos($process.MainWindowHandle, [IntPtr]::Zero, 0, 0, $r.right - $r.left + 160 * $grow, $r.bottom - $r.top + 90 * $grow, 0x16)
            $settle = 4000
        }
        if ($i -gt 0) { Send-FgKey $process $(if ($livePlan[$i] -eq 4) { 0x80 } else { 0x81 }) }
        Start-Sleep -Milliseconds $settle
        $process.Refresh()
        if ($process.HasExited) { throw "early exit $($process.ExitCode) in phase $i" }
        $black1 = [FgLive]::Capture($process.MainWindowHandle, (Join-Path $directory "phase$i-a.png"))
        Start-Sleep -Milliseconds 300
        $start = Get-QpcMs
        Start-Sleep -Milliseconds 3000
        $end = Get-QpcMs
        $black2 = [FgLive]::Capture($process.MainWindowHandle, (Join-Path $directory "phase$i-b.png"))
        $owner = [uint32]0
        $null = [FgHarness.User32]::GetWindowThreadProcessId([FgHarness.User32]::GetForegroundWindow(), [ref]$owner)
        $rect = New-Object FgLive+Rect
        $null = [FgLive]::GetClientRect($process.MainWindowHandle, [ref]$rect)
        $process.Refresh()
        $lines += [string]::Format($culture, 'phase={0} x={1} start={2:F3} end={3:F3} black={4:F3} handles={5} private={6} foreground={7} width={8}',
            $i, $livePlan[$i], $start, $end, [math]::Max($black1, $black2), $process.HandleCount, $process.PrivateMemorySize64,
            [int]($owner -eq $process.Id), $rect.right)
    }
    return $lines
}

# Checks of a live case; the verdict is PASS, PASS_LOG_ONLY, ONLY_X2 or UNVERIFIED.
function Assert-FrameGenPhases($fgCase, [string]$directory, [string[]]$fg, [string]$monitor) {
    $name = $fgCase.Name
    $maxLines = @($fg | Where-Object { $_ -match 'phase=max output=(\w+) max_frames=(\d+) source=(\w+)' })
    if ($maxLines.Count -ne 1 -or $maxLines[0] -notmatch "phase=max output=$($fgCase.Fg) max_frames=(\d+) source=(\w+)") { throw "${name}: no single line with the generator's maximum" }
    $max = [int]$Matches[1]; $source = $Matches[2]
    # DLSS-G offers x4 on this GPU (RTX 5070): less is a regression, not a generator that only does x2.
    if ($fgCase.Fg -eq 'dlssg' -and -not $fgCase.Mfg -and $max -lt 3) { throw "${name}: DLSS-G offers at most $($max + 1)x, at least 4x expected on this GPU" }
    $phaseFile = Join-Path $directory 'fg-phases.txt'
    if (-not (Test-Path -LiteralPath $phaseFile)) { throw "${name}: fg-phases.txt missing" }
    $phases = @([IO.File]::ReadAllLines($phaseFile) | Where-Object { $_ })
    if ($phases.Count -ne $livePlan.Count) { throw "${name}: $($phases.Count) phases, expected $($livePlan.Count)" }
    $changes = @($fg | Where-Object { $_ -match 'phase=test_count ' })
    if ($changes.Count -ne $livePlan.Count - 1) { throw "${name}: $($changes.Count) changes of the count logged, expected $($livePlan.Count - 1)" }
    for ($i = 0; $i -lt $changes.Count; $i++) {
        $asked = $livePlan[$i + 1] - 1
        if ($changes[$i] -notmatch "output=$($fgCase.Fg) requested=$asked applied=$([math]::Min($asked, $max)) max_frames=$max\s*$") { throw "${name}: change $($i + 1) is not requested=$asked applied=$([math]::Min($asked, $max)): $($changes[$i])" }
    }
    $logs = @(Get-ChildItem -LiteralPath $directory -Filter 'OptiScaler-ReShade_*.log')
    $all = @([IO.File]::ReadAllLines($logs[0].FullName))
    if (@($all | Where-Object { $_ -match 'event=addon_menu state=open source=key ' }).Count -ne 2 -or
        @($all | Where-Object { $_ -match 'event=addon_menu state=closed reason=key frames=(\d{2,}) ' }).Count -ne 2) { throw "${name}: the menu was not opened and closed twice" }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $parsed = @()
    foreach ($line in $phases) {
        if ($line -notmatch '^phase=(\d+) x=(\d) start=([\d.]+) end=([\d.]+) black=([\d.]+) handles=(\d+) private=(\d+) foreground=([01]) width=(\d+)$') { throw "${name}: malformed phase line: $line" }
        if ([int]$Matches[1] -ne $parsed.Count -or [int]$Matches[2] -ne $livePlan[$parsed.Count]) { throw "${name}: phases are not the planned sequence: $line" }
        $parsed += @{ X = [int]$Matches[2]; Start = [double]::Parse($Matches[3], $culture); End = [double]::Parse($Matches[4], $culture)
            Black = [double]::Parse($Matches[5], $culture); Handles = [int]$Matches[6]; Private = [long]$Matches[7]; Foreground = [int]$Matches[8]; Width = [int]$Matches[9] }
    }
    $dark = @($parsed | Where-Object { $_.Black -gt 0.9 })
    if ($dark.Count) { throw "${name}: $($dark.Count) phase(s) with a black picture" }
    if ($parsed[$liveResizeAt].Width -le $parsed[0].Width -or $parsed[$liveRestoreAt].Width -ne $parsed[0].Width) { throw "${name}: the window did not grow before phase $liveResizeAt and shrink back before phase $liveRestoreAt" }
    $first = $parsed[0]
    $twos = @($parsed | Where-Object { $_.X -eq 2 })
    $handles = ($twos | ForEach-Object { $_.Handles - $first.Handles } | Measure-Object -Maximum).Maximum
    $bytes = ($twos | ForEach-Object { $_.Private - $first.Private } | Measure-Object -Maximum).Maximum
    $last = $parsed[$parsed.Count - 1]
    Write-Host "FG_RESOURCES case=$name handles_last=$($last.Handles - $first.Handles) handles_max=$handles private_last_mb=$([math]::Round(($last.Private - $first.Private) / 1MB, 1)) private_max_mb=$([math]::Round($bytes / 1MB, 1)) x2_private_mb=$(($twos | ForEach-Object { [math]::Round($_.Private / 1MB) }) -join ',') x2_handles=$(($twos | ForEach-Object { $_.Handles }) -join ',')"
    # Back to the first x2 phase (same window size): the room is for what the first resize allocates once (measured with
    # XeFG: handles step up once and stay, over 12 resizes). Between x2 phases of one size, changes of the count add nothing.
    if ($last.Handles - $first.Handles -gt 120 -or $last.Private - $first.Private -gt 256MB) { throw "${name}: resources do not come back to the first x2 phase" }
    foreach ($group in @(@(0, 2, 4), @(6, 8))) {
        $from = $parsed[$group[0]]
        foreach ($i in $group) {
            if ($parsed[$i].Handles - $from.Handles -gt 20 -or $parsed[$i].Private - $from.Private -gt 64MB) { throw "${name}: resources grow with the changes (phase $($group[0]) to $i)" }
        }
    }
    $csv = Join-Path $directory 'presentmon.csv'
    if ($monitor -eq 'none') { Write-Host "FG_COUNT case=$name verdict=log_only reason=no_presentmon max_frames=$max"; return 'PASS_LOG_ONLY' }
    if ($monitor -ne 'ok' -or -not (Test-Path -LiteralPath $csv)) { throw "${name}: PresentMon gave no data ($monitor)" }
    $rows = @(Import-Csv -LiteralPath $csv)
    $column = @($rows[0].PSObject.Properties.Name | Where-Object { $_ -match '^(CPUStartQPCTimeInMs|CPUStartQPCTime|TimeInQPCMs|TimeInMs|CPUStartTimeInMs)$' })[0]
    if (-not $column) { throw "${name}: no time column in presentmon.csv" }
    $times = @{}
    foreach ($row in $rows) {
        $chain = $row.SwapChainAddress
        if (-not $times.ContainsKey($chain)) { $times[$chain] = New-Object System.Collections.Generic.List[double] }
        $times[$chain].Add([double]::Parse($row.$column, $culture))
    }
    $wrong = @(); $unfocused = 0
    for ($i = 0; $i -lt $parsed.Count; $i++) {
        $p = $parsed[$i]
        $counts = @($times.Keys | ForEach-Object { $key = $_; $n = 0; foreach ($t in $times[$key]) { if ($t -ge $p.Start -and $t -lt $p.End) { $n++ } }; $n } | Sort-Object -Descending)
        if ($counts.Count -lt 2 -or $counts[1] -lt 30) { throw "${name}: phase $i has no presents of two swapchains" }
        $seconds = ($p.End - $p.Start) / 1000.0
        $ratio = $counts[0] / $counts[1]
        $expected = [math]::Min($p.X - 1, $max) + 1
        Write-Host ([string]::Format($culture, 'FG_PHASE case={0} phase={1} asked=x{2} expected=x{3} menu={4} base_fps={5:F1} presented_fps={6:F1} ratio={7:F2} foreground={8}',
            $name, $i, $p.X, $expected, [int](($i -ge 3 -and $i -lt 5) -or ($i -ge 7 -and $i -lt 9)), ($counts[1] / $seconds), ($counts[0] / $seconds), $ratio, $p.Foreground))
        if ([math]::Abs($ratio - $expected) -gt 0.1 * $expected) { $wrong += "phase $i ratio $([math]::Round($ratio, 2)) expected $expected"; if (-not $p.Foreground) { $unfocused++ } }
    }
    if ($wrong.Count) {
        if ($fgCase.Fg -eq 'dlssg' -and $unfocused -eq $wrong.Count) { Write-Host "FG_COUNT case=$name verdict=unverified reason=not_foreground"; return 'UNVERIFIED' }
        throw "${name}: presented / program frames are not the multiplier asked for ($($wrong -join '; '))"
    }
    if ($fgCase.Mfg -and $max -lt 3) { throw "${name}: the replacement offers at most $($max + 1)x, at least 4x expected" }
    if ($max -lt 3) {
        Write-Host "FG_COUNT case=$name verdict=only_x2 max_frames=$max source=$source x4=not_offered"
        if ($max -ne 1) { throw "${name}: maximum $max is neither one frame nor three or more" }
        return 'ONLY_X2'
    }
    Write-Host "FG_COUNT case=$name verdict=pass max_frames=$max source=$source"
    return 'PASS'
}
$notSelected = 0
if ($AddonFrameGenCase) {
    $wanted = @($AddonFrameGenCase -split ',' | Where-Object { $_ })
    if (-not $wanted.Count) { throw "-AddonFrameGenCase names no case" }
    $unknown = @($wanted | Where-Object { @($fgCases | ForEach-Object { $_.Name }) -notcontains $_ })
    if ($unknown.Count) { throw "unknown -AddonFrameGenCase: $($unknown -join ', ')" }
    $notSelected = $fgCases.Count - $wanted.Count
    $fgCases = @($fgCases | Where-Object { $wanted -contains $_.Name })
}

# The staged replacement of a mfg case: the custom folder's name (XeFG) and the library file, or $null when not staged.
function Get-MfgLibrary($fgCase) {
    $optiscaler = Join-Path (Split-Path -Parent (Resolve-Path -LiteralPath $Executable).Path) 'OptiScaler'
    if ($fgCase.Mfg -eq 'fsrfg') {
        $file = Join-Path $optiscaler 'dlss-enabler-headless.dll'
        if (Test-Path -LiteralPath $file) { return @{ Folder = ''; File = $file } }
        return $null
    }
    foreach ($folder in $xefgLibraries) {
        $file = @(Get-ChildItem -LiteralPath (Join-Path $optiscaler "custom\$folder\dlssg") -Filter '*.dll' -ErrorAction SilentlyContinue)
        if ($file.Count -eq 1) { return @{ Folder = $folder; File = $file[0].FullName } }
    }
    return $null
}

function Get-MfgVariable($fgCase) {
    if ($fgCase.Mfg -eq 'fsrfg') { return 'dlssg+arturs' }
    $library = Get-MfgLibrary $fgCase
    return "dlssg+custom:$(if ($library) { $library.Folder } else { $xefgLibraries[0] })"
}

if (-not $AddonFrameGenCase) {
    if (-not $Replay) {
        foreach ($case in @($fgCases | Where-Object { $_.Mfg -and -not $_.Explicit -and -not (Get-MfgLibrary $_) })) { Write-Host "FG_NOT_STAGED case=$($case.Name)" }
    }
    # A replacement case whose library is not staged, and the smoke ones, are not part of this run: not counted as skipped.
    $fgCases = @($fgCases | Where-Object { -not $_.Explicit -and (-not $_.Mfg -or $(if ($Replay) { Test-Path -LiteralPath (Join-Path $output $_.Name) } else { Get-MfgLibrary $_ })) })
}

# What the add-on log must say when a replacement generates.
function Assert-FrameGenReplacement($fgCase, [string[]]$fg) {
    $name = $fgCase.Name
    $kind = if ($fgCase.Mfg -eq 'fsrfg') { 'arturs' } else { 'custom' }
    $provider = @($fg | Where-Object { $_ -match 'phase=provider requested=' })
    if ($provider.Count -lt 1) { throw "${name}: no line saying which library generates" }
    foreach ($line in $provider) {
        if ($line -notmatch "phase=provider requested=$kind name=`"([^`"]*)`" real=$kind result=ok reason=none max_frames=(\d+) version=[\d.]+ path=`"([^`"]+)`"") { throw "${name}: the library in use is not the one asked for: $line" }
        $folder = $Matches[1]; $max = [int]$Matches[2]; $path = $Matches[3]
        $expected = if ($kind -eq 'arturs') { '\\OptiScaler\\dlss-enabler-headless\.dll$' } else { "\\OptiScaler\\custom\\$([regex]::Escape($folder))\\dlssg\\[^\\]+\.dll$" }
        if ($path -notmatch $expected) { throw "${name}: unexpected library path $path" }
        if ($kind -eq 'custom' -and $xefgLibraries -notcontains $folder) { throw "${name}: unknown custom library $folder" }
        if ($max -lt 3) { throw "${name}: the replacement offers at most $($max + 1)x, at least 4x expected" }
    }
    if (-not @($fg | Where-Object { $_ -match 'phase=redirect_patched module=sl\.common\.dll entries=[1-9]' }).Count) { throw "${name}: sl.common was not redirected" }
    if (-not @($fg | Where-Object { $_ -match 'phase=redirect result=ok ' }).Count) { throw "${name}: no redirection" }
    if (-not @($fg | Where-Object { $_ -match 'phase=redirect_call function=LoadLibrary\w+ name=_?nvngx\.dll caller=sl\.common\.dll answer=addon' }).Count) { throw "${name}: Streamline never asked this module for the NGX core" }
    if (-not @($fg | Where-Object { $_ -match 'phase=provider_create result=0x00000001' }).Count) { throw "${name}: the replacement created no feature" }
    if (@($fg | Where-Object { $_ -match 'phase=(provider|replacement) .*result=(error|refused)|phase=disabled .*result=error' }).Count) { throw "${name}: the add-on reported the replacement as failed" }
    $summary = @($fg | Where-Object { $_ -match 'phase=provider_summary creates=(\d+) evaluates=(\d+) evaluate_failures=(\d+) releases=(\d+) ' })
    if ($summary.Count -ne 1 -or $summary[0] -notmatch 'creates=(\d+) evaluates=(\d+) evaluate_failures=(\d+) ') { throw "${name}: no provider summary" }
    if ([uint64]$Matches[2] -eq 0) { throw "${name}: the replacement was never asked to generate (NVIDIA's DLSS-G did, or nothing)" }
    if ([uint64]$Matches[3] -ne 0) { throw "${name}: $($Matches[3]) evaluate(s) of the replacement failed" }
    Write-Host "FG_PROVIDER case=$name unofficial_dll=1 evaluates=$($Matches[2]) $($provider[0] -replace '^.*phase=provider ', '')"
    if ($fgCase.NgxRestart) {
        foreach ($wanted in 'phase=provider_shutdown reason=host_ngx_shutdown result=0x00000001 ', 'phase=provider_restart evaluates_before=',
            'phase=enabled reason=host_ngx_restarted ') {
            if (-not @($fg | Where-Object { $_ -match $wanted }).Count) { throw "${name}: no '$wanted' line: the replacement was not restarted with the program's NGX" }
        }
        if (@($fg | Where-Object { $_ -match 'phase=provider_init result=ok ' }).Count -ne 2) { throw "${name}: expected the provider's start and one start again" }
        if (@($fg | Where-Object { $_ -match 'phase=provider_create result=0x00000001' }).Count -lt 2) { throw "${name}: no feature created after the restart" }
        $before = [uint64](@($fg | Where-Object { $_ -match 'phase=provider_restart ' })[0] -replace '^.*evaluates_before=', '')
        $after = [uint64]($summary[0] -replace '^.*evaluates=(\d+) .*$', '$1')
        if ($after -le $before + 100) { throw "${name}: the replacement did not generate after the restart (before $before, total $after)" }
        Write-Host "FG_RESTART case=$name evaluates_before=$before evaluates_total=$after"
    }
    if ($fgCase.Foreign) {
        if (-not @($fg | Where-Object { $_ -match 'phase=foreign_ngx entry=Init_Ext ' }).Count -or -not @($fg | Where-Object { $_ -match 'phase=foreign_ngx entry=Shutdown1 ' }).Count) { throw "${name}: the other module's Init / Shutdown1 were not kept away from the provider" }
        # The program's own NGX shutdown (at exit) shuts the provider down once, after it gave the feature back.
        $own = @($fg | Where-Object { $_ -match 'phase=disabled reason=host_ngx_shutdown |phase=provider_shutdown ' })
        if (@($fg | Where-Object { $_ -match 'phase=provider_init ' }).Count -ne 1 -or ($own.Count -and ($own.Count -ne 2 -or $own[0] -notmatch 'phase=disabled '))) { throw "${name}: the other module's calls touched the provider" }
        $evaluated = [uint64]($summary[0] -replace '^.*evaluates=(\d+) .*$', '$1')
        if ($evaluated -le 400) { throw "${name}: the replacement stopped generating after the other module's calls ($evaluated evaluates)" }
    }
    if ($summary[0] -notmatch ' stale_calls=0 ') { throw "${name}: calls reached the replacement while it was shut down: $($summary[0])" }
    $others = if ($fgCase.Foreign) { '[1-9]\d*' } else { '0' }
    $redirect = @($fg | Where-Object { $_ -match "phase=redirect_summary .*other_callers=$others\s*$" })
    if ($redirect.Count -ne 1) { throw "${name}: NGX calls from outside Streamline, or no redirection summary" }
    if (-not @($fg | Where-Object { $_ -match 'phase=redirect_restored patched=(\d+) restored=\1\s*$' }).Count) { throw "${name}: import entries not restored" }
    if ($fgCase.Live) {
        # One line per change of the count, each covering the phase before it.
        $counts = @($fg | Where-Object { $_ -match 'phase=provider_count ' })
        if ($counts.Count -ne $livePlan.Count - 1) { throw "${name}: $($counts.Count) provider counts, expected $($livePlan.Count - 1)" }
        $previous = [uint64]0
        for ($i = 0; $i -lt $counts.Count; $i++) {
            if ($counts[$i] -notmatch 'phase=provider_count evaluates=(\d+) failures=0 max_index=(\d+)') { throw "${name}: provider count $($i + 1): $($counts[$i])" }
            $total = [uint64]$Matches[1]; $index = [int]$Matches[2]
            if ($total -le $previous) { throw "${name}: the replacement generated nothing in phase $i" }
            if ($livePlan[$i] -eq 4 -and $index -ne 3) { throw "${name}: phase $i (x4) reached generated frame $index of 3" }
            $previous = $total
        }
    }
}

function Remove-AddonSettings([string]$appDirectory) {
    $reshadeIni = Join-Path $appDirectory 'ReShade.ini'
    if (-not (Test-Path -LiteralPath $reshadeIni)) { return }
    $kept = @(); $inSection = $false
    foreach ($line in [IO.File]::ReadAllLines($reshadeIni)) {
        if ($line -match '^\[') { $inSection = $line -eq '[OPTISCALER_ADDON]' }
        if (-not $inSection) { $kept += $line }
    }
    [IO.File]::WriteAllLines($reshadeIni, [string[]]$kept)
}

function Invoke-FrameGenCase($fgCase, [string]$directory, [bool]$keepSettings = $false) {
    $appDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $Executable).Path
    New-Item -ItemType Directory -Path $directory | Out-Null
    $inject = $fgCase.Inject
    if (($fgCase.Live -or $fgCase.Mfg) -and $env:OPTISCALER_HARNESS_FG_INJECT) { $inject += ",$env:OPTISCALER_HARNESS_FG_INJECT" }
    $variable = $fgCase.Fg
    if ($fgCase.Mfg) {
        $variable = Get-MfgVariable $fgCase
        $library = Get-MfgLibrary $fgCase
        $described = if ($library) { "file=$($library.File) sha256=$((Get-FileHash -LiteralPath $library.File -Algorithm SHA256).Hash)" } else { 'file=none' }
        [IO.File]::WriteAllLines((Join-Path $directory 'fg-library.txt'), [string[]]@("unofficial_dll=1 $described"))
        Write-Host "FG_LIBRARY case=$($fgCase.Name) unofficial_dll=1 $described"
    }
    $set = @{ OPTISCALER_ADDON_MODE = 'visible'; OPTISCALER_ADDON_FG = $variable; OPTISCALER_DEMO_TEST_MODE = [string]$fgCase.DemoMode; OPTISCALER_ADDON_TEST_INJECT = $inject
        OPTISCALER_ADDON_UPSCALER = ''; OPTISCALER_DEMO_TRACE = ''; DONUT_MEDIA_PATH = (Resolve-Path -LiteralPath $MediaPath).Path
        OPTISCALER_DEMO_DEBUG_LAYERS = $(if ($DebugLayers) { Join-Path $directory 'debug-layers.txt' } else { '' }) }
    foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $(if ($set[$name]) { $set[$name] } else { $null }), 'Process') }
    if (-not $keepSettings) { Remove-AddonSettings $appDirectory }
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
        if ($AddonFrameGenPresentMon -and -not $fgCase.NoMonitor) {
            $csv = Join-Path $directory 'presentmon.csv'
            $length = if ($fgCase.Live) { '--qpc_time_ms --timed 90' } else { "--timed $([math]::Max(5, $SecondsPerCase - 6))" }
            $presentMon = Start-Process -FilePath $AddonFrameGenPresentMon -Verb RunAs -PassThru -WindowStyle Hidden -ArgumentList `
                "--process_id $($process.Id) --output_file `"$csv`" $length --terminate_after_timed --stop_existing_session --no_console_stats"
        }
        Add-Type -Namespace FgHarness -Name User32 -MemberDefinition '[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
            [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);' -ErrorAction SilentlyContinue
        $samples = 0; $owned = 0
        if ($fgCase.Live) {
            Start-Sleep -Seconds 3 # past ReShade's start message and PresentMon's start
            [IO.File]::WriteAllLines((Join-Path $directory 'fg-phases.txt'), [string[]]@(Invoke-FrameGenPhases $process $directory))
        }
        $measure = [Diagnostics.Stopwatch]::StartNew()
        while (-not $fgCase.Live -and $measure.Elapsed.TotalSeconds -lt $SecondsPerCase) {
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
            if (-not $presentMon.WaitForExit(45000)) { $monitor = 'timeout' }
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

# The three starts of fg-xefg-restart, each in its own folder; OptiScaler.ini's hash around every start.
function Invoke-FrameGenRestart($fgCase, [string]$directory) {
    $appDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $Executable).Path
    New-Item -ItemType Directory -Path $directory | Out-Null
    $iniPath = Join-Path $appDirectory 'OptiScaler.ini'
    $original = [IO.File]::ReadAllBytes($iniPath)
    $start = @{ Name = $fgCase.Name; Fg = $fgCase.Fg; Inject = ''; NoMonitor = $true }
    $lines = @()
    try {
        foreach ($number in 1, 2, 3) {
            if ($number -eq 3) { # the user writes a value of his own
                $section = ''
                $changed = @([IO.File]::ReadAllLines($iniPath) | ForEach-Object {
                        if ($_ -match '^\[(.+)\]') { $section = $Matches[1] }
                        if ($section -eq 'XeFG' -and $_ -match '^DepthInverted\s*=') { 'DepthInverted=true' } else { $_ } })
                [IO.File]::WriteAllLines($iniPath, [string[]]$changed)
                Copy-Item -LiteralPath $iniPath -Destination (Join-Path $directory 'ini-user.ini')
            }
            $before = (Get-FileHash -LiteralPath $iniPath -Algorithm SHA256).Hash
            Invoke-FrameGenCase $start (Join-Path $directory "start$number") ($number -gt 1)
            $after = (Get-FileHash -LiteralPath $iniPath -Algorithm SHA256).Hash
            $lines += "start=$number ini_before=$before ini_after=$after"
            Copy-Item -LiteralPath (Join-Path $appDirectory 'ReShade.ini') -Destination (Join-Path $directory "start$number\ReShade.ini")
        }
    }
    finally {
        [IO.File]::WriteAllBytes($iniPath, $original)
        Remove-AddonSettings $appDirectory
        [IO.File]::WriteAllLines((Join-Path $directory 'restart-meta.txt'), [string[]]$lines)
    }
}

function Assert-FrameGenRestart($fgCase, [string]$directory) {
    $name = $fgCase.Name
    $meta = @([IO.File]::ReadAllLines((Join-Path $directory 'restart-meta.txt')) | Where-Object { $_ })
    if ($meta.Count -ne 3) { throw "${name}: $($meta.Count) starts recorded, expected 3" }
    foreach ($number in 1, 2, 3) {
        $null = Assert-FrameGenCase @{ Name = "$name start $number"; Fg = $fgCase.Fg; Inject = '' } (Join-Path $directory "start$number")
        if ($meta[$number - 1] -notmatch "^start=$number ini_before=([0-9A-F]{64}) ini_after=([0-9A-F]{64})$") { throw "${name}: restart-meta.txt malformed" }
        if ($Matches[1] -cne $Matches[2]) { throw "${name}: OptiScaler.ini changed during start $number" }
    }
    if (($meta[0] -split ' ')[1] -cne ($meta[1] -split ' ')[1]) { throw "${name}: OptiScaler.ini differs between start 1 and start 2" }
    # What XeFG itself was created with, from the core log: start 1 the default, start 2 the game's, start 3 the user's.
    $wanted = @{ 1 = '1 0 0'; 2 = '0 0 0'; 3 = '1 0 0' }
    foreach ($number in 1, 2, 3) {
        $core = @(Get-ChildItem -LiteralPath (Join-Path $directory "start$number") -Filter 'OptiScaler-Core_*.log')[0]
        $text = [IO.File]::ReadAllText($core.FullName)
        $got = @(foreach ($label in 'Inverted Depth', 'Jittered Velocity', 'High Res MV') {
                if ($text -notmatch "XeFG_Dx12::CreateSwapchain1?Internal ${label}: (true|false)") { throw "${name}: start $number has no creation flag '$label' in the core log" }
                [int]($Matches[1] -eq 'true') }) -join ' '
        Write-Host "FG_XEFG_FLAGS case=$name start=$number created=$($got -replace ' ', ',')"
        if ($got -cne $wanted[$number]) { throw "${name}: start $number created XeFG with inverted/jittered/highres $got, expected $($wanted[$number])" }
    }
    $expected = @{ 1 = 'created=1,0,0 game=0,0,0 stored=1 applies=next_start'; 2 = 'created=0,0,0 game=0,0,0 stored=0 applies=same'; 3 = 'created=1,0,0 game=0,0,0 stored=0 applies=user_ini' }
    foreach ($number in 1, 2, 3) {
        $log = @(Get-ChildItem -LiteralPath (Join-Path $directory "start$number") -Filter 'OptiScaler-ReShade_*.log')[0]
        $lines = @([IO.File]::ReadAllLines($log.FullName) | Where-Object { $_ -match 'event=addon_fg phase=xefg_flags ' })
        if ($lines.Count -ne 1 -or $lines[0] -notmatch 'phase=xefg_flags created_inverted=(\d) created_jittered=(\d) created_highres=(\d) game_inverted=(\d) game_jittered=(\d) game_highres=(\d) stored=(\d) store_us=(\d+) applies=(\w+)\s*$') { throw "${name}: start $number has no single xefg_flags line" }
        $got = "created=$($Matches[1]),$($Matches[2]),$($Matches[3]) game=$($Matches[4]),$($Matches[5]),$($Matches[6]) stored=$($Matches[7]) applies=$($Matches[9])"
        $micro = [long]$Matches[8]
        Write-Host "FG_XEFG_FLAGS case=$name start=$number $got store_us=$micro"
        if ($got -cne $expected[$number]) { throw "${name}: start $number logged '$got', expected '$($expected[$number])'" }
        if ($micro -gt 5000) { throw "${name}: storing the flags took $micro us on the render thread" }
    }
    return 'PASS'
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
        $replacement = if (-not $fgCase.Mfg) { 'none\s*$' } elseif ($fgCase.Mfg -eq 'fsrfg') { 'arturs\s*$' } else { 'custom name="[^"]+"\s*$' }
        if ((& $count "phase=config output=$($fgCase.Fg) replacement=$replacement") -ne 1) { throw "${name}: expected one config line for $($fgCase.Fg)" }
        if ($fgCase.Mfg) { Assert-FrameGenReplacement $fgCase $fg }
        if ((& $count 'phase=hook result=ok ') -ne 1) { throw "${name}: factory hook not installed" }
        if ((& $count 'phase=unhooked result=ok\s*$') -ne 1) { throw "${name}: factory hook not removed" }
        if ((& $count 'phase=shutdown swapchain_alive=0 ') -ne 1) { throw "${name}: FG swapchain alive at shutdown" }
        # What the add-on counted: frames copied to the DX12 side and calls of the generator.
        $measured = @($fg | Where-Object { $_ -match 'phase=summary dispatched=(\d+) dispatch_failed=(\d+) copies=(\d+) copy_failures=(\d+)' })
        if ($measured.Count -ne 1 -or $measured[0] -notmatch 'phase=summary dispatched=(\d+) dispatch_failed=(\d+) copies=(\d+) copy_failures=(\d+)') { throw "${name}: no addon_fg summary line" }
        $dispatched = [uint64]$Matches[1]; $dispatchFailed = [uint64]$Matches[2]; $copies = [uint64]$Matches[3]; $copyFailures = [uint64]$Matches[4]
        if ($copyFailures -ne 0 -or (& $count 'phase=copy_failed ') -ne 0) { throw "${name}: $copyFailures DX11 to DX12 frame copies failed" }
        $injected = $fgCase.Inject -and -not $fgCase.Live
        if (-not $injected -and ($dispatched -eq 0 -or $copies -eq 0)) { throw "${name}: nothing was generated (dispatched=$dispatched copies=$copies)" }
        if (-not $injected -and $dispatchFailed -ne 0) { throw "${name}: $dispatchFailed frame(s) not generated (dispatch_failed)" }
        $coreLogs = @(Get-ChildItem -LiteralPath $directory -Filter 'OptiScaler-Core_*.log')
        if ($coreLogs.Count -ne 1) { throw "${name}: expected one core log, found $($coreLogs.Count)" }
        $coreErrors = @([IO.File]::ReadAllLines($coreLogs[0].FullName) | Where-Object { $_ -match '^\[[0-9:.]+\] \[[EC]\] ' })
        if ($coreErrors.Count) { throw "${name}: $($coreErrors.Count) error line(s) in the core log; first: $($coreErrors[0])" }
        # NVIDIA's own generator writes this line when Streamline creates it, whatever the add-on's counters say.
        if ($fgCase.Mfg -and @([IO.File]::ReadAllLines($coreLogs[0].FullName) | Where-Object { $_ -match '\[FrameGeneration\].*Creating feature' }).Count) { throw "${name}: NVIDIA's DLSS-G created its generator" }
        if ($injected) {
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
        if ($fgCase.Mfg -eq 'fsrfg') {
            # DLSS Enabler 4.8.11 (closed) mistracks the state of textures of its own FSR 3 interpolation (FI_*): those
            # errors are said, not hidden, and any other id or resource still fails.
            # Only with the demo's per-resource counts (resource_keys line, not capped): without them one FI_* message could
            # stand for the same id on another resource, so an older log gets no exception and fails.
            $own = @()
            if (@($messages | Where-Object { $_ -cmatch '^resource_keys n=\d+ capped=0$' }).Count -eq 1) {
                foreach ($id in 527, 538) {
                    $total = @($messages | Where-Object { $_ -cmatch "^count api=D3D12 severity=ERROR id=$id count=(\d+)$" } | ForEach-Object { [uint64]($_ -replace '^.*count=', '') })
                    $explained = [uint64]0; $other = 0
                    foreach ($line in @($messages | Where-Object { $_ -cmatch "^count_resource api=D3D12 severity=ERROR id=$id " })) {
                        if ($line -cmatch "count=(\d+) resources='FI_\w+'(,'FI_\w+')*$") { $explained += [uint64]$Matches[1] } else { $other++ }
                    }
                    if ($total.Count -eq 1 -and $other -eq 0 -and $explained -eq $total[0]) {
                        $own += @($errors | Where-Object { $_ -cmatch "^message api=D3D12 severity=ERROR id=$id " })
                        Write-Host "FG_LIBRARY_ERRORS case=$name id=$id count=$explained resources=FI_* source=third_party_library"
                    }
                }
            } else { Write-Host "FG_LIBRARY_ERRORS case=$name exception=not_applied reason=no_per_resource_counts" }
            $errors = @($errors | Where-Object { $own -notcontains $_ })
        }
        if ($errors.Count) { throw "${name}: $($errors.Count) debug layer error(s); first: $($errors[0])" }
    }
    if ($fgCase.Live) { return Assert-FrameGenPhases $fgCase $directory $fg $monitor }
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
$passed = 0; $logOnly = 0; $unverified = 0; $onlyX2 = 0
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
            if ($fgCase.Restart) { Invoke-FrameGenRestart $fgCase $directory } else { Invoke-FrameGenCase $fgCase $directory }
        }
        elseif (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            throw "$($fgCase.Name): no case folder in the replay (leave it out with -AddonFrameGenCase)"
        }
        $verdict = if ($fgCase.Restart) { Assert-FrameGenRestart $fgCase $directory } else { Assert-FrameGenCase $fgCase $directory }
        Write-Output "$verdict $($fgCase.Name)"
        if ($verdict -eq 'PASS') { $passed++ } elseif ($verdict -eq 'PASS_LOG_ONLY') { $logOnly++ } elseif ($verdict -eq 'ONLY_X2') { $onlyX2++ } else { $unverified++ }
    }
    catch {
        $failures.Add($fgCase.Name)
        Write-Output "HARNESS_FAILURE $($fgCase.Name): $($_.Exception.Message)"
        if (-not $ContinueOnError) { break }
    }
}
Write-Output "HARNESS_SUMMARY passed=$passed failed=$($failures.Count) pass_log_only=$logOnly unverified=$unverified only_x2=$onlyX2 not_selected=$notSelected"
$script:FrameGenExitCode = if ($failures.Count) { 1 } else { 0 }
