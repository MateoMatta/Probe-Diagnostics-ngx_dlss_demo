# Harness.Menu.ps1 - part of dx11-diagnostic-harness-V3.ps1, -AddonMenuOnly (E1.14e1b; runs and exits, opt-in only).
# OptiScaler's own menu inside the ReShade add-on. Keys are POSTED to the demo window (ReShade reads the window's messages),
# so nothing is typed into the user's session and no focus is needed. Pictures are taken with PrintWindow, independent of any
# add-on log; what the game received comes from the demo's own input file (OPTISCALER_DEMO_MENU_TEST input=).
# Cases: menu-never (control: no menu line, image unchanged), menu-open (menu on screen, gone after closing, game gets no
# keys while open, D3D11 state unchanged), menu-norestore (negative control: the state check must see the unrestored state),
# menu-cycle (100 open/close: handles and memory flat), menu-lifecycle (resize, minimise, full screen, swapchain
# recreations, MSAA with the menu open), menu-exit (process exit with the menu open), menu-rgb10 / menu-rgba16f / menu-bgra8,
# menu-nodlss (no DLSS evaluate at all: every tab is visited, closed, opened again), menu-latedlss (DLSS starts while the menu
# is open), menu-keybind (the tab changes while the menu key is being chosen: the choice is dropped, no later key takes it),
# menu-save (Save Settings by declared keys: nothing changed leaves OptiScaler.ini byte-identical, one option changed changes
# that key only, a read-only file stays and the failure is logged; the staged file is restored), menu-off (add-on not started: the shortcut key does nothing), menu-overlay (only one panel at a time: each key replaces the
# other panel, quick and same-frame presses), menu-both (its negative control), menu-fsrfg / menu-xefg (menu open with frame generation).
# menu-ctrlkey (ReShade's key is Ctrl + the menu key: one press does one thing), menu-reset (ReShade's overlay open over a
# resize, a full screen change and a new swapchain: never both), menu-inputproc (ReShade lets input through: the menu says
# so), menu-mouse (posted button, wheel and move messages; the pointer position comes from menu-mouse.txt through the
# declared token menu_mouse, because ReShade reads it from the real cursor, and the widgets' places from the add-on's log).
# -ReplayDir reads saved case folders: every selected case needs its folder.
$allowed = @('AddonMenuOnly', 'AddonMenuCase', 'Executable', 'MediaPath', 'OutputPath', 'SecondsPerCase', 'ShaderPath',
    'ContinueOnError', 'FastExit', 'DebugLayers', 'ReplayDir')
foreach ($boundName in $PSBoundParameters.Keys) {
    if ($allowed -notcontains $boundName) { throw "-AddonMenuOnly cannot be combined with -$boundName" }
}

$menuCases = @(
    @{ Name = 'menu-never'; Kind = 'never' }, @{ Name = 'menu-open'; Kind = 'open' },
    @{ Name = 'menu-norestore'; Kind = 'norestore' }, @{ Name = 'menu-cycle'; Kind = 'cycle' },
    @{ Name = 'menu-lifecycle'; Kind = 'lifecycle' }, @{ Name = 'menu-exit'; Kind = 'exit' },
    @{ Name = 'menu-rgb10'; Kind = 'format'; Format = 'rgb10'; Dxgi = 24 },
    @{ Name = 'menu-rgba16f'; Kind = 'format'; Format = 'rgba16f'; Dxgi = 10 },
    @{ Name = 'menu-bgra8'; Kind = 'format'; Format = 'bgra8'; Dxgi = 87 },
    @{ Name = 'menu-nodlss'; Kind = 'nodlss' }, @{ Name = 'menu-latedlss'; Kind = 'latedlss' },
    @{ Name = 'menu-keybind'; Kind = 'keybind' }, @{ Name = 'menu-save'; Kind = 'save' },
    @{ Name = 'menu-ctrlkey'; Kind = 'ctrlkey' }, @{ Name = 'menu-reset'; Kind = 'reset' },
    @{ Name = 'menu-inputproc'; Kind = 'inputproc' }, @{ Name = 'menu-mouse'; Kind = 'mouse' }, @{ Name = 'menu-off'; Kind = 'off' }, @{ Name = 'menu-overlay'; Kind = 'overlay' }, @{ Name = 'menu-both'; Kind = 'both' },
    @{ Name = 'menu-fsrfg'; Kind = 'fg'; Fg = 'fsrfg' }, @{ Name = 'menu-xefg'; Kind = 'fg'; Fg = 'xefg' }
)
$notSelected = 0
if ($AddonMenuCase) {
    $wanted = @($AddonMenuCase -split ',' | Where-Object { $_ })
    if (-not $wanted.Count) { throw "-AddonMenuCase names no case" }
    $unknown = @($wanted | Where-Object { @($menuCases | ForEach-Object { $_.Name }) -notcontains $_ })
    if ($unknown.Count) { throw "unknown -AddonMenuCase: $($unknown -join ', ')" }
    $notSelected = $menuCases.Count - $wanted.Count
    $menuCases = @($menuCases | Where-Object { $wanted -contains $_.Name })
}

Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class MenuHarness
{
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr wparam, IntPtr lparam);
    [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint code, uint type);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);
    // Resizes the window by the given pixels without moving or activating it.
    public static bool Grow(IntPtr window, int dx, int dy)
    {
        Rect r;
        if (!GetWindowRect(window, out r)) return false;
        return SetWindowPos(window, IntPtr.Zero, 0, 0, r.right - r.left + dx, r.bottom - r.top + dy, 0x16); // NOMOVE | NOZORDER | NOACTIVATE
    }
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int left, top, right, bottom; }
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr window, out Rect rect);
    public static bool Capture(IntPtr window, string path)
    {
        Rect r;
        if (!GetClientRect(window, out r) || r.right <= 0 || r.bottom <= 0) return false;
        using (var bitmap = new Bitmap(r.right, r.bottom, PixelFormat.Format32bppRgb))
        {
            bool ok;
            using (var g = Graphics.FromImage(bitmap))
            {
                var dc = g.GetHdc();
                ok = PrintWindow(window, dc, 3); // client only, composed by the desktop (flip model)
                g.ReleaseHdc(dc);
            }
            bitmap.Save(path, ImageFormat.Png);
            return ok;
        }
    }
    static int[] Pixels(string path)
    {
        using (var bitmap = new Bitmap(path))
        {
            var data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            var pixels = new int[bitmap.Width * bitmap.Height];
            Marshal.Copy(data.Scan0, pixels, 0, pixels.Length);
            bitmap.UnlockBits(data);
            return pixels;
        }
    }
    // Share of pixels that differ by more than 24 in some channel.
    public static double Changed(string first, string second)
    {
        var a = Pixels(first);
        var b = Pixels(second);
        if (a.Length != b.Length) return 1.0;
        int changed = 0;
        for (int i = 0; i < a.Length; i++)
            for (int shift = 0; shift < 24; shift += 8)
                if (Math.Abs(((a[i] >> shift) & 255) - ((b[i] >> shift) & 255)) > 24) { changed++; break; }
        return (double)changed / a.Length;
    }
    // The same share inside one rectangle (left, top, right, bottom) of the two pictures.
    public static double ChangedIn(string first, string second, int x0, int y0, int x1, int y1)
    {
        var a = Pixels(first);
        var b = Pixels(second);
        int width;
        using (var bitmap = new Bitmap(first)) width = bitmap.Width;
        if (a.Length != b.Length) return 1.0;
        int changed = 0;
        for (int y = y0; y < y1; y++)
            for (int x = x0; x < x1; x++)
                for (int shift = 0; shift < 24; shift += 8)
                    if (Math.Abs(((a[y * width + x] >> shift) & 255) - ((b[y * width + x] >> shift) & 255)) > 24) { changed++; break; }
        return (double)changed / ((x1 - x0) * (y1 - y0));
    }
}
'@

# The full menu is on screen: four parts of it must each have changed. Rectangles and floors were measured on the 1600x900
# demo window (breaker T10, 2026-12-25: title 1.0, bottom bar 0.91-1.0, sidebar 0.19-1.0, body 0.16-0.84, noise 0), so the
# picture must have that size. A half menu fails at least one of them.
$menuZones = @(
    @{ Name = 'title'; Rect = 531, 126, 1069, 138; Floor = 0.95 }, @{ Name = 'bottombar'; Rect = 532, 753, 1070, 771; Floor = 0.8 },
    @{ Name = 'sidebar'; Rect = 538, 175, 634, 355; Floor = 0.15 }, @{ Name = 'body'; Rect = 645, 330, 1065, 700; Floor = 0.12 })

function Assert-MenuPicture([string]$name, [string]$closed, [string]$open) {
    $image = [Drawing.Image]::FromFile($open)
    try { $size = "$($image.Width)x$($image.Height)" } finally { $image.Dispose() }
    if ($size -ne '1600x900') { throw "${name}: the menu zones were measured at 1600x900, the picture is $size" }
    $shares = @(); $low = @()
    foreach ($zone in $menuZones) {
        $r = $zone.Rect
        $share = [MenuHarness]::ChangedIn($closed, $open, $r[0], $r[1], $r[2], $r[3])
        $shares += "$($zone.Name)=$([math]::Round($share, 3))"
        if ($share -lt $zone.Floor) { $low += "$($zone.Name) $([math]::Round($share, 3)) < $($zone.Floor)" }
    }
    Write-Host "MENU_IMAGE case=$name $($shares -join ' ')"
    if ($low.Count) { throw "${name}: the menu is not on screen in full ($($low -join ', '))" }
}

function Send-MenuKey($process, [int]$key) {
    $process.Refresh()
    $scan = [MenuHarness]::MapVirtualKey([uint32]$key, 0)
    $extended = if ($key -eq 0x2D) { 1L -shl 24 } else { 0L }
    $down = 1L -bor ([long]$scan -shl 16) -bor $extended
    $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x100, [IntPtr]$key, [IntPtr]$down)
    Start-Sleep -Milliseconds 100
    $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x101, [IntPtr]$key, [IntPtr]($down -bor 0xC0000000L))
}

# Down and up of several keys at once, so that they reach the same frame.
function Send-MenuKeys($process, [int[]]$keys) {
    $process.Refresh()
    foreach ($up in $false, $true) {
        foreach ($key in $keys) {
            $bits = 1L -bor ([long][MenuHarness]::MapVirtualKey([uint32]$key, 0) -shl 16) -bor $(if ($key -eq 0x2D -or $key -eq 0x24) { 1L -shl 24 } else { 0L })
            if ($up) { $bits = $bits -bor 0xC0000000L }
            $null = [MenuHarness]::PostMessage($process.MainWindowHandle, $(if ($up) { 0x101 } else { 0x100 }), [IntPtr]$key, [IntPtr]$bits)
        }
        Start-Sleep -Milliseconds 60
    }
}

# Both keys down, then released one at a time: the modifier first or the key first.
function Send-MenuChord($process, [int]$modifier, [int]$key, [bool]$modifierFirst) {
    $process.Refresh()
    $bits = { param($k) 1L -bor ([long][MenuHarness]::MapVirtualKey([uint32]$k, 0) -shl 16) -bor $(if ($k -eq 0x2D) { 1L -shl 24 } else { 0L }) }
    foreach ($k in $modifier, $key) { $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x100, [IntPtr]$k, [IntPtr](& $bits $k)); Start-Sleep -Milliseconds 60 }
    $order = if ($modifierFirst) { $modifier, $key } else { $key, $modifier }
    foreach ($k in $order) { $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x101, [IntPtr]$k, [IntPtr]((& $bits $k) -bor 0xC0000000L)); Start-Sleep -Milliseconds 150 }
}

# The pointer: its position goes through menu-mouse.txt (declared token menu_mouse) and, for the game, a posted move.
function Set-MenuMouse($process, [string]$appDirectory, [int]$x, [int]$y) {
    [IO.File]::WriteAllText((Join-Path $appDirectory 'menu-mouse.txt'), "$x $y")
    $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x200, [IntPtr]::Zero, [IntPtr](($y -shl 16) -bor $x))
    Start-Sleep -Milliseconds 300
}

function Send-MenuClick($process, [int]$x, [int]$y) {
    $at = [IntPtr](($y -shl 16) -bor $x)
    $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x201, [IntPtr]1, $at)
    Start-Sleep -Milliseconds 120
    $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x202, [IntPtr]::Zero, $at)
    Start-Sleep -Milliseconds 500
}

function Send-MenuWheel($process, [int]$notches) {
    foreach ($i in 1..[math]::Abs($notches)) {
        $null = [MenuHarness]::PostMessage($process.MainWindowHandle, 0x20A, [IntPtr][long]([math]::Sign($notches) * 120 * 65536), [IntPtr]::Zero)
        Start-Sleep -Milliseconds 100
    }
    Start-Sleep -Milliseconds 400
}

# The last place the add-on reported for a widget, from its log while the demo still writes it.
function Get-MenuWidget($process, [string]$appDirectory, [datetime]$launched, [string]$name) {
    $log = Get-ChildItem -LiteralPath $appDirectory -Filter "OptiScaler-ReShade_$($process.Id)_*.log" | Where-Object { $_.LastWriteTime -ge $launched } | Select-Object -First 1
    if (-not $log) { throw "no add-on log yet" }
    $stream = [IO.File]::Open($log.FullName, 'Open', 'Read', 'ReadWrite')
    try { $text = (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
    $found = [regex]::Matches($text, "state=widget name=$([regex]::Escape($name)) rect=(-?\d+),(-?\d+),(-?\d+),(-?\d+) visible=(\d)")
    if (-not $found.Count) { throw "the add-on did not report the widget $name" }
    $g = $found[$found.Count - 1].Groups
    [pscustomobject]@{ X = ([int]$g[1].Value + [int]$g[3].Value) / 2 -as [int]; Y = ([int]$g[2].Value + [int]$g[4].Value) / 2 -as [int]; Top = [int]$g[2].Value; Visible = [int]$g[5].Value }
}

function Get-MenuScroll($process, [string]$appDirectory, [datetime]$launched) {
    $log = Get-ChildItem -LiteralPath $appDirectory -Filter "OptiScaler-ReShade_$($process.Id)_*.log" | Where-Object { $_.LastWriteTime -ge $launched } | Select-Object -First 1
    if (-not $log) { throw "no add-on log yet" }
    $stream = [IO.File]::Open($log.FullName, 'Open', 'Read', 'ReadWrite')
    try { $text = (New-Object IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
    $found = [regex]::Matches($text, "state=scroll y=(\d+) max=(\d+)")
    if (-not $found.Count) { throw "the add-on did not report a scroll position" }
    $g = $found[$found.Count - 1].Groups
    [pscustomobject]@{ Y = [int]$g[1].Value; Max = [int]$g[2].Value }
}

function Get-MenuInputCount([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try { return @((New-Object IO.StreamReader($stream)).ReadToEnd() -split "`n" | Where-Object { $_ }).Count } finally { $stream.Dispose() }
}

function Save-MenuShot($process, [string]$path) {
    $process.Refresh()
    if (-not [MenuHarness]::Capture($process.MainWindowHandle, $path)) { throw "could not capture the demo window" }
}

# The demo still writes this file: open it with write sharing, and "not yet readable" just means "try again".
function Test-MenuText([string]$path, [string]$text) {
    try {
        $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        try { return (New-Object IO.StreamReader($stream)).ReadToEnd().Contains($text) } finally { $stream.Dispose() }
    } catch [IO.IOException] { return $false }
}

function Invoke-MenuCase($menuCase, [string]$directory) {
    $appDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $Executable).Path
    New-Item -ItemType Directory -Path $directory | Out-Null
    $kind = $menuCase.Kind
    $demoTest = 'input=' + (Join-Path $directory 'game-input.txt')
    if ($menuCase.Format) { $demoTest = "format=$($menuCase.Format);$demoTest" }
    if ($kind -eq 'latedlss') { $demoTest = "dlss=900;$demoTest" }
    $inject = @{ nodlss = 'menu_state_check,menu_tour'; latedlss = 'menu_state_check,menu_tour'; keybind = 'menu_keybind,menu_assume_focus'; open = 'menu_state_check'; norestore = 'menu_state_check,menu_no_restore'; cycle = 'menu_state_check'; lifecycle = 'menu_state_check'; overlay = 'menu_state_check'; both = 'menu_no_exclusive'; fg = 'menu_state_check'; save = 'menu_save,menu_assume_focus'; ctrlkey = 'menu_state_check'; reset = 'menu_state_check'; mouse = 'menu_mouse,menu_assume_focus,menu_state_check' }[$kind]
    $actions = @{ lifecycle = 'resize@900,restoresize@1100,minimise@1300,fullscreen@1700,windowed@2000,recreate@2300'; exit = 'exit@900'; reset = 'fps=60,fullscreen@2400,windowed@3000,recreate@3600' }[$kind]
    $set = @{ OPTISCALER_ADDON_MODE = $(if ($kind -eq 'off') { '' } else { 'visible' }); OPTISCALER_ADDON_FG = $menuCase.Fg; OPTISCALER_ADDON_TEST_INJECT = $inject
        OPTISCALER_ADDON_UPSCALER = ''; OPTISCALER_DEMO_TRACE = ''; DONUT_MEDIA_PATH = (Resolve-Path -LiteralPath $MediaPath).Path
        OPTISCALER_DEMO_MENU_TEST = $demoTest; OPTISCALER_DEMO_FG_TEST = $actions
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
    # ReShade settings of one case only; the file is put back after it.
    $reshadeSettings = @{ ctrlkey = @{ KeyOverlay = '45,1,0,0' }; inputproc = @{ InputProcessing = '1' } }[$kind]
    $reshadeOriginal = $null
    if ($reshadeSettings) {
        $reshadeOriginal = [IO.File]::ReadAllBytes($reshadeIni)
        $changed = @([IO.File]::ReadAllLines($reshadeIni) | ForEach-Object {
                if ($_ -match '^(\w+)=' -and $reshadeSettings.ContainsKey($Matches[1])) { "$($Matches[1])=$($reshadeSettings[$Matches[1]])" } else { $_ } })
        foreach ($key in $reshadeSettings.Keys) { if ($changed -notcontains "$key=$($reshadeSettings[$key])") { throw "$($menuCase.Name): $key not found in ReShade.ini" } }
        [IO.File]::WriteAllLines($reshadeIni, [string[]]$changed)
    }
    $preArchive = Move-ReShadeLogToArchive $appDirectory 'pre' $menuCase.Name
    if ($preArchive) { Write-Host "RESHADE_LOG_ARCHIVED phase=pre case=$($menuCase.Name) path=$preArchive" }
    $stdout = Join-Path $directory 'demo-stdout.txt'
    $iniPath = Join-Path $appDirectory 'OptiScaler.ini'
    $iniBefore = $null
    if ($kind -eq 'mouse') {
        # A short menu, so that some tabs are longer than it and the wheel has something to scroll.
        $iniBefore = [IO.File]::ReadAllBytes($iniPath)
        $section = ''
        $short = @([IO.File]::ReadAllLines($iniPath) | ForEach-Object {
                if ($_ -match '^\[(.+)\]') { $section = $Matches[1] }
                if ($section -eq 'Menu' -and $_ -match '^Height\s*=') { 'Height=400' } else { $_ } })
        if ($short -notcontains 'Height=400') { throw "$($menuCase.Name): [Menu] Height not found in OptiScaler.ini" }
        [IO.File]::WriteAllLines($iniPath, [string[]]$short)
    }
    $launched = Get-Date # Windows reuses process ids: only this run's log files are taken
    $process = Start-Process -FilePath (Join-Path $appDirectory (Split-Path -Leaf $Executable)) -WorkingDirectory $appDirectory `
        -ArgumentList "-d3d11 -width 1600 -height 900 -aamode $(if ($kind -eq 'nodlss' -or $kind -eq 'latedlss') { 'temporal' } else { 'dlss' })" -PassThru -RedirectStandardOutput $stdout
    $notes = @()
    $blocker = $null
    if ($kind -eq 'save') { $iniBefore = [IO.File]::ReadAllBytes($iniPath) }
    try {
        $null = $process.Handle
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($process.MainWindowHandle -eq 0 -and $watch.Elapsed.TotalSeconds -lt 30) {
            Start-Sleep -Milliseconds 250
            $process.Refresh()
            if ($process.HasExited) { throw "$($menuCase.Name): early exit $($process.ExitCode)" }
        }
        if ($process.MainWindowHandle -eq 0) { throw "$($menuCase.Name): main window did not appear within 30 seconds" }
        Start-Sleep -Seconds $(if ($actions -or $kind -eq 'nodlss' -or $kind -eq 'latedlss') { 3 } else { 9 }) # past ReShade's start message
        if ($kind -eq 'never') {
            Save-MenuShot $process (Join-Path $directory 'closed1.png')
            Start-Sleep -Seconds 2
            Save-MenuShot $process (Join-Path $directory 'closed2.png')
        }
        elseif ($kind -eq 'open' -or $kind -eq 'format') {
            Save-MenuShot $process (Join-Path $directory 'closed1.png')
            Send-MenuKey $process 0x4A # J: the game must get it (menu closed)
            Start-Sleep -Milliseconds 500
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 2
            Save-MenuShot $process (Join-Path $directory 'open.png')
            Send-MenuKey $process 0x4B # K: the game must NOT get it
            Start-Sleep -Milliseconds 500
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 2
            Save-MenuShot $process (Join-Path $directory 'closed2.png')
            Send-MenuKey $process 0x4C # L: the game must get it again
            Start-Sleep -Milliseconds 500
        }
        elseif ($kind -eq 'nodlss' -or $kind -eq 'latedlss') {
            Save-MenuShot $process (Join-Path $directory 'closed1.png')
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds $(if ($kind -eq 'latedlss') { 12 } else { 6 }) # the tour of the tabs; DLSS starts at frame 900
            $process.Refresh()
            if ($process.HasExited) { throw "$($menuCase.Name): early exit $($process.ExitCode)" }
            Save-MenuShot $process (Join-Path $directory 'open.png')
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 2
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
        }
        elseif ($kind -eq 'keybind') {
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 4   # the add-on opens the Menu tab, starts choosing the key, then changes the tab
            Send-MenuKey $process 0x57; Start-Sleep -Seconds 1   # W: must not become the menu key
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1   # Insert still closes
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1   # and opens
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
        }
        elseif ($kind -eq 'save') {
            # F13 (0x7C) changes an option in the open menu, F14 (0x7D) presses Save Settings.
            $keep = { param($file) Copy-Item -LiteralPath $iniPath -Destination (Join-Path $directory $file) }
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 2
            & $keep 'ini-start.ini'
            $written = (Get-Item -LiteralPath $iniPath).LastWriteTimeUtc.Ticks
            Send-MenuKey $process 0x7D; Start-Sleep -Seconds 2
            & $keep 'ini-unchanged.ini'
            $notes += "unchanged_rewritten=$([int]((Get-Item -LiteralPath $iniPath).LastWriteTimeUtc.Ticks -ne $written))"
            Send-MenuKey $process 0x7C; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x7D; Start-Sleep -Seconds 2
            & $keep 'ini-one.ini'
            (Get-Item -LiteralPath $iniPath).IsReadOnly = $true
            Send-MenuKey $process 0x7C; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x7D; Start-Sleep -Seconds 2
            & $keep 'ini-readonly.ini'
            (Get-Item -LiteralPath $iniPath).IsReadOnly = $false
            # A file that is not read-only and still cannot be written: a folder sits where the temporary file goes.
            $blocker = "$iniPath.$($process.Id).tmp"
            New-Item -ItemType Directory -Path $blocker | Out-Null
            Send-MenuKey $process 0x7D; Start-Sleep -Seconds 2
            Save-MenuShot $process (Join-Path $directory 'blocked.png')
            & $keep 'ini-blocked.ini'
            Remove-Item -LiteralPath $blocker
            # Nothing to save and no file: F13 takes the change back, the file is moved away, Save must not create one.
            Move-Item -LiteralPath $iniPath -Destination (Join-Path $directory 'ini-moved.ini')
            Send-MenuKey $process 0x7C; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x7D; Start-Sleep -Seconds 2
            $notes += "missing_created=$([int](Test-Path -LiteralPath $iniPath))"
            Copy-Item -LiteralPath (Join-Path $directory 'ini-moved.ini') -Destination $iniPath -Force
            $notes += "temporary_files=$(@(Get-ChildItem -LiteralPath $appDirectory -Filter 'OptiScaler.ini.*.tmp').Count)"
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
        }
        elseif ($kind -eq 'ctrlkey') {
            # ReShade's key is Ctrl+Insert, the menu key Insert. The modifier is released first, then the key first.
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
            foreach ($modifierFirst in $true, $true, $false, $false) { Send-MenuChord $process 0x11 0x2D $modifierFirst; Start-Sleep -Seconds 1 }
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
            Send-MenuChord $process 0x11 0x2D $true; Start-Sleep -Seconds 1   # over the open menu
            Save-MenuShot $process (Join-Path $directory 'reshade.png')
            Send-MenuChord $process 0x11 0x2D $true; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
        }
        elseif ($kind -eq 'reset') {
            $press = { param([int]$key) Send-MenuKey $process $key; Start-Sleep -Seconds 1 }
            $resize = { param([int]$by) if (-not [MenuHarness]::Grow($process.MainWindowHandle, $by, $by / 2)) { throw "could not resize" }; Start-Sleep -Seconds 2 }
            $action = { param([string]$text)
                $wait = [Diagnostics.Stopwatch]::StartNew()
                while (-not (Test-MenuText $stdout $text)) {
                    if ($process.HasExited -or $wait.Elapsed.TotalSeconds -gt 90) { throw "the demo action '$text' did not happen" }
                    Start-Sleep -Milliseconds 250
                }
                Start-Sleep -Seconds 2 }
            $late = { param([string]$text) if (Test-MenuText $stdout $text) { throw "'$text' happened before the harness was ready" } }
            & $press 0x2D; & $press 0x2D
            & $press 0x24; & $resize 160; & $press 0x2D     # overlay open over a resize, then the menu key
            Save-MenuShot $process (Join-Path $directory 'after-resize.png')
            & $press 0x2D
            & $press 0x24; & $resize -160; & $press 0x24; & $press 0x2D   # closed by Home after the resize
            & $press 0x2D
            & $late 'action=fullscreen '
            & $press 0x24; & $action 'action=fullscreen '; & $press 0x2D; & $press 0x2D
            & $action 'action=windowed '
            & $late 'action=recreate '
            & $press 0x24; & $action 'action=recreate '; & $press 0x2D; & $press 0x2D   # a new swapchain: overlay closed
        }
        elseif ($kind -eq 'inputproc') {
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 2
            Save-MenuShot $process (Join-Path $directory 'open.png')
            Send-MenuKey $process 0x4B
            Start-Sleep -Milliseconds 500
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 1
        }
        elseif ($kind -eq 'mouse') {
            $widget = { param($name) Get-MenuWidget $process $appDirectory $launched $name }
            $click = { param($x, $y) Set-MenuMouse $process $appDirectory $x $y; Send-MenuClick $process $x $y }
            $gameInput = Join-Path $directory 'game-input.txt'
            $outside = { Set-MenuMouse $process $appDirectory 1300 700; Send-MenuClick $process 1300 700; Send-MenuWheel $process -1 }
            & $outside                                    # menu closed: the game gets these
            $notes += "input_before_open=$(Get-MenuInputCount $gameInput)"
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 2
            $notes += "input_open=$(Get-MenuInputCount $gameInput)"
            $box = & $widget 'override_sharpness'
            if (-not $box.Visible) { throw "the Override checkbox is not on screen" }
            & $click $box.X $box.Y                        # the checkbox
            Save-MenuShot $process (Join-Path $directory 'open.png')
            Copy-Item -LiteralPath $iniPath -Destination (Join-Path $directory 'ini-before.ini')
            $save = & $widget 'save'
            & $click $save.X $save.Y
            Start-Sleep -Seconds 1
            Copy-Item -LiteralPath $iniPath -Destination (Join-Path $directory 'ini-saved.ini')
            # The wheel, on the first tab that is longer than the menu (reached by clicking the sidebar).
            $scroll = { Get-MenuScroll $process $appDirectory $launched }
            $tall = $null
            foreach ($tab in 'Upscaling', 'Compatibility', 'Menu', 'Frame Gen', 'Latency', 'Textures', 'Status') {
                $at = & $widget $tab
                & $click $at.X $at.Y
                Set-MenuMouse $process $appDirectory 900 450  # over the body of the menu
                if ((& $scroll).Max -gt 0) { $tall = $tab; break }
            }
            if (-not $tall) { throw "no tab is longer than the menu: the wheel cannot be tested" }
            $top = (& $scroll).Y
            Send-MenuWheel $process -2
            $scrolled = (& $scroll).Y
            Send-MenuWheel $process 2
            $notes += "wheel_tab=$($tall -replace ' ', '_') wheel_y_before=$top wheel_y_scrolled=$scrolled wheel_y_back=$((& $scroll).Y)"
            $close = & $widget 'close'
            Set-MenuMouse $process $appDirectory $close.X $close.Y
            Send-MenuClick $process $close.X $close.Y
            Start-Sleep -Seconds 1
            $notes += "input_closed=$(Get-MenuInputCount $gameInput)"
            Save-MenuShot $process (Join-Path $directory 'closed2.png')
            Set-MenuMouse $process $appDirectory 1200 600; Send-MenuClick $process 1200 600; Send-MenuWheel $process -1
            Start-Sleep -Milliseconds 500
        }
        elseif ($kind -eq 'off') {
            Save-MenuShot $process (Join-Path $directory 'closed1.png')
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 2
            Save-MenuShot $process (Join-Path $directory 'closed2.png')
        }
        elseif ($kind -eq 'overlay') {
            # Insert = 0x2D (menu), Home = 0x24 (ReShade's overlay). Each step of the table of transitions, then quick ones.
            # H1-H4, one press per step (the exact transitions are asserted): menu open and closed, Home with nothing open,
            # Home again, Home over the menu, Insert over ReShade, Home over the menu, Home.
            foreach ($key in 0x2D, 0x2D, 0x24, 0x24, 0x2D, 0x24, 0x2D, 0x24, 0x24) { Send-MenuKey $process $key; Start-Sleep -Seconds 1 }
            Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1
            Save-MenuShot $process (Join-Path $directory 'menu.png')
            Send-MenuKey $process 0x24; Start-Sleep -Seconds 2
            Save-MenuShot $process (Join-Path $directory 'reshade.png')
            Send-MenuKey $process 0x24; Start-Sleep -Seconds 1
            Send-MenuKey $process 0x2D; Send-MenuKey $process 0x2D; Start-Sleep -Seconds 1 # double press
            foreach ($i in 1..10) { # both keys in one frame, and nearly so
                Send-MenuKeys $process @(0x24, 0x2D); Start-Sleep -Milliseconds 700
                Send-MenuKeys $process @(0x2D, 0x24); Start-Sleep -Milliseconds 700
            }
        }
        elseif ($kind -eq 'both') {
            foreach ($key in 0x2D, 0x24, 0x2D) { Send-MenuKey $process $key; Start-Sleep -Seconds 1 }
        }
        elseif ($kind -eq 'fg') {
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 4
            Save-MenuShot $process (Join-Path $directory 'open.png')
            Start-Sleep -Seconds 1
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 1
            Save-MenuShot $process (Join-Path $directory 'closed2.png')
        }
        elseif ($kind -eq 'norestore') {
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 3
            Send-MenuKey $process 0x2D
            Start-Sleep -Seconds 1
        }
        elseif ($kind -eq 'cycle') {
            foreach ($i in 1..100) {
                Send-MenuKey $process 0x2D; Start-Sleep -Milliseconds 250
                Send-MenuKey $process 0x2D; Start-Sleep -Milliseconds 250
                if ($i -eq 5 -or $i -eq 100) {
                    Start-Sleep -Seconds 2
                    $process.Refresh()
                    $notes += "cycle=$i handles=$($process.HandleCount) private=$($process.PrivateMemorySize64)"
                }
            }
        }
        else { # lifecycle, exit: opened once, the demo's own actions do the rest
            Send-MenuKey $process 0x2D
            $last = if ($kind -eq 'exit') { 'action=exit ' } else { 'action=recreate ' }
            $wait = [Diagnostics.Stopwatch]::StartNew()
            while (-not $process.HasExited -and $wait.Elapsed.TotalSeconds -lt 120 -and -not (Test-MenuText $stdout $last)) {
                Start-Sleep -Milliseconds 500
            }
            if ($kind -eq 'lifecycle') {
                Start-Sleep -Seconds 3
                if (-not $process.HasExited) { Save-MenuShot $process (Join-Path $directory 'open.png') }
            }
        }
        if ($kind -eq 'exit') {
            if (-not $process.WaitForExit(30000)) { throw "$($menuCase.Name): the demo did not exit by itself" }
        }
        else {
            $process.Refresh()
            if ($process.HasExited) { throw "$($menuCase.Name): early exit $($process.ExitCode)" }
            if (-not $process.CloseMainWindow()) { throw "$($menuCase.Name): could not request close" }
            if (-not $process.WaitForExit(30000)) { throw "$($menuCase.Name): close timed out" }
        }
    }
    finally {
        $process.Refresh()
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue; $null = $process.WaitForExit(15000) }
        foreach ($filter in @("OptiScaler-ReShade_$($process.Id)_*.log", "OptiScaler-Core_$($process.Id).log")) {
            Get-ChildItem -LiteralPath $appDirectory -Filter $filter | Where-Object { $_.LastWriteTime -ge $launched } | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $directory }
        }
        if (Test-Path -LiteralPath (Join-Path $appDirectory 'ReShade.log')) {
            Copy-Item -LiteralPath (Join-Path $appDirectory 'ReShade.log') -Destination $directory
            $null = Move-ReShadeLogToArchive $appDirectory 'post' $menuCase.Name
        }
        foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
        if ($reshadeOriginal) { [IO.File]::WriteAllBytes($reshadeIni, $reshadeOriginal) }
        if ($blocker -and (Test-Path -LiteralPath $blocker -PathType Container)) { Remove-Item -LiteralPath $blocker }
        Remove-Item -LiteralPath (Join-Path $appDirectory 'menu-mouse.txt') -ErrorAction SilentlyContinue
        if ($iniBefore) {
            (Get-Item -LiteralPath $iniPath).IsReadOnly = $false
            [IO.File]::WriteAllBytes($iniPath, $iniBefore)
        }
    }
    [IO.File]::WriteAllLines((Join-Path $directory 'menu-meta.txt'), [string[]](@("exit=$($process.ExitCode) layers=$([int][bool]$DebugLayers)") + $notes))
}

function Assert-MenuCase($menuCase, [string]$directory) {
    $name = $menuCase.Name; $kind = $menuCase.Kind
    $meta = [IO.File]::ReadAllText((Join-Path $directory 'menu-meta.txt'))
    if ($meta -notmatch 'exit=(-?\d+)') { throw "${name}: menu-meta.txt malformed" }
    if ([int]$Matches[1] -ne 0) { throw "${name}: demo exit code $($Matches[1])" }
    $logs = @(Get-ChildItem -LiteralPath $directory -Filter 'OptiScaler-ReShade_*.log')
    if ($logs.Count -ne 1) { throw "${name}: expected one add-on log, found $($logs.Count)" }
    $lines = @([IO.File]::ReadAllLines($logs[0].FullName))
    $menu = @($lines | Where-Object { $_ -match '\bevent=addon_menu(_setting)?\b' })
    if (@($menu | Where-Object { $_ -match 'state=(error|unavailable)' }).Count) { throw "${name}: the menu reported $(@($menu -match 'state=(error|unavailable)')[0])" }
    if ($kind -ne 'exit' -and $kind -ne 'off') { # ExitProcess skips the add-on's unload, as for every other add-on evidence
        $shutdown = @($lines | Where-Object { $_ -match '\bevent=logger_shutdown ' })
        if (-not $shutdown.Count -or @($shutdown | Where-Object { $_ -notmatch 'dropped=0 file_write_failed=0 .*truncated=0' }).Count) { throw "${name}: logger_shutdown missing or not clean" }
        if (-not @($lines | Where-Object { $_ -match '\bevent=core_shutdown hooks_installed=0 changed_prologues=0 changed_iat=0 ' }).Count) { throw "${name}: core_shutdown with hooks left or missing" }
        if ($kind -eq 'nodlss') {
            if (@($lines | Where-Object { $_ -match '\bevent=addon_upscale_eval_(create\b|summary evaluates=[1-9])' }).Count) { throw "${name}: DLSS was evaluated, this case must have none" }
        }
        elseif (-not @($lines | Where-Object { $_ -match '\bevent=addon_upscale_eval_summary evaluates=[1-9]\d* succeeded=[1-9]\d* failures=0 ' }).Count) { throw "${name}: no successful upscaler evaluations" }
    }
    if (@($lines | Where-Object { $_ -match '\bevent=addon_upscale_eval_error\b' }).Count) { throw "${name}: upscaler evaluation error" }
    $count = { param($pattern) @($menu | Where-Object { $_ -match $pattern }).Count }
    $shot = { param($file) $path = Join-Path $directory $file; if (-not (Test-Path -LiteralPath $path)) { throw "${name}: $file missing" }; $path }
    if ($kind -eq 'never') {
        if ($menu.Count) { throw "${name}: $($menu.Count) menu line(s) although it was never opened" }
        $same = [MenuHarness]::Changed((& $shot 'closed1.png'), (& $shot 'closed2.png'))
        Write-Host "MENU_IMAGE case=$name never_vs_never=$([math]::Round($same, 4))"
        if ($same -gt 0.02) { throw "${name}: the still scene changes by $same, the image checks cannot be trusted" }
    }
    elseif ($kind -eq 'open' -or $kind -eq 'format') {
        if ((& $count 'state=open source=key ') -ne 1) { throw "${name}: expected one open by key" }
        if ((& $count 'state=closed reason=key frames=(\d{2,}) state_changes=0') -ne 1) { throw "${name}: expected one close by key with frames drawn and state unchanged" }
        if (& $count 'state=d3d11_state_changed') { throw "${name}: the game's D3D11 state changed" }
        if (& $count 'state=input_processing ') { throw "${name}: a notice about ReShade's input setting although it blocks everything" }
        if ($menuCase.Dxgi -and (& $count "state=target .* format=$($menuCase.Dxgi) ") -lt 1) { throw "${name}: the back buffer is not format $($menuCase.Dxgi)" }
        $openShare = [MenuHarness]::Changed((& $shot 'closed1.png'), (& $shot 'open.png'))
        $afterShare = [MenuHarness]::Changed((& $shot 'closed1.png'), (& $shot 'closed2.png'))
        Write-Host "MENU_IMAGE case=$name open=$([math]::Round($openShare, 4)) after_close=$([math]::Round($afterShare, 4))"
        Assert-MenuPicture $name (& $shot 'closed1.png') (& $shot 'open.png')
        if ($afterShare -gt 0.02) { throw "${name}: the image after closing differs from before ($afterShare)" }
        $keys = @([IO.File]::ReadAllLines((& $shot 'game-input.txt')) | Where-Object { $_ -match '^key \d+ 1$' } | ForEach-Object { [int]($_ -split ' ')[1] })
        if ($keys -notcontains 74 -or $keys -notcontains 76) { throw "${name}: the game did not get the keys sent with the menu closed (got $($keys -join ','))" }
        if ($keys -contains 75) { throw "${name}: the game got a key while the menu was open" }
    }
    elseif ($kind -eq 'nodlss' -or $kind -eq 'latedlss') {
        if ((& $count 'state=open source=key ') -ne 2 -or (& $count 'state=closed reason=key .*state_changes=0') -ne 2) { throw "${name}: expected two clean open/close by key" }
        foreach ($tab in 'Upscaling', 'Frame Gen', 'Latency', 'Textures', 'Compatibility', 'Menu', 'Status') {
            if ((& $count "state=tour tab=$tab`$") -lt 1) { throw "${name}: tab $tab was not visited" }
        }
        if (& $count 'state=d3d11_state_changed') { throw "${name}: the game's D3D11 state changed" }
        $null = & $shot 'open.png'
        if ($kind -eq 'latedlss') {
            $at = @{}
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if (-not $at.open -and $lines[$i] -match '\bevent=addon_menu state=open ') { $at.open = $i }
                if (-not $at.create -and $lines[$i] -match '\bevent=addon_upscale_eval_create result=ok') { $at.create = $i }
                if (-not $at.closed -and $lines[$i] -match '\bevent=addon_menu state=closed ') { $at.closed = $i }
            }
            if (-not ($at.create -and $at.open -lt $at.create -and $at.create -lt $at.closed)) { throw "${name}: DLSS did not start while the menu was open" }
        }
    }
    elseif ($kind -eq 'keybind') {
        if ((& $count 'state=key_capture_started') -ne 1) { throw "${name}: the choice of the menu key did not start" }
        if ((& $count 'state=key_capture_cancelled reason=not_drawn') -ne 1) { throw "${name}: the pending choice was not dropped when the tab changed" }
        if ((& $count 'state=open source=key ') -ne 2 -or (& $count 'state=closed reason=key ') -ne 2) { throw "${name}: Insert did not keep closing and opening the menu (a later key took its place?)" }
        if (& $count 'state=key_capture_assigned') { throw "${name}: a key was taken as the menu key" }
    }
    elseif ($kind -eq 'save') {
        $text = { param($file) [Convert]::ToBase64String([IO.File]::ReadAllBytes((& $shot $file))) }
        $saves = @($menu | Where-Object { $_ -match 'state=settings_save ' } | ForEach-Object { $_ -replace '^.*state=settings_save ', '' })
        $expected = 'result=ok keys=0|result=ok keys=1|result=failed error=6009 keys=1 notice=read_only|result=failed error=5 keys=1 notice=cannot_write|result=ok keys=0'
        if (($saves -join '|').Trim() -cne $expected) { throw "${name}: the saves reported '$($saves -join '|')', expected '$expected'" }
        if ((& $text 'ini-start.ini') -cne (& $text 'ini-unchanged.ini')) { throw "${name}: Save with nothing changed changed OptiScaler.ini" }
        $before = @([IO.File]::ReadAllLines((& $shot 'ini-unchanged.ini')))
        $after = @([IO.File]::ReadAllLines((& $shot 'ini-one.ini')))
        if ($before.Count -ne $after.Count) { throw "${name}: Save of one option changed the number of lines ($($before.Count) to $($after.Count))" }
        $differ = @(0..($before.Count - 1) | Where-Object { $before[$_] -cne $after[$_] })
        if ($differ.Count -ne 1 -or $after[$differ[0]] -notmatch '^OverrideSharpness\s*=\s*true$') { throw "${name}: Save of one option changed $($differ.Count) line(s), expected OverrideSharpness only" }
        if ((& $text 'ini-one.ini') -cne (& $text 'ini-readonly.ini')) { throw "${name}: the read-only OptiScaler.ini was changed" }
        if ((& $text 'ini-one.ini') -cne (& $text 'ini-blocked.ini')) { throw "${name}: the save that could not be written changed OptiScaler.ini" }
        if ($meta -notmatch 'unchanged_rewritten=0\b') { throw "${name}: Save with nothing changed wrote OptiScaler.ini again" }
        if ($meta -notmatch 'missing_created=0\b') { throw "${name}: Save with nothing changed created OptiScaler.ini" }
        if ($meta -notmatch 'temporary_files=0\b') { throw "${name}: a temporary file was left beside OptiScaler.ini" }
    }
    elseif ($kind -eq 'ctrlkey' -or $kind -eq 'reset') {
        $steps = (@($menu | ForEach-Object {
            if ($_ -match 'state=open .* replaced=(\w+) ') { "open:$($Matches[1])" }
            elseif ($_ -match 'state=closed reason=(\w+) ') { "closed:$($Matches[1])" }
            elseif ($_ -match 'state=reshade_overlay open=(\d)') { "reshade:$($Matches[1])" } }) -join ' ')
        $menuTwice = 'open:none closed:key'
        $expected = if ($kind -eq 'ctrlkey') {
            "$menuTwice reshade:1 reshade:0 reshade:1 reshade:0 open:none closed:reshade_overlay reshade:1 reshade:0 $menuTwice"
        }
        else {
            "$menuTwice reshade:1 reshade:0 open:reshade_overlay closed:key reshade:1 reshade:0 $menuTwice reshade:1 reshade:0 open:reshade_overlay closed:key reshade:1 $menuTwice"
        }
        if ($steps -cne $expected) { throw "${name}: the transitions differ: $steps" }
        if (& $count 'state=both_open') { throw "${name}: ReShade's overlay and the menu were open at the same time" }
        if (& $count 'state=d3d11_state_changed') { throw "${name}: the game's D3D11 state changed" }
        if ($kind -eq 'reset') {
            $demo = [IO.File]::ReadAllText((& $shot 'demo-stdout.txt'))
            foreach ($action in 'fullscreen', 'windowed', 'recreate') {
                if ($demo -notmatch "action=$action result=0x00000000") { throw "${name}: demo action $action did not happen" }
            }
            if ((& $count 'state=overlay_kept_over_reset ') -lt 3) { throw "${name}: ReShade's open overlay was not kept over the resets" }
            $null = & $shot 'after-resize.png'
        }
        else { $null = & $shot 'reshade.png' }
    }
    elseif ($kind -eq 'inputproc') {
        if ((& $count 'state=input_processing value=1 ') -ne 1) { throw "${name}: the menu did not notice ReShade's input setting" }
        $got = @([IO.File]::ReadAllLines((& $shot 'game-input.txt')) | Where-Object { $_ -match '^key 75 1$' }).Count
        Write-Host "MENU_INPUT case=$name game_got_key_with_menu_open=$got"
        $null = & $shot 'open.png'
    }
    elseif ($kind -eq 'mouse') {
        if ($meta -notmatch 'input_before_open=(\d+)\r?\ninput_open=(\d+)\r?\nwheel_tab=\w+ wheel_y_before=(\d+) wheel_y_scrolled=(\d+) wheel_y_back=(\d+)\r?\ninput_closed=(\d+)') { throw "${name}: menu-meta.txt lacks the mouse notes" }
        $n0 = [int]$Matches[1]; $n1 = [int]$Matches[2]; $top = [int]$Matches[3]; $scrolled = [int]$Matches[4]; $back = [int]$Matches[5]; $n2 = [int]$Matches[6]
        $inputLines = @([IO.File]::ReadAllLines((& $shot 'game-input.txt')))
        $phase = { param($from, $to) if ($to -gt $from) { $inputLines[$from..($to - 1)] } }
        foreach ($part in @(@{ Label = 'before opening'; Lines = @(& $phase 0 $n0); X = 1300; Y = 700 }, @{ Label = 'after closing'; Lines = @(& $phase $n2 $inputLines.Count); X = 1200; Y = 600 })) {
            foreach ($wanted in "move $($part.X) $($part.Y)", 'button 0 1', 'button 0 0', 'wheel 0 -1') {
                if ($part.Lines -notcontains $wanted) { throw "${name}: the game did not get '$wanted' $($part.Label)" }
            }
        }
        $leaked = @(& $phase $n1 $n2 | Where-Object { $_ -match '^(button|wheel|move) ' })
        Write-Host "MENU_INPUT case=$name while_open=$($leaked.Count) wheel_y=$top,$scrolled,$back"
        if ($leaked.Count) { throw "${name}: the game got mouse input while the menu was open: $($leaked[0])" }
        if (-not ($scrolled -gt $top -and $back -lt $scrolled)) { throw "${name}: the wheel did not scroll the menu (positions $top, $scrolled, $back)" }
        $saves = @($menu | Where-Object { $_ -match 'state=settings_save ' } | ForEach-Object { $_ -replace '^.*state=settings_save ', '' })
        if ($saves.Count -ne 1 -or $saves[0].Trim() -cne 'result=ok keys=1') { throw "${name}: the click on Save Settings reported '$($saves -join '|')', expected one save of one key" }
        $before = @([IO.File]::ReadAllLines((& $shot 'ini-before.ini')))
        $after = @([IO.File]::ReadAllLines((& $shot 'ini-saved.ini')))
        if ($before.Count -ne $after.Count) { throw "${name}: Save changed the number of lines" }
        $differ = @(0..($before.Count - 1) | Where-Object { $before[$_] -cne $after[$_] })
        if ($differ.Count -ne 1 -or $after[$differ[0]] -notmatch '^OverrideSharpness\s*=\s*true$') { throw "${name}: Save changed $($differ.Count) line(s), expected OverrideSharpness only (the checkbox click)" }
        if ((& $count 'state=closed reason=close_button .*state_changes=0') -ne 1 -or (& $count 'state=open ') -ne 1) { throw "${name}: the Close button did not close the menu" }
    }
    elseif ($kind -eq 'off') {
        if ($menu.Count) { throw "${name}: menu line(s) with the add-on not started" }
        $share = [MenuHarness]::Changed((& $shot 'closed1.png'), (& $shot 'closed2.png'))
        if ($share -gt 0.02) { throw "${name}: the image changed after the shortcut key ($share)" }
    }
    elseif ($kind -eq 'overlay') {
        $steps = @($menu | ForEach-Object {
            if ($_ -match 'state=open .* replaced=(\w+) ') { "open:$($Matches[1])" }
            elseif ($_ -match 'state=closed reason=(\w+) ') { "closed:$($Matches[1])" }
            elseif ($_ -match 'state=reshade_overlay open=(\d)') { "reshade:$($Matches[1])" } })
        $expected = 'open:none closed:key reshade:1 reshade:0 open:none closed:reshade_overlay reshade:1 reshade:0 open:reshade_overlay closed:reshade_overlay reshade:1 reshade:0'
        if (($steps | Select-Object -First 12) -join ' ' -cne $expected) { throw "${name}: the H1-H4 transitions differ: $(($steps | Select-Object -First 12) -join ' ')" }
        if (& $count 'state=both_open') { throw "${name}: ReShade's overlay and the menu were open at the same time" }
        if ((& $count 'state=open .* replaced=reshade_overlay ') -lt 1) { throw "${name}: the menu key did not replace ReShade's overlay" }
        if ((& $count 'state=closed reason=reshade_overlay .*state_changes=0') -lt 2) { throw "${name}: ReShade's overlay did not replace the menu" }
        if (& $count 'state=reshade_overlay open=1 menu=1') { throw "${name}: an overlay opened and left the menu open" }
        $share = [MenuHarness]::Changed((& $shot 'menu.png'), (& $shot 'reshade.png'))
        Write-Host "MENU_IMAGE case=$name menu_vs_reshade=$([math]::Round($share, 4))"
        if ($share -lt 0.05) { throw "${name}: the picture did not change from the menu to ReShade's overlay" }
    }
    elseif ($kind -eq 'both') {
        if ((& $count 'state=both_open') -lt 1) { throw "${name}: the check did not see both panels open (negative control)" }
    }
    elseif ($kind -eq 'fg') {
        if ((& $count 'state=open source=key ') -ne 1 -or (& $count 'state=closed reason=key frames=(\d{2,}) state_changes=0') -ne 1) { throw "${name}: not opened and closed once with frames drawn" }
        if (-not @($lines | Where-Object { $_ -match "\bevent=addon_fg phase=created output=$($menuCase.Fg) " }).Count) { throw "${name}: no frame generation swapchain" }
        if (-not @($lines | Where-Object { $_ -match '\bevent=addon_fg phase=summary dispatched=[1-9]\d* dispatch_failed=0 copies=[1-9]\d* copy_failures=0' }).Count) { throw "${name}: frame generation did not run clean" }
        $share = [MenuHarness]::Changed((& $shot 'open.png'), (& $shot 'closed2.png'))
        Write-Host "MENU_IMAGE case=$name open_vs_closed=$([math]::Round($share, 4))"
        Assert-MenuPicture $name (& $shot 'closed2.png') (& $shot 'open.png')
    }
    elseif ($kind -eq 'norestore') {
        if ((& $count 'state=d3d11_state_changed') -ne 1) { throw "${name}: the state check did not see the unrestored state (negative control)" }
    }
    elseif ($kind -eq 'cycle') {
        if ((& $count 'state=open ') -ne 100 -or (& $count 'state=closed reason=key .*state_changes=0') -ne 100) { throw "${name}: expected 100 clean open/close, got $(& $count 'state=open ') / $(& $count 'state=closed ')" }
        if ($meta -notmatch '(?s)cycle=5 handles=(\d+) private=(\d+).*cycle=100 handles=(\d+) private=(\d+)') { throw "${name}: no handle counts" }
        $handles = [int]$Matches[3] - [int]$Matches[1]; $bytes = [long]$Matches[4] - [long]$Matches[2]
        Write-Host "MENU_RESOURCES case=$name handles_delta=$handles private_delta=$bytes"
        if ($handles -gt 30 -or $bytes -gt 64MB) { throw "${name}: resources grow over 95 cycles (handles $handles, bytes $bytes)" }
    }
    else {
        if ((& $count 'state=open ') -ne 1) { throw "${name}: expected one open" }
        if (& $count 'state=closed reason=(?!shutdown)') { throw "${name}: the menu closed on its own: $(@($menu -match 'state=closed')[0])" }
        if ($kind -eq 'lifecycle') {
            $stdout = [IO.File]::ReadAllText((& $shot 'demo-stdout.txt'))
            foreach ($action in 'resize', 'restoresize', 'minimise', 'fullscreen', 'windowed', 'recreate') {
                if ($stdout -notmatch "action=$action result=0x00000000") { throw "${name}: demo action $action did not happen" }
            }
            if ((& $count 'state=target ') -lt 3) { throw "${name}: the menu did not follow the new back buffers" }
            if ((& $count 'state=closed reason=shutdown .*state_changes=0') -ne 1) { throw "${name}: not open until the end, or state changed" }
            $null = & $shot 'open.png'
        }
    }
    $debug = Join-Path $directory 'debug-layers.txt'
    $layersAsked = $DebugLayers -or $meta -match '\blayers=1\b'
    if ($layersAsked -and -not (Test-Path -LiteralPath $debug)) { throw "${name}: debug layers asked for but debug-layers.txt is missing" }
    if ((Test-Path -LiteralPath $debug) -and $kind -ne 'norestore') {
        $errors = @([IO.File]::ReadAllLines($debug) | Where-Object { $_ -match '^message .*severity=(ERROR|CORRUPTION)' })
        if ($errors.Count) { throw "${name}: $($errors.Count) debug layer error(s); first: $($errors[0])" }
    }
}

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
foreach ($menuCase in $menuCases) {
    $directory = Join-Path $output $menuCase.Name
    try {
        if (-not $Replay) {
            if (Get-Process -Name 'ngx_dlss_demo', 'ngx_dlss_demo_av', 'PresentMon-*' -ErrorAction SilentlyContinue) { throw "$($menuCase.Name): a demo or PresentMon is already running" }
            Invoke-MenuCase $menuCase $directory
        }
        elseif (-not (Test-Path -LiteralPath $directory -PathType Container)) {
            throw "$($menuCase.Name): no case folder in the replay (leave it out with -AddonMenuCase)"
        }
        Assert-MenuCase $menuCase $directory
        Write-Output "PASS $($menuCase.Name)"
        $passed++
    }
    catch {
        $failures.Add($menuCase.Name)
        Write-Output "HARNESS_FAILURE $($menuCase.Name): $($_.Exception.Message)"
        if (-not $ContinueOnError) { break }
    }
}
Write-Output "HARNESS_SUMMARY passed=$passed failed=$($failures.Count) pass_log_only=0 unverified=0 not_selected=$notSelected"
$script:MenuExitCode = if ($failures.Count) { 1 } else { 0 }
